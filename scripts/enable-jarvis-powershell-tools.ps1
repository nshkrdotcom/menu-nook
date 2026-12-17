# Activate in the current owner PowerShell session, not a child process.
[CmdletBinding()]
param([switch]$PassThru, [switch]$Startup)
$ErrorActionPreference = 'Stop'
if ($Startup) {
    . (Join-Path $PSScriptRoot 'jarvis-shell-startup-policy.ps1')
    try {
        if (!(Test-JarvisInteractiveConsole -Arguments @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1) `
            -Redirected ([Console]::IsInputRedirected) -HostName $Host.Name -UserInteractive ([Environment]::UserInteractive))) { return }
    } catch { return }
}
try {
    $root = Split-Path $PSScriptRoot
    . (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
    $nook = New-NookContext $root
    Assert-NookActivation $nook
    $publisher = Join-Path $nook.Release 'bin\jarvis-publisher.exe'
    & (Join-Path $PSScriptRoot 'sign.ps1') -Path $publisher -VerifyOnly
    $profileDir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
    if (!$Startup -and (Test-Path -LiteralPath (Join-Path $profileDir 'guest-collection.paused'))) { throw 'Finish maintenance first.' }
    $p = Get-Content -LiteralPath (Join-Path $profileDir 'profile.json') -Raw | ConvertFrom-Json
    if (!@($p.continuous_sources | Where-Object {$_.kind -ceq 'powershell'}).Count) { throw 'No PowerShell source enrolled.' }
    Import-Module (Join-Path $root 'integrations\powershell\Jarvis.Recorder.psm1') -Global -ErrorAction Stop
    Enable-JarvisTools -Publisher $publisher -ProfileDirectory $profileDir -PassThru:$PassThru -Verbose:(!$Startup)
} catch {
    if (!$Startup) { throw }
    Write-Warning 'Jarvis: PowerShell startup observation unavailable; your shell is unaffected.' -WarningAction Continue
}
