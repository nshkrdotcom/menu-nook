[CmdletBinding()]
param([switch]$Generic, [switch]$Test, [switch]$Dialyzer,
    [string]$CacheDirectory, [string]$ReuseNativeFrom)
$ErrorActionPreference = 'Stop'
if ($ReuseNativeFrom -and ($Test -or $Generic)) { throw 'Native reuse applies to signed paired releases.' }
if ($Dialyzer -and ($Generic -or !$Test)) { throw 'Use -Dialyzer with the paired -Test build.' }
$root = Split-Path $PSScriptRoot
. "$PSScriptRoot\paired-release.ps1"
$runtime = Join-Path $root 'out\dev-runtime'
$saved = @{}
foreach ($key in 'Path','MIX_ENV','MIX_HOME','MIX_TARGET','ERL_LIBS','NOOK_TEST_HELPER') {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
}
try {
    if (Test-Path -LiteralPath "$runtime\elixir\bin\mix.bat") {
        $env:Path = "$runtime\otp\bin;$runtime\elixir\bin;$env:Path"
        $env:MIX_HOME = "$runtime\mix"
    }
    $env:MIX_TARGET = if ($Generic) { 'generic' } else { 'host' }
    $env:MIX_ENV = if ($Test) { 'test' } else { 'prod' }
    if ($Test -and !$Generic) {
        $previous = Get-NookReusableNative $root
        $nativeProof = Join-Path $root 'out\native-qualified.txt'
        if ($previous) {
            $env:NOOK_TEST_HELPER = Join-Path $previous 'menu-nook.exe'
            $nativeHash = (Get-FileHash -LiteralPath $env:NOOK_TEST_HELPER).Hash
            if (!(Test-Path -LiteralPath $nativeProof) -or [IO.File]::ReadAllText($nativeProof) -cne $nativeHash) {
                & (Join-Path $root 'tests\jarvis_focus_check.ps1')
                [IO.File]::WriteAllText($nativeProof,$nativeHash)
            } else { Write-Host 'Using previously qualified unchanged signed native helper.' }
        } else {
            & (Join-Path $root 'tests\jarvis_focus_check.ps1')
            $env:NOOK_TEST_HELPER = Join-Path $root 'out\menu-nook.exe'
            & (Join-Path $root 'build.ps1')
            [IO.File]::WriteAllText($nativeProof,(Get-FileHash -LiteralPath $env:NOOK_TEST_HELPER).Hash)
        }
    }
    if ($Test -or $Generic) {
        $path = & "$PSScriptRoot\stage-desktop.ps1" -Generic:$Generic
        $output = Join-Path $root 'out'
    } else {
        $stage = New-NookReleaseStage $root (Join-Path (Split-Path $root) 'jarvis')
        $path = $stage.Desktop
        $output = $stage.Output
    }
    $fresh = $path
    if (!$CacheDirectory) {
        $pointer = Join-Path $root ('out\desktop-cache-' + $env:MIX_TARGET + '.txt')
        if (Test-Path -LiteralPath $pointer -PathType Leaf) {
            $CacheDirectory = Join-Path (Join-Path $root 'out') ([IO.File]::ReadAllText($pointer).Trim())
        }
    }
    if (!$CacheDirectory) {
        $CacheDirectory = Join-Path $root ('out\cache-desktop-' + $env:MIX_TARGET)
    }
    if ($CacheDirectory) { $path = Sync-NookBuildStage $root $fresh $CacheDirectory }
    Write-Host "Desktop stage $path"
    Push-Location $path
    try {
        & mix deps.get --check-locked
        if ($LASTEXITCODE) { throw 'Locked dependency resolution failed.' }
        if ($Test) {
            & mix test --warnings-as-errors
            if ($LASTEXITCODE) { throw 'Desktop tests failed.' }
            if (!$Generic) {
                & mix test test/jarvis_profile_creation_test.exs --only live --no-compile --warnings-as-errors
            }
        } else {
            & mix compile --warnings-as-errors
            if ($LASTEXITCODE) { throw 'Desktop production compilation failed.' }
            & mix release --no-compile --overwrite --path (Join-Path $output 'desktop-provider')
        }
        if ($LASTEXITCODE) { throw 'Desktop build or tests failed.' }
        if (!$Test -and !$Generic) {
            if ($CacheDirectory) { Assert-NookBuildStage (Split-Path (Split-Path $fresh)) $CacheDirectory }
            if (!$ReuseNativeFrom) { $ReuseNativeFrom = Get-NookReusableNative $root }
            Publish-NookRelease $stage $ReuseNativeFrom
        }
        if ($Dialyzer) {
            $env:ERL_LIBS = Join-Path (Split-Path (Split-Path (Get-Command mix).Source)) 'lib'
            $elixir = Get-ChildItem "$env:ERL_LIBS\*\ebin" -Directory | Select-Object -ExpandProperty FullName
            $lib = Join-Path $path '_build\test\lib'
            $apps = 'jarvis','nook_desktop','nook_provider'
            $targets = $apps | ForEach-Object { Join-Path $lib "$_\ebin" }
            $deps = Get-ChildItem $lib -Directory | Where-Object { $_.Name -notin $apps } |
                ForEach-Object { Join-Path $_.FullName 'ebin' } | Where-Object { Test-Path -LiteralPath $_ }
            $plt = Join-Path $path '_build\paired.plt'
            # Optional dependency calls may be unresolved while building the table.
            # Run the three applications with Dialyzer's default warnings.
            $stamp = "$plt.inputs"
            $versions = (& elixir --version) -join "`n"
            if ($LASTEXITCODE) { throw 'Cannot resolve Dialyzer toolchain version.' }
            $inputs = @($versions, (Get-FileHash -LiteralPath (Join-Path $path 'mix.lock')).Hash)
            foreach ($ebin in @($elixir) + @($deps)) { $inputs += Get-NookTreeDigest $ebin }
            $fingerprint = $inputs -join "`n"
            if (!(Test-Path -LiteralPath $plt) -or !(Test-Path -LiteralPath $stamp) -or [IO.File]::ReadAllText($stamp) -cne $fingerprint) {
                & dialyzer --build_plt --output_plt $plt -Wno_unknown --apps erts kernel stdlib crypto compiler public_key ssl inets tools syntax_tools runtime_tools asn1 mnesia sasl parsetools $elixir $deps
                if ($LASTEXITCODE) { throw 'Dialyzer dependency table failed.' }
                [IO.File]::WriteAllText($stamp,$fingerprint)
            } else { Write-Host 'Reusing unchanged Dialyzer dependency table.' }
            & dialyzer --no_check_plt --plt $plt $targets
            if ($LASTEXITCODE) { throw 'Paired Dialyzer analysis failed.' }
        }
    } finally { Pop-Location }
} finally {
    foreach ($key in $saved.Keys) {
        [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process')
    }
}
