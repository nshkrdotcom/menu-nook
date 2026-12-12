param([Parameter(Mandatory)][string]$VcVars)
$ErrorActionPreference = 'Stop'
$compile = 'cl /nologo /TC /std:c17 /W4 /WX /DUNICODE /D_UNICODE /Foout\\ /Feout\control-check.exe tests\control_check.c /link user32.lib gdi32.lib shell32.lib comctl32.lib iphlpapi.lib ws2_32.lib'
& cmd.exe /d /c ('call "{0}" && {1}' -f $VcVars, $compile)
if ($LASTEXITCODE) { throw 'Native control fixture did not compile.' }

$root = Join-Path $PWD ("out\control test " + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path "$root\scripts")
$script = "$root\scripts\nook-control.ps1"
Set-Content -LiteralPath $script -Value 'param($Action) if ($Action -cne "StartDashboard") { exit 1 }' -Encoding ASCII
foreach ($release in 'out\desktop-provider', 'out\pair-123456789abc\desktop-provider') {
    & ./out/control-check.exe $root "$root\$release"
    if ($LASTEXITCODE) { throw "Native control rejected $release ($LASTEXITCODE)." }
}
Set-Content -LiteralPath $script -Value 'exit 1' -Encoding ASCII
& ./out/control-check.exe $root "$root\out\pair-123456789abc\desktop-provider"
if ($LASTEXITCODE -ne 3) { throw 'Control accepted a failed activation.' }
Write-Host 'Native Control startup checks passed.'
exit 0
