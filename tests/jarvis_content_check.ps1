$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Push-Location $root
try {
    New-Item -ItemType Directory -Force out\content-objects | Out-Null
    # Invoke from the same x64 VS developer shell as the other native checks.
    & cl.exe /nologo /std:c++17 /W4 /WX /EHsc /MT /DUNICODE /D_UNICODE /Foout\content-objects\ /Feout\jarvis-content-check.exe tests\jarvis_content_check.cpp src\jarvis_content.cpp user32.lib ole32.lib oleaut32.lib uuid.lib uiautomationcore.lib
    if ($LASTEXITCODE -ne 0) { throw 'Content fixture compilation failed' }
    & out\jarvis-content-check.exe
    if ($LASTEXITCODE -ne 0) { throw 'Native content fixture failed' }
} finally { Pop-Location }
