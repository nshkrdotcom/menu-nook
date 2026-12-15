# Focused existing native replay fixture; never touches the enrolled replay store.
param([switch]$Stress)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$vswhere = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or !$vs) { throw 'MSVC x64 build tools unavailable.' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
Push-Location $root
try {
    [void](New-Item -ItemType Directory -Force -Path 'out\verify-objects')
    $compile = 'cl /nologo /TC /std:c17 /W4 /WX /DUNICODE /D_UNICODE /Foout\\verify-objects\\ /Feout\replay-check.exe tests\replay_check.c /link user32.lib gdi32.lib bcrypt.lib winsqlite3.lib'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $compile)
    if ($LASTEXITCODE -ne 0) { throw 'Native replay writer fixture did not compile.' }
    $signConfig = Join-Path $env:USERPROFILE '.config\menu-nook\development-signing.json'
    if ($env:MENU_NOOK_SIGN_THUMBPRINT -or (Test-Path -LiteralPath $signConfig)) {
        & ./scripts/sign.ps1 -Path out/replay-check.exe
    }
    if ($Stress) { & ./out/replay-check.exe --stress }
    else { & ./out/replay-check.exe }
    if ($LASTEXITCODE -ne 0) { throw 'Native replay writer fixture failed.' }
} finally { Pop-Location }
