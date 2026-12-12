param([switch]$ReplaceDemo)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$runtime = Join-Path $root 'out\dev-runtime'
$iex = Join-Path $runtime 'elixir\bin\iex.bat'
if (!(Test-Path -LiteralPath $iex)) {
    throw 'The portable Elixir toolchain is missing from out\dev-runtime.'
}

$ini = Join-Path $env:LOCALAPPDATA 'Programs\Menu Nook\tray.ini'
Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class NookIexSettings {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern uint GetPrivateProfileString(string section, string key, string fallback,
        StringBuilder value, int length, string path);
}
'@
function Read-Setting($section, $key) {
    $value = [Text.StringBuilder]::new(256)
    [void][NookIexSettings]::GetPrivateProfileString($section, $key, '', $value, $value.Capacity, $ini)
    $value.ToString()
}

$section = 1..8 | ForEach-Object { "provider$_" } | Where-Object {
    (Read-Setting $_ 'instance') -eq 'desktop-example'
} | Select-Object -First 1
if (!$section) {
    throw 'Desktop Lab is not enrolled. Run scripts\install.ps1 -Demo -Start first.'
}
$portText = Read-Setting $section 'port'
$token = Read-Setting $section 'token'
$port = 0
if (![int]::TryParse($portText, [ref]$port) -or $port -lt 1 -or $port -gt 65535 -or
    $token -notmatch '^[A-Za-z0-9_.-]{32,63}$') {
    throw 'The Desktop Lab enrollment has an invalid port or credential.'
}

$listener = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue
if ($listener) {
    if (!$ReplaceDemo) {
        throw 'A process is already listening on the configured port. Use -ReplaceDemo to stop the packaged demo and open the live provider in IEx. Its in-memory state will reset.'
    }
    . "$PSScriptRoot\paired-release.ps1"
    $demoRoot = (Get-NookReleaseRoot $root (Read-Setting $section 'release_root')) + '\'
    $owners = @($listener.OwningProcess | Sort-Object -Unique)
    if ($owners.Count -ne 1) {
        throw 'The configured port has multiple listeners.'
    }
    $process = Get-Process -Id $owners[0]
    if ($process.ProcessName -ne 'erl' -or !$process.Path -or
        !$process.Path.StartsWith($demoRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The listener is not the packaged Desktop Lab from this repository. It was left running.'
    }
    Stop-Process -InputObject $process
    if (!$process.WaitForExit(5000)) {
        throw 'The previous Desktop Lab did not exit.'
    }
}

$env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
$env:MIX_HOME = "$runtime\mix"
$env:MIX_ENV = 'dev'
$env:RELEASE_DISTRIBUTION = 'none'
$env:NOOK_EXAMPLE_INSTANCE = 'desktop-example'
$env:NOOK_EXAMPLE_PORT = "$port"
$env:NOOK_EXAMPLE_TOKEN = $token
Write-Host 'In Nook, select Refresh integrations once IEx starts.'
Write-Host 'At the IEx prompt: NookDesktop.snapshot()'
$savedTarget = $env:MIX_TARGET
$env:MIX_TARGET = 'host'
$desktop = & (Join-Path $root 'scripts\stage-desktop.ps1')
Push-Location $desktop
try {
    & mix deps.get --check-locked
    if ($LASTEXITCODE) { throw 'Staged dependency resolution failed.' }
    & $iex -S mix
    if ($LASTEXITCODE) { throw "IEx exited with code $LASTEXITCODE." }
} finally {
    Pop-Location
    $env:MIX_TARGET = $savedTarget
}
