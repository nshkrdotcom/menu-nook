[CmdletBinding()]
param([string]$Destination, [string]$ReuseToolsFrom)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$out=Join-Path $root 'out'
if (!$Destination) { $Destination=$out }
New-Item -ItemType Directory -Path $Destination -Force | Out-Null
if ($ReuseToolsFrom) {
    # The paired release publisher already verified the signed source tree and
    # unchanged tool inputs. No downloads, compilation or publisher re-signing.
    foreach ($name in 'jarvis-publisher.exe','watchexec.exe') {
        Copy-Item -LiteralPath (Join-Path $ReuseToolsFrom $name) -Destination $Destination -Force
    }
} else {
    & (Join-Path $PSScriptRoot 'build-publisher.ps1')
    if ($Destination -ne $out) {
        Copy-Item -LiteralPath "$out\jarvis-publisher.exe" -Destination $Destination -Force
    }
    . (Join-Path $PSScriptRoot 'observation\upstream.ps1')
    $cache = Join-Path $env:USERPROFILE 'Downloads\jarvis-upstream-cache'
    Copy-NookUpstreamExecutable 'watchexec-windows' $cache (Join-Path $Destination 'watchexec.exe') 'watchexec.exe'
}

Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'observation\watchexec.args') -Destination (Join-Path $Destination 'watchexec.args') -Force
