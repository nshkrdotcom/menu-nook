# Explicit owner operation. Stop the installed tray and provider first.
# This discards independent measured replay pages, never journal evidence.
param([switch]$ConfirmForgetAll, [switch]$ConfirmForgetRange, [string]$From, [string]$To)
$ErrorActionPreference = 'Stop'
if ([bool]$ConfirmForgetAll -eq [bool]$ConfirmForgetRange) { throw 'Choose exactly one: -ConfirmForgetAll or -ConfirmForgetRange -From <UTC ISO 8601> -To <UTC ISO 8601>.' }
$tray = Join-Path $env:LOCALAPPDATA 'Programs\Menu Nook\menu-nook.exe'
$profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (!(Test-Path -LiteralPath $tray -PathType Leaf)) { throw 'Installed signed tray not found.' }
if ($ConfirmForgetAll) {
    if ($From -or $To) { throw 'Do not supply a range with -ConfirmForgetAll.' }
    $arguments = @('--jarvis-replay-reset', ('"{0}"' -f $profile))
} else {
    if (!$From -or !$To -or $From -notmatch '(?:Z|[+-]\d{2}:\d{2})$' -or $To -notmatch '(?:Z|[+-]\d{2}:\d{2})$') { throw 'Both range endpoints must include a UTC offset.' }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $start = [DateTimeOffset]::Parse($From,$culture).UtcDateTime.Ticks
    $end = [DateTimeOffset]::Parse($To,$culture).UtcDateTime.Ticks
    $fromUs = [long][Math]::Floor(([decimal]$start - 621355968000000000) / 10)
    $toUs = [long][Math]::Ceiling(([decimal]$end - 621355968000000000) / 10)
    if ($fromUs -le 0 -or $start -ge $end) { throw 'Invalid range.' }
    $arguments = @('--jarvis-replay-forget-range', ('"{0}"' -f $profile), $fromUs.ToString($culture), $toUs.ToString($culture))
}
$p = Start-Process -FilePath $tray -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
try {
    if ($p.ExitCode -ne 0) { throw 'Forget refused or incomplete. Verify both pair processes are stopped and inspect the private store before restarting.' }
} finally { $p.Dispose() }
if ($ConfirmForgetRange) { Write-Output 'Pages intersecting the selected range were logically forgotten; retained sequence gaps mark the removed observations. Adjacent observations on the same pages are also removed.' }
else { Write-Output 'Measured replay store forgotten.' }
Write-Output 'Stopping cleared volatile review. The journal was not modified. This is logical deletion, not physical secure erasure.'
