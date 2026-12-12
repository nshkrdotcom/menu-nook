[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Git,
    [string]$Model,
    [string]$Exports,
    [string]$Editors,
    [string]$SourcePurposes,
    [string]$ContextModelDigest,
    [string]$HindsightImageDigest,
    [string]$HindsightOpenApiDigest,
    [string]$HindsightKeyFile,
    [switch]$AutoReview,
    [switch]$StructuredReviewQualified
)
$ErrorActionPreference = 'Stop'
# Explicit local user opt-in. Stop Desktop Lab and the tray first, and install
# the matching built executable/release before running this script.
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext (Split-Path $PSScriptRoot)
if (!(Test-Path -LiteralPath $nook.Tray -PathType Leaf)) { throw 'Install the matching Menu Nook build first.' }
if (Get-NookTrayProcess (Get-NookTrayWindow)) { throw 'Stop the tray before provisioning Jarvis.' }
$enrollment = Get-NookDemoEnrollment $nook
if ($enrollment -and (Get-NookDemoListener $enrollment)) { throw 'Stop Desktop Lab before provisioning Jarvis.' }
$gitExe = (Resolve-Path -LiteralPath $Git).Path
if ((Split-Path $gitExe -Leaf) -ine 'git.exe' -or !(Test-Path -LiteralPath $gitExe -PathType Leaf)) { throw 'Select the trusted installed Git for Windows executable.' }
if ($Model -and ($Model.Length -gt 128 -or $Model -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:/, -]*$')) { throw 'Enter an exact installed local model name.' }
$knownModels = @('qwen3:8b', 'qwen3:14b', 'qwen3-vl:8b-instruct', 'esc-qwen3:14b-nothink')
$names = @()
if ($Model) {
    $names = @($Model.Split(',') | ForEach-Object { $_.Trim() })
    if (@($names | Where-Object { $_ -cnotin $knownModels }).Count -or @($names | Select-Object -Unique).Count -ne $names.Count) { throw 'Choose distinct supported exact model tags.' }
    $Model = $names -join ','
}
if ($StructuredReviewQualified -and $names.Count -ne 1) { throw 'Qualification requires exactly one individually tested local model.' }
if ($ContextModelDigest -and (!$StructuredReviewQualified -or $ContextModelDigest -cnotmatch '^[0-9a-f]{64}$')) { throw 'Context interpretation requires a qualified exact model and its SHA-256 digest.' }
$memory = $null
if ($HindsightImageDigest -or $HindsightOpenApiDigest -or $HindsightKeyFile) {
    if ($HindsightImageDigest -cnotmatch '^[0-9a-f]{64}$' -or $HindsightOpenApiDigest -cnotmatch '^[0-9a-f]{64}$' -or !$HindsightKeyFile) { throw 'Select the qualified Hindsight image, OpenAPI digest and key file together.' }
    $memory = @{ image = $HindsightImageDigest; openapi = $HindsightOpenApiDigest }
}
$dir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
# Refuse reparse points on every existing ancestor before writing.
for ($cursor = $dir; $cursor; $cursor = Split-Path $cursor -Parent) {
    if (Test-Path -LiteralPath $cursor) {
        $item = Get-Item -LiteralPath $cursor -Force
        if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Private profile must use ordinary local directories.' }
    }
    if ($cursor -eq [IO.Path]::GetPathRoot($cursor)) { break }
}
if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($dir)).DriveType -ne [IO.DriveType]::Fixed) { throw 'Private profile must be on a fixed local drive.' }
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$owner = $identity.User
$system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetOwner($owner)
$acl.SetAccessRuleProtection($true, $false)
$inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
foreach ($sid in @($owner, $system)) {
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', $inherit, 'None', 'Allow'))
}
if (!(Test-Path -LiteralPath $dir)) {
    # Create with the restrictive ACL, not a broad temporary directory.
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        [void][IO.Directory]::CreateDirectory($dir, $acl)
    } else {
        # PowerShell 7 exposes the ACL overload through FileSystemAclExtensions.
        [void][IO.FileSystemAclExtensions]::CreateDirectory($acl, $dir)
    }
}
# Do not repair existing broad permissions silently; the native checker must
# accept every existing DB and credential before any write.
$check = Start-Process -FilePath $nook.Tray -ArgumentList @('--jarvis-profile-check', ('"{0}"' -f $dir)) -Wait -PassThru -WindowStyle Hidden
if ($check.ExitCode -ne 0) { throw 'Profile ACL, ownership, location or existing file validation failed. No configuration written.' }
# Current-format provisioning is a fresh operation. Never overwrite an existing profile.
if (Test-Path -LiteralPath (Join-Path $dir 'profile.json')) { throw 'Existing profile requires current-format recovery, not provisioning.' }
$guardDir = "$dir.guard"
if (Test-Path -LiteralPath $guardDir) { throw 'Existing independent guard requires recovery.' }
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [void][IO.Directory]::CreateDirectory($guardDir, $acl)
} else {
    [void][IO.FileSystemAclExtensions]::CreateDirectory($acl, $guardDir)
}
foreach ($name in @('settings','delivery','imports','jobs','backups')) {
    $child = Join-Path $dir $name
    if (Test-Path -LiteralPath $child) { throw 'Unexpected existing private directory.' }
    [void][IO.Directory]::CreateDirectory($child)
}
$exportSelections = @()
if ($Exports) {
    $exportSelections = @(Get-Content -LiteralPath $Exports -Raw | ConvertFrom-Json)
}
$configPath = Join-Path $dir 'profile.json'
if (Test-Path -LiteralPath $configPath) {
    $old = Get-Item -LiteralPath $configPath -Force
    if ($old.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing a reparse-point configuration.' }
}
$editorSelections = @()
if ($Editors) { $editorSelections = @(Get-Content -LiteralPath $Editors -Raw | ConvertFrom-Json) }
if ($memory) {
    $key = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $HindsightKeyFile).Path)
    if ($key -cnotmatch '^[A-Za-z0-9_.-]{32,256}$') { throw 'Invalid dedicated Hindsight credential.' }
    [IO.File]::WriteAllText((Join-Path $dir 'hindsight.key'), $key, [Text.UTF8Encoding]::new($false))
    $key = $null
}
$sourcePurposes = @()
if ($SourcePurposes) { $sourcePurposes = @(Get-Content -LiteralPath $SourcePurposes -Raw | ConvertFrom-Json) }
$config = @{ source_purposes = $sourcePurposes; hindsight = $memory; journal_format = 1; context_model_digest = $(if ($ContextModelDigest) { $ContextModelDigest } else { $null }); editors = $editorSelections; exports = $exportSelections; git = $gitExe; model = $(if ($Model) { $Model } else { $null }); auto_review = [bool]$AutoReview; structured_review = [bool]$StructuredReviewQualified } | ConvertTo-Json -Compress
[IO.File]::WriteAllText($configPath, $config, [Text.UTF8Encoding]::new($false))
$check = Start-Process -FilePath $nook.Tray -ArgumentList @('--jarvis-profile-check', ('"{0}"' -f $dir)) -Wait -PassThru -WindowStyle Hidden
if ($check.ExitCode -ne 0) { throw 'Configuration created but native validation failed. Keep the profile stopped.' }
'Jarvis profile provisioned. Start the matching tray and Desktop Lab using Menu Nook Control.'
