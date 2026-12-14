# Read-only developer view. History is a streaming, bounded selection, not a replay.
param(
    [ValidateRange(1, 1024)][int]$Events = 16,
    [switch]$History,
    [DateTimeOffset]$From = [DateTimeOffset]::MinValue,
    [DateTimeOffset]$To = [DateTimeOffset]::MaxValue,
    [ValidatePattern('^[0-9a-f]{32}$')][string]$Attempt
)
$ErrorActionPreference = 'Stop'
if ($From -gt $To) { throw 'From must precede To.' }
$path = Join-Path (Split-Path $PSScriptRoot) 'out\desktop-trace.jsonl'
function Show-NookTrace($Record, $Rows, $Source, $Coverage) {
    [ordered]@{
        source = $Source
        captured_utc = [DateTimeOffset]::FromUnixTimeMilliseconds($Record.captured_at_ms).UtcDateTime.ToString('o')
        boot_id = $Record.boot_id
        desktop = $Record.desktop
        processes = $Record.processes
        last_seq = $Record.last_seq
        missed_in_sample = $Record.missed
        coverage = $Coverage
        events = @($Rows | Select-Object -Last $Events)
    } | ConvertTo-Json -Depth 16
}
$explicit = $History -or $Attempt -or $PSBoundParameters.ContainsKey('From') -or $PSBoundParameters.ContainsKey('To')
if (!$explicit) {
    try {
        $live = Invoke-RestMethod 'http://127.0.0.1:47291/jarvis?trace=1' -TimeoutSec 4
        if ($live.desktop) {
            Show-NookTrace $live $live.events 'live' $live.desktop.history_range
            return
        }
    } catch { Write-Warning 'Live trace unavailable. Showing recorded history.' }
}
# Explicit history scans both files in chronological order without retaining all rows.
$selected = [Collections.Generic.Queue[object]]::new()
$latest = $null; $earliest = $null; $last = $null; $firstMatch = $null; $lastMatch = $null
$matched = 0L; $samples = 0L; $missing = 0L; $missingPeriods = 0L; $invalid = 0L
foreach ($file in @("$path.1", $path)) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
    # Assign the lazy .NET enumerable directly rather than through a pipeline.
    if ($explicit) { $lines = [IO.File]::ReadLines($file) } else { $lines = @(Get-Content -LiteralPath $file -Tail 32) }
    foreach ($line in $lines) {
        try {
            $sample = $line | ConvertFrom-Json -ErrorAction Stop
            if (!$sample.boot_id) { continue }
            $time = [DateTimeOffset]::FromUnixTimeMilliseconds($sample.captured_at_ms)
        } catch { $invalid++; continue }
        if ($null -eq $earliest -or $time -lt $earliest) { $earliest = $time }
        if ($null -eq $last -or $time -gt $last) { $last = $time }
        # Events can predate their rollup by a period or a write outage.
        $inRange = $time -ge $From -and $time -le $To
        if ($inRange) {
            $samples++; $missing += [long]$sample.missed; $missingPeriods += [long]$sample.missed_periods
            $latest = $sample
        }
        foreach ($row in @($sample.events)) {
            if (!$row) { continue }
            $eventTime = [DateTimeOffset]::FromUnixTimeMilliseconds($row.utc_ms)
            if ($eventTime -lt $From -or $eventTime -gt $To) { continue }
            if ($Attempt -and $Attempt -notin @($row.trace, $row.packet, $row.run)) { continue }
            $matched++
            if ($null -eq $firstMatch) { $firstMatch = $eventTime }
            $lastMatch = $eventTime
            if ($selected.Count -ge $Events) { [void]$selected.Dequeue() }
            $selected.Enqueue($row)
            if ($null -eq $latest) { $latest = $sample }
        }
    }
}
if ($null -eq $latest) {
    [ordered]@{source='history'; retained_from=$earliest; retained_to=$last; matched_events=0; invalid_lines=$invalid; note='No matching retained sample; absence is not proof of no attempt.'} | ConvertTo-Json
    return
}
$coverage = [ordered]@{
    retained_from=$earliest; retained_to=$last; requested_from=$From; requested_to=$To
    attempt=$Attempt; matched_events=$matched; omitted_by_limit=[Math]::Max(0, $matched - $selected.Count)
    first_matching_event=$firstMatch; last_matching_event=$lastMatch; matching_samples=$samples
    missed_events_in_samples=$missing; missed_periods=$missingPeriods; invalid_lines=$invalid
    full_retained_scan=[bool]$explicit
}
Show-NookTrace $latest $selected.ToArray() 'history' $coverage
