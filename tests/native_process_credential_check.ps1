# Pure credential schema/identity tests; no profile writes or secrets.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\native-process-credentials.ps1')
$source = [pscustomobject]@{id=('a'*32);kind='windows-processes'}
$fixture = 'f'*64
$doc = [ordered]@{id=$source.id;kind=$source.kind;key=$fixture}
if ((ConvertFrom-NookProcessCredential (ConvertTo-Json -InputObject $doc -Compress) $source) -cne $fixture) { throw 'Valid credential rejected.' }
$invalid = @(
    '{not-json',
    (ConvertTo-Json -InputObject @($doc,$doc) -Compress),
    (ConvertTo-Json -InputObject @{id=('b'*32);kind=$source.kind;key=$fixture} -Compress),
    (ConvertTo-Json -InputObject @{id=$source.id;kind='ubuntu-processes';key=$fixture} -Compress),
    (ConvertTo-Json -InputObject @{id=$source.id;kind=$source.kind;key=('F'*64)} -Compress),
    (ConvertTo-Json -InputObject @{id=$source.id;kind=$source.kind;key=123} -Compress),
    (ConvertTo-Json -InputObject @{id=$source.id;kind=$source.kind;key=$fixture;extra=$true} -Compress)
)
foreach ($value in $invalid) {
    $rejected=$false
    try { [void](ConvertFrom-NookProcessCredential $value $source) } catch { $rejected=$true }
    if (!$rejected) { throw 'Invalid fixture credential accepted.' }
}
Assert-NookOwnerCreationToken
Write-Host "PASS native credential schema: one valid and $($invalid.Count) rejected fixtures; ordinary owner token verified."
