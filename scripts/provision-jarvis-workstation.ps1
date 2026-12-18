# Greenfield owner provisioning. A reset is destructive to Jarvis data only.
[CmdletBinding()]
param([switch]$ResetRecorder,
    [switch]$EnableAccountProcessAudit,
    [string]$WindowsRoot = 'C:\Users\Home\projects',
    [string]$Distribution = 'ubuntu26-dev')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\owner-token.ps1"
Assert-NookOwnerCreationToken
if (!$EnableAccountProcessAudit) { throw 'Explicit -EnableAccountProcessAudit required for native Windows process services.' }
$repo = Split-Path $PSScriptRoot
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$release = Get-NookPairedRelease $repo
$manifest = Import-PowerShellDataFile -LiteralPath (Join-Path $release 'pair.psd1')
$head = & git.exe -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $manifest.Nook -cne $head) { throw 'Build the current signed pair before provisioning.' }
if ($Distribution -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw 'Invalid distribution.' }
function Invoke-NookNativeElevation([ValidateSet('Stage','Enable')][string]$Action,[string]$SelectionPath) {
    $serviceScript = Join-Path $PSScriptRoot 'native-process-services.ps1'
    $parameters = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $serviceScript + '"'),'-Action',$Action,'-Distribution',$Distribution,'-EnableAccountProcessAudit')
    if ($Action -ceq 'Stage') { $parameters += @('-Selection',('"' + $SelectionPath + '"')) }
    $proc = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $parameters -Verb RunAs -Wait -PassThru
    try { if ($proc.ExitCode -ne 0) { throw "Privileged native $Action failed; leave profile paused." } } finally { $proc.Dispose() }
}
function Assert-OrdinaryPath([string]$Path) {
    for ($p = $Path; $p; $p = Split-Path $p -Parent) {
        if (Test-Path -LiteralPath $p) {
            $v = Get-Item -LiteralPath $p -Force
            if (!$v.PSIsContainer -or ($v.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Unsafe directory: $p" }
        }
        if ($p -eq [IO.Path]::GetPathRoot($p)) { break }
    }
}
function Assert-DiscardTree([string]$Path) {
    Assert-OrdinaryPath $Path
    if (!(Test-Path -LiteralPath $Path)) { return }
    $todo = New-Object 'System.Collections.Generic.Stack[string]'
    $todo.Push($Path)
    while ($todo.Count) {
        foreach ($v in @(Get-ChildItem -LiteralPath ($todo.Pop()) -Force)) {
            if ($v.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked recorder path: $($v.FullName)" }
            if ($v.PSIsContainer) { $todo.Push($v.FullName) }
        }
    }
}
function New-Source([string]$Kind, [hashtable]$Target) {
    [ordered]@{kind=$Kind;id=[guid]::NewGuid().ToString('N');binding=[guid]::NewGuid().ToString('N');target=$Target}
}
$WindowsRoot = [IO.Path]::GetFullPath($WindowsRoot).TrimEnd('\')
if (!(Test-Path -LiteralPath $WindowsRoot -PathType Container)) { throw 'Windows projects root unavailable.' }
Assert-OrdinaryPath $WindowsRoot
$linuxRoots = @('/home/home/p/g/n','/home/home/p/g/North-Shore-AI','/home/home/p/g/g')
$linuxGit = @('/home/home/p/g/n/AITrace','/home/home/p/g/North-Shore-AI/ExDataCheck','/home/home/p/g/g/gcms')
$sources = @(
    New-Source 'windows-files' @{environment='windows';root=$WindowsRoot}
)
foreach ($name in @('jarvis','menu-nook')) {
    $path = Join-Path $WindowsRoot $name
    if (!(Test-Path -LiteralPath $path -PathType Container)) { throw "Missing repository: $path" }
    Assert-OrdinaryPath $path
    $sources += New-Source 'git' @{environment='windows';root=$path}
}
foreach ($path in $linuxRoots + $linuxGit) {
    & wsl.exe -d $Distribution --exec test -d $path
    if ($LASTEXITCODE -ne 0) { throw "Missing WSL directory: $path" }
    if ($path -cin $linuxRoots) {
        $sources += New-Source 'ubuntu-files' @{environment='wsl';distribution=$Distribution;root=$path}
    } else {
        $sources += New-Source 'git' @{environment='wsl';distribution=$Distribution;root=$path}
    }
}
$owner = [Security.Principal.WindowsIdentity]::GetCurrent()
$uid = & wsl.exe -d $Distribution --exec id -u
if ($LASTEXITCODE -ne 0 -or $uid -notmatch '^[1-9][0-9]*$') { throw 'Cannot identify selected WSL owner UID.' }
$sources += New-Source 'windows-processes' @{environment='windows';account=$owner.Name;sid=$owner.User.Value;project_root=$WindowsRoot}
foreach ($root in $linuxRoots) {
    $sources += New-Source 'ubuntu-processes' @{environment='wsl';distribution=$Distribution;uid=[int64]$uid;root=$root}
}
$dir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
$targets = @($dir,"$dir.guard","$dir.replay")
foreach ($path in $targets) { Assert-DiscardTree $path }
if (!$ResetRecorder -and @($targets | Where-Object {Test-Path -LiteralPath $_}).Count) { throw 'Recorder exists. Explicit -ResetRecorder is required.' }
$guestInstaller = & wsl.exe -d $Distribution --exec wslpath -a (Join-Path $repo 'integrations\source-worker\install.bash')
if ($LASTEXITCODE -ne 0) { throw 'WSL path mapping failed.' }
$reset = & wsl.exe -d $Distribution --exec wslpath -a (Join-Path $repo 'integrations\source-worker\discard-state.py')
if ($LASTEXITCODE -ne 0) { throw 'WSL reset path mapping failed.' }
# Compile/install the current Linux probe before discarding any recordings.
& wsl.exe -d $Distribution --exec /bin/bash $guestInstaller
if ($LASTEXITCODE -ne 0) { throw 'Current Linux probe installation failed.' }
$selection = Join-Path $env:TEMP ('jarvis-sources-' + [guid]::NewGuid().ToString('N') + '.json')
[IO.File]::WriteAllText($selection,(ConvertTo-Json -InputObject $sources -Depth 8 -Compress),[Text.UTF8Encoding]::new($false))
try {
    Invoke-NookNativeElevation Stage $selection
    $old = New-NookContext $repo
    Stop-NookTray $old
    Stop-NookDemo $old (Get-NookDemoEnrollment $old)
    & wsl.exe -d $Distribution --exec systemctl --user stop jarvis-guest-collector.service
    if ($LASTEXITCODE -ne 0) { throw 'Guest service stop failed.' }
    if ($ResetRecorder) {
        foreach ($path in $targets) { Assert-DiscardTree $path }
        & wsl.exe -d $Distribution --exec /usr/bin/python3 -I -B $reset --discard
        if ($LASTEXITCODE -ne 0) { throw 'Guest state discard failed.' }
        foreach ($path in $targets) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
        }
    }
    & (Join-Path $PSScriptRoot 'install.ps1') -Demo -Start -ContinuousSources $selection -GuestDistribution $Distribution
    $current = New-NookContext $repo
    if ($current.Release -cne (Join-Path $release 'desktop-provider')) { throw 'Installed release mismatch.' }
    Assert-NookActivation $current
    $p = Get-Content -LiteralPath (Join-Path $dir 'profile.json') -Raw | ConvertFrom-Json
    if (@($p.continuous_sources).Count -ne $sources.Count -or $p.model -or $p.hindsight) { throw 'Unexpected fresh profile.' }
    if (!(Test-Path -LiteralPath (Join-Path $dir 'guest-collection.paused'))) { throw 'Expected explicit maintenance pause.' }
    Write-Host "FRESH WORKSTATION INSTALLED: $($sources.Count) real sources. No migration." -ForegroundColor Green
    & (Join-Path $PSScriptRoot 'prepare-jarvis-native-process.ps1') -Distribution $Distribution
    Invoke-NookNativeElevation Enable
    Write-Host 'Choose Finish maintenance in Jarvis. Native process delivery and WSL acquisition then resume.'
    Start-Process 'http://127.0.0.1:47291/jarvis'
} finally {
    Remove-Item -LiteralPath $selection -Force -ErrorAction SilentlyContinue
}
