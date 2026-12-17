$ErrorActionPreference = 'Stop'
$dir = Join-Path (Split-Path $PSScriptRoot) 'out'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $compiler /nologo /target:exe /reference:System.Web.Extensions.dll "/out:$dir\jarvis-publisher.exe" "$PSScriptRoot\Publisher.cs"
if ($LASTEXITCODE) {throw 'Publisher compilation failed'}
