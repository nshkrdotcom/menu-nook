[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Distribution)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\owner-token.ps1"
Assert-NookOwnerCreationToken
if ($Distribution -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw 'Invalid distribution' }
$dir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
$profile = Join-Path $dir 'profile.json'
$consent = Join-Path $dir 'guest-collection.json'
$pause = Join-Path $dir 'guest-collection.paused'
$epoch = Join-Path $dir 'guest-collection.epoch'
$raw = [IO.File]::ReadAllText($profile) | ConvertFrom-Json
$sources = @($raw.continuous_sources | Where-Object {
    $_.kind -ceq 'ubuntu-files' -and $_.target.environment -ceq 'wsl' -and
    $_.target.distribution -ceq $Distribution
})
if (!$sources.Count) { throw 'No existing enrolled WSL metadata roots in this distribution' }
if (Test-Path -LiteralPath $consent) { throw 'Existing guest consent; do not overwrite or change enrolled roots implicitly' }
if ((Test-Path -LiteralPath $pause) -or (Test-Path -LiteralPath $epoch)) { throw 'Existing guest control state; reconcile before provisioning' }
$hash = (Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash.ToLowerInvariant()
$doc = [ordered]@{version=1;profile_sha256=$hash;sources=$sources}
$repo = Split-Path $PSScriptRoot
$installer = Join-Path $repo 'integrations\source-worker\install-guest.bash'
$guestInstaller = (& wsl.exe --distribution $Distribution --exec wslpath -a $installer)
if ($LASTEXITCODE -ne 0) { throw 'Cannot map installer path' }
$guestProfile = (& wsl.exe --distribution $Distribution --exec wslpath -a $dir)
if ($LASTEXITCODE -ne 0) { throw 'Cannot map profile path' }
if ($guestProfile -cnotmatch '^/mnt/[a-z]/') { throw 'Guest collector requires the standard mounted Windows drive' }
$utf8 = New-Object System.Text.UTF8Encoding($false)
# Stage in a paused state. A failed installer never arms guest capture.
[IO.File]::WriteAllText($pause, 'paused', $utf8)
[IO.File]::WriteAllText($epoch, [guid]::NewGuid().ToString('N'), $utf8)
try {
    & wsl.exe --distribution $Distribution --exec /bin/bash $guestInstaller $guestProfile $Distribution
    if ($LASTEXITCODE -ne 0) { throw 'Guest installation failed; collector remains paused' }
    if ((Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash.ToLowerInvariant() -cne $hash) { throw 'Profile changed during installation' }
    [IO.File]::WriteAllText($consent, ($doc | ConvertTo-Json -Depth 8 -Compress), $utf8)
    Write-Host "Independent guest collector installed for $($sources.Count) existing roots. Still paused."
    Write-Host 'Restart the paired provider, then explicitly choose Finish maintenance in the Jarvis console.'
} catch {
    Write-Warning 'Guest consent was not armed. Leave the pause marker in place pending review.'
    throw
}
