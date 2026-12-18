# Explicit reports for managed runs and authorized agent/GitHub sources.
function Publish-JarvisReport {
    param([string]$Publisher,[string]$ProfileDirectory,[string]$Source,[string]$Session,[hashtable]$Data, [string]$Scope)
    if ($PWD.Provider.Name -ne 'FileSystem') { throw 'Select the enrolled workspace' }
    if (!$Scope) { $Scope = $PWD.ProviderPath }
    $packet = @{session=$Session;scope=$Scope;data=$Data} | ConvertTo-Json -Compress -Depth 4
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $packet | & $Publisher publish $ProfileDirectory $Source
    if ($LASTEXITCODE) {throw 'Jarvis did not confirm journal commit'}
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
Export-ModuleMember -Function Publish-JarvisReport, Send-JarvisCodexEvent, Get-JarvisGitHubState
