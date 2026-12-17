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
        Send-JarvisRunEvent @{ operation='result'; run=$run; outcome=$outcome; exit_code=$code }
        $global:LASTEXITCODE = $code
    } catch {
        Send-JarvisRunEvent @{ operation='interrupt'; run=$run }
        throw
    }
}
Export-ModuleMember -Function Start-JarvisShellObservation, Stop-JarvisShellObservation, Invoke-JarvisObserved
