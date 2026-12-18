# Protected publication credentials. No secrets in arguments or console output.
. "$PSScriptRoot\owner-token.ps1"
function ConvertFrom-NookProcessCredential([string]$Json, $Source) {
    try { $doc = ConvertFrom-Json -InputObject $Json -ErrorAction Stop }
    catch { throw 'Malformed protected publication credential.' }
    if ($doc -isnot [pscustomobject] -or @($doc.PSObject.Properties).Count -ne 3 -or
        $doc.id -isnot [string] -or $doc.id -cne $Source.id -or
        $doc.kind -isnot [string] -or $doc.kind -cne $Source.kind -or
        $doc.key -isnot [string] -or $doc.key -cnotmatch '^[a-f0-9]{64}$') {
        throw 'Protected publication credential identity or format mismatch.'
    }
    return $doc.key
}
function Invoke-NookProcessCredentialHelper([string]$Helper,[string]$Directory,$Source,
    [ValidateSet('read','write')][string]$Mode,[string]$Payload) {
    if ($Source.id -cnotmatch '^[a-f0-9]{32}$' -or $Source.kind -cnotin @('windows-processes','ubuntu-processes') -or
        $Directory -match '["\r\n]') { throw 'Invalid publication target.' }
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Helper
    $psi.Arguments = '--jarvis-private-' + $Mode + ' "' + $Directory + '" publication-' + $Source.id
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $output = $proc.StandardOutput.ReadToEndAsync()
        $errorOutput = $proc.StandardError.ReadToEndAsync()
        if ($Mode -ceq 'write') {
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Payload)
            try {
                $prefix = [Text.Encoding]::ASCII.GetBytes("$($bytes.Length)`n")
                $proc.StandardInput.BaseStream.Write($prefix,0,$prefix.Length)
                $proc.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
            } finally { [Array]::Clear($bytes,0,$bytes.Length) }
        }
        $proc.StandardInput.Close()
        if (!$proc.WaitForExit(5000)) {
            $proc.Kill(); [void]$proc.WaitForExit(2000)
            throw 'Protected publication helper timed out.'
        }
        if ($proc.ExitCode -ne 0 -or !$output.Wait(1000) -or !$errorOutput.Wait(1000)) {
            throw "Protected publication $Mode failed. No sensors activated."
        }
        return (ConvertFrom-NookProcessCredential $output.Result $Source)
    } finally { $proc.Dispose() }
}
function Read-NookProcessCredential([string]$Helper,[string]$Directory,$Source) {
    Invoke-NookProcessCredentialHelper $Helper $Directory $Source read
}
function Initialize-NookProcessCredential([string]$Helper,[string]$Directory,$Source) {
    Assert-NookOwnerCreationToken
    if ($Source.id -cnotmatch '^[a-f0-9]{32}$' -or $Source.kind -cnotin @('windows-processes','ubuntu-processes')) { throw 'Invalid source credential identity.' }
    $page = Join-Path $Directory ('delivery\publication-' + $Source.id + '.page')
    if (Test-Path -LiteralPath "$page.pending") { throw 'Interrupted publication exists; leave profile paused.' }
    if (Test-Path -LiteralPath $page) {
        [void](Read-NookProcessCredential $Helper $Directory $Source)
        return
    }
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes); $key = [BitConverter]::ToString($bytes).Replace('-','').ToLowerInvariant() }
    finally { $rng.Dispose(); [Array]::Clear($bytes,0,$bytes.Length) }
    $payload = ConvertTo-Json -InputObject @{id=$Source.id;kind=$Source.kind;key=$key} -Compress
    if ((Invoke-NookProcessCredentialHelper $Helper $Directory $Source write $payload) -cne $key) { throw 'Protected publication read-back mismatch.' }
    if ((Read-NookProcessCredential $Helper $Directory $Source) -cne $key) { throw 'Protected publication verification failed.' }
}
