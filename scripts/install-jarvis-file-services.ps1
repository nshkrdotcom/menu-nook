# Install only the enrolled WSL filesystem sources. No new Windows privilege or audit changes.
[CmdletBinding()]
param([string]$Distribution = 'ubuntu26-dev')
$ErrorActionPreference = 'Stop'
if ($Distribution -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw 'Invalid distribution.' }
$repo = Split-Path $PSScriptRoot
$profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis\profile.json'
$doc = Get-Content -LiteralPath $profile -Raw | ConvertFrom-Json
$files = @($doc.continuous_sources | Where-Object {$_.kind -ceq 'ubuntu-files'})
$processes = @($doc.continuous_sources | Where-Object {$_.kind -ceq 'ubuntu-processes'})
if (!$files.Count -or $files.Count -ne $processes.Count) { throw 'WSL file and process scopes must match.' }
function Guest-Path([string]$Path) {
    $mapped = & wsl.exe -d $Distribution --exec wslpath -a $Path
    if ($LASTEXITCODE -ne 0 -or @($mapped).Count -ne 1 -or $mapped -cnotmatch '^/mnt/[a-z]/') { throw 'Cannot map repository file into WSL.' }
    return [string]$mapped
}
$pairs = @()
foreach ($source in $files) {
    $root = [string]$source.target.root
    if ($source.id -cnotmatch '^[a-f0-9]{32}$' -or $source.target.distribution -cne $Distribution -or $root -cnotmatch '^/home/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$') { throw 'Invalid filesystem selection.' }
    if (@($processes | Where-Object {$_.target.root -ceq $root -and $_.target.distribution -ceq $Distribution}).Count -ne 1) { throw 'Unmatched file root.' }
    $pairs += [string]$source.id; $pairs += $root
}
$obs = Join-Path $repo 'integrations\observation'
$guest = Guest-Path (Join-Path $obs 'native-guest.sh')
$reader = Guest-Path (Join-Path $obs 'journal-reader.c')
$argsFile = Guest-Path (Join-Path $obs 'watchexec.args')
& wsl.exe -d $Distribution -u root --exec /bin/bash $guest install-files $reader $argsFile @pairs
if ($LASTEXITCODE -ne 0) { throw 'Independent WSL filesystem installation failed.' }
