$ErrorActionPreference = 'Stop'
$vswhere = Join-Path "${env:ProgramFiles(x86)}" 'Microsoft Visual Studio\Installer\vswhere.exe'
if (!(Test-Path -LiteralPath $vswhere)) {
    throw 'MSVC Build Tools and the Windows SDK are required.'
}
$installation = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$installation) {
    throw 'No Visual Studio installation with the MSVC x64 tools was found.'
}
$vcvars = Join-Path $installation 'VC\Auxiliary\Build\vcvars64.bat'
if (!(Test-Path -LiteralPath $vcvars)) {
    throw 'Could not find vcvars64.bat.'
}

Push-Location $PSScriptRoot
try {
    New-Item -ItemType Directory -Path out -Force | Out-Null
    $compile = 'rc /nologo /fo out\menu-nook.res res\menu-nook.rc && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\jarvis_uia.obj src\jarvis_uia.cpp && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\jarvis_content.obj src\jarvis_content.cpp && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\jarvis_workstation.obj src\jarvis_workstation.cpp && cl /nologo /MT /TC /std:c17 /W4 /WX /O1 /GL /DUNICODE /D_UNICODE /DYYJSON_READER_DEPTH_LIMIT=32 /DYYJSON_DISABLE_WRITER /DYYJSON_DISABLE_UTILS /Foout\\ /Feout\menu-nook.exe src\tray.c src\control.c src\settings.c src\capture.c src\replay.c src\clipboard.c src\capture_pipe.c src\providers.c src\jarvis_native.c src\jarvis_wire.c src\jarvis_review_wire.c src\jarvis_observe_wire.c src\jarvis_delivery.c vendor\yyjson\yyjson.c /link out\jarvis_uia.obj out\jarvis_content.obj out\jarvis_workstation.obj ole32.lib oleaut32.lib uuid.lib uiautomationcore.lib out\menu-nook.res /SUBSYSTEM:WINDOWS /LTCG /OPT:REF /OPT:ICF user32.lib gdi32.lib shell32.lib advapi32.lib bcrypt.lib winhttp.lib wtsapi32.lib iphlpapi.lib ws2_32.lib comctl32.lib winsqlite3.lib /MANIFEST:EMBED /MANIFESTINPUT:app.manifest'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $compile)
    if ($LASTEXITCODE -ne 0) {
        throw "Build failed with exit code $LASTEXITCODE."
    }
    if (!(Test-Path -LiteralPath out\tray.ini)) {
        Copy-Item -LiteralPath tray.ini -Destination out\tray.ini
    }
    $signConfig = Join-Path $env:USERPROFILE '.config\menu-nook\development-signing.json'
    if ($env:MENU_NOOK_SIGN_THUMBPRINT -or (Test-Path -LiteralPath $signConfig)) {
        & (Join-Path $PSScriptRoot 'scripts\sign.ps1') -Path (Join-Path $PSScriptRoot 'out\menu-nook.exe')
    }
    Get-Item -LiteralPath out\menu-nook.exe
} finally {
    Pop-Location
}
