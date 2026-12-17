[CmdletBinding()]
param([string]$Distribution = 'ubuntu26-dev')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$profileDir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (Test-Path -LiteralPath (Join-Path $profileDir 'guest-collection.paused')) { throw 'Finish maintenance in Jarvis first.' }
$config = Get-Content -LiteralPath (Join-Path $profileDir 'profile.json') -Raw | ConvertFrom-Json
$source = @($config.continuous_sources | Where-Object {$_.kind -ceq 'powershell'})
if ($source.Count -ne 1) { throw 'Expected one PowerShell project grant.' }
$cwd = Join-Path $source[0].target.root 'jarvis'
$session = & (Join-Path $PSScriptRoot 'enable-jarvis-powershell-tools.ps1') -PassThru
if ($session -cnotmatch '^[a-f0-9]{32}$') { throw 'PowerShell session unavailable.' }
try {
    Push-Location $cwd
    try {
        if ((Get-Command git).CommandType -ne 'Function') { throw 'Git wrapper not enabled.' }
        & git --version
        if ($LASTEXITCODE -ne 0) { throw 'Git fixture failed.' }
    } finally { Pop-Location }
    Push-Location $env:USERPROFILE
    try { & git --version; if ($LASTEXITCODE -ne 0) { throw 'Outside-scope Git fixture failed.' } }
    finally { Pop-Location }
} finally { Disable-JarvisTools }
$code = @'
import hashlib, json, sqlite3, sys
from pathlib import Path
path, source, session, cwd = sys.argv[1:]
with sqlite3.connect(Path(path).resolve().as_uri() + '?mode=ro', uri=True, timeout=5) as db:
    db.execute('PRAGMA query_only=ON')
    rows = db.execute("""SELECT DISTINCT a.id, p.bytes
        FROM artifact a JOIN part p ON p.scope=a.scope AND p.artifact=a.id AND p.key='fields'
        JOIN receipt r ON r.scope=a.scope AND r.artifact=a.id AND r.state='accepted'
        WHERE a.scope='desktop' AND a.source=? AND a.origin='observed'
        AND json_extract(CAST(p.bytes AS TEXT), '$.session')=?""", (source, session)).fetchall()
fields = [json.loads(row[1]) for row in rows]
starts = [f for f in fields if f.get('operation') == 'start']
ends = [f for f in fields if f.get('operation') == 'result']
if not (len(fields) == 2 and len(starts) == len(ends) == 1 and
        starts[0]['run'] == ends[0]['run'] and
        all(f['tool'] == 'git' and f['shell'] == 'powershell' and f['binding'] == source
            and f['cwd'] == hashlib.sha256(cwd.encode()).hexdigest() for f in fields) and
        ends[0]['exit_code'] == 0 and ends[0]['outcome'] == 'success'):
    raise SystemExit('PowerShell accepted originals, scope or receipts not confirmed.')
print('PASS: ordinary nested PowerShell Git invocation retained; outside-scope invocation excluded.')
'@
$py = Get-Command py.exe -ErrorAction SilentlyContinue
$pyArgs = @('-3','-B','-')
if (!$py) { $py = Get-Command python.exe -ErrorAction Stop; $pyArgs = @('-B','-') }
$code | & $py.Source @pyArgs (Join-Path $profileDir 'journal.sqlite3') $source[0].id $session $cwd
if ($LASTEXITCODE -ne 0) { throw 'Installed PowerShell qualification failed.' }
& (Join-Path $PSScriptRoot 'enable-jarvis-shell-tools.ps1') -Distribution $Distribution -QualificationRoot '/home/home/p/g/n'
Write-Host 'SHELL COLLECTION QUALIFIED' -ForegroundColor Green
