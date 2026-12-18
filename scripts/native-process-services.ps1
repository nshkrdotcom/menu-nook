# Production native sensors. Windows PowerShell 5.1, same elevated owner account.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][ValidateSet('Stage','Enable','Remove')][string]$Action,
    [string]$Selection,
    [string]$Distribution = 'ubuntu26-dev',
    [string]$Cache = (Join-Path $env:USERPROFILE 'Downloads\jarvis-upstream-cache'),
    [switch]$EnableAccountProcessAudit,
    [switch]$DiscardNativeState,
    [string]$LogPath)
$ErrorActionPreference = 'Stop'
if ($LogPath) { Start-Transcript -Path $LogPath -Force | Out-Null }
try {
$repo = Split-Path $PSScriptRoot
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
. (Join-Path $PSScriptRoot 'native-process-selection.ps1')
. (Join-Path $PSScriptRoot 'native-process-credentials.ps1')
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (!([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Use an elevated Windows PowerShell session of the recorder owner.' }
if ($Distribution -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw 'Invalid WSL distribution.' }
$base = Join-Path $env:ProgramData 'MenuNookNativeProcesses'
$profile = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
$spool = "$profile.native-process-spool"
$task = 'MenuNookNativeTelemetry'
$statePath = Join-Path $base 'ownership.json'
$planPath = Join-Path $base 'plan.json'
$collector = Join-Path $base 'otelcol-contrib.exe'
$configPath = Join-Path $base 'collector.json'
$sysmon = Join-Path $base 'Sysmon64.exe'
$channel = 'Microsoft-Windows-Sysmon/Operational'
$utf8 = [Text.UTF8Encoding]::new($false,$true)
$subcategory = '/subcategory:{0CCE922C-69AE-11D9-BED3-505054503030}'
. (Join-Path $repo 'integrations\observation\upstream.ps1')
$guest = Join-Path $repo 'integrations\observation\native-guest.sh'
function Write-Json([string]$Path,$Value) {
    [IO.File]::WriteAllText($Path,($Value | ConvertTo-Json -Depth 20 -Compress),$utf8)
}
function Assert-Ordinary([string]$Path) {
    for ($p = $Path; $p; $p = Split-Path $p -Parent) {
        if (Test-Path -LiteralPath $p) {
            if ((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked native service path refused.' }
        }
        if ($p -eq [IO.Path]::GetPathRoot($p)) { break }
    }
}
function New-PrivateDirectory([string]$Path,[string[]]$Sids,[string]$Owner) {
    Assert-Ordinary $Path
    if (Test-Path -LiteralPath $Path) { throw 'Native service state already exists; explicit removal required.' }
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new($Owner))
    $acl.SetAccessRuleProtection($true,$false)
    foreach ($sid in $Sids) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
    }
    [void][IO.Directory]::CreateDirectory($Path,$acl)
}
function Assert-Private([string]$Path,[string[]]$Sids) {
    Assert-Ordinary $Path
    $acl = Get-Acl -LiteralPath $Path
    $rules = @($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]))
    if (@($rules | Where-Object { $_.IdentityReference.Value -notin $Sids -or $_.AccessControlType -ne 'Allow' }).Count) { throw 'Unexpected native service permissions.' }
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $Sids) { throw 'Unexpected native service owner.' }
}
function Assert-DiscardTree([string]$Path) {
    Assert-Ordinary $Path
    if (!(Test-Path -LiteralPath $Path)) { return }
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Path)
    while ($stack.Count) {
        foreach ($f in @(Get-ChildItem -LiteralPath ($stack.Pop()) -Force)) {
            if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked native state entry refused.' }
            if ($f.PSIsContainer) { $stack.Push($f.FullName) }
        }
    }
}
function Get-AuditSetting {
    $rows = @(& auditpol.exe /get $subcategory /r)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read process termination auditing.' }
    $row = @($rows | ConvertFrom-Csv | Where-Object { $_.'Subcategory GUID' -ieq '{0CCE922C-69AE-11D9-BED3-505054503030}' })
    if ($row.Count -ne 1 -or $row[0].'Policy Target' -ine 'System') { throw 'Unexpected audit policy; no modification permitted.' }
    switch -CaseSensitive ([string]$row[0].'Inclusion Setting') {
        'No Auditing' { return 0 }
        'Success' { return 1 }
        'Failure' { return 2 }
        'Success and Failure' { return 3 }
        default { throw 'Unrecognized audit policy.' }
    }
}
function Set-AuditSuccess([string]$Value) {
    & auditpol.exe /set $subcategory "/success:$Value" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Process Termination audit update failed.' }
}
function Test-SysmonInstalled {
    $services = @(Get-Service -Name 'Sysmon*' -ErrorAction SilentlyContinue)
    $drivers = @(Get-CimInstance Win32_SystemDriver -Filter "Name LIKE 'Sysmon%'" -ErrorAction Stop)
    $feature = Get-WindowsOptionalFeature -Online -FeatureName Sysmon -ErrorAction SilentlyContinue
    return ($services.Count -gt 0 -or $drivers.Count -gt 0 -or ($feature -and [string]$feature.State -in @('Enabled','EnablePending','DisablePending')))
}
function Invoke-Sysmon([string[]]$Arguments,[string]$Label) {
    $sig = Get-AuthenticodeSignature -LiteralPath $sysmon
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft Corporation') { throw 'Sysmon signature verification failed.' }
    $out = Join-Path $base ($Label + '.out'); $err = Join-Path $base ($Label + '.err')
    $p = Start-Process -FilePath $sysmon -ArgumentList $Arguments -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    try { if ($p.ExitCode -ne 0) { throw "Sysmon $Label failed: exit $($p.ExitCode)" } } finally { $p.Dispose() }
    return $out
}
function Map-Guest([string]$Path) {
    $result = & wsl.exe -d $Distribution --exec wslpath -a $Path
    if ($LASTEXITCODE -ne 0 -or @($result).Count -ne 1 -or $result -cnotmatch '^/mnt/[a-z]/') { throw 'Expected mounted Windows path in selected WSL distribution.' }
    return [string]$result
}
function New-Key {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [BitConverter]::ToString($bytes).Replace('-','').ToLowerInvariant()
}
function Get-OwnedState {
    Assert-Private $base @('S-1-5-18','S-1-5-32-544')
    Assert-Private $statePath @('S-1-5-18','S-1-5-32-544')
    $s = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    if ($s.version -ne 1 -or $s.owner -cne $identity.User.Value -or $s.distribution -cne $Distribution -or $s.profile -cne $profile) { throw 'Native state not owned by this enrollment.' }
    return $s
}
function Stop-Owned($s) {
    $failed = @()
    try {
        if ($s.task) {
            $registered = Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
            if ($registered) {
                if (@($registered.Actions).Count -ne 1 -or $registered.Actions[0].Execute -ine $collector) { throw 'Unexpected telemetry task; left unchanged.' }
                Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $task -Confirm:$false
            }
        }
    } catch { $failed += 'task' }
    try {
        if ($s.guest) {
            $guestPath = Map-Guest $guest
            & wsl.exe -d $Distribution -u root --exec /bin/bash $guestPath remove
            if ($LASTEXITCODE -ne 0) { throw 'Owned WSL sensor removal failed.' }
        }
    } catch { $failed += 'WSL' }
    try {
        if ($s.sysmon -and (Test-SysmonInstalled)) {
            [void](Invoke-Sysmon @('-u') 'uninstall')
            if (Test-SysmonInstalled) { throw 'Owned Sysmon removal did not verify.' }
        }
    } catch { $failed += 'Sysmon' }
    try {
        if ($s.audit_changed) {
            $current = Get-AuditSetting
            if ($current -eq ($s.audit_before -bor 1)) { Set-AuditSuccess 'disable' }
            elseif ($current -ne $s.audit_before) { throw 'Audit policy changed outside Jarvis. Manual reconciliation required; left unchanged.' }
            if ((Get-AuditSetting) -ne $s.audit_before) { throw 'Original audit policy restoration failed.' }
        }
    } catch { $failed += 'audit policy' }
    if ($failed.Count) { throw ('Native cleanup incomplete: ' + ($failed -join ', ') + '. Owned state retained for explicit recovery.') }
    Write-Host 'Owned native sensors stopped. OS event logs were not cleared.'
}
if ($Action -eq 'Remove') {
    if (!$DiscardNativeState) { throw 'Specify -DiscardNativeState to remove the owned native queue, configuration and WSL export spool.' }
    $s = Get-OwnedState
    Stop-Owned $s
    foreach ($dir in @($base,$spool)) { Assert-DiscardTree $dir }
    foreach ($dir in @($base,$spool)) { if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
    Write-Host 'NATIVE PROCESS SERVICES REMOVED' -ForegroundColor Green
    return
}
if (!$EnableAccountProcessAudit) { throw 'Explicit -EnableAccountProcessAudit required: account-wide Sysmon command lines in native logs and system-wide process termination auditing.' }
if ($Action -eq 'Stage') {
    if (!$Selection) { throw 'Fresh process source selection required.' }
    if (Test-SysmonInstalled) { throw 'Existing Sysmon installation is unmanaged. No change permitted.' }
    if (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) { throw 'Existing telemetry task. No change permitted.' }
    $audit = Get-AuditSetting
    if (($audit -band 1) -eq 0 -and (Get-CimInstance Win32_ComputerSystem).PartOfDomain) { throw 'Domain-managed audit policy left unchanged.' }
    if (!(Get-WinEvent -ListLog Security).IsEnabled) { throw 'Security log not enabled.' }
    $guestUid = @(& wsl.exe -d $Distribution --exec id -u)
    if ($LASTEXITCODE -ne 0 -or $guestUid.Count -ne 1 -or $guestUid[0] -cnotmatch '^[1-9][0-9]*$') { throw 'Cannot identify selected WSL owner UID.' }
    $sources = @(Read-NookNativeProcessSelection ([IO.File]::ReadAllText($Selection)) $identity.Name $identity.User.Value $Distribution ([long]$guestUid[0]))
    Write-Host "Native process selection verified: one Windows account and $($sources.Count - 1) WSL roots."

    if ((Test-Path -LiteralPath $base) -or (Test-Path -LiteralPath $spool)) { throw 'Existing native state. Remove explicitly first.' }
    # Root-side preflight checks only. No existing systemd units or config overwritten.
    $guestPath = Map-Guest $guest
    & wsl.exe -d $Distribution -u root --exec /bin/bash $guestPath preflight
    if ($LASTEXITCODE -ne 0) { throw 'WSL native process preflight failed.' }
    New-PrivateDirectory $base @('S-1-5-18','S-1-5-32-544') 'S-1-5-32-544'
    $s = [pscustomobject]@{version=1;owner=$identity.User.Value;distribution=$Distribution;profile=$profile;sysmon=$false;audit_before=$audit;audit_changed=$false;guest=$false;task=$false;enabled=$false}
    Write-Json $statePath $s
    New-PrivateDirectory $spool @('S-1-5-18',$identity.User.Value) $identity.User.Value
    [void](New-Item -ItemType Directory -Path (Join-Path $base 'queue'))
    Copy-NookUpstreamExecutable 'otel-windows' $Cache $collector 'otelcol-contrib.exe'
    [void](Get-NookUpstreamAsset 'tetragon-linux' $Cache)
    [void](Get-NookUpstreamAsset 'watchexec-linux' $Cache)
    $zip = Join-Path $Cache 'Sysmon.zip'
    if (!(Test-Path -LiteralPath $zip -PathType Leaf)) {
        $previousProgress = $ProgressPreference
        try {
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -UseBasicParsing -Uri 'https://download.sysinternals.com/files/Sysmon.zip' -OutFile $zip
        } finally { $ProgressPreference = $previousProgress }
    }
    Assert-Ordinary $zip
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $entries = @($z.Entries | Where-Object {$_.FullName -ieq 'Sysmon64.exe'})
        if ($entries.Count -ne 1 -or $entries[0].Length -le 0 -or $entries[0].Length -gt 30MB) { throw 'Unexpected Sysmon package.' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0],$sysmon,$false)
    } finally { $z.Dispose() }
    $schemaRaw = Get-Content -LiteralPath (Invoke-Sysmon @('-accepteula','-s') 'schema') -Raw
    $a = $schemaRaw.IndexOf('<manifest'); $b = $schemaRaw.LastIndexOf('</manifest>')
    if ($a -lt 0 -or $b -le $a) { throw 'Cannot read Sysmon filtering schema.' }
    $schema = [xml]$schemaRaw.Substring($a,$b+11-$a)
    $version = [string]$schema.manifest.schemaversion
    $rules = @($schema.manifest.events.event | ForEach-Object {[string]$_.rulename} | Where-Object {$_} | Sort-Object -Unique)
    if ($version -notmatch '^\d+\.\d+$' -or $rules.Count -lt 10 -or 'ProcessCreate' -cnotin $rules -or 'ProcessTerminate' -cnotin $rules) { throw 'Unrecognized Sysmon schema.' }
    $account = [Security.SecurityElement]::Escape($identity.Name)
    $xml = '<Sysmon schemaversion="' + $version + '"><EventFiltering>'
    foreach ($rule in $rules) {
        if ($rule -notmatch '^[A-Za-z][A-Za-z0-9]+$') { throw 'Unexpected Sysmon event rule.' }
        $xml += '<' + $rule + ' onmatch="include">'
        if ($rule -cin @('ProcessCreate','ProcessTerminate')) { $xml += '<User condition="is">' + $account + '</User>' }
        $xml += '</' + $rule + '>'
    }
    $xml += '</EventFiltering></Sysmon>'
    [IO.File]::WriteAllText((Join-Path $base 'sysmon.xml'),$xml,$utf8)
    $keys = @{}; foreach ($source in $sources) { $keys[$source.id] = New-Key }
    $cutoff = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ',[Globalization.CultureInfo]::InvariantCulture)
    Write-Json $planPath @{sources=$sources;keys=$keys;spool=$spool;storage=(Join-Path $base 'queue');cutoff=$cutoff}
    Write-NookCollectorConfig (Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json) $configPath
    $p = Start-Process -FilePath $collector -ArgumentList @('validate','--config',('"' + $configPath + '"')) -NoNewWindow -PassThru -Wait -RedirectStandardOutput (Join-Path $base 'validate.out') -RedirectStandardError (Join-Path $base 'validate.err')
    try { if ($p.ExitCode -ne 0) { throw 'Production OTel configuration rejected. No recorder reset or sensor installation performed. Inspect only safe diagnostic categories.' } } finally { $p.Dispose() }
    Write-Host 'NATIVE PROCESS SERVICE PREFLIGHT PASSED' -ForegroundColor Green
    return
}
# Enable only the exact staged enrollment, after the signed fresh profile exists.
$s = Get-OwnedState
if ($s.enabled -or $s.task -or $s.sysmon -or $s.guest -or $s.audit_changed) { throw 'Existing/partial native activation; remove owned state explicitly first.' }
Assert-Private $planPath @('S-1-5-18','S-1-5-32-544')
$plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
if ($plan.spool -cne $spool -or $plan.storage -cne (Join-Path $base 'queue')) { throw 'Unexpected staged storage locations.' }
$doc = Get-Content -LiteralPath (Join-Path $profile 'profile.json') -Raw | ConvertFrom-Json
if (!(Test-Path -LiteralPath (Join-Path $profile 'guest-collection.paused'))) { throw 'Fresh recorder must remain in maintenance until native setup succeeds.' }
$guestUid = @(& wsl.exe -d $Distribution --exec id -u)
if ($LASTEXITCODE -ne 0 -or $guestUid.Count -ne 1 -or $guestUid[0] -cnotmatch '^[1-9][0-9]*$') { throw 'Cannot identify selected WSL owner UID.' }
$actual = @(Read-NookNativeProcessSelection (ConvertTo-Json -InputObject @($doc.continuous_sources) -Depth 12 -Compress) $identity.Name $identity.User.Value $Distribution ([long]$guestUid[0]))
if ($actual.Count -ne @($plan.sources).Count) { throw 'Staged process selections do not match the profile.' }
foreach ($source in $plan.sources) {
    $match = @($actual | Where-Object {$_.id -ceq $source.id -and $_.kind -ceq $source.kind -and $_.binding -ceq $source.binding})
    if ($match.Count -ne 1 -or @($match[0].target.PSObject.Properties).Count -ne @($source.target.PSObject.Properties).Count) { throw 'Staged process identity mismatch.' }
    foreach ($property in $source.target.PSObject.Properties) { if ($match[0].target.($property.Name) -cne $property.Value) { throw 'Staged process scope mismatch.' } }
}
# The already installed signed executable must match the selected release.
$nook = New-NookContext $repo
if ($nook.Release -cne (Join-Path (Get-NookPairedRelease $repo) 'desktop-provider')) { throw 'Installed pair mismatch.' }
Assert-NookActivation $nook
Assert-Private $spool @('S-1-5-18',$identity.User.Value)
Assert-Private (Join-Path $base 'queue') @('S-1-5-18','S-1-5-32-544')
Assert-Private $configPath @('S-1-5-18','S-1-5-32-544')
if (@(Get-ChildItem -LiteralPath (Join-Path $base 'queue') -Force).Count -or
    @(Get-ChildItem -LiteralPath $spool -Force).Count) { throw 'Native data already exists; activation refused.' }
