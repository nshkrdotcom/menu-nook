# Pure profile encoding. Parse the selected files before creating any profile state.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Git,
    [string]$Model,
    [string]$Editors,
    [string]$Exports,
    [string]$SourcePurposes,
    [string]$ContinuousSources,
    [switch]$RetainDesktopActivity,
    [string]$ContextModelDigest,
    [hashtable]$Hindsight,
    [switch]$AutoReview,
    [switch]$StructuredReview
)
$ErrorActionPreference = 'Stop'

function Read-JarvisSelections([string]$Path) {
    if ($Path) {
        $items = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($item in $items) { $item }
    }
}

$profileData = @{
    git = $Git
    model = $(if ($Model) { $Model } else { $null })
    journal_format = 1
    retain_desktop_activity = [bool]$RetainDesktopActivity
    auto_review = [bool]$AutoReview
    structured_review = [bool]$StructuredReview
    context_model_digest = $(if ($ContextModelDigest) { $ContextModelDigest } else { $null })
    hindsight = $Hindsight
    editors = @(Read-JarvisSelections $Editors)
    exports = @(Read-JarvisSelections $Exports)
    source_purposes = @(Read-JarvisSelections $SourcePurposes)
    continuous_sources = @(Read-JarvisSelections $ContinuousSources)
}
$json = ConvertTo-Json -InputObject $profileData -Compress -Depth 8
if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 65536) { throw 'Profile exceeds the host limit.' }
$json
