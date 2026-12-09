[CmdletBinding(DefaultParameterSetName='Grant')]
param(
    [Parameter(Mandatory=$true,ParameterSetName='Grant')][string]$ProjectId,
    [Parameter(Mandatory=$true,ParameterSetName='Grant')][ValidateSet('code','notepad','devenv')][string]$Application,
    [Parameter(Mandatory=$true,ParameterSetName='Grant')][string]$Resource,
    [Parameter(Mandatory=$true,ParameterSetName='Revoke')][switch]$Revoke
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext (Split-Path $PSScriptRoot)
if (Get-NookTrayProcess (Get-NookTrayWindow)) { throw 'Stop the tray first.' }
$enrollment = Get-NookDemoEnrollment $nook
if ($enrollment -and (Get-NookDemoListener $enrollment)) { throw 'Stop Desktop Lab first.' }
$dir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
$configPath = Join-Path $dir 'profile.json'
if (!(Test-Path -LiteralPath $configPath -PathType Leaf)) { throw 'Use the existing enrolled profile; do not create a new one here.' }
function Assert-PrivateProfile([string]$Path) {
    $check = Start-Process -FilePath $nook.Tray -ArgumentList @('--jarvis-profile-check', ('"{0}"' -f $Path)) -Wait -PassThru -WindowStyle Hidden
    if ($check.ExitCode -ne 0) { throw 'Native private-profile validation failed. Keep it stopped.' }
}
Assert-PrivateProfile $dir
$config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (!$Revoke) {
    if ($ProjectId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw 'Use an enrolled opaque project ID from the private console.' }
    if ($Resource.Length -gt 128 -or $Resource -cnotmatch '^[A-Za-z0-9_-][A-Za-z0-9_./-]*$' -or
        [IO.Path]::GetExtension($Resource) -notin @('.ex','.exs','.c','.h','.md','.txt','.py','.js','.ts')) { throw 'Use an allowed project-relative small source/document path with forward slashes.' }
    foreach ($part in $Resource.Split('/')) {
        if (!$part -or $part.StartsWith('.') -or $part.EndsWith('.') -or $part -match '^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\.|$)' -or
            $part -match '(credential|secret|password|token|private|\.env|keyring|id_rsa|id_ed25519|config)') { throw 'Unsafe resource label.' }
    }
    if (!$config.structured_review -or !$config.model) { throw 'Existing qualified local model is required; do not change qualification here.' }
    Write-Host "Grant: $ProjectId / $Resource / $Application. While Jarvis is armed, pinned and automatic cognition is enabled, the host may read and retain the entire file (maximum 2048 bytes), nearby Git status counts, and send that data to the selected local model. No other resource is granted."
    if ((Read-Host 'Confirm this is non-sensitive and authorize local retention and interpretation (type GRANT)') -cne 'GRANT') { throw 'No grant written.' }
    $config | Add-Member -NotePropertyName work_grant -NotePropertyValue ([ordered]@{project_id=$ProjectId; application=$Application.ToLowerInvariant(); resource=$Resource; retain=$true; local_inference=$true}) -Force
} else {
    $config.PSObject.Properties.Remove('work_grant')
}
# Preserve the existing file ACL. Keep a private copy of the old config, not a
# broad temporary copy. The delivery workflow separately backs up the database.
$old = Join-Path $dir ('profile-before-work-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json')
Copy-Item -LiteralPath $configPath -Destination $old
Set-Acl -LiteralPath $old -AclObject (Get-Acl -LiteralPath $configPath)
[IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
Assert-PrivateProfile $dir
if ($Revoke) { 'Work grant revoked. Previously retained evidence remains until explicitly deleted.' }
else { 'Scoped work grant saved. Start the matching tray and provider, select the granted pin and explicitly arm activity.' }
