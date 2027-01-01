#!/usr/bin/env python3
"""Out-of-town local stations: one small file per station, so the TV fetches
only the rows it shows. Separate from fetch.ps1 so a refusal here cannot break
the Boston guide. Output: out/st/<CALL>.json and out/index.json.

How it stays full when the listings site refuses requests (it answers 429
"Too Many Requests" on some days):
  - It starts from the listings already published (prev/, the markets branch)
    and only replaces what it has fetched again. Nothing goes blank.
  - It asks at a steady pace, and waits (1, 2, 4, 5 minutes) after a refusal.
  - It fetches two days ahead, so one missed day still leaves listings.
  - Missing hours come first, soonest first; refreshing comes last.

Run: python3 markets.py   (standard library only)
"""
import datetime
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, 'out')
PREV = os.path.join(HERE, 'prev')
URL = os.environ.get('GRID_URL', 'https://tvlistings.gracenote.com/api/grid')
PACE = float(os.environ.get('PACE', '1.0'))          # seconds between requests
WAITS = [float(x) for x in os.environ.get('WAITS', '60,120,240,300').split(',')]
BUDGET = float(os.environ.get('BUDGET', '3600'))     # stop asking after this many seconds
WINDOW = 6 * 3600
AHEAD = 48 * 3600
REFRESH = 12 * 3600       # listings this near are asked for again every day
MAX_ERRORS = 20           # other errors in a row (site down) before giving up


class Refused(Exception):
    pass


def read_lines(name):
    with open(os.path.join(HERE, name), encoding='utf-8') as f:
        return [x.strip() for x in f]


def read_json(path, default):
    try:
        with open(path, encoding='utf-8') as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def base(call):
    """Main-channel variants only: WCVB, WCVBDT, WCVBHD (not WCVBDT2)."""
    return re.match(r'^(.+?)(DT|HD|SD|CD|LD)?$', call.upper()).group(1)


def unix(iso):
    d = datetime.datetime.fromisoformat(iso.replace('Z', '+00:00'))
    if d.tzinfo is None:
        d = d.replace(tzinfo=datetime.timezone.utc)
    return int(d.timestamp())


class Site:
    """Asks the listings site, at a steady pace, and waits when it refuses."""

    def __init__(self):
        self.start = self.last = time.time()
        self.calls = self.refusals = self.errors = self.row = 0

    def left(self):
        return BUDGET - (time.time() - self.start)

    def grid(self, zipcode, t):
        """One 6-hour window for one market. None = this one failed, go on."""
        url = (URL + '?lineupId=USA-lineupId-DEFAULT&timespan=6&headendId=lineupId&country=USA'
               '&timezone=&device=-&postalCode=%s&isOverride=true&time=%d&pref=16%%2C128&userId=-'
               '&aid=orbebb&languagecode=en-us' % (zipcode, t))
        for wait in WAITS + [None]:
            time.sleep(max(0, self.last + PACE - time.time()))
            if self.left() <= 0:
                raise Refused('out of time')
            self.last = time.time()
            self.calls += 1
            try:
                req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0 (compatible; tv-guide-job)'})
                with urllib.request.urlopen(req, timeout=60) as r:
                    data = json.load(r)
                self.row = 0
                return data
            except urllib.error.HTTPError as e:
                if e.code != 429:
                    return self.failed(zipcode, t, e)
                self.refusals += 1
                if wait is None:
                    raise Refused('still refused after waiting')
                asked = e.headers.get('Retry-After') or ''
                wait = max(wait, min(600, int(asked))) if asked.isdigit() else wait
                if wait > self.left():
                    raise Refused('out of time')
                print('refused (429) after %d requests: waiting %d s' % (self.calls, wait), flush=True)
                time.sleep(wait)
            except (OSError, ValueError) as e:
                return self.failed(zipcode, t, e)

    def failed(self, zipcode, t, e):
        self.errors += 1
        self.row += 1
        print('skip %s %d: %s' % (zipcode, t, e), flush=True)
        if self.row >= MAX_ERRORS:
            raise Refused('the site is not answering')
        return None


