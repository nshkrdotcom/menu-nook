$ErrorActionPreference = 'Stop'
Push-Location (Split-Path $PSScriptRoot)
try {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
    [void](New-Item -ItemType Directory -Force -Path 'out\focus-objects')
    $compile = 'cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\focus-objects\jarvis_uia.obj src\jarvis_uia.cpp && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\focus-objects\jarvis_button.obj tests\jarvis_button.cpp && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\focus-objects\jarvis_content.obj src\jarvis_content.cpp && cl /nologo /c /std:c++17 /W4 /WX /O1 /EHsc /MT /DUNICODE /D_UNICODE /Foout\focus-objects\jarvis_workstation.obj src\jarvis_workstation.cpp && cl /nologo /MT /TC /std:c17 /W4 /WX /DUNICODE /D_UNICODE /Foout\focus-objects\\ /Feout\jarvis-focus-check.exe tests\jarvis_focus_check.c src\jarvis_wire.c src\jarvis_review_wire.c src\jarvis_observe_wire.c src\jarvis_delivery.c src\replay.c vendor\yyjson\yyjson.c /link out\focus-objects\jarvis_button.obj out\focus-objects\jarvis_uia.obj out\focus-objects\jarvis_content.obj out\focus-objects\jarvis_workstation.obj ole32.lib oleaut32.lib uuid.lib uiautomationcore.lib user32.lib gdi32.lib shell32.lib advapi32.lib bcrypt.lib winhttp.lib wtsapi32.lib iphlpapi.lib ws2_32.lib comctl32.lib winsqlite3.lib'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $compile)
    if ($LASTEXITCODE) { throw 'Native focus fixture did not compile.' }
    foreach ($kind in @('', '--link', '--menu', '--split')) {
        $arguments = @()
        if ($kind) { $arguments += $kind }
        & ./out/jarvis-focus-check.exe @arguments | Where-Object { !$_.StartsWith("{") }
        if ($LASTEXITCODE) { throw "Private desktop focus check $kind failed at step $LASTEXITCODE." }
    }
} finally {
    Pop-Location
}
