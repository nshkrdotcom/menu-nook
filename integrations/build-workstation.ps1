[CmdletBinding()]
param([string]$Destination)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$out=Join-Path $root 'out'
if (!$Destination) { $Destination=$out }
& (Join-Path $PSScriptRoot 'build-publisher.ps1')
$target=Join-Path $out 'probe-build'
$cargo=Get-Command cargo.exe -ErrorAction SilentlyContinue
if (!$cargo) {$cargo=Get-Command (Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe') -ErrorAction Stop}
& $cargo.Source build --locked --release --manifest-path "$PSScriptRoot\source-worker\Cargo.toml" --target-dir $target
if ($LASTEXITCODE) {throw 'Filesystem reader compilation failed'}
New-Item -ItemType Directory -Path $Destination -Force | Out-Null
Copy-Item -LiteralPath "$target\release\jarvis-source-probe.exe" -Destination $Destination -Force
if ($Destination -ne $out) {
    Copy-Item -LiteralPath "$out\jarvis-publisher.exe" -Destination $Destination -Force
}
