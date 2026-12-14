param([switch]$Browser, [switch]$Dialyzer, [switch]$AllowClipboardFixtureElevation, [switch]$ReplayStress)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$savedEnvironment = @{}
foreach ($name in 'Path', 'MIX_HOME', 'MIX_ENV') {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
Push-Location $root
try {
    $runtime = Join-Path $root 'out\dev-runtime'
    $mix = Join-Path $runtime 'elixir\bin\mix.bat'
    if (Test-Path -LiteralPath $mix) {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    } else {
        $mix = 'mix'
    }
    & ./scripts/build-desktop.ps1 -Test -Dialyzer:$Dialyzer
    & ./scripts/build-desktop.ps1 -Generic -Test

    $programFiles = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $vswhere = Join-Path $programFiles 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
    $objects = Join-Path $root 'out\verify-objects'
    [void](New-Item -ItemType Directory -Force -Path $objects)
    $compile = 'cl /nologo /TC /std:c17 /W4 /WX /DUNICODE /D_UNICODE /Foout\\verify-objects\\ /Feout\capture-wake-check.exe tests\capture_wake_check.c src\replay.c vendor\yyjson\yyjson.c /link user32.lib gdi32.lib advapi32.lib wtsapi32.lib shell32.lib bcrypt.lib winsqlite3.lib'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $compile)
    if ($LASTEXITCODE) { throw 'Native capture fixture did not compile.' }
    $signConfig = Join-Path $env:USERPROFILE '.config\menu-nook\development-signing.json'
    if ($env:MENU_NOOK_SIGN_THUMBPRINT -or (Test-Path -LiteralPath $signConfig)) {
        & ./scripts/sign.ps1 -Path out/capture-wake-check.exe
    }
    & ./out/capture-wake-check.exe
    $captureResult = $LASTEXITCODE
    if ($captureResult -eq 77) {
        if ($AllowClipboardFixtureElevation) {
            # Verify the configured signer immediately before running only
            # the synthetic clipboard fixture in a separate elevated process.
            $fixture = (Resolve-Path -LiteralPath 'out/capture-wake-check.exe').Path
            & ./scripts/sign.ps1 -Path $fixture -VerifyOnly
            Write-Host 'Requesting UAC for the signed clipboard-only fixture.'
            try {
                $token = [Guid]::NewGuid().ToString('N')
                $report = Join-Path ([IO.Path]::GetTempPath()) "nook-clipboard-$token.txt"
                $child = Start-Process -FilePath $fixture -ArgumentList @('--clipboard-only',$token) `
                    -Verb RunAs -Wait -PassThru
                try { $captureResult = $child.ExitCode } finally { $child.Dispose() }
                Write-Host "Elevated clipboard fixture exit: $captureResult"
                if (Test-Path -LiteralPath $report -PathType Leaf) {
                    Get-Content -LiteralPath $report | ForEach-Object { Write-Host "CLIPBOARD: $_" }
                    Remove-Item -LiteralPath $report -Force
                } else {
                    Write-Host 'Elevated fixture did not create its diagnostic report.'
                    if (!$captureResult) { $captureResult = 1 }
                }
            } catch {
                Write-Host 'Clipboard elevation or diagnostic collection failed.'
                $captureResult = 77
            }
        } else {
            Write-Host 'Private station needs elevation; retry with -AllowClipboardFixtureElevation.'
        }
    }

    & ./tests/control_check.ps1 -VcVars $vcvars
    if ($LASTEXITCODE) { throw 'Native control fixture failed.' }

    $wireCompile = 'cl /nologo /TC /std:c17 /W4 /WX /DYYJSON_READER_DEPTH_LIMIT=32 /DYYJSON_DISABLE_WRITER /DYYJSON_DISABLE_UTILS /Foout\\verify-objects\\ /Feout\jarvis-wire-check.exe tests\jarvis_wire_check.c src\jarvis_wire.c vendor\yyjson\yyjson.c'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $wireCompile)
    if ($LASTEXITCODE) { throw 'Jarvis wire fixture did not compile.' }
    & ./out/jarvis-wire-check.exe
    if ($LASTEXITCODE) { throw 'Jarvis wire fixture failed.' }
    $reviewCompile = 'cl /nologo /TC /std:c17 /W4 /WX /Foout\\verify-objects\\ /Feout\jarvis-review-wire-check.exe tests\jarvis_review_wire_check.c src\jarvis_review_wire.c'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $reviewCompile)
    if ($LASTEXITCODE) { throw 'Jarvis review wire fixture did not compile.' }
    & ./out/jarvis-review-wire-check.exe
    if ($LASTEXITCODE) { throw 'Jarvis review wire fixture failed.' }


    $deliveryCompile = 'cl /nologo /TC /std:c17 /W4 /WX /Foout\\verify-objects\\ /Feout\jarvis-delivery-wire-check.exe tests\jarvis_delivery_check.c src\jarvis_delivery.c'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $deliveryCompile)
    if ($LASTEXITCODE) { throw 'Jarvis delivery wire fixture did not compile.' }
    & ./out/jarvis-delivery-wire-check.exe
    if ($LASTEXITCODE) { throw 'Jarvis delivery wire fixture failed.' }


    $observeCompile = 'cl /nologo /TC /std:c17 /W4 /WX /Foout\\verify-objects\\ /Feout\jarvis-observe-wire-check.exe tests\jarvis_observe_wire_check.c src\jarvis_observe_wire.c'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $observeCompile)
    if ($LASTEXITCODE) { throw 'Jarvis observation wire fixture did not compile.' }
    & ./out/jarvis-observe-wire-check.exe
    if ($LASTEXITCODE) { throw 'Jarvis observation wire fixture failed.' }

    $replayCompile = 'cl /nologo /TC /std:c17 /W4 /WX /DUNICODE /D_UNICODE /Foout\\verify-objects\\ /Feout\replay-check.exe tests\replay_check.c /link user32.lib gdi32.lib bcrypt.lib winsqlite3.lib'
    & cmd.exe /d /c ('call "{0}" && {1}' -f $vcvars, $replayCompile)
    if ($LASTEXITCODE) { throw 'Native replay writer fixture did not compile.' }
    if ($env:MENU_NOOK_SIGN_THUMBPRINT -or (Test-Path -LiteralPath $signConfig)) {
        & ./scripts/sign.ps1 -Path out/replay-check.exe
    }
    if ($ReplayStress) { & ./out/replay-check.exe --stress }
    else { & ./out/replay-check.exe }
    $replayResult = $LASTEXITCODE
    if ($captureResult) { throw 'Native capture fixture failed.' }
    if ($replayResult) { throw 'Native replay writer fixture failed.' }

    . ./scripts/nook-lifecycle.ps1
    $nook = New-NookContext $root
    $enrollment = Get-NookDemoEnrollment $nook
    if (!$enrollment -or !(Get-NookDemoListener $enrollment)) {
        if ($Browser) { throw 'Start the installed tray and dashboard before running -Browser.' }
        Write-Host 'Live endpoint checks skipped because Desktop Lab is stopped or unenrolled.'
        return
    }
    $view = Get-NookDemoView $enrollment
    $url = Get-NookDashboardUrl $view
    if (!$view.runtime -or !$url) { throw 'Expected a running v1 provider with a dashboard URL.' }
    $page = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 3
    if ($page.StatusCode -ne 200 -or !$page.Content.Contains('Desktop capture')) {
        throw 'Dashboard endpoint check failed.'
    }
    # The HTML can respond while a blocked capture pipe starves filesystem reads.
    $style = Invoke-WebRequest -Uri ([uri]::new([uri]$url, '/assets/dashboard.css')) -UseBasicParsing -TimeoutSec 3
    if ($style.StatusCode -ne 200 -or $style.Headers['Content-Type'] -notlike 'text/css*') {
        throw 'Dashboard stylesheet endpoint check failed.'
    }
    Write-Host 'Live provider v1 and dashboard HTTP checks passed.'

    if ($Browser) {
        $node = (Get-Command node -ErrorAction Stop).Source
        $edge = Join-Path $programFiles 'Microsoft\Edge\Application\msedge.exe'
        $profile = Join-Path $root ("out\verify-edge-" + [Guid]::NewGuid().ToString('N'))
        $browserProcess = Start-Process -FilePath $edge -ArgumentList @(
            '--headless=new', '--no-first-run', '--disable-extensions', '--remote-debugging-port=0',
            ('--user-data-dir="{0}"' -f $profile), 'about:blank'
        ) -WindowStyle Hidden -PassThru
        try {
            $portFile = Join-Path $profile 'DevToolsActivePort'
            for ($i = 0; $i -lt 50 -and !(Test-Path -LiteralPath $portFile); $i++) {
                Start-Sleep -Milliseconds 100
            }
            $debugPort = Get-Content -LiteralPath $portFile -TotalCount 1
            & $node tests/liveview_browser_check.mjs $debugPort $url
            if ($LASTEXITCODE) { throw 'Desktop Lab browser checks failed.' }
        } finally {
            if (!$browserProcess.WaitForExit(3000)) { Stop-Process -InputObject $browserProcess }
            $browserProcess.Dispose()
        }
    }
} finally {
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
    }
    Pop-Location
}
