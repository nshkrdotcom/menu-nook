# Synthetic regression. Run in Windows PowerShell 5.1; no OS or profile changes.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot) 'scripts\native-process-selection.ps1')
$account='TEST\Owner'; $sid='S-1-5-21-1-2-3-1001'; $distro='ubuntu26-dev'; $uid=1000
function New-Fixture {
    $items = @()
    $other = @('windows-files','git','git','ubuntu-files','ubuntu-files','ubuntu-files','git','git','git')
    foreach ($kind in $other) {
        $items += [ordered]@{kind=$kind;id=[guid]::NewGuid().ToString('N');binding=[guid]::NewGuid().ToString('N');target=@{}}
    }
    $items += [ordered]@{kind='windows-processes';id=[guid]::NewGuid().ToString('N');binding=[guid]::NewGuid().ToString('N');target=@{environment='windows';account=$account;sid=$sid;project_root='C:\projects'}}
    foreach ($path in @('/home/home/p/g/n','/home/home/p/g/North-Shore-AI','/home/home/p/g/g')) {
        $items += [ordered]@{kind='ubuntu-processes';id=[guid]::NewGuid().ToString('N');binding=[guid]::NewGuid().ToString('N');target=@{environment='wsl';distribution=$distro;uid=$uid;root=$path}}
    }
    return $items
}
function Read-Fixture($items) {
    Read-NookNativeProcessSelection (ConvertTo-Json -InputObject $items -Depth 8 -Compress) $account $sid $distro $uid
}
function Assert-Rejected($items,[string]$Reason) {
    $rejected=$false
    try { $null = @(Read-Fixture $items) }
    catch { if ($_.Exception.Message -notlike "*$Reason*") { throw }; $rejected=$true }
    if (!$rejected) { throw "Unexpected selection acceptance: $Reason" }
}
$f = @(New-Fixture)
$r = @(Read-Fixture $f)
if ($f.Count -ne 13 -or $r.Count -ne 4 -or $r[0].id -cne $f[9].id -or ($r.id -join ',') -cne ($f[9..12].id -join ',')) { throw 'Mixed JSON selection did not preserve exact process identities.' }
$f=@(New-Fixture); $f[9].target.account='TEST\Other'; Assert-Rejected $f 'Windows process source owner mismatch'
$f=@(New-Fixture); $f[9].target.sid='S-1-5-21-1-2-3-1002'; Assert-Rejected $f 'Windows process source owner mismatch'
$f=@(New-Fixture); $f[10].target.distribution='other'; Assert-Rejected $f 'distribution or UID type mismatch'
$f=@(New-Fixture); $f[11].target.uid=1001; Assert-Rejected $f 'owner UID mismatch'
$f=@(New-Fixture); $f[10].target.uid='1000'; Assert-Rejected $f 'distribution or UID type mismatch'
$f=@(New-Fixture); $f[10].id=$f[9].id; Assert-Rejected $f 'Duplicate native source identity'
$f=@(New-Fixture); Assert-Rejected @($f | Where-Object {$_.kind -cne 'windows-processes'}) 'exactly one Windows'
$f=@(New-Fixture); Assert-Rejected @($f | Where-Object {$_.kind -cne 'ubuntu-processes'}) 'one to eight WSL'
$f=@(New-Fixture); Assert-Rejected @($f + $f[9]) 'exactly one Windows'
Assert-Rejected @() 'exactly one Windows'
Write-Host 'PASS Windows PowerShell 5.1 native source selection: mixed 13-source array and 10 rejection cases.'
