# Read-only developer view. The installed provider writes history independently.
param([ValidateRange(1, 256)][int]$Events = 16, [switch]$History)
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path $PSScriptRoot) 'out\desktop-trace.jsonl'

function Show-NookTrace($Record, $Rows, $Source) {
    [ordered]@{
        source = $Source
        captured_utc = [DateTimeOffset]::FromUnixTimeMilliseconds($Record.captured_at_ms).UtcDateTime.ToString('o')
        boot_id = $Record.boot_id
        desktop = $Record.desktop
        last_seq = $Record.last_seq
        missed_in_sample = $Record.missed
        events = @($Rows | Select-Object -Last $Events)
    } | ConvertTo-Json -Depth 10
}

if (!$History) {
    try {
        $live = Invoke-RestMethod 'http://127.0.0.1:47291/jarvis?trace=1' -TimeoutSec 4
        if ($live.desktop) {
            Show-NookTrace $live $live.events 'live'
            return
        }
    } catch {
        Write-Warning 'Live trace unavailable. Showing recorded history.'
    }
}

# Read newest samples first. A crash can leave an incomplete final line.
$boots = [ordered]@{}
foreach ($file in @($path, "$path.1")) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
    $lines = @(Get-Content -LiteralPath $file -Tail 128)
    [array]::Reverse($lines)
    foreach ($line in $lines) {
        try { $sample = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        $id = $sample.boot_id
        if (!$id) { continue }
        if (!$boots.Contains($id)) {
            if ($boots.Count -eq 2) { break }
            $boots[$id] = @{Latest = $sample; Rows = @()}
        }
        if ($boots[$id].Rows.Count -lt $Events) {
            $boots[$id].Rows = @($sample.events) + $boots[$id].Rows
        }
    }
}
if (!$boots.Count) { throw 'No installed desktop trace samples available.' }
foreach ($entry in $boots.Values) { Show-NookTrace $entry.Latest $entry.Rows 'history' }
