[CmdletBinding()]
param([switch]$Generic, [switch]$Test)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$runtime = Join-Path $root 'out\dev-runtime'
$saved = @{}
foreach ($key in 'Path','MIX_ENV','MIX_HOME','MIX_TARGET') {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
}
try {
    if (Test-Path -LiteralPath "$runtime\elixir\bin\mix.bat") {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    }
    $env:MIX_TARGET = if ($Generic) { 'generic' } else { 'host' }
    $env:MIX_ENV = if ($Test) { 'test' } else { 'prod' }
    $path = & "$PSScriptRoot\stage-desktop.ps1" -Generic:$Generic
    Push-Location $path
    try {
        & mix deps.get --check-locked
        if ($LASTEXITCODE) { throw 'Locked dependency resolution failed.' }
        if ($Test) {
            & mix test --warnings-as-errors
        } else {
            & mix release --overwrite --path (Join-Path $root 'out\desktop-provider')
        }
        if ($LASTEXITCODE) { throw 'Desktop build or tests failed.' }
    } finally { Pop-Location }
} finally {
    foreach ($key in $saved.Keys) {
        [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process')
    }
}
