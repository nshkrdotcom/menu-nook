[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[a-p]{32}$')][string]$ExtensionId,
      [Parameter(Mandatory)][string]$ProfileDirectory,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$Navigation,
      [ValidatePattern('^[a-f0-9]{32}$')][string]$Interaction,
      [ValidatePattern('^[a-f0-9]{32}$')][string]$Document)
$ErrorActionPreference='Stop'
$exe=(Resolve-Path (Join-Path $PSScriptRoot '..\..\..\out\jarvis-publisher.exe')).ProviderPath
$origin="chrome-extension://$ExtensionId/"
$sources=@{navigation=$Navigation}
if ($Interaction) {$sources.interaction=$Interaction}
if ($Document) {$sources.document=$Document}
$config=@{extension=$origin;profile=(Resolve-Path $ProfileDirectory).ProviderPath;sources=$sources}
$manifest=Get-Content (Join-Path $PSScriptRoot 'manifest.example.json') -Raw | ConvertFrom-Json
$manifest.path=$exe
$manifest.allowed_origins=@($origin)
$manifest.description='Jarvis owner-selected tab'
$utf8=[Text.UTF8Encoding]::new($false)
[IO.File]::WriteAllText("$exe.json",($config|ConvertTo-Json),$utf8)
[IO.File]::WriteAllText("$exe.manifest.json",($manifest|ConvertTo-Json),$utf8)
$key="HKCU:\Software\Google\Chrome\NativeMessagingHosts\$($manifest.name)"
New-Item $key -Force | Out-Null
Set-Item $key -Value "$exe.manifest.json"
