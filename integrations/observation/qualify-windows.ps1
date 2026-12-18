# Windows PowerShell 5.1, fixture-only Windows sensor qualification.
# An existing Sysmon installation is never reconfigured. If absent, the explicit
# -TemporarySysmon switch permits a Microsoft-signed, fixture-only installation.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Cache, [switch]$TemporarySysmon)
$ErrorActionPreference = 'Stop'
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (!([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Windows sensor qualification requires an elevated PowerShell process.'
}
$Cache = [IO.Path]::GetFullPath($Cache)
$utf8 = [Text.UTF8Encoding]::new($false,$true)
$token = [guid]::NewGuid().ToString('N')
# Only this uniquely named child directory is removed in finally. Downloads
# themselves remain in the explicit owner cache for reuse on subsequent tests.
$fixtureDir = Join-Path $env:LOCALAPPDATA ('Menu Nook\Qualification-' + $token)
if (Test-Path -LiteralPath $fixtureDir) { throw 'Fixture directory collision.' }
[void](New-Item -ItemType Directory -Path $fixtureDir)
$exe = Join-Path $fixtureDir ('jarvis-fixture-' + $token + '.exe')
$channel = 'Microsoft-Windows-Sysmon/Operational'
$owned = $false
$sysmon = $null
$sub = 'jarvis-fixture-' + $token
$registered = $false
function Read-EventFields($Event) {
    $doc = [xml]$Event.ToXml()
    $fields = @{}
    foreach ($node in @($doc.Event.EventData.Data)) { $fields[[string]$node.Name] = [string]$node.'#text' }
    $fields
}
function Read-ExactEvents([string]$Log, [string]$Name, [string]$Value, [int[]]$EventIds) {
    if ($Value -match "['<>]" -or $Name -notmatch '^[A-Za-z]+$') { throw 'Invalid synthetic XPath.' }
    $filter = (($EventIds | ForEach-Object {"EventID=$_"}) -join ' or ')
    $query = "*[System[($filter)]] and *[EventData[Data[@Name='$Name']='$Value']]"
    # Never query or print arbitrary events. The exact unique fixture path is
    # selected by the Event Log service before rendering.
    @(Get-WinEvent -LogName $Log -FilterXPath $query -ErrorAction SilentlyContinue)
}
function Invoke-Sysmon([string[]]$Arguments, [string]$Label) {
    $out = Join-Path $fixtureDir ($Label + '.out')
    $err = Join-Path $fixtureDir ($Label + '.err')
    $signature = Get-AuthenticodeSignature -LiteralPath $sysmon
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') { throw 'Sysmon signature verification failed.' }
    $p = Start-Process -FilePath $sysmon -ArgumentList $Arguments -NoNewWindow -PassThru -Wait -RedirectStandardOutput $out -RedirectStandardError $err
    try { if ($p.ExitCode -ne 0) { throw "Sysmon $Label failed (exit $($p.ExitCode))." } } finally { $p.Dispose() }
    $out
}
try {
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\cmd.exe') -Destination $exe
    $existing = @(Get-Service -Name 'Sysmon*' -ErrorAction SilentlyContinue)
    $drivers = @(Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name LIKE 'Sysmon%'" -ErrorAction Stop)
    $feature = Get-WindowsOptionalFeature -Online -FeatureName Sysmon -ErrorAction SilentlyContinue
    $installed = $existing.Count -gt 0 -or $drivers.Count -gt 0 -or ($feature -and [string]$feature.State -in @('Enabled','EnablePending','DisablePending'))
    if (!$installed) {
        if (!$TemporarySysmon) { throw 'Sysmon absent. No service installed because -TemporarySysmon was not selected.' }
        # Official distribution, no remote scripts. Check Authenticode before use.
        $zip = Join-Path $Cache 'Sysmon.zip'
        if (!(Test-Path -LiteralPath $zip -PathType Leaf)) {
            Invoke-WebRequest -UseBasicParsing -Uri 'https://download.sysinternals.com/files/Sysmon.zip' -OutFile $zip
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            # Sysinternals archives have used different filename casing. Select
            # only a root-level x64 binary, and refuse ambiguous packages.
            $entries = @($archive.Entries | Where-Object { $_.FullName -ieq 'Sysmon64.exe' })
            if ($entries.Count -ne 1) {
                Write-Host "CHECK Sysmon ZIP: $($archive.Entries.Count) entries; x64 matches=$($entries.Count)"
                throw 'Expected one root-level Sysmon64.exe (case-insensitive). No installation performed.'
            }
            $entry = $entries[0]
            if ($entry.Length -le 0 -or $entry.Length -gt 30MB) { throw 'Unexpected Sysmon executable size.' }
            Write-Host "CHECK Sysmon x64 package entry: $($entry.FullName), $($entry.Length) bytes"
            $sysmon = Join-Path $fixtureDir 'Sysmon64.exe'
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$sysmon,$false)
        } finally { $archive.Dispose() }
        # Parse the binary's actual schema and deny every configurable event
        # except ProcessCreate/Terminate for the one fixture image. No broad
        # default Sysmon profile is installed.
        $schemaFile = Invoke-Sysmon @('-accepteula','-s') 'schema'
        $raw = Get-Content -LiteralPath $schemaFile -Raw
        $start = $raw.IndexOf('<manifest')
        $end = $raw.LastIndexOf('</manifest>')
        if ($start -lt 0 -or $end -le $start) { throw 'Cannot read Sysmon schema; no installation performed.' }
        $schema = [xml]$raw.Substring($start,$end + 11 - $start)
        $version = [string]$schema.manifest.schemaversion
        $rules = @($schema.manifest.events.event | ForEach-Object {[string]$_.rulename} | Where-Object {$_} | Sort-Object -Unique)
        if ($version -notmatch '^\d+\.\d+$' -or 'ProcessCreate' -cnotin $rules -or 'ProcessTerminate' -cnotin $rules -or $rules.Count -lt 10) { throw 'Unrecognized Sysmon filtering schema.' }
        $image = [Security.SecurityElement]::Escape($exe)
        $xml = '<Sysmon schemaversion="' + $version + '"><EventFiltering>'
        foreach ($rule in $rules) {
            if ($rule -notmatch '^[A-Za-z][A-Za-z0-9]+$') { throw 'Unexpected Sysmon rule name.' }
            $xml += '<' + $rule + ' onmatch="include">'
            if ($rule -cin @('ProcessCreate','ProcessTerminate')) { $xml += '<Image condition="is">' + $image + '</Image>' }
            $xml += '</' + $rule + '>'
        }
        $xml += '</EventFiltering></Sysmon>'
        $config = Join-Path $fixtureDir 'fixture.xml'
        [IO.File]::WriteAllText($config,$xml,$utf8)
        # Set ownership before installation so a partial install is also cleaned
        # up. We checked both services and drivers before touching the system.
        $owned = $true
        [void](Invoke-Sysmon @('-accepteula','-i',('"' + $config + '"')) 'install')
        Write-Host 'Temporary fixture-only Sysmon installed.'
    } else {
        Write-Host 'Existing Sysmon facility detected; using its current configuration unchanged.'
    }
    $log = Get-WinEvent -ListLog $channel -ErrorAction Stop
    if (!$log.IsEnabled) { throw 'Existing Sysmon event channel disabled; left unchanged.' }
    # Also qualify WMI's real stop status without modifying global audit policy.
    # No event handler or permanent subscription is installed.
    $name = [IO.Path]::GetFileName($exe)
    try {
        Register-WmiEvent -Query "SELECT * FROM Win32_ProcessStopTrace WHERE ProcessName='$name'" -SourceIdentifier $sub -ErrorAction Stop | Out-Null
        $registered = $true
    } catch { Write-Host 'BLOCKED WMI stop trace subscription unavailable.' }
    $p = Start-Process -FilePath $exe -ArgumentList @('/d','/c','exit','/b','37') -WorkingDirectory $fixtureDir -PassThru -Wait -WindowStyle Hidden
    try { $pidFixture = $p.Id; if ($p.ExitCode -ne 37) { throw 'Native fixture did not return 37.' } } finally { $p.Dispose() }
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    $events = @()
    do {
        $events = @(Read-ExactEvents $channel 'Image' $exe @(1,5))
        if (@($events | Where-Object {$_.Id -eq 1}).Count -and @($events | Where-Object {$_.Id -eq 5}).Count) { break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $deadline)
    $starts = @($events | Where-Object {$_.Id -eq 1})
    $ends = @($events | Where-Object {$_.Id -eq 5})
    if ($starts.Count -ne 1 -or $ends.Count -ne 1) { throw 'Sysmon did not provide exactly one start and one end for the fixture.' }
    $a = Read-EventFields $starts[0]
    $b = Read-EventFields $ends[0]
    if (!$a.ProcessGuid -or $a.ProcessGuid -cne $b.ProcessGuid -or [int]$a.ProcessId -ne $pidFixture -or
        $a.CurrentDirectory.TrimEnd('\') -ine $fixtureDir.TrimEnd('\') -or !$a.ParentProcessGuid -or
        $a.CommandLine -notmatch 'exit\s+/b\s+37') { throw 'Sysmon identity, CWD, parent or command metadata mismatch.' }
    Write-Host 'PASS Sysmon: executable, CWD, parent, command marker, shared process GUID.' -ForegroundColor Green
    $audit = @(Read-ExactEvents 'Security' 'ProcessName' $exe @(4689))
    $auditMatch = $false
    foreach ($entry in $audit) {
        $f = Read-EventFields $entry
        if ($f.ProcessId -match '^0x[0-9a-f]+$' -and [Convert]::ToUInt64($f.ProcessId.Substring(2),16) -eq $pidFixture -and
            $f.Status -match '^0x[0-9a-f]+$' -and [Convert]::ToUInt64($f.Status.Substring(2),16) -eq 37) { $auditMatch = $true }
    }
    if ($auditMatch) { Write-Host 'PASS Security 4689: exit status 37.' -ForegroundColor Green }
    else { Write-Host 'BLOCKED Security 4689: no matching exit-status event under existing audit policy. Policy unchanged.' }
    $wmiMatch = $false
    if ($registered) {
        $event = Wait-Event -SourceIdentifier $sub -Timeout 15
        if ($event) {
            $f = $event.SourceEventArgs.NewEvent
            if ([uint32]$f.ProcessID -eq $pidFixture -and [uint32]$f.ExitStatus -eq 37) { $wmiMatch = $true }
        }
    }
    if ($wmiMatch) { Write-Host 'PASS WMI stop trace: exit status 37.' -ForegroundColor Green }
    else { Write-Host 'BLOCKED WMI stop trace: matching exit status unavailable.' }
    # Real Event Log receiver check: forward only this unique fixture's two
    # synthetic records through the exact pinned upstream OTel distribution.
    $py = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $pyArgs = @('-3','-I','-B')
    if (!$py) { $py = Get-Command python.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1; $pyArgs = @('-I','-B') }
    & $py.Source @pyArgs (Join-Path $PSScriptRoot 'qualification.py') $Cache --windows-image $exe --event-ids "$($starts[0].RecordId),$($ends[0].RecordId)"
    if ($LASTEXITCODE -ne 0) { throw 'Windows Event Log to OTLP qualification failed.' }
    if (!$auditMatch) { throw 'Selected persistent Windows exit-status source is not yet qualified. WMI result is supplemental only.' }
} finally {
    if ($registered) {
        Unregister-Event -SourceIdentifier $sub -ErrorAction SilentlyContinue
        Remove-Event -SourceIdentifier $sub -ErrorAction SilentlyContinue
    }
    if ($owned) {
        # Never uninstall an already-existing sensor. Only uninstall this test's
        # verified binary; never clear the Windows Event Log.
        [void](Invoke-Sysmon @('-u') 'uninstall')
        if (@(Get-Service -Name 'Sysmon*' -ErrorAction SilentlyContinue).Count) { throw 'Temporary Sysmon service cleanup did not verify.' }
        Write-Host 'Temporary Sysmon removed. Synthetic Windows Event Log records remain.'
    }
    if (Test-Path -LiteralPath $fixtureDir) { Remove-Item -LiteralPath $fixtureDir -Recurse -Force }
}
