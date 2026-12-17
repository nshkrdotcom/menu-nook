# Fail closed for automation and redirected input. Allow only ordinary console
# launch options, not abbreviated or unknown switches that could run scripts.
function Test-JarvisInteractiveConsole {
    param([string[]]$Arguments, [bool]$Redirected, [string]$HostName, [bool]$UserInteractive)
    if ($Redirected -or !$UserInteractive -or $HostName -ne 'ConsoleHost') { return $false }
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        if ($arg -in @('-NoLogo','-NoExit','-Sta','-Mta','-Login')) { continue }
        if ($arg -in @('-ExecutionPolicy','-WorkingDirectory','-WindowStyle')) {
            $i++
            if ($i -ge $Arguments.Count -or $Arguments[$i].StartsWith('-')) { return $false }
            continue
        }
        return $false
    }
    return $true
}
