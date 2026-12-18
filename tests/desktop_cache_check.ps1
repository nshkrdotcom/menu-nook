[CmdletBinding()]
param([string]$FixtureRoot)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
. "$repo\scripts\paired-release.ps1"
if (!$FixtureRoot) { $FixtureRoot = Join-Path $repo ('out\cache-test-' + [guid]::NewGuid().ToString('N')) }
if (Test-Path -LiteralPath $FixtureRoot) { throw 'Cache test requires a new synthetic fixture directory.' }
[void](New-Item -ItemType Directory -Path $FixtureRoot)
$fresh = Join-Path $FixtureRoot 'out\stage-0123456789ab'
$cache = Join-Path $FixtureRoot 'out\cache-desktop-host'
$desktop = Join-Path $fresh 'examples\desktop'
$cachedDesktop = Join-Path $cache 'examples\desktop'
function Put-Fixture([string]$Path, [string]$Content) {
    [void](New-Item -ItemType Directory -Path (Split-Path $Path) -Force)
    [IO.File]::WriteAllText($Path,$Content)
}
function Expect-Rejected([scriptblock]$Action,[string]$Message) {
    try { $null = & $Action } catch {
        if ($_.Exception.Message -like $Message) { return }
        throw
    }
    throw "Expected cache rejection: $Message"
}
$source = Join-Path $desktop 'lib\sample.ex'
$target = Join-Path $cachedDesktop 'lib\sample.ex'
Put-Fixture $source 'first'
Put-Fixture (Join-Path $fresh 'sdk\provider\mix.exs') 'provider'
$null = Sync-NookBuildStage $FixtureRoot $desktop $cache
# Exactly the kind of ExUnit fixture reported by QA24, plus retained build trees.
$generated = @('tmp\NookDesktop.JarvisProfileSettingsTest\test-purpose\purposes.json',
    '_build\test\lib\test.marker','_build\prod\lib\prod.marker','deps\fixture\dep.marker')
foreach ($name in $generated) { Put-Fixture (Join-Path $cachedDesktop $name) $name }
(Get-Item -LiteralPath $target).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-2)
$before = (Get-Item -LiteralPath $target).LastWriteTimeUtc
$null = Sync-NookBuildStage $FixtureRoot $desktop $cache
Assert-NookBuildStage $fresh $cache
if ((Get-Item -LiteralPath $target).LastWriteTimeUtc -ne $before) { throw 'Unchanged source was rewritten.' }
foreach ($name in $generated) {
    if ([IO.File]::ReadAllText((Join-Path $cachedDesktop $name)) -cne $name) { throw 'Generated cache contents changed.' }
}
# Source modifications still require an exact refresh; tmp under lib is source.
Put-Fixture $source 'second'
Expect-Rejected { Assert-NookBuildStage $fresh $cache } 'Cached stage source mismatch:*'
$stale = Join-Path $cache 'sdk\provider\lib\nook\jarvis_socket.ex'
$staleJarvis = Join-Path $cachedDesktop 'vendor\jarvis\core\jarvis_core\lib\jarvis\world.ex'
Put-Fixture $stale 'deleted provider module'
Put-Fixture $staleJarvis 'deleted Jarvis module'
$unknown = Join-Path $cache 'unexpected.txt'
Put-Fixture $unknown 'outside staged projects'
Expect-Rejected { Sync-NookBuildStage $FixtureRoot $desktop $cache } 'Unexpected file outside staged project roots:*'
if ([IO.File]::ReadAllText($target) -cne 'first' -or !(Test-Path -LiteralPath $stale)) { throw 'Cache changed before inventory guard passed.' }
[IO.File]::Delete($unknown) # Only this test's synthetic unexpected file.
$null = Sync-NookBuildStage $FixtureRoot $desktop $cache
Assert-NookBuildStage $fresh $cache
if ((Test-Path -LiteralPath $stale) -or (Test-Path -LiteralPath $staleJarvis)) { throw 'Deleted sources survived synchronization.' }
if ([IO.File]::ReadAllText($target) -cne 'second') { throw 'Changed source was not refreshed.' }
foreach ($name in $generated) {
    if ([IO.File]::ReadAllText((Join-Path $cachedDesktop $name)) -cne $name) { throw 'Generated cache contents changed during refresh.' }
}
# Never allow generated directories as inputs in a supposedly source-only stage.
Put-Fixture (Join-Path $desktop 'tmp\bad.json') 'unexpected fresh fixture'
Expect-Rejected { Sync-NookBuildStage $FixtureRoot $desktop $cache } 'Unexpected generated path in fresh stage:*'
# A real null backup argument is required on Windows PowerShell 5.1.
$pointer = Join-Path $FixtureRoot 'release-pointer.txt'
$pending = "$pointer.pending"
[IO.File]::WriteAllText($pointer,'old')
[IO.File]::WriteAllText($pending,'new')
[IO.File]::Replace($pending,$pointer,[NullString]::Value)
if ([IO.File]::ReadAllText($pointer) -cne 'new' -or (Test-Path -LiteralPath $pending)) { throw 'No-backup pointer replacement failed.' }
Write-Host 'PASS cache: ExUnit scratch, unchanged timestamps, retained build/dependency trees, source deletion, out-of-scope file rejection and no-backup pointer replacement'
