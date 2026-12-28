# Collects new posts from the official feeds listed in sources.json (same folder).
# Run without switches to write state\new-items.json.
# Run with -Commit after the report is saved, to mark those items as seen.
# Keep this file ASCII only (Windows PowerShell 5.1 reads BOM-less files as ANSI).
param(
    # 0 = automatic: 30 days on the first run, 1 day afterwards.
    [int]$Days = 0,
    [int]$MaxPerSource = 200,
    [switch]$Commit
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$stateDir = Join-Path $PSScriptRoot 'state'
$seenPath = Join-Path $stateDir 'seen.txt'
$newPath = Join-Path $stateDir 'new-items.json'
$pendingPath = Join-Path $stateDir 'pending.txt'
if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory $stateDir | Out-Null }
# This marker is created by the first -Commit.
$markerPath = Join-Path $stateDir 'first-run-done.txt'
$firstRun = -not (Test-Path $markerPath)

if ($Commit) {
    # pending.txt holds every link in the window, including those cut by MaxPerSource.
    if (-not (Test-Path $pendingPath)) { Write-Output 'Nothing to commit.'; return }
    $links = @(Get-Content $pendingPath -Encoding UTF8 | Where-Object { $_ })
    if ($links.Count) { Add-Content $seenPath $links -Encoding UTF8 }
    Remove-Item $pendingPath
    if ($firstRun) { Set-Content $markerPath (Get-Date -Format 'yyyy-MM-dd') -Encoding UTF8 }
    Write-Output "Marked $($links.Count) items as seen."
    return
}

function Get-NodeText($node, [string[]]$names) {
    foreach ($n in $names) {
        $child = $node.SelectSingleNode("*[local-name()='$n']")
        if ($child -and $child.InnerText.Trim()) { return $child.InnerText.Trim() }
    }
    return ''
}

$seen = @{}
if (Test-Path $seenPath) { Get-Content $seenPath -Encoding UTF8 | ForEach-Object { $seen[$_] = $true } }

$sources = Get-Content (Join-Path $PSScriptRoot 'sources.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ($Days -le 0) { $Days = if ($firstRun) { 30 } else { 1 } }
# 2 extra hours so a late or early run does not drop posts; seen.txt removes repeats.
$cutoff = [DateTimeOffset]::Now.AddDays(-$Days).AddHours(-2)
Write-Output "MODE  first-run=$firstRun  days=$Days"
$result = New-Object System.Collections.ArrayList
$pending = New-Object System.Collections.ArrayList

foreach ($s in $sources) {
    if (-not $s.on) { continue }
    if ($s.type -ne 'rss') { Write-Output "PAGE  $($s.name)  $($s.url)"; continue }
    try {
        $web = New-Object Net.WebClient
        $web.Headers.Add('User-Agent', 'news-briefing/1.0')
        $bytes = $web.DownloadData($s.url)
        # Some servers send gzip even when it was not asked for.
        if ($bytes.Length -gt 2 -and $bytes[0] -eq 0x1F -and $bytes[1] -eq 0x8B) {
            $gz = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(, $bytes)), [IO.Compression.CompressionMode]::Decompress)
            $plain = New-Object IO.MemoryStream
            $gz.CopyTo($plain)
            $bytes = $plain.ToArray()
        }
        $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF, ' ', "`r", "`n", "`t")
        $xml = New-Object Xml.XmlDocument
        $xml.XmlResolver = $null
        $xml.LoadXml($text)
        $nodes = $xml.SelectNodes("//*[local-name()='item' or local-name()='entry']")

        $found = foreach ($node in $nodes) {
            $when = [DateTimeOffset]::MinValue
            $raw = Get-NodeText $node @('pubDate', 'published', 'updated', 'date')
            if (-not [DateTimeOffset]::TryParse($raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$when)) { continue }
            if ($when -lt $cutoff) { continue }

            $link = Get-NodeText $node @('link')
            if (-not $link) {
                $a = $node.SelectSingleNode("*[local-name()='link' and (not(@rel) or @rel='alternate')]")
                if ($a) { $link = $a.GetAttribute('href') }
            }
            # The first run ignores seen.txt for feeds, so nothing in the month is skipped.
            if (-not $link -or (-not $firstRun -and $seen.ContainsKey($link))) { continue }

            $summary = (Get-NodeText $node @('description', 'summary', 'content')) -replace '<[^>]+>', ' ' -replace '\s+', ' '
            if ($summary.Length -gt 300) { $summary = $summary.Substring(0, 300) }

            [pscustomobject]@{
                source  = $s.name
                date    = $when.ToString('yyyy-MM-dd')
                title   = Get-NodeText $node @('title')
                link    = $link
                summary = $summary.Trim()
            }
        }
        $picked = @($found | Sort-Object date -Descending | Select-Object -First $MaxPerSource)
        foreach ($p in $picked) { [void]$result.Add($p) }
        foreach ($f in @($found)) { if ($f) { [void]$pending.Add($f.link) } }
        Write-Output "OK    $($s.name)  new=$($picked.Count)"
    }
    catch {
        Write-Output "FAIL  $($s.name)  $($s.url)  $($_.Exception.Message)"
    }
}

ConvertTo-Json -InputObject @($result.ToArray()) -Depth 3 | Set-Content $newPath -Encoding UTF8
Set-Content $pendingPath -Value @($pending.ToArray()) -Encoding UTF8
Write-Output "TOTAL $($result.Count) -> $newPath"