class Listings:
    def __init__(self, now):
        idx = read_json(os.path.join(PREV, 'index.json'), {})
        self.now = now
        self.rows = {}                        # call sign -> { start: row }
        for call in idx.get('st', []):
            rows = read_json(os.path.join(PREV, 'st', call + '.json'), [])
            self.rows[call] = {r[0]: r for r in rows if r[1] > now - 6 * 3600}
        self.owner = idx.get('own', {})       # call sign -> zip that supplies it
        self.cover = {z: {int(t): at for t, at in c.items() if int(t) + WINDOW > now - 6 * 3600}
                      for z, c in idx.get('cover', {}).items()}   # zip -> { window: fetched at }

    def add(self, zipcode, t, grid, want):
        for c in grid.get('channels') or []:
            b = base(c.get('callSign') or '-')
            if b not in want or self.owner.setdefault(b, zipcode) != zipcode:
                continue
            new = {}
            for e in c.get('events') or []:
                p = e.get('program') or {}
                s = unix(e['startTime'])
                new[s] = [s, unix(e['endTime']), p.get('title') or '', p.get('episodeTitle') or '',
                          (p.get('shortDesc') or '')[:160]]
            if not new:
                continue                      # an empty answer never wipes what we have
            old = self.rows.setdefault(b, {})
            for s in [s for s in old if t <= s < t + WINDOW]:
                del old[s]
            old.update(new)
        self.cover.setdefault(zipcode, {})[t] = self.now

    def station(self, call):
        """Rows in time order; a schedule change never leaves two shows at once."""
        rows = [list(self.rows[call][s]) for s in sorted(self.rows[call])]
        for a, b in zip(rows, rows[1:]):
            a[1] = min(a[1], b[0])
        return [r for r in rows if r[1] > r[0]]

    def write(self):
        os.makedirs(os.path.join(OUT, 'st'), exist_ok=True)

        def put(name, data):
            with open(os.path.join(OUT, name), 'w', encoding='utf-8') as f:
                json.dump(data, f, ensure_ascii=False, separators=(',', ':'))
        done, on_now = [], 0
        for call in sorted(self.rows):
            rows = self.station(call)
            if rows:
                put('st/%s.json' % call, rows)
                done.append(call)
                on_now += any(r[0] <= self.now < r[1] for r in rows)
        put('index.json', {'made': self.now, 'st': done, 'own': self.owner,
                           'cover': {z: {str(t): at for t, at in c.items()} for z, c in self.cover.items()}})
        return len(done), on_now


def plan(lst, zips, now):
    """(zip, window) pairs: missing ones, soonest first, then the refreshes."""
    first = (now - 3 * 3600) // WINDOW * WINDOW
    windows = range(first, now + AHEAD, WINDOW)
    missing = [(z, t) for t in windows for z in zips if t not in lst.cover.get(z, {})]
    again = [(z, t) for t in windows if t < now + REFRESH for z in zips if t in lst.cover.get(z, {})]
    return missing + again


def main():
    now = int(time.time())
    want = {x.upper() for x in read_lines('stations.txt') if x and not x.startswith('#')}
    zips = [x[:5] for x in read_lines('markets.txt') if re.match(r'^\d{5}', x)]
    lst, site = Listings(now), Site()
    for call in [c for c in lst.rows if c not in want]:
        del lst.rows[call]
    todo = plan(lst, zips, now)
    useless, got = set(), 0
    stopped = ''
    try:
        for z, t in todo:
            if z in useless:
                continue
            grid = site.grid(z, t)
            if grid is None:
                continue
            lst.add(z, t, grid, want)
            got += 1
            if z not in lst.owner.values():
                useless.add(z)                # this market adds no stations: skip its other windows
    except Refused as e:
        stopped = str(e)
    count, on_now = lst.write()
    print('%d stations of %d wanted, %d with a show on now; %d of %d windows fetched, %d requests, '
          '%d refused, %d errors' % (count, len(want), on_now, got, len(todo), site.calls, site.refusals, site.errors))
    if stopped:
        print('::warning::Stopped early (%s). Earlier listings are kept.' % stopped)
    if not got or not count:
        sys.exit('Nothing new was fetched: keeping what is published.')


if __name__ == '__main__':
    main()
