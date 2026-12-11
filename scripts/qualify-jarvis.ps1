[CmdletBinding()]
param(
    [string]$JarvisRoot = (Join-Path $HOME 'projects\jarvis'),
    [string]$Model,
    [switch]$Install
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$names = @('esc-qwen3:14b-nothink', 'qwen3:14b', 'qwen3:8b', 'qwen3-vl:8b-instruct')
$environmentNames = @('Path','MIX_HOME','MIX_ENV','MIX_TARGET',
    'NOOK_JARVIS_DB','NOOK_JARVIS_NATIVE','NOOK_JARVIS_GIT','NOOK_JARVIS_PROJECT',
    'NOOK_JARVIS_OLLAMA_MODEL','NOOK_JARVIS_OLLAMA_MODELS','NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED',
    'NOOK_JARVIS_AUTO_BRIEF','NOOK_JARVIS_SMOKE_CHECKOUT')
$saved = @{}
foreach ($name in $environmentNames) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$run = Join-Path $root ('out\jarvis-qualification-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $run -Force | Out-Null
$stage = 'preflight'
$private = $null
$transcript = $false
$localPassed = $false
function Check-Native([string]$Operation) {
    if ($LASTEXITCODE -ne 0) { throw "$Operation failed (exit $LASTEXITCODE)." }
}
function Gate([string]$Name) {
    "$Name`: PASS" | Tee-Object -FilePath (Join-Path $run 'summary.txt') -Append
}
function Assert-PrivateProfile([string]$Exe, [string]$Dir) {
    $check = Start-Process -FilePath $Exe -ArgumentList @('--jarvis-profile-check', ('"{0}"' -f $Dir)) -Wait -PassThru -WindowStyle Hidden
    if ($check.ExitCode -ne 0) { throw 'Native private-profile check failed.' }
}
Push-Location $root
try {
    Start-Transcript -Path (Join-Path $run 'qualification.log') | Out-Null
    $transcript = $true
    Write-Host "Evidence: $run"
    $jarvis = (Resolve-Path -LiteralPath $JarvisRoot).Path
    if (!(Test-Path -LiteralPath (Join-Path $jarvis 'core\jarvis_runtime\lib\jarvis\runtime.ex'))) { throw 'Use a complete sibling Jarvis source checkout.' }
    $git = (Get-Command git.exe -CommandType Application).Source
    & $git -C $root rev-parse HEAD
    Check-Native 'Menu Nook revision'
    & $git -C $jarvis rev-parse HEAD
    Check-Native 'Jarvis revision'
    $runtime = Join-Path $root 'out\dev-runtime'
    $mix = Join-Path $runtime 'elixir\bin\mix.bat'
    if (Test-Path -LiteralPath $mix) {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    } else { $mix = (Get-Command mix.bat -CommandType Application).Source }
    $env:MIX_TARGET = 'host'
    $desktop = & (Join-Path $root 'scripts\stage-desktop.ps1') -JarvisRoot $jarvis
    foreach ($name in @('NOOK_JARVIS_DB','NOOK_JARVIS_NATIVE','NOOK_JARVIS_GIT','NOOK_JARVIS_PROJECT','NOOK_JARVIS_OLLAMA_MODEL','NOOK_JARVIS_OLLAMA_MODELS','NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED','NOOK_JARVIS_AUTO_BRIEF','NOOK_JARVIS_SMOKE_CHECKOUT')) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    # Only already installed weights. No model pulls, no cloud fallback.
    $tags = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5 -MaximumRedirection 0
    $installed = @($tags.models | Where-Object { $_.size -gt 0 -and !$_.remote_host -and !$_.remote_model } | ForEach-Object { $_.name })
    Write-Host ('Installed local model candidates: ' + ($installed -join ', '))
    if (!$Model) { $Model = $names | Where-Object { $_ -cin $installed } | Select-Object -First 1 }
    if (!$Model -or $Model -cnotin $names -or $Model -cnotin $installed) {
        throw 'No supported installed local model selected. Rerun with -Model and an exact supported installed tag.'
    }
    $modelInfo = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/show' -Method Post -ContentType 'application/json' -Body (@{model=$Model} | ConvertTo-Json -Compress) -TimeoutSec 5 -MaximumRedirection 0
    if ($modelInfo.remote_host -or $modelInfo.remote_model) { throw 'Remote Ollama models are not admitted.' }
    Write-Host "Selected installed model: $Model"
    $Model | Set-Content -LiteralPath (Join-Path $run 'model.txt') -Encoding ASCII
    $signConfig = Join-Path $HOME '.config\menu-nook\development-signing.json'
    if (!$env:MENU_NOOK_SIGN_THUMBPRINT -and !(Test-Path -LiteralPath $signConfig)) { throw 'Existing development signing configuration is required.' }
    $locks = @((Join-Path $desktop 'mix.lock'),(Join-Path $root 'examples\desktop\mix.lock'), (Join-Path $jarvis 'apps\jarvis\mix.lock'))
    $hashes = @{}
    foreach ($lock in $locks) { $hashes[$lock] = (Get-FileHash -LiteralPath $lock).Hash }
    Gate 'preflight'

    $stage = 'native-build'
    & (Join-Path $root 'build.ps1')
    $native = Join-Path $root 'out\menu-nook.exe'
    if (!(Test-Path -LiteralPath $native -PathType Leaf)) { throw 'Native build missing.' }
    Gate 'native-build'

    $stage = 'desktop-tests'
    Push-Location $desktop
    try {
        $env:MIX_ENV = 'test'
        & $mix deps.get --check-locked
        Check-Native 'Locked desktop dependencies'
        & $mix test test/jarvis_control_test.exs test/jarvis_settings_snapshot_test.exs test/jarvis_editor_evidence_test.exs test/jarvis_stream_test.exs test/jarvis_host_boundary_test.exs test/jarvis_host_integration_test.exs test/jarvis_world_activity_test.exs
        Check-Native 'Focused Jarvis host tests'
        Gate 'desktop-tests'

        $stage = 'local-loop'
        # Isolate the synthetic profile from the installed private profile.
        $private = Join-Path $env:LOCALAPPDATA ('Nook-Jarvis-QC-' + [Guid]::NewGuid().ToString('N').Substring(0,12))
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($owner)
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
        foreach ($sid in @($owner, $system)) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', $inherit, 'None', 'Allow'))
        }
        [void][IO.Directory]::CreateDirectory($private, $acl)
        Assert-PrivateProfile $native $private
        Write-Host "Isolated synthetic profile: $private"
        $fixture = Join-Path $private 'fixture'
        New-Item -ItemType Directory -Path $fixture | Out-Null
        & $git -C $fixture init -q -b main
        Check-Native 'Synthetic Git fixture'
        'Synthetic activity qualification' | Set-Content -LiteralPath (Join-Path $fixture 'fixture.txt') -Encoding ASCII
        $env:NOOK_JARVIS_DB = Join-Path $private 'jarvis.sqlite3'
        $env:NOOK_JARVIS_NATIVE = $native
        $env:NOOK_JARVIS_GIT = $git
        $env:NOOK_JARVIS_SMOKE_CHECKOUT = $fixture
        $env:NOOK_JARVIS_OLLAMA_MODEL = $Model
        $env:NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED = '1'
        & $mix run --no-start scripts/jarvis_live_smoke.exs
        Check-Native 'Real local model and SQLite recovery'
        Assert-PrivateProfile $native $private
        Gate 'local-loop'
        $localPassed = $true
        foreach ($name in @('NOOK_JARVIS_DB','NOOK_JARVIS_NATIVE','NOOK_JARVIS_GIT','NOOK_JARVIS_OLLAMA_MODEL','NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED','NOOK_JARVIS_SMOKE_CHECKOUT')) {
            Remove-Item "Env:$name" -ErrorAction SilentlyContinue
        }
        # Never overwrite an executing packaged release.
        $stage = 'release'
        . (Join-Path $root 'scripts\nook-lifecycle.ps1')
        $nook = New-NookContext $root
        Stop-NookDemo $nook (Get-NookDemoEnrollment $nook)
        $env:MIX_ENV = 'prod'
        & $mix deps.get --check-locked
        Check-Native 'Locked production dependencies'
        & $mix release --overwrite --path (Join-Path $root 'out\desktop-provider')
        Check-Native 'Desktop provider release'
        foreach ($lock in $locks) {
            if ((Get-FileHash -LiteralPath $lock).Hash -ne $hashes[$lock]) { throw "Dependency lock changed: $lock" }
        }
        Gate 'release'
    } finally { Pop-Location }

    if ($Install) {
        $stage = 'install'
        & (Join-Path $root 'scripts\install.ps1') -Demo
        & (Join-Path $root 'scripts\nook-control.ps1') -Action StopTray
        & (Join-Path $root 'scripts\nook-control.ps1') -Action StopDashboard
        & (Join-Path $root 'scripts\enable-jarvis.ps1') -Git $git -Model $Model -AutoReview -StructuredReviewQualified
        & (Join-Path $root 'scripts\nook-control.ps1') -Action StartBoth
        $response = Invoke-WebRequest -Uri 'http://127.0.0.1:47291/jarvis' -UseBasicParsing -TimeoutSec 5 -MaximumRedirection 0
        if ($response.StatusCode -ne 200 -or !$response.Content.Contains('Pair Jarvis console') -or $response.Content.Contains('Private profile')) { throw 'Installed private console unavailable.' }
        $health = Invoke-WebRequest -Uri 'http://127.0.0.1:47291/jarvis?report=1' -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0
        if ($health.StatusCode -ne 200 -or !$health.Content.Contains('Private profile')) { throw 'Installed projection unavailable.' }
        Gate 'install'
    }
    Write-Host 'Build and isolated local loop qualified. Native live activity still needs explicit tray consent.'
    Write-Host "Evidence: $run"
} catch {
    Write-Host "STOP: $stage; evidence: $run"
    throw
} finally {
    if ($private -and (Test-Path -LiteralPath $private)) {
        # Only our generated isolated synthetic directory, never the real profile.
        if ($localPassed) { Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction SilentlyContinue }
        else { Write-Host "Synthetic profile retained for diagnosis: $private" }
    }
    if ($transcript) { Stop-Transcript | Out-Null }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    Pop-Location
}
