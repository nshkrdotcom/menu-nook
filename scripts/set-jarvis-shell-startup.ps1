# Explicit owner opt-in. Only exact current-user interactive startup files.
# Does not enroll sources, reset recorder data, or modify execution policy.
[CmdletBinding()]
param([switch]$Disable, [switch]$Check,
      [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$')][string]$Distribution = 'ubuntu26-dev')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$editor = Join-Path $root 'integrations\shell\profile_hook.py'
$startup = Join-Path $PSScriptRoot 'enable-jarvis-powershell-tools.ps1'
$py = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$pyArgs = @('-3','-I','-B')
if (!$py) { $py = Get-Command python.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1; $pyArgs = @('-I','-B') }
$profiles = @()
foreach ($name in @('powershell.exe','pwsh.exe')) {
    $hostExe = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$hostExe) { continue }
    $result = @(& $hostExe.Source -NoLogo -NoProfile -NonInteractive -Command '$PROFILE.CurrentUserCurrentHost')
    if ($LASTEXITCODE -ne 0 -or $result.Count -ne 1 -or ![IO.Path]::IsPathRooted($result[0])) {
        throw "Cannot resolve owner startup file for $name."
    }
    $profiles += [string]$result[0]
}
if (!$profiles.Count) { throw 'No supported PowerShell console found.' }
$profiles = @($profiles | Select-Object -Unique)
function Convert-GuestPath([string]$Path) {
    $result = @(& wsl.exe -d $Distribution --exec wslpath -a $Path)
    if ($LASTEXITCODE -ne 0 -or $result.Count -ne 1 -or $result[0] -cnotmatch '^/') { throw 'WSL path mapping failed.' }
    ([string]$result[0]).Trim()
}
$linuxEditor = Convert-GuestPath $editor
$linuxStartup = Convert-GuestPath (Join-Path $root 'integrations\bash\jarvis-startup.bash')
if (!$Disable) {
    # Verify the actual installed publisher and both existing grants before any edit.
    . (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
    $nook = New-NookContext $root
    Assert-NookActivation $nook
    & (Join-Path $PSScriptRoot 'sign.ps1') -Path (Join-Path $nook.Release 'bin\jarvis-publisher.exe') -VerifyOnly
    $dir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
    $p = Get-Content -LiteralPath (Join-Path $dir 'profile.json') -Raw | ConvertFrom-Json
    if (!@($p.continuous_sources | Where-Object {$_.kind -ceq 'powershell'}).Count -or
        !@($p.continuous_sources | Where-Object {$_.kind -ceq 'bash' -and $_.target.distribution -ceq $Distribution}).Count) {
        throw 'Existing PowerShell and selected Bash grants are required.'
    }
}
$winArgs = @($editor,'--kind','powershell','--startup',$startup)
foreach ($file in $profiles) { $winArgs += @('--profile',$file) }
$linuxArgs = @($linuxEditor,'--kind','bash','--startup',$linuxStartup)
if ($Disable) { $winArgs += '--remove'; $linuxArgs += '--remove' }
# Preflight both environments before writing either. Linked or edited profiles
# are refused; no profile contents are printed or uploaded.
& $py.Source @pyArgs @winArgs
if ($LASTEXITCODE -ne 0) { throw 'PowerShell startup preflight failed; no files changed.' }
& wsl.exe -d $Distribution --exec /usr/bin/python3 -I -B @linuxArgs
if ($LASTEXITCODE -ne 0) { throw 'Bash startup preflight failed; no files changed.' }
if ($Check) { return }
& $py.Source @pyArgs @winArgs --apply
if ($LASTEXITCODE -ne 0) { throw 'PowerShell startup update failed. Rerun to converge after resolving the blocker.' }
& wsl.exe -d $Distribution --exec /usr/bin/python3 -I -B @linuxArgs --apply
if ($LASTEXITCODE -ne 0) { throw 'Bash startup update failed. Rerun to converge after resolving the blocker.' }
if ($Disable) {
    Write-Host 'SHELL STARTUP DISABLED. Close existing observed shells or disable their session wrappers.' -ForegroundColor Green
} else {
    Write-Host 'SHELL STARTUP ENABLED. Open a fresh normal PowerShell and Ubuntu Bash terminal.' -ForegroundColor Green
    Write-Host 'Existing enrolled roots only; no arguments, output or history. New shells resolve the installed signed publisher.'
}
