# Profile and publication writes must use the ordinary recorder owner token.
function Assert-NookOwnerCreationToken {
    $who = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($who)
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
            !$who.Owner -or $who.Owner.Value -cne $who.User.Value) {
            throw 'Use non-administrator Windows PowerShell of the recorder owner for profile and credential creation.'
        }
    } finally { $who.Dispose() }
}
