# Out-of-town local stations: one small file per station, so the TV fetches
# only the rows it shows. Separate from fetch.ps1 so a block here cannot
# break the Boston guide. Output: out/st/<CALL>.json and out/index.json.
#
# How it stays full when the listings site refuses requests (it answers 429
# "Too Many Requests" on some days):
#  - It starts from the listings already published (prev/, the markets branch)
#    and only replaces what it has fetched again. Nothing goes blank.
#  - It asks at a steady pace, and waits (1, 2, 4, 5 minutes) after a refusal.
#  - It fetches two days ahead, so one missed day still leaves listings.
#  - Missing hours come first, soonest first; refreshing comes last.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Join-Path $here 'out'
$stDir = Join-Path $outDir 'st'
$prev = Join-Path $here 'prev'
New-Item -ItemType Directory -Force $stDir | Out-Null

function Setting($name, $default) { $v = [Environment]::GetEnvironmentVariable($name); if ($v) { $v } else { $default } }
$site = Setting 'GRID_URL' 'https://tvlistings.gracenote.com/api/grid'
$pace = [double](Setting 'PACE' '1.0')                      # seconds between requests
$waits = @((Setting 'WAITS' '60,120,240,300').Split(',') | ForEach-Object { [double]$_ })
$budget = [double](Setting 'BUDGET' '3600')                 # stop asking after this many seconds
$window = 6 * 3600
$ahead = 48 * 3600
$refresh = 12 * 3600      # listings this near are asked for again every day
$maxErrors = 20           # other errors in a row (site down) before giving up

$want = @{}
Get-Content (Join-Path $here 'stations.txt') | ForEach-Object {
    $c = $_.Trim().ToUpper()
    if ($c -and -not $c.StartsWith('#')) { $want[$c] = 1 }
}
$zips = @(Get-Content (Join-Path $here 'markets.txt') | Where-Object { $_ -match '^\d{5}' } | ForEach-Object { $_.Substring(0, 5) })

