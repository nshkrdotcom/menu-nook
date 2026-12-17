# Explicit per-shell activation or resolution for an opted-in interactive startup hook.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$')][string]$Distribution,
      [string]$QualificationRoot, [switch]$StartupPaths)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext $root
Assert-NookActivation $nook
if (!$StartupPaths -and !(Get-NookDemoView (Get-NookDemoEnrollment $nook))) {
    throw 'Start the installed Jarvis provider before activation.'
}
$publisher = Join-Path $nook.Release 'bin\jarvis-publisher.exe'
if (!(Test-Path -LiteralPath $publisher -PathType Leaf)) { throw 'Installed publisher unavailable.' }
& (Join-Path $PSScriptRoot 'sign.ps1') -Path $publisher -VerifyOnly
$profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (!$StartupPaths -and (Test-Path -LiteralPath (Join-Path $profile 'guest-collection.paused'))) {
    throw 'Choose Finish maintenance in Jarvis before enabling shell tools.'
}
$config = Get-Content -LiteralPath (Join-Path $profile 'profile.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$scopes = @($config.continuous_sources | Where-Object {
    $_.kind -ceq 'bash' -and $_.target.environment -ceq 'wsl' -and $_.target.distribution -ceq $Distribution
})
if (!$scopes.Count) { throw 'No existing Bash grants in this distribution. No change made.' }
function Convert-GuestPath([string]$Path) {
    $v = & wsl.exe -d $Distribution --exec wslpath -a $Path
    if ($LASTEXITCODE -ne 0 -or @($v).Count -ne 1 -or $v -cnotmatch '^/') { throw 'WSL path mapping failed.' }
    ([string]$v).Trim()
}
function Quote-Bash([string]$Text) {
    # Single-quote shell literals, including any embedded apostrophe.
    "'" + $Text.Replace("'", "'" + '"' + "'" + '"' + "'") + "'"
}
$linuxProfile = Convert-GuestPath $profile
$linuxPublisher = Convert-GuestPath $publisher
if ($StartupPaths) {
    if ($QualificationRoot) { throw 'Startup resolution cannot run qualification.' }
    $linuxProfile
    $profile
    $linuxPublisher
    return
}
$linuxAdapter = Convert-GuestPath (Join-Path $root 'integrations\bash\jarvis-tools.bash')
if ($QualificationRoot) {
    $selected = @($scopes | Where-Object { $_.target.root -ceq $QualificationRoot })
    if ($selected.Count -ne 1 -or $selected[0].id -cnotmatch '^[a-f0-9]{32}$') {
        throw 'Qualification requires one exact already-enrolled Bash root.'
    }
    $fixture = Convert-GuestPath (Join-Path $root 'integrations\bash\tests\installed.bash')
    $session = & wsl.exe -d $Distribution --exec /bin/bash $fixture `
        $linuxProfile $profile $linuxPublisher $QualificationRoot
    if ($LASTEXITCODE -ne 0 -or @($session).Count -ne 1 -or $session -cnotmatch '^[a-f0-9]{32}$') {
        throw 'Synthetic ordinary Git invocation failed.'
    }
    $code = @'
import json, sqlite3, sys
from pathlib import Path
path, source, session = sys.argv[1:]
with sqlite3.connect(Path(path).resolve().as_uri() + '?mode=ro', uri=True, timeout=5) as db:
    db.execute('PRAGMA query_only=ON')
    rows = db.execute('''SELECT DISTINCT a.id, p.bytes
        FROM artifact a JOIN part p ON p.scope=a.scope AND p.artifact=a.id AND p.key='fields'
        JOIN receipt r ON r.scope=a.scope AND r.artifact=a.id AND r.state='accepted'
        WHERE a.scope='desktop' AND a.source=? AND a.origin='observed'
        AND json_extract(CAST(p.bytes AS TEXT), '$.session')=?''', (source, session)).fetchall()
fields = [json.loads(row[1]) for row in rows]
starts = [f for f in fields if f.get('operation') == 'start']
ends = [f for f in fields if f.get('operation') == 'result']
if not (len(fields) == 2 and len(starts) == len(ends) == 1 and
        starts[0]['run'] == ends[0]['run'] and
        all(f['tool'] == 'git' and f['shell'] == 'bash' and f['binding'] == source for f in fields) and
        ends[0]['exit_code'] == 0 and ends[0]['outcome'] == 'success'):
    raise SystemExit('Synthetic shell originals or receipts not confirmed.')
print('PASS: ordinary git invocation produced exactly two accepted originals.')
'@
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    $pyArgs = @('-3','-B','-')
    if (!$py) { $py = Get-Command python.exe -ErrorAction SilentlyContinue; $pyArgs = @('-B','-') }
    if (!$py) { throw 'Windows Python is required for the read-only Journal check.' }
    $code | & $py.Source @pyArgs (Join-Path $profile 'journal.sqlite3') $selected[0].id $session
    if ($LASTEXITCODE -ne 0) { throw 'Installed shell qualification failed.' }
}
$activation = 'source ' + (Quote-Bash $linuxAdapter) + ' && jarvis_tools_enable ' +
    (Quote-Bash $linuxProfile) + ' ' + (Quote-Bash $profile) + ' ' + (Quote-Bash $linuxPublisher)
Write-Host "`n=== BASH ACTIVATION (run in your Ubuntu shell) ===" -ForegroundColor Green
Write-Host $activation
Write-Host 'Existing Bash grants only. Tool class, run ID, scope and exit status; no command arguments or output.'
Write-Host 'Disable in that shell: jarvis_tools_disable. No shell startup files changed.'
