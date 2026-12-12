param(
    [Parameter(Mandatory)][string[]]$Path,
    [switch]$VerifyOnly,
    [string]$Thumbprint = $env:MENU_NOOK_SIGN_THUMBPRINT,
    [string]$Configuration = (Join-Path $env:USERPROFILE '.config\menu-nook\development-signing.json')
)

$ErrorActionPreference = 'Stop'

if (!$Thumbprint -and (Test-Path -LiteralPath $Configuration)) {
    $cfg = Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
    $Thumbprint = [string]$cfg.certificate_thumbprint
}
if (!$Thumbprint) {
    throw "Local signing thumbprint not configured. Set MENU_NOOK_SIGN_THUMBPRINT or create $Configuration."
}
$Thumbprint = $Thumbprint.Replace(' ', '').ToUpperInvariant()
if ($Thumbprint -notmatch '^[0-9A-F]{40}$') {
    throw "Invalid certificate thumbprint: '$Thumbprint'."
}

$certPath = "Cert:\CurrentUser\My\$Thumbprint"
if (!(Test-Path -LiteralPath $certPath)) {
    throw "Code-signing certificate not found in CurrentUser\My: $Thumbprint"
}
$cert = Get-Item -LiteralPath $certPath
$now = Get-Date
if (!$VerifyOnly -and !$cert.HasPrivateKey) {
    throw "Certificate $Thumbprint does not have a private key."
}
if ($cert.NotBefore -gt $now -or $cert.NotAfter -le $now) {
    throw "Certificate $Thumbprint is outside its validity period ($($cert.NotBefore) .. $($cert.NotAfter))."
}
$hasCodeSigning = $false
foreach ($eku in $cert.EnhancedKeyUsageList) {
    if ($eku.ObjectId -eq '1.3.6.1.5.5.7.3.3') { $hasCodeSigning = $true; break }
}
if (!$hasCodeSigning) {
    throw "Certificate $Thumbprint does not have the Code Signing EKU (1.3.6.1.5.5.7.3.3)."
}

function Test-LocalSignature([string]$FilePath, [string]$ExpectedThumbprint) {
    $sig = Get-AuthenticodeSignature -LiteralPath $FilePath
    if (!$sig -or !$sig.SignerCertificate) {
        throw "No embedded Authenticode signature found on $FilePath."
    }
    if ($sig.SignerCertificate.Thumbprint -ne $ExpectedThumbprint) {
        throw "Signer thumbprint mismatch on $FilePath (got $($sig.SignerCertificate.Thumbprint), expected $ExpectedThumbprint)."
    }
    if ($sig.Status -eq 'Valid') {
        return
    }
    # Expected when a self-signed dev cert is trusted via App Control rather than Trusted Root.
    # HashMismatch, NotSigned, NotTrusted, Revoked, or other UnknownError statuses fail closed.
    if ($sig.Status -eq 'UnknownError' -and
        $sig.StatusMessage -like '*terminated in a root certificate which is not trusted by the trust provider*') {
        return
    }
    throw "Signature verification failed on $FilePath (Status=$($sig.Status): $($sig.StatusMessage))."
}

foreach ($item in $Path) {
    $resolved = (Resolve-Path -LiteralPath $item).Path
    if ($VerifyOnly) {
        Test-LocalSignature -FilePath $resolved -ExpectedThumbprint $Thumbprint
        continue
    }
    $result = Set-AuthenticodeSignature -LiteralPath $resolved -Certificate $cert -HashAlgorithm SHA256
    if (!$result -or !$result.SignerCertificate) {
        throw "Failed to sign $resolved."
    }
    Test-LocalSignature -FilePath $resolved -ExpectedThumbprint $Thumbprint
    Write-Host "Signed $resolved ($Thumbprint)"
}
