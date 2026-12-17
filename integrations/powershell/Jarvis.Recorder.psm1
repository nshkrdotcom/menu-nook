# Explicit per-shell session. No profile auto-modification, transcription,
# key hooks, raw command arguments or output capture.
$script:Recorder = $null
function Start-JarvisShellObservation {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$Session,
          [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$Workspace,
          [Parameter(Mandatory)][scriptblock]$Sink)
    $script:Recorder = @{ Session = $Session; Workspace = $Workspace; Sink = $Sink }
}
function Stop-JarvisShellObservation { $script:Recorder = $null }
function Send-JarvisRunEvent([hashtable]$Event) {
    if (!$script:Recorder) { return }
    $Event.session = $script:Recorder.Session
    $Event.workspace = $script:Recorder.Workspace
    $Event.occurred_us = [long](([DateTime]::UtcNow.Ticks - 621355968000000000L) / 10)
    try { & $script:Recorder.Sink $Event | Out-Null } catch { Write-Warning 'Jarvis shell coverage unavailable.' }
}
function Invoke-JarvisObserved {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('git','gh','mix','cargo','cmake','ninja','msbuild','dotnet','npm','python','node','wsl')][string]$Tool,
          [string[]]$ArgumentList = @())
    $exe = Get-Command $Tool -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $run = [Guid]::NewGuid().ToString('N')
    Send-JarvisRunEvent @{ operation='start'; run=$run; tool=$Tool }
    try {
        & $exe.Source @ArgumentList
        $code = $LASTEXITCODE
        $outcome = if ($code -eq 0) { 'success' } else { 'failure' }
        Send-JarvisRunEvent @{ operation='result'; tool=$Tool; run=$run; outcome=$outcome; exit_code=$code }
        $global:LASTEXITCODE = $code
    } catch {
        Send-JarvisRunEvent @{ operation='interrupt'; tool=$Tool; run=$run }
        throw
    }
}
function Publish-JarvisReport {
    param([string]$Publisher,[string]$ProfileDirectory,[string]$Source,[string]$Session,[hashtable]$Data)
    if ($PWD.Provider.Name -ne 'FileSystem') { throw 'Select the enrolled workspace' }
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $packet = @{session=$Session;scope=$PWD.ProviderPath;data=$Data} | ConvertTo-Json -Compress -Depth 4
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $packet | & $Publisher publish $ProfileDirectory $Source
    if ($LASTEXITCODE) {throw 'Jarvis did not confirm journal commit'}
}
function Start-JarvisPublisher {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Publisher,[Parameter(Mandatory)][string]$ProfileDirectory,
          [Parameter(Mandatory)][string]$Source,[string]$Runs)
    $sink = {
        param($eventData)
        $data = @{operation=$eventData.operation;run=$eventData.run;tool=$eventData.tool}
        if ($eventData.ContainsKey('exit_code')) { $data.exit_code=$eventData.exit_code }
        foreach ($id in @($Source,$Runs)) {
            if ($id) { Publish-JarvisReport $Publisher $ProfileDirectory $id $eventData.session $data }
        }
    }.GetNewClosure()
    Start-JarvisShellObservation -Session ([Guid]::NewGuid().ToString('N')) -Workspace $Source -Sink $sink
}
function Send-JarvisCodexEvent {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Publisher,[Parameter(Mandatory)][string]$ProfileDirectory,
          [Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$Session,
          [Parameter(Mandatory)][string]$Turn,[Parameter(ValueFromPipeline)][string]$Record)
    process {
        if ($Record.Length -le 65536) {
            $kind = ($Record | ConvertFrom-Json -ErrorAction Stop).type
            if ($kind -cin @('thread.started','turn.started','turn.completed','turn.failed','item.started','item.completed')) {
                Publish-JarvisReport $Publisher $ProfileDirectory $Source $Session @{type=$kind;turn=$Turn}
            }
        }
    }
}
function Get-JarvisGitHubState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Publisher,[Parameter(Mandatory)][string]$ProfileDirectory,
          [Parameter(Mandatory)][string]$Source,[ValidateSet('pr','issue')][string]$Kind,[int]$Number)
    if ($Number -lt 1 -or $env:GH_REPO) {throw 'Select an object in the current repository'}
    $row = & gh.exe $Kind view $Number --json number,state | ConvertFrom-Json
    if ($LASTEXITCODE -or $row.number -ne $Number) {throw 'GitHub object unavailable'}
    Publish-JarvisReport $Publisher $ProfileDirectory $Source ([Guid]::NewGuid().ToString('N')) @{operation=$Kind;number=$Number;state=$row.state}
    $row
}
Export-ModuleMember -Function Start-JarvisShellObservation, Stop-JarvisShellObservation, Invoke-JarvisObserved, Start-JarvisPublisher, Publish-JarvisReport, Send-JarvisCodexEvent, Get-JarvisGitHubState
