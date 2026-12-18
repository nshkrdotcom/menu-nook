[CmdletBinding()]
param(
    [string]$JarvisRoot = (Join-Path $PSScriptRoot '..\..\jarvis'),
    [switch]$Generic
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$work = Join-Path $repo ('out\stage-' + [guid]::NewGuid().ToString('N').Substring(0,12))
$desktop = Join-Path $work 'examples\desktop'
foreach ($relative in 'sdk\provider','examples\desktop') {
    $target = Join-Path $work $relative
    $source = Join-Path $repo $relative
    [void](New-Item -ItemType Directory -Path $target -Force)
    foreach ($name in 'assets','config','lib','priv','rel','scripts','test','mix.exs','mix.lock','README.md','CHANGELOG.md','LICENSE') {
        if ($Generic -and $relative -eq 'examples\desktop' -and $name -eq 'scripts') { continue }
        $item = Join-Path $source $name
        if (Test-Path -LiteralPath $item) {
            Copy-Item -LiteralPath $item -Destination $target -Recurse -Force
        }
    }
}
if ($Generic) {
    Remove-Item -LiteralPath "$desktop\lib\jarvis_host", "$desktop\lib\jarvis_host.ex", `
        "$desktop\lib\jarvis_config.ex", "$desktop\priv\static\jarvis.css" -Recurse -Force
    Get-ChildItem -LiteralPath "$desktop\test" -Filter 'jarvis_*_test.exs' -File | Remove-Item -Force
}
if (!$Generic) {
    $package = Join-Path $desktop 'vendor\jarvis'
    & elixir (Join-Path $JarvisRoot 'scripts\stage_hex.exs') $package | Out-Host
    if ($LASTEXITCODE) { throw 'Could not stage the paired Jarvis package.' }
    foreach ($name in 'mix.exs','lib\jarvis.ex','core\jarvis_runtime\lib\jarvis\profile_gate.ex',
        'priv\repo\migrations\journal.sql','lib\jarvis\migrations.ex','core\jarvis_runtime\lib\jarvis\journal\queries.sql') {
        if (!(Test-Path -LiteralPath (Join-Path $package $name) -PathType Leaf)) {
            throw "Incomplete staged package ($name)."
        }
    }
}
$desktop
