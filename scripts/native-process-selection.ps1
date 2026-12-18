# Windows PowerShell 5.1 selection validation. Pure: no service or profile writes.
function Read-NookNativeProcessSelection([string]$Json,[string]$Account,[string]$Sid,[string]$Distribution,[long]$Uid) {
    if (!$Account -or !$Sid -or !$Distribution -or $Uid -le 0 -or $Uid -gt [uint32]::MaxValue) { throw 'Invalid expected source owner.' }
    # PS 5.1 ConvertFrom-Json emits a JSON array as one pipeline object.
    # Assign first and explicitly enumerate its elements, not the array itself.
    $selection = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    if ($selection -isnot [array]) { throw 'Source selection must be a JSON array.' }
    $processes = @(foreach ($source in $selection) {
        if ($source.kind -cin @('windows-processes','ubuntu-processes')) { $source }
    })
    $windows = @($processes | Where-Object {$_.kind -ceq 'windows-processes'})
    $linux = @($processes | Where-Object {$_.kind -ceq 'ubuntu-processes'})
    if ($windows.Count -ne 1) { throw 'Expected exactly one Windows process source.' }
    if ($linux.Count -lt 1 -or $linux.Count -gt 8) { throw 'Expected one to eight WSL process sources.' }
    foreach ($source in $processes) {
        if ($source.id -cnotmatch '^[a-f0-9]{32}$' -or $source.binding -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid native source identity.' }
    }
    if (@($processes.id | Sort-Object -Unique).Count -ne $processes.Count) { throw 'Duplicate native source identity.' }
    $target = $windows[0].target
    if ($target.environment -cne 'windows' -or $target.account -cne $Account -or $target.sid -cne $Sid) { throw 'Windows process source owner mismatch.' }
    foreach ($source in $linux) {
        $target = $source.target
        if ($target.environment -cne 'wsl' -or $target.distribution -cne $Distribution -or
            ($target.uid -isnot [int] -and $target.uid -isnot [long])) { throw 'WSL process source distribution or UID type mismatch.' }
        if ([long]$target.uid -ne $Uid) { throw 'WSL process source owner UID mismatch.' }
    }
    return $processes
}
