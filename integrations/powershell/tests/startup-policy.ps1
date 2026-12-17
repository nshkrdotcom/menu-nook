$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path (Split-Path $PSScriptRoot))
. (Join-Path $root 'scripts\jarvis-shell-startup-policy.ps1')
function Assert-Startup([string[]]$Argv, [bool]$Expected, [bool]$Redirected=$false, [string]$Name='ConsoleHost', [bool]$Interactive=$true) {
    $actual = Test-JarvisInteractiveConsole -Arguments $Argv -Redirected $Redirected -HostName $Name -UserInteractive $Interactive
    if ($actual -ne $Expected) { throw 'Unexpected startup policy decision.' }
}
Assert-Startup @() $true
Assert-Startup @('-NoLogo','-NoExit','-ExecutionPolicy','RemoteSigned','-WorkingDirectory','C:\work') $true
Assert-Startup @('-File','foo.ps1') $false
Assert-Startup @('-Command','Get-ChildItem') $false
Assert-Startup @('-c','Get-ChildItem') $false
Assert-Startup @('-EncodedCommand','abcd') $false
Assert-Startup @('-NonInteractive') $false
Assert-Startup @('-ExecutionPolicy') $false
Assert-Startup @() $false $true
Assert-Startup @() $false $false 'Visual Studio Code Host'
Assert-Startup @() $false $false 'ConsoleHost' $false
Write-Host 'PowerShell interactive startup policy: 11 passed.'
