[CmdletBinding()]
param([string]$Distribution='ubuntu26-dev')
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$dir=Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
if (Test-Path -LiteralPath (Join-Path $dir 'guest-collection.paused')) { throw 'Finish maintenance in Jarvis first.' }
$doc=Get-Content -LiteralPath (Join-Path $dir 'profile.json') -Raw | ConvertFrom-Json
$win=@($doc.continuous_sources | Where-Object {$_.kind -ceq 'windows-processes'})
$linux=@($doc.continuous_sources | Where-Object {$_.kind -ceq 'ubuntu-processes' -and $_.target.distribution -ceq $Distribution})
if ($win.Count -ne 1 -or !$linux.Count) { throw 'Native process sources missing.' }
if ((Get-ScheduledTask -TaskName 'MenuNookNativeTelemetry').State -ne 'Running') { throw 'Owned telemetry task is not running.' }
$deadline=[DateTime]::UtcNow.AddSeconds(40)
do {
    & wsl.exe -d $Distribution --exec /usr/bin/pgrep -x tetragon | Out-Null
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep -Seconds 1
} while ([DateTime]::UtcNow -lt $deadline)
if ($LASTEXITCODE -ne 0) { throw 'Owned Tetragon sensor not running.' }
$name='jarvis-fixture-'+[guid]::NewGuid().ToString('N')
$fixture=Join-Path $env:LOCALAPPDATA ('Menu Nook\'+$name+'.exe')
if (Test-Path -LiteralPath $fixture) { throw 'Fixture collision.' }
$pyFile=Join-Path $root 'integrations\observation\verify_native.py'
$guestFile=& wsl.exe -d $Distribution --exec wslpath -a $pyFile
if ($LASTEXITCODE -ne 0) { throw 'Cannot map guest fixture launcher.' }
try {
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\cmd.exe') -Destination $fixture
    $p=Start-Process -FilePath $fixture -ArgumentList @('/d','/c','exit','/b','37') -WorkingDirectory $win[0].target.project_root -PassThru -Wait -WindowStyle Hidden
    try { if ($p.ExitCode -ne 37) { throw 'Windows fixture exit mismatch.' } } finally { $p.Dispose() }
    & wsl.exe -d $Distribution --exec /usr/bin/python3 -I -B $guestFile guest $linux[0].target.root $name
    if ($LASTEXITCODE -ne 0) { throw 'WSL fixture failed.' }
    $py=Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $a=@($pyFile,'check',(Join-Path $dir 'journal.sqlite3'),$win[0].id,$linux[0].id,($name+'.exe'),$name)
    if ($py) { & $py.Source -3 -I -B @a } else { & python.exe -I -B @a }
    if ($LASTEXITCODE -ne 0) { throw 'Installed native process evidence gate failed.' }
    Write-Host 'NATIVE PROCESS JOURNAL VERIFIED' -ForegroundColor Green
} finally { Remove-Item -LiteralPath $fixture -Force -ErrorAction SilentlyContinue }
