# Pure profile encoding. Parse the selected files before creating any profile state.
[CmdletBinding()]
param(
    [string]$Model,
    [string]$SourcePurposes,
    [string]$ContinuousSources,
    [string]$ContextModelDigest,
    [hashtable]$Hindsight,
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
    model = $(if ($Model) { $Model } else { $null })
    journal_format = 1
    structured_review = [bool]$StructuredReview
    context_model_digest = $(if ($ContextModelDigest) { $ContextModelDigest } else { $null })
    hindsight = $Hindsight
    source_purposes = @(Read-JarvisSelections $SourcePurposes)
    continuous_sources = @(Read-JarvisSelections $ContinuousSources)
}
$json = ConvertTo-Json -InputObject $profileData -Compress -Depth 8
if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 65536) { throw 'Profile exceeds the host limit.' }
$json