# Stage keys were private validation-only values, never published. Read the
# real keys through the signed owner-file checker, with no elevated writes.
foreach ($source in $plan.sources) {
    $plan.keys.($source.id) = Read-NookProcessCredential (Join-Path $nook.Release 'bin\profile-security.exe') $profile $source
}
$plan.cutoff = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ',[Globalization.CultureInfo]::InvariantCulture)
$pendingPlan = Join-Path $base 'plan-enable.json'
$pendingConfig = Join-Path $base 'collector-enable.json'
if ((Test-Path -LiteralPath $pendingPlan) -or (Test-Path -LiteralPath $pendingConfig)) { throw 'Interrupted collector preparation; inspect owned stage.' }
try {
    Write-Json $pendingPlan $plan
    Write-NookCollectorConfig $plan $pendingConfig
    $p = Start-Process -FilePath $collector -ArgumentList @('validate','--config',('"' + $pendingConfig + '"')) -NoNewWindow -Wait -PassThru -RedirectStandardOutput (Join-Path $base 'enable-validate.out') -RedirectStandardError (Join-Path $base 'enable-validate.err')
    try { if ($p.ExitCode -ne 0) { throw 'Owner-credential OTel config validation failed.' } } finally { $p.Dispose() }
    [IO.File]::Replace($pendingConfig,$configPath,[NullString]::Value)
} finally {
    foreach ($path in @($pendingPlan,$pendingConfig)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } }
}
Write-Host "Validated collector configuration with $($actual.Count) owner-created credentials. No profile ownership changes."
if (!(Test-Path -LiteralPath (Join-Path $profile 'guest-collection.paused') -PathType Leaf)) { throw 'Profile must remain paused.' }
try {
    $linux = @($actual | Where-Object {$_.kind -ceq 'ubuntu-processes'})
    $guestPath = Map-Guest $guest
    $archivePath = Map-Guest (Get-NookUpstreamAsset 'tetragon-linux' $Cache)
    $watchArchive = Map-Guest (Get-NookUpstreamAsset 'watchexec-linux' $Cache)
    $profilePath = Map-Guest (Join-Path $profile 'profile.json')
    $profileHash = (Get-FileHash -LiteralPath (Join-Path $profile 'profile.json') -Algorithm SHA256).Hash.ToLowerInvariant()
    $spoolPath = Map-Guest $spool
    $roots = @($linux | ForEach-Object {$_.target.root})
    $s.guest = $true; Write-Json $statePath $s
    & wsl.exe -d $Distribution -u root --exec /bin/bash $guestPath install $archivePath $profilePath $profileHash $spoolPath ([string]$linux[0].target.uid) @roots
    if ($LASTEXITCODE -ne 0) { throw 'Native WSL service installation failed.' }
    & wsl.exe -d $Distribution -u root --exec /bin/bash $guestPath install-watchexec $watchArchive
    if ($LASTEXITCODE -ne 0) { throw 'Pinned WSL Watchexec installation failed.' }
    & (Join-Path $PSScriptRoot 'install-jarvis-file-services.ps1') -Distribution $Distribution
    if (Test-SysmonInstalled) { throw 'Sysmon state changed during staging. Left unchanged.' }
    if ((Get-AuditSetting) -ne $s.audit_before) { throw 'Audit policy changed during staging. Left unchanged.' }
    $s.sysmon = $true; Write-Json $statePath $s
    [void](Invoke-Sysmon @('-accepteula','-i',('"' + (Join-Path $base 'sysmon.xml') + '"')) 'install')
    if (!(Get-WinEvent -ListLog $channel).IsEnabled) { throw 'Sysmon channel unavailable.' }
    if (($s.audit_before -band 1) -eq 0) {
        $s.audit_changed = $true; Write-Json $statePath $s
        Set-AuditSuccess 'enable'
        if ((Get-AuditSetting) -ne ($s.audit_before -bor 1)) { throw 'Process termination auditing not effective.' }
    }
    $act = New-ScheduledTaskAction -Execute $collector -Argument ('--config "' + $configPath + '"') -WorkingDirectory $base
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $s.task = $true; Write-Json $statePath $s
    Register-ScheduledTask -TaskName $task -Action $act -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
    Start-ScheduledTask -TaskName $task
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ((Get-ScheduledTask -TaskName $task).State -ne 'Running') {
        if ([DateTime]::UtcNow -ge $deadline) { throw 'Native telemetry task did not start.' }
        Start-Sleep -Milliseconds 200
    }
    $s.enabled = $true; Write-Json $statePath $s
    Remove-Item -LiteralPath $planPath -Force
    Write-Host 'NATIVE PROCESS SERVICES INSTALLED' -ForegroundColor Green
    Write-Host 'Windows OS logging is now independent. Finish maintenance in Jarvis to allow Journal delivery and WSL process collection.'
} catch {
    Write-Warning 'Native activation failed; stopping owned sensors and restoring the original audit setting. Fresh profile remains paused.'
    Stop-Owned $s
    throw
}

} finally { if ($LogPath) { Stop-Transcript | Out-Null } }
