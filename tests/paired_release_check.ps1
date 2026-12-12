# Exercise installation preflight without installing or changing the selected build.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. "$root\scripts\nook-lifecycle.ps1"

function Assert-ReleaseRejected([scriptblock]$Action, [string]$Expected) {
    try { & $Action }
    catch {
        if ($_.Exception.Message -like $Expected) { return }
        throw
    }
    throw "Expected rejection for $Expected"
}

$pair = Get-Content -LiteralPath "$root\jarvis-pair.json" -Raw | ConvertFrom-Json
Assert-NookJarvisRevision $pair $pair.commit
Assert-ReleaseRejected { Assert-NookJarvisRevision $pair ('0' * 40) } 'Jarvis HEAD differs*'
Assert-ReleaseRejected { Get-NookReleaseRoot $root "$root\out\unrelated\desktop-provider" } 'Desktop release must*'
$selected = Get-NookPairedRelease $root
$metadata = Import-PowerShellDataFile -LiteralPath "$selected\pair.psd1"
Assert-NookJarvisRevision $pair $metadata.Jarvis
Assert-ReleaseRejected { Assert-NookRelease $selected @{commit = '0' * 40} } 'Jarvis HEAD differs*'
$versions = & "$selected\desktop-provider\bin\nook_desktop.bat" eval 'IO.puts Application.spec(:jarvis, :vsn)'
if ($LASTEXITCODE -or $versions -cne $pair.contract.package) { throw 'Packaged Jarvis version differs.' }
$activation = @{Root=$root; Release="$selected\desktop-provider"; Tray="$selected\menu-nook.exe"}
Assert-NookActivation $activation
$activation.Tray = "$selected\pair.psd1"
Assert-ReleaseRejected { Assert-NookActivation $activation } 'Installed tray differs*'
$activation.Release = ''
Assert-ReleaseRejected { Assert-NookActivation $activation } 'Missing enrolled release root*'
if ((Get-NookReleaseRoot $root "$selected\desktop-provider") -ne "$selected\desktop-provider") {
    throw 'Selected release did not round-trip.'
}
$temp = Join-Path $root ('out\pair-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -Path "$temp\desktop-provider" -ItemType Directory)
Copy-Item -LiteralPath "$selected\menu-nook.exe","$selected\pair.psd1" -Destination $temp
Set-Content -LiteralPath "$temp\desktop-provider\fixture" -Value 'wrong build'
Assert-ReleaseRejected { Assert-NookRelease $temp } 'Release bytes differ*'
$one = Get-NookTreeDigest "$temp\desktop-provider"
Rename-Item -LiteralPath "$temp\desktop-provider\fixture" -NewName 'renamed'
if ($one -eq (Get-NookTreeDigest "$temp\desktop-provider")) { throw 'Tree digest missed a rename.' }
Write-Host 'PASS signed pair, revision mismatch, release root, provider substitution and rename'
