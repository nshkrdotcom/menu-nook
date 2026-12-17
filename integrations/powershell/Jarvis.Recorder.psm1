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
    param([string]$Publisher,[string]$ProfileDirectory,[string]$Source,[string]$Session,[hashtable]$Data, [string]$Scope)
    if ($PWD.Provider.Name -ne 'FileSystem') { throw 'Select the enrolled workspace' }
    if (!$Scope) { $Scope = $PWD.ProviderPath }
    $packet = @{session=$Session;scope=$Scope;data=$Data} | ConvertTo-Json -Compress -Depth 4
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
# Ordinary native-tool invocations, explicitly enabled in the owner shell.
# These functions never read history, arguments for reporting, stdout, stderr
# or environment variables. Existing aliases/functions/scripts take precedence.
$script:Tools = $null
$script:ToolNames = @('git','gh','mix','cargo','cmake','ninja','msbuild','dotnet','npm','python','node','wsl')

function Test-JarvisOrdinaryDirectory([string]$Path) {
    if ($Path -notmatch '^[A-Za-z]:[\\/].+' -or $Path.Length -gt 1024) { return $false }
    for ($p = $Path; $p; $p = Split-Path $p -Parent) {
        $item = Get-Item -LiteralPath $p -Force -ErrorAction Stop
        if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        if ($p -eq [IO.Path]::GetPathRoot($p)) { break }
    }
    return $true
}

function Find-JarvisToolScope {
    if (!$script:Tools -or $PWD.Provider.Name -ne 'FileSystem') { return }
    try {
        $dir = $script:Tools.Profile
        if (Test-Path -LiteralPath (Join-Path $dir 'guest-collection.paused') -ErrorAction Stop) { return }
        $file = Get-Item -LiteralPath (Join-Path $dir 'profile.json') -ErrorAction Stop
        if ($file.Length -gt 65536 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
        $cwd = [IO.Path]::GetFullPath($PWD.ProviderPath).TrimEnd('\')
        if (!(Test-JarvisOrdinaryDirectory $cwd)) { return }
        $config = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
        $matches = @($config.continuous_sources | ForEach-Object {
            if ($_.kind -ceq 'powershell' -and $_.target.environment -ceq 'windows' -and
                $_.id -cmatch '^[a-f0-9]{32}$' -and (Test-JarvisOrdinaryDirectory $_.target.root)) {
                $root = [IO.Path]::GetFullPath($_.target.root).TrimEnd('\')
                if ($cwd.Equals($root,[StringComparison]::OrdinalIgnoreCase) -or
                    $cwd.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)) {
                    [pscustomobject]@{Id=$_.id; Scope=$cwd; Length=$root.Length}
                }
            }
        } | Sort-Object Length -Descending)
        if (!$matches.Count -or ($matches.Count -gt 1 -and $matches[0].Length -eq $matches[1].Length)) { return }
        $matches[0]
    } catch { return }
}

function Send-JarvisToolReport($Selection, [hashtable]$Data) {
    if (!$Selection -or !$script:Tools) { return $false }
    $previous = $global:LASTEXITCODE
    try {
        Publish-JarvisReport -Publisher $script:Tools.Publisher -ProfileDirectory $script:Tools.Profile `
            -Source $Selection.Id -Session $script:Tools.Session -Data $Data -Scope $Selection.Scope | Out-Null
        return $true
    } catch {
        if (!$script:Tools.Warned) {
            $script:Tools.Warned = $true
            Write-Warning 'Jarvis: tool metadata delivery unavailable (command still runs).' -WarningAction Continue
        }
        return $false
    } finally { $global:LASTEXITCODE = $previous }
}

function Invoke-JarvisToolInvocation {
    param([string]$Tool, [object[]]$Arguments, [bool]$HasInput, [object]$InputObjects)
    if ($Tool -cnotin $script:ToolNames) { throw 'Unsupported observed tool.' }
    $exe = Get-Command $Tool -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $selected = Find-JarvisToolScope
    $run = [guid]::NewGuid().ToString('N')
    $recorded = Send-JarvisToolReport $selected @{operation='start';run=$run;tool=$Tool}
    try {
        if ($HasInput) { $InputObjects | & $exe.Source @Arguments }
        else { & $exe.Source @Arguments }
        $code = $LASTEXITCODE
    } catch {
        if ($recorded) {
            $current = Find-JarvisToolScope
            if ($current -and $current.Id -ceq $selected.Id) {
                [void](Send-JarvisToolReport $current @{operation='interrupt';run=$run;tool=$Tool})
            }
        }
        throw
    }
    if ($recorded) {
        $current = Find-JarvisToolScope
        if ($current -and $current.Id -ceq $selected.Id) {
            [void](Send-JarvisToolReport $current @{operation='result';run=$run;tool=$Tool;exit_code=$code})
        }
    }
    $global:LASTEXITCODE = $code
}

function Enable-JarvisTools {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Publisher,[Parameter(Mandatory)][string]$ProfileDirectory,[switch]$PassThru)
    if ($script:Tools) { if ($PassThru) { $script:Tools.Session }; return }
    if (!(Test-Path -LiteralPath $Publisher -PathType Leaf) -or
        !(Test-Path -LiteralPath (Join-Path $ProfileDirectory 'profile.json') -PathType Leaf)) {
        throw 'Install and provision Jarvis first.'
    }
    $script:Tools = @{Publisher=$Publisher;Profile=$ProfileDirectory;Session=[guid]::NewGuid().ToString('N');Warned=$false;Owned=@{}}
    foreach ($tool in $script:ToolNames) {
        $command = Get-Command $tool -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$command -or $command.CommandType -ne 'Application') { continue }
        # The name is drawn only from the fixed list above. The wrapper passes
        # the original argument array directly to the native executable.
        $body = [scriptblock]::Create("Jarvis.Recorder\Invoke-JarvisToolInvocation -Tool '$tool' -Arguments `$args -HasInput `$MyInvocation.ExpectingInput -InputObjects `$input")
        Set-Item -Path "Function:global:$tool" -Value $body
        $script:Tools.Owned[$tool] = $body.ToString()
    }
    Write-Verbose "Jarvis tool observation enabled ($($script:Tools.Owned.Count) tools)."
    if ($PassThru) { $script:Tools.Session }
}

function Disable-JarvisTools {
    if (!$script:Tools) { return }
    foreach ($tool in $script:Tools.Owned.Keys) {
        $fn = Get-Item -Path "Function:global:$tool" -ErrorAction SilentlyContinue
        if ($fn -and $fn.ScriptBlock.ToString() -ceq $script:Tools.Owned[$tool]) {
            Remove-Item -Path "Function:global:$tool" -ErrorAction Stop
        }
    }
    $script:Tools = $null
}

Export-ModuleMember -Function Start-JarvisShellObservation, Stop-JarvisShellObservation, Invoke-JarvisObserved, Start-JarvisPublisher, Publish-JarvisReport, Send-JarvisCodexEvent, Get-JarvisGitHubState, Enable-JarvisTools, Disable-JarvisTools, Invoke-JarvisToolInvocation
