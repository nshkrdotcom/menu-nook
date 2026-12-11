[CmdletBinding()]
param(
    [string]$JarvisRoot = (Join-Path $HOME 'projects\jarvis'),
    [string[]]$AuthorizeCheckoutHistoryAndLocalRetention = @(),
    [string]$PreviousFixture = '',
    [switch]$Install
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$stage = 'preflight'
$private = $null
$fixturePassed = $false
$stopped = $false
$started = $false
$vars = @('Path','MIX_HOME','MIX_ENV','MIX_TARGET',
    'NOOK_JARVIS_DB','NOOK_JARVIS_NATIVE','NOOK_JARVIS_GIT','NOOK_JARVIS_PROJECT',
    'NOOK_JARVIS_OLLAMA_MODEL','NOOK_JARVIS_OLLAMA_MODELS',
    'NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED','NOOK_JARVIS_AUTO_BRIEF',
    'NOOK_JARVIS_SMOKE_CHECKOUT','NOOK_JARVIS_SMOKE_PRIVATE_PARENT',
    'NOOK_JARVIS_PREVIOUS_FIXTURE',
    'NOOK_JARVIS_TEST_GIT','NOOK_JARVIS_TEST_NATIVE',
    'NOOK_JARVIS_PRODUCT_SCOPES','NOOK_JARVIS_PRODUCT_AUTHORITY','NOOK_JARVIS_QUALIFICATION_RECEIPTS')
$saved = @{}
foreach ($v in $vars) { $saved[$v] = [Environment]::GetEnvironmentVariable($v, 'Process') }
function Check-Exit([string]$Operation) {
    if ($LASTEXITCODE -ne 0) { throw "$Operation failed (exit $LASTEXITCODE)." }
}
function Clear-FixtureEnvironment {
    foreach ($v in $vars | Where-Object { $_ -like 'NOOK_JARVIS_*' }) {
        Remove-Item "Env:$v" -ErrorAction SilentlyContinue
    }
}
function Gate([string]$Name) { Write-Host "PASS: $Name" }
function Get-InstalledWorkReport([datetime]$Deadline) {
    # The dashboard may listen before the private runtime finishes recovery.
    # Retry only the explicit service-unavailable status, never auth errors,
    # redirects, mutations, or generic transport failures.
    $nextWait = Get-Date
    do {
        try {
            $report = Invoke-WebRequest -Uri 'http://127.0.0.1:47291/jarvis?report=1' -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0
            if ([int]$report.StatusCode -ne 200 -or $report.Content -notmatch 'Private profile\. Local work understanding\.') {
                throw 'Unexpected private Jarvis report response.'
            }
            return $report
        } catch {
            $http = $_.Exception.Response
            if ($null -eq $http -or [int]$http.StatusCode -ne 503) { throw }
            if ((Get-Date) -ge $nextWait) {
                Write-Host 'WAIT: private Jarvis work report HTTP 503; startup or projection not ready.'
                $nextWait = (Get-Date).AddSeconds(15)
            }
        }
        if ((Get-Date) -lt $Deadline) { Start-Sleep -Seconds 2 }
    } while ((Get-Date) -lt $Deadline)
    throw 'Private Jarvis work report did not become ready before the deadline (HTTP 503).'
}
function Write-SafeTrace {
    # This is a read-only projection of the allowlisted BEAM trace, not the
    # profile, model response, Git stream or generic provider logs.
    try {
        $trace = Invoke-RestMethod -Uri 'http://127.0.0.1:47291/jarvis?trace=1' -TimeoutSec 5 -MaximumRedirection 0
        $target = Join-Path $root 'out\jarvis-trace-last.json'
        ConvertTo-Json -InputObject $trace -Depth 12 | Set-Content -LiteralPath $target -Encoding UTF8
        $header = @{}
        foreach ($property in $trace.PSObject.Properties) {
            if ($property.Name -ne 'events') { $header[$property.Name] = $property.Value }
        }
        $allEvents = @($trace.events)
        $filtered = @($allEvents | Where-Object {
            $_.event -notin @('store_save','git_command') -or $_.status -ne 'ok'
        })
        # Retain inference lifecycle and failures even after long scan-only tails.
        $important = @($filtered | Where-Object {
            $_.event -in @('runtime_start_phase','runtime_start_failed','runtime_started',
                'interpretation_queued','interpretation_started','interpretation_admission',
                'interpretation_finished','inference_finished','citation_validation',
                'worker_exception','worker_failed','store_failure','store_history','report_failed') -or
            $_.status -in @('error','failed','cancelled','interrupted','denied','timeout','off_current_chain')
        })
        $events = @((@($important | Select-Object -Last 128) +
            @($filtered | Select-Object -Last 32)) | Sort-Object -Property seq -Unique)
        $header['omitted_by_print_filter'] = $allEvents.Count - $filtered.Count
        $header['omitted_by_print_limit'] = $filtered.Count - $events.Count
        $header['important_events'] = $important.Count
        $header['printed_important_events'] = @($events | Where-Object { $_.seq -in $important.seq }).Count
        Write-Host 'JARVIS_TRACE_BEGIN'
        Write-Host (ConvertTo-Json -InputObject $header -Depth 12 -Compress)
        foreach ($event in $events) { Write-Host (ConvertTo-Json -InputObject $event -Depth 12 -Compress) }
        Write-Host 'JARVIS_TRACE_END'
        Write-Host 'Full bounded metadata-only trace saved to out\jarvis-trace-last.json.'
    } catch {
        Write-Host 'JARVIS_TRACE_UNAVAILABLE: local snapshot unavailable; checking safe critical breadcrumbs.'
        foreach ($name in @('desktop-provider.log','desktop-provider-errors.log')) {
            $path = Join-Path (Join-Path $root 'out') $name
            if (Test-Path -LiteralPath $path) {
                Get-Content -LiteralPath $path -Tail 1000 -ErrorAction SilentlyContinue | ForEach-Object {
                    if ($_ -match 'jarvis_trace (\{.*\})$') {
                        try {
                            $event = $Matches[1] | ConvertFrom-Json
                            if ($event.event -in @('runtime_start_failed','store_failure','worker_exception')) {
                                Write-Host ('JARVIS_TRACE_CRITICAL ' + (ConvertTo-Json -InputObject $event -Depth 12 -Compress))
                            }
                        } catch { }
                    }
                }
            }
        }
    }
}
Push-Location $root
try {
    $jarvis = (Resolve-Path -LiteralPath $JarvisRoot).Path
    if (!(Test-Path -LiteralPath (Join-Path $jarvis 'core\jarvis_runtime\lib\jarvis\runtime.ex'))) {
        throw 'Use the complete local Jarvis checkout.'
    }
    $git = (Get-Command git.exe -CommandType Application).Source
    foreach ($r in @($jarvis,$root)) {
        & $git -C $r rev-parse HEAD
        Check-Exit 'Repository identity'
        $dirty = & $git -C $r status --porcelain --untracked-files=no
        Check-Exit 'Repository status'
        if ($dirty) { throw "Commit the tracked source changes first: $r" }
    }
    $qualifiedJarvis = (& $git -C $jarvis rev-parse HEAD).Trim()
    Check-Exit 'Jarvis qualification identity'
    $qualifiedNook = (& $git -C $root rev-parse HEAD).Trim()
    Check-Exit 'Menu Nook qualification identity'
    $scopes = @($AuthorizeCheckoutHistoryAndLocalRetention | ForEach-Object {
        (Resolve-Path -LiteralPath $_).Path
    } | Select-Object -Unique)
    if (!$Install -and $scopes.Count -gt 0) { throw 'Standing authorization requires -Install.' }
    $runtime = Join-Path $root 'out\dev-runtime'
    $mix = Join-Path $runtime 'elixir\bin\mix.bat'
    if (Test-Path -LiteralPath $mix) {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    } else { $mix = (Get-Command mix.bat -CommandType Application).Source }
    $env:MIX_TARGET = 'host'
    $desktop = & (Join-Path $root 'scripts\stage-desktop.ps1') -JarvisRoot $jarvis
    Clear-FixtureEnvironment
    Remove-Item Env:MIX_ENV -ErrorAction SilentlyContinue
    $profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
    $settings = Get-Content -LiteralPath (Join-Path $profile 'profile.json') -Raw | ConvertFrom-Json
    $model = [string]$settings.model
    if (!$settings.structured_review -or !$model -or $model.Contains(',')) {
        throw 'Existing profile must have one qualified local structured model.'
    }
    $tags = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5 -MaximumRedirection 0
    if (!(@($tags.models | Where-Object { $_.name -ceq $model -and $_.size -gt 0 -and !$_.remote_host -and !$_.remote_model }).Count)) {
        throw 'Existing qualified model is not installed locally.'
    }
    $info = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/show' -Method Post -ContentType 'application/json' -Body (@{model=$model} | ConvertTo-Json -Compress) -TimeoutSec 5 -MaximumRedirection 0
    if ($info.remote_host -or $info.remote_model) { throw 'Remote inference is not permitted.' }
    Write-Host "Local model: $model"
    $locks = @((Join-Path $desktop 'mix.lock'),(Join-Path $root 'examples\desktop\mix.lock'),(Join-Path $jarvis 'apps\jarvis\mix.lock'),(Join-Path $jarvis 'mix.lock'))
    $hashes = @{}
    foreach ($lock in $locks) { $hashes[$lock] = (Get-FileHash -LiteralPath $lock).Hash }

    $stage = 'jarvis-release-quality'
    Push-Location $jarvis
    try {
        & $mix quality --release
        Check-Exit 'Jarvis release quality'
    } finally { Pop-Location }
    Gate $stage
    $stage = 'native-build'
    $signConfig = Join-Path $HOME '.config\menu-nook\development-signing.json'
    if (!$env:MENU_NOOK_SIGN_THUMBPRINT -and !(Test-Path -LiteralPath $signConfig)) { throw 'Existing development signing configuration is required.' }
    & (Join-Path $root 'build.ps1')
    $native = Join-Path $root 'out\menu-nook.exe'
    if (!(Test-Path -LiteralPath $native -PathType Leaf)) { throw 'Native build missing.' }
    Gate $stage

    $stage = 'private-product-fixture'
    $private = Join-Path $env:LOCALAPPDATA ('Nook-Jarvis-Product-' + [Guid]::NewGuid().ToString('N'))
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($owner)
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    foreach ($sid in @($owner,$system)) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl',$inherit,'None','Allow'))
    }
    [void][IO.Directory]::CreateDirectory($private, $acl)
    $fixture = Join-Path $private 'fixture'
    $hooks = Join-Path $private 'empty-hooks'
    $smokeProfile = Join-Path $private 'profile'
    foreach ($d in @($fixture,$hooks,$smokeProfile)) { [void][IO.Directory]::CreateDirectory($d, $acl) }
    & $git -C $fixture init -q -b main
    Check-Exit 'Fixture Git init'
    & $git -C $fixture config core.hooksPath $hooks
    Check-Exit 'Fixture hooks isolation'
    & $git -C $fixture config commit.gpgsign false
    Check-Exit 'Fixture signing isolation'
    & $git -C $fixture config core.autocrlf false
    Check-Exit 'Fixture line-ending isolation'
    [IO.File]::WriteAllText((Join-Path $fixture 'retry_policy.ex'), "defmodule RetryPolicy do`n  def retry_limit, do: 3`nend`n", [Text.UTF8Encoding]::new($false))
    & $git -C $fixture add retry_policy.ex
    Check-Exit 'Fixture stage'
    & $git -C $fixture -c 'user.name=Jarvis Fixture' -c 'user.email=fixture@example.invalid' commit -qm 'Establish retry limit'
    Check-Exit 'Fixture commit'
    $env:NOOK_JARVIS_DB = Join-Path $smokeProfile 'jarvis.sqlite3'
    $env:NOOK_JARVIS_NATIVE = $native
    $env:NOOK_JARVIS_GIT = $git
    $env:NOOK_JARVIS_TEST_GIT = $git
    $env:NOOK_JARVIS_TEST_NATIVE = $native
    $env:NOOK_JARVIS_SMOKE_CHECKOUT = $fixture
    $env:NOOK_JARVIS_SMOKE_PRIVATE_PARENT = $private
    $env:NOOK_JARVIS_OLLAMA_MODEL = $model
    $env:NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED = '1'
    Push-Location $desktop
    try {
        $stage = 'host-tests'
        $env:MIX_ENV = 'test'
        & $mix deps.get --check-locked
        Check-Exit 'Staged dependencies'
        & $mix compile --warnings-as-errors
        Check-Exit 'Host test compilation'
        & $mix test --include real_checkout --warnings-as-errors
        Check-Exit 'Host and native checkout regressions'
        Gate $stage
        if ($PreviousFixture) {
            $old = [IO.Path]::GetFullPath($PreviousFixture)
            $parent = [IO.Path]::GetFullPath($env:LOCALAPPDATA)
            if ((Split-Path -Parent $old) -ine $parent -or
                (Split-Path -Leaf $old) -notmatch '^Nook-Jarvis-Product-[0-9a-f]{32}$') {
                throw 'PreviousFixture must be a disposable product fixture directly under LOCALAPPDATA.'
            }
            if (Test-Path -LiteralPath $old -PathType Container) {
                $env:NOOK_JARVIS_PREVIOUS_FIXTURE = $old
                & $mix run --no-start scripts/jarvis_previous_fixture.exs
                if ($LASTEXITCODE -ne 0) { Write-Host 'Previous fixture diagnostic unavailable.' }
                Remove-Item Env:NOOK_JARVIS_PREVIOUS_FIXTURE -ErrorAction SilentlyContinue
            } else {
                Write-Host 'Previous disposable fixture no longer exists.'
            }
        }
        $stage = 'real-independent-product-loop'
        Write-Host 'START: actual independent local-model product fixture'
        & $mix run --no-start scripts/jarvis_product_smoke.exs
        Check-Exit 'Independent product fixture'
        $fixturePassed = $true
        Gate $stage
        Clear-FixtureEnvironment
        $stage = 'production-compile'
        $env:MIX_ENV = 'prod'
        & $mix deps.get --check-locked
        Check-Exit 'Staged dependencies'
        & $mix compile --warnings-as-errors
        Check-Exit 'Production compile'
        Gate $stage
    } finally { Pop-Location }
    if (!$Install) { Write-Host 'Fixture qualified; installation not requested.'; return }

    $stage = 'profile-backup'
    & (Join-Path $root 'scripts\nook-control.ps1') -Action StopTray
    & (Join-Path $root 'scripts\nook-control.ps1') -Action StopDashboard
    $stopped = $true
    $backup = "$profile-backup-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
    [void][IO.Directory]::CreateDirectory($backup,(Get-Acl -LiteralPath $profile))
    & robocopy.exe $profile $backup /E /COPY:DATS /DCOPY:DAT /R:0 /W:0 /XJ /NFL /NDL /NJH /NJS
    if ($LASTEXITCODE -ge 8) { throw 'Private backup failed.' }
    Write-Host 'Private profile backup created locally; do not upload it.'
    $stage = 'release'
    Push-Location $desktop
    try {
        & $mix release --overwrite --path (Join-Path $root 'out\desktop-provider')
        Check-Exit 'Provider release'
    } finally { Pop-Location }
    foreach ($lock in $locks) {
        if ((Get-FileHash -LiteralPath $lock).Hash -ne $hashes[$lock]) { throw "Dependency lock changed: $lock" }
    }
    Gate $stage
    $stage = 'install'
    & (Join-Path $root 'scripts\install.ps1') -JarvisAtLogin
    if ($scopes.Count -gt 0) {
        $stage = 'explicit-standing-authorization'
        Write-Host ('Authorizing bounded committed and changed checkout text, local retention and local inference for: ' + ($scopes -join '; '))
        $env:NOOK_JARVIS_PRODUCT_SCOPES = ConvertTo-Json -InputObject @($scopes) -Compress
        $env:NOOK_JARVIS_PRODUCT_AUTHORITY = 'grant'
        Push-Location $desktop
        try {
            & $mix run --no-start scripts/jarvis_checkout_admin.exs
            Check-Exit 'Standing authorization'
        } finally { Pop-Location }
        Clear-FixtureEnvironment
    }
    $stage = 'qualification-receipts'
    foreach ($item in @(@{path=$jarvis; commit=$qualifiedJarvis},@{path=$root; commit=$qualifiedNook})) {
        $actual = (& $git -C $item.path rev-parse HEAD).Trim()
        Check-Exit 'Qualified revision recheck'
        $dirty = & $git -C $item.path status --porcelain --untracked-files=no
        Check-Exit 'Qualified tracked source recheck'
        if ($actual -ne $item.commit -or $dirty) { throw 'Qualified source changed before receipt admission.' }
    }
    $run = [Guid]::NewGuid().ToString('N')
    $env:NOOK_JARVIS_QUALIFICATION_RECEIPTS = ConvertTo-Json -Compress -InputObject @(
        @{path=$jarvis; commit=$qualifiedJarvis; check='jarvis_release_quality'; run_id=$run},
        @{path=$root; commit=$qualifiedNook; check='menu_nook_product_qualification'; run_id=$run})
    Push-Location $desktop
    try {
        & $mix run --no-start scripts/jarvis_record_qualification.exs
        Check-Exit 'Private qualified revision receipts'
    } finally { Pop-Location; Remove-Item Env:NOOK_JARVIS_QUALIFICATION_RECEIPTS -ErrorAction SilentlyContinue }
    Gate $stage
    $stage = 'startup'
    & (Join-Path $root 'scripts\nook-control.ps1') -Action StartBoth
    $started = $true
    & (Join-Path $root 'scripts\nook-control.ps1') -Action Status
    Gate $stage
    $stage = 'installed-work-readiness'
    $response = Get-InstalledWorkReport ((Get-Date).AddSeconds(90))
    Gate $stage
    $stage = 'installed-work-report'
    # Poll the session-free, private, no-store projection only.
    $deadline = (Get-Date).AddMinutes(6)
    $accepted = @()
    $settled = @()
    $current = @()
    $tipAccepted = @()
    $workingOk = @()
    $lastReport = ''
    $nextReport = Get-Date
    do {
        $articles = [regex]::Matches($response.Content,'(?s)<article class="jarvis-work-result" data-state="(accepted|learning)" data-scan="(pending|settled)" data-history="(pending|advancing|current|blocked)" data-tip="(accepted|pending|no-evidence|unavailable|blocked)" data-working="(pending|clean|sampled|partial|blocked)">.*?</article>')
        $accepted = @($articles | Where-Object { $_.Groups[1].Value -eq 'accepted' })
        $settled = @($articles | Where-Object { $_.Groups[2].Value -eq 'settled' })
        $current = @($articles | Where-Object { $_.Groups[3].Value -eq 'current' })
        $blocked = @($articles | Where-Object { $_.Groups[3].Value -eq 'blocked' })
        $tipAccepted = @($current | Where-Object { $_.Groups[4].Value -eq 'accepted' })
        $tipWaiting = @($current | Where-Object { $_.Groups[4].Value -eq 'pending' })
        $tipBlocked = @($current | Where-Object { $_.Groups[4].Value -eq 'blocked' })
        $workingOk = @($articles | Where-Object { $_.Groups[5].Value -in @('clean','sampled') })
        $report = "Installed report: $($settled.Count)/$($articles.Count) scans settled; $($current.Count)/$($articles.Count) frontiers match last observed HEAD; $($tipAccepted.Count)/$($articles.Count) targets with all retained semantic pages accepted; $($blocked.Count) acquisition blocked; $($tipBlocked.Count) semantic blocked; $($accepted.Count) with retained commentary."
        if ($report -ne $lastReport -or (Get-Date) -ge $nextReport) {
            Write-Host $report
            $lastReport = $report
            $nextReport = (Get-Date).AddSeconds(15)
        }
        if ($articles.Count -eq 0 -or ($current.Count -eq $articles.Count -and $tipWaiting.Count -eq 0)) { break }
        Start-Sleep -Seconds 5
        if ((Get-Date) -ge $deadline) { break }
        $response = Get-InstalledWorkReport $deadline
    } while ((Get-Date) -lt $deadline)
    foreach ($article in $articles) {
        $text = [regex]::Replace($article.Value,'</(?:h2|p|section)>',"`n")
        $text = [Net.WebUtility]::HtmlDecode([regex]::Replace($text,'<[^>]+>',''))
        Write-Host $text.Trim()
    }
    if ($articles.Count -gt 0 -and $current.Count -eq $articles.Count -and $tipAccepted.Count -eq $articles.Count -and $workingOk.Count -eq $articles.Count) {
        Write-Host 'Observed frontiers caught up and retained target semantic pages accepted. Earlier coverage, working interpretation and real usefulness remain separate checks.'
    } else {
        Write-Host "OPEN: live checkout convergence or target interpretation incomplete ($($current.Count)/$($articles.Count) observed frontiers current; $($tipAccepted.Count)/$($articles.Count) targets accepted; $($workingOk.Count)/$($articles.Count) working scans clean or sampled)."
        if ($articles.Count -eq 0) { Write-Host 'No active authorized scopes, Jarvis globally paused, or installed report contract unavailable.' }
    }
    Write-SafeTrace
} catch {
    Write-Host "STOP: $stage"
    if ($stage -in @('startup','installed-work-readiness','installed-work-report')) { Write-SafeTrace }
    if ($stopped -and !$started) { Write-Host 'Tray/provider were stopped; deployment did not finish. Do not overwrite the profile.' }
    throw
} finally {
    if ($private -and (Test-Path -LiteralPath $private)) {
        if ($fixturePassed) { Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction SilentlyContinue }
        else { Write-Host "Isolated fixture retained for diagnosis: $private" }
    }
    foreach ($v in $vars) { [Environment]::SetEnvironmentVariable($v,$saved[$v],'Process') }
    Pop-Location
}
