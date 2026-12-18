[CmdletBinding()]
param([string]$Distribution='ubuntu26-dev')
$ErrorActionPreference='Stop'
. "$PSScriptRoot\nook-lifecycle.ps1"
. "$PSScriptRoot\native-process-selection.ps1"
. "$PSScriptRoot\native-process-credentials.ps1"
Assert-NookOwnerCreationToken
$repo=Split-Path $PSScriptRoot
$nook=New-NookContext $repo
$release=Get-NookPairedRelease $repo
if ($nook.Release -cne (Join-Path $release 'desktop-provider')) { throw 'Installed release is not the selected signed pair.' }
Assert-NookActivation $nook
$dir=Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (!(Test-Path -LiteralPath (Join-Path $dir 'guest-collection.paused') -PathType Leaf)) { throw 'Profile must remain in maintenance.' }
$p=Start-Process -FilePath (Join-Path $nook.Release 'bin\profile-security.exe') -ArgumentList @('--profile-check',('"{0}"' -f $dir)) -Wait -PassThru -WindowStyle Hidden
try { if ($p.ExitCode -ne 0) { throw 'Native profile validation failed; no credentials written.' } } finally { $p.Dispose() }
$doc=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $dir 'profile.json')))
$who=[Security.Principal.WindowsIdentity]::GetCurrent()
$uid=@(& wsl.exe -d $Distribution --exec id -u)
if ($LASTEXITCODE -ne 0 -or $uid.Count -ne 1 -or $uid[0] -cnotmatch '^[1-9][0-9]*$') { throw 'Cannot identify selected WSL owner UID.' }
$sources=@(Read-NookNativeProcessSelection (ConvertTo-Json -InputObject @($doc.continuous_sources) -Depth 12 -Compress) $who.Name $who.User.Value $Distribution ([long]$uid[0]))
foreach ($source in $sources) { Initialize-NookProcessCredential (Join-Path $nook.Release 'bin\profile-security.exe') $dir $source }
if (!(Test-Path -LiteralPath (Join-Path $dir 'guest-collection.paused') -PathType Leaf)) { throw 'Maintenance changed during credential preparation.' }
Write-Host "OWNER PUBLICATION CREDENTIALS VERIFIED: $($sources.Count) sources; no native services activated." -ForegroundColor Green
