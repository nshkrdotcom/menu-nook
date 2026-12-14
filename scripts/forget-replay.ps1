# Explicit owner operation. Stop the installed tray and provider first.
# This discards the independent experiment store, not journal evidence.
param([switch]$ConfirmForgetAll)
$ErrorActionPreference = 'Stop'
if (!$ConfirmForgetAll) { throw 'Pass -ConfirmForgetAll to remove all measured replay data. Stop the tray and provider first.' }
$tray = Join-Path $env:LOCALAPPDATA 'Programs\Menu Nook\menu-nook.exe'
$profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (!(Test-Path -LiteralPath $tray -PathType Leaf)) { throw 'Installed signed tray not found.' }
$p = Start-Process -FilePath $tray -ArgumentList @('--jarvis-replay-reset', ('"{0}"' -f $profile)) -Wait -PassThru -WindowStyle Hidden
if ($p.ExitCode -ne 0) { throw 'Forget refused or incomplete. Verify both pair processes are stopped and inspect the private store; retry before restarting.' }
Write-Output 'Measured replay store forgotten. Volatile review was cleared by stopping the provider. This is logical deletion, not physical secure erasure.'
