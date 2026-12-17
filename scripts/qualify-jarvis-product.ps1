# Current-format continuous work qualification scaffold.
# No install or installed-profile writes. Full real-provider gates remain TODO.
[CmdletBinding()]
param([string]$JarvisRoot = (Join-Path $HOME 'projects\jarvis'))
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$jarvis = (Resolve-Path -LiteralPath $JarvisRoot).Path
$names = @('Path','MIX_HOME','MIX_ENV','MIX_TARGET','NOOK_TEST_HELPER','NOOK_TEST_FOCUS_HELPER',
    'NOOK_QA_CONTEXT_MODEL','NOOK_QA_CONTEXT_DIGEST')
$saved = @{}
foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
function Check-Exit([string]$Operation) {
    if ($LASTEXITCODE -ne 0) { throw "$Operation failed (exit $LASTEXITCODE)." }
}
Push-Location $root
try {
    foreach ($repo in @($root,$jarvis)) {
        $dirty = & git -C $repo status --porcelain --untracked-files=all
        Check-Exit 'Source status'
        if ($dirty) { throw "Commit source changes first: $repo" }
    }
    $head = (& git -C $jarvis rev-parse HEAD).Trim()
    Check-Exit 'Jarvis identity'
    $pin = (Get-Content -Raw -LiteralPath (Join-Path $root 'jarvis-pair.json') | ConvertFrom-Json).commit
    if ($head -cne $pin) { throw 'Pair revision mismatch.' }
    # Read only the installed model selection. Never open its journal or replay.
    $profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis\profile.json'
    $settings = Get-Content -Raw -LiteralPath $profile | ConvertFrom-Json
    $model = [string]$settings.model
    $digest = [string]$settings.context_model_digest
    if ($settings.journal_format -ne 1 -or !$settings.structured_review -or
        !$model -or $model.Contains(',') -or $digest -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Installed profile lacks an exact qualified current-format local context route. Do not silently repin.'
    }
    $tags = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5 -MaximumRedirection 0
    $matches = @($tags.models | Where-Object {
        $_.name -ceq $model -and $_.digest -ceq $digest -and $_.size -gt 0 -and !$_.remote_host -and !$_.remote_model
    })
    if ($matches.Count -ne 1) { throw 'Pinned local model is missing or changed.' }
    $show = Invoke-WebRequest -Uri 'http://127.0.0.1:11434/api/show' -Method Post -UseBasicParsing -ContentType 'application/json' -Body (@{model=$model;verbose=$false} | ConvertTo-Json -Compress) -TimeoutSec 8 -MaximumRedirection 0
    $info = $show.Content | ConvertFrom-Json
    if ($info.remote_host -or $info.remote_model) { throw 'Remote inference is prohibited.' }
    $lengths = @($info.model_info.PSObject.Properties | Where-Object {
        $_.Name -like '*.context_length' -and $_.Value -is [ValueType] -and $_.Value -gt 0
    } | ForEach-Object { [long]$_.Value })
    $chunked = [string]$show.Headers['Transfer-Encoding'] -match 'chunked'
    $replyBytes = [Text.Encoding]::UTF8.GetByteCount([string]$show.Content)
    Write-Host "Ollama metadata: HTTP $($show.StatusCode); chunked=$chunked; bytes=$replyBytes; advertised context=$($lengths -join ',')"
    Write-Host "Qualified local model: $model"
    $runtime = Join-Path $root 'out\dev-runtime'
    $mix = Join-Path $runtime 'elixir\bin\mix.bat'
    if (Test-Path -LiteralPath $mix) {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    } else { $mix = (Get-Command mix.bat -ErrorAction Stop).Source }
    $env:MIX_TARGET = 'host'
    $env:MIX_ENV = 'test'
    $env:NOOK_QA_CONTEXT_MODEL = $model
    $env:NOOK_QA_CONTEXT_DIGEST = $digest
    & (Join-Path $root 'build.ps1') | Out-Host
    & (Join-Path $root 'tests\jarvis_focus_check.ps1')
    $env:NOOK_TEST_HELPER = Join-Path $root 'out\menu-nook.exe'
    $env:NOOK_TEST_FOCUS_HELPER = Join-Path $root 'out\jarvis-focus-check.exe'
    & (Join-Path $root 'scripts\sign.ps1') -Path $env:NOOK_TEST_HELPER -VerifyOnly
    $desktop = & (Join-Path $root 'scripts\stage-desktop.ps1') -JarvisRoot $jarvis
    Push-Location $desktop
    try {
        & $mix deps.get --check-locked
        Check-Exit 'Locked desktop dependencies'
        & $mix compile --warnings-as-errors
        Check-Exit 'Strict host compilation'
        & $mix test test/jarvis_continuous_work_test.exs --include sprint --warnings-as-errors
        Check-Exit 'Continuous work integration fixtures'
        Write-Host 'PASS: continuous work integration fixtures (disposable profile; not installed model qualification)'
        $env:MIX_ENV = 'prod'
        & $mix deps.get --check-locked
        Check-Exit 'Production dependencies'
        & $mix compile --warnings-as-errors
        Check-Exit 'Production compile'
    } finally { Pop-Location }
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name,$saved[$name],'Process') }
    Pop-Location
}
