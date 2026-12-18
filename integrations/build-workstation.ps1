[CmdletBinding()]
param([string]$Destination)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$out=Join-Path $root 'out'
if (!$Destination) { $Destination=$out }
& (Join-Path $PSScriptRoot 'build-publisher.ps1')
New-Item -ItemType Directory -Path $Destination -Force | Out-Null
if ($Destination -ne $out) {
    Copy-Item -LiteralPath "$out\jarvis-publisher.exe" -Destination $Destination -Force
}

. (Join-Path $PSScriptRoot 'observation\upstream.ps1')
$cache = Join-Path $env:USERPROFILE 'Downloads\jarvis-upstream-cache'
Copy-NookUpstreamExecutable 'watchexec-windows' $cache (Join-Path $Destination 'watchexec.exe') 'watchexec.exe'