# Main-channel variants only: WCVB, WCVBDT, WCVBHD... (not WCVBDT2).
function Base($cs) { return [regex]::Match("$cs".ToUpper(), '^(.+?)(DT|HD|SD|CD|LD)?$').Groups[1].Value }
function UnixOf($iso) {
    if ($iso -is [DateTime]) { $d = $iso.ToUniversalTime() }
    else { $d = [DateTime]::Parse($iso, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [int64]($d - [DateTime]'1970-01-01').TotalSeconds
}
function ReadJson($path) {
    try { return (Get-Content -Raw -Encoding utf8 $path | ConvertFrom-Json -AsHashtable -NoEnumerate) } catch { return $null }
}

$now = [int64]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds

# What was published last time.
$rows = @{}      # call sign -> { start: row }
$owner = @{}     # call sign -> zip that supplies it
$cover = @{}     # zip -> { window start: when it was fetched }
$index = ReadJson (Join-Path $prev 'index.json')
if ($index) {
    foreach ($call in $index.st) {
        if (-not $want[$call]) { continue }
        $rows[$call] = @{}
        foreach ($r in (ReadJson (Join-Path $prev "st/$call.json"))) {
            if ($r[1] -gt $now - 6 * 3600) { $rows[$call][[int64]$r[0]] = $r }
        }
    }
    if ($index.own) { foreach ($k in $index.own.Keys) { $owner[$k] = $index.own[$k] } }
    if ($index.cover) {
        foreach ($z in $index.cover.Keys) {
            $cover[$z] = @{}
            foreach ($t in $index.cover[$z].Keys) {
                if ([int64]$t + $window -gt $now - 6 * 3600) { $cover[$z][[int64]$t] = $index.cover[$z][$t] }
            }
        }
    }
}

# The plan: missing windows, soonest first for every market, then refreshes.
$first = [int64]([Math]::Floor(($now - 3 * 3600) / $window) * $window)
$missing = New-Object Collections.ArrayList
$again = New-Object Collections.ArrayList
for ($t = $first; $t -lt $now + $ahead; $t += $window) {
    foreach ($z in $zips) {
        if (-not ($cover[$z] -and $cover[$z].ContainsKey($t))) { [void]$missing.Add(@($z, $t)) }
        elseif ($t -lt $now + $refresh) { [void]$again.Add(@($z, $t)) }
    }
}
$todo = @($missing) + @($again)

$clock = [Diagnostics.Stopwatch]::StartNew()
$lastAt = -$pace; $calls = 0; $refused = 0; $fails = 0; $inRow = 0; $got = 0; $stopped = ''
$useless = @{}

foreach ($job in $todo) {
    $z = $job[0]; $t = $job[1]
    if ($useless[$z]) { continue }
    $url = "${site}?lineupId=USA-lineupId-DEFAULT&timespan=6&headendId=lineupId&country=USA&timezone=&device=-&postalCode=$z&isOverride=true&time=$t&pref=16%2C128&userId=-&aid=orbebb&languagecode=en-us"
    $grid = $null
    for ($try = 0; $try -le $waits.Count; $try++) {
        $rest = $lastAt + $pace - $clock.Elapsed.TotalSeconds
        if ($rest -gt 0) { Start-Sleep -Milliseconds ([int]($rest * 1000)) }
        if ($clock.Elapsed.TotalSeconds -gt $budget) { $stopped = 'out of time'; break }
        $lastAt = $clock.Elapsed.TotalSeconds
        $calls++
        try { $grid = Invoke-RestMethod $url -TimeoutSec 60; $inRow = 0; break }
        catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -ne 429) {
                $fails++; $inRow++
                Write-Host "skip $z $t : $($_.Exception.Message)"
                if ($inRow -ge $maxErrors) { $stopped = 'the site is not answering' }
                break
            }
            $refused++
            if ($try -ge $waits.Count) { $stopped = 'still refused after waiting'; break }
            $wait = $waits[$try]
            try { $wait = [Math]::Max($wait, [Math]::Min(600, $_.Exception.Response.Headers.RetryAfter.Delta.TotalSeconds)) } catch { }
            if ($clock.Elapsed.TotalSeconds + $wait -gt $budget) { $stopped = 'out of time'; break }
            Write-Host "refused (429) after $calls requests: waiting $wait s"
            Start-Sleep -Milliseconds ([int]($wait * 1000))
        }
    }
    if ($stopped) { break }
    if (-not $grid) { continue }

    $got++
    $mine = $false
    foreach ($c in $grid.channels) {
        $b = Base $c.callSign
        if (-not $want[$b]) { continue }
        if (-not $owner[$b]) { $owner[$b] = $z }
        if ($owner[$b] -ne $z) { continue }
        $mine = $true
        if (-not @($c.events).Count) { continue }    # an empty answer never wipes what we have
        if (-not $rows[$b]) { $rows[$b] = @{} }
        foreach ($s in @($rows[$b].Keys)) { if ($s -ge $t -and $s -lt $t + $window) { $rows[$b].Remove($s) } }
        foreach ($e in $c.events) {
            $s = UnixOf $e.startTime
            $p = $e.program
            $desc = "$($p.shortDesc)"
            if ($desc.Length -gt 160) { $desc = $desc.Substring(0, 160) }
            $rows[$b][$s] = @($s, (UnixOf $e.endTime), "$($p.title)", "$($p.episodeTitle)", $desc)
        }
    }
    if (-not $cover[$z]) { $cover[$z] = @{} }
    $cover[$z][$t] = $now
    # This market adds no stations: skip its other windows.
    if (-not $mine -and -not ($owner.Values -contains $z)) { $useless[$z] = 1 }
}

# Write every station: what was fetched now, else what was there before.
$enc = New-Object Text.UTF8Encoding $false
$done = New-Object Collections.ArrayList
$onNow = 0
foreach ($k in @($rows.Keys | Sort-Object)) {
    $list = @($rows[$k].Keys | Sort-Object | ForEach-Object { , @($rows[$k][$_]) })
    # A schedule change never leaves two shows at once.
    for ($i = 0; $i -lt $list.Count - 1; $i++) { if ($list[$i][1] -gt $list[$i + 1][0]) { $list[$i][1] = $list[$i + 1][0] } }
    if (-not $list.Count) { continue }
    [IO.File]::WriteAllText((Join-Path $stDir "$k.json"), (ConvertTo-Json $list -Depth 4 -Compress), $enc)
    [void]$done.Add($k)
    if (@($list | Where-Object { $_[0] -le $now -and $now -lt $_[1] }).Count) { $onNow++ }
}
$coverOut = @{}
foreach ($z in $cover.Keys) { $coverOut[$z] = @{}; foreach ($t in $cover[$z].Keys) { $coverOut[$z]["$t"] = $cover[$z][$t] } }
$doc = [ordered]@{ made = $now; st = @($done); own = $owner; cover = $coverOut }
[IO.File]::WriteAllText((Join-Path $outDir 'index.json'), (ConvertTo-Json $doc -Depth 5 -Compress), $enc)
Write-Host ("{0} stations of {1} wanted, {2} with a show on now; {3} of {4} windows fetched, {5} requests, {6} refused, {7} errors" -f $done.Count, $want.Count, $onNow, $got, $todo.Count, $calls, $refused, $fails)
if ($stopped) { Write-Host "::warning::Stopped early ($stopped). Earlier listings are kept." }
if (-not $got -or -not $done.Count) { throw 'Nothing new was fetched: keeping what is published.' }
