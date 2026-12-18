param([switch]$Start, [switch]$Demo, [switch]$Generic, [string]$ContinuousSources, [string]$NativeDistribution)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext $root
$artifact = Join-Path $root 'out\menu-nook.exe'
if ($Generic -and !$Demo) { throw 'Use -Generic with -Demo.' }
$paired = $Demo -and !$Generic
if ($paired) {
    . "$PSScriptRoot\owner-token.ps1"
    Assert-NookOwnerCreationToken
}
$profileDir = Join-Path $env:LOCALAPPDATA 'Menu Nook\Jarvis'
$fresh = $paired -and !(Test-Path -LiteralPath $profileDir)
if (($ContinuousSources -or $NativeDistribution) -and !$fresh) { throw 'Source selection requires a fresh profile.' }
if ($NativeDistribution -and !$ContinuousSources) { throw 'Select guest sources explicitly.' }
if ($fresh -and (Test-Path -LiteralPath "$profileDir.guard")) { throw 'A journal guard exists without its profile.' }
if ($Demo) {
    $output = if ($Generic) { Join-Path $root 'out' } else { Get-NookPairedRelease $root }
    $artifact = Join-Path $output 'menu-nook.exe'
    $selected = Join-Path $output 'desktop-provider'
    if (!(Test-Path -LiteralPath "$selected\bin\nook_desktop.bat" -PathType Leaf)) {
        throw 'Build the Desktop provider first.'
    }
}
if (!(Test-Path -LiteralPath $artifact)) { throw 'Run build.ps1 first.' }

New-Item -ItemType Directory -Force $nook.Install | Out-Null
if (!(Test-Path -LiteralPath $nook.Ini)) {
    Copy-Item -LiteralPath (Join-Path $root 'tray.ini') -Destination $nook.Ini
}

if ($Demo) {
    $section = Get-NookDemoSection $nook
    if (!$section) {
        $section = 1..8 | ForEach-Object { "provider$_" } | Where-Object {
            !(Get-NookSetting $nook $_ 'instance') -and !(Get-NookSetting $nook $_ 'port')
        } | Select-Object -First 1
    }
    if (!$section) { throw 'No free provider slots in tray.ini.' }

    $token = Get-NookSetting $nook $section 'token'
    if ($token -notmatch '^[A-Za-z0-9_.-]{32,63}$') {
        $bytes = New-Object byte[] 24
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
        $token = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    }

    $port = Get-NookSetting $nook $section 'port'
    if (!$port) { $port = '43127' }
    if ($port -notmatch '^\d{1,5}$' -or [int]$port -notin 1..65535) { throw 'Invalid enrolled demo port.' }
}

$controlWindow = [NookLifecycle]::FindWindow('MenuNookControlWindow', 'Menu Nook Control')
$controlProcess = Get-NookTrayProcess $controlWindow
if ($controlProcess -and $controlProcess.Path -eq $nook.Tray) {
    if (![NookLifecycle]::PostMessage($controlWindow, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) -or
        !$controlProcess.WaitForExit(10000)) { throw 'Could not close Menu Nook Control before updating.' }
}
Stop-NookTray $nook
if ($Demo) {
    if ($fresh -or $nook.Release -ne $selected) { Stop-NookDemo $nook (Get-NookDemoEnrollment $nook) }
    $nook.Release = $selected
}
Copy-Item -LiteralPath $artifact -Destination $nook.Tray -Force
if ((Get-FileHash $artifact).Hash -ne (Get-FileHash -LiteralPath $nook.Tray).Hash) {
    throw 'Installed executable did not match the build.'
}

if ($fresh) {
    $options = @{
        Git = (Get-Command git.exe -ErrorAction Stop).Source
        RetainDesktopActivity = $true
        ContinuousSources = $ContinuousSources
    }
    & (Join-Path $PSScriptRoot 'enable-jarvis.ps1') @options
    if ($NativeDistribution) {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText((Join-Path $profileDir 'guest-collection.paused'), 'paused', $utf8)
        [IO.File]::WriteAllText((Join-Path $profileDir 'native-collection.json'),
            (ConvertTo-Json -InputObject @{distribution=$NativeDistribution} -Compress), $utf8)
    }
}

if ($Demo) {
    [void](Start-NookDemo $nook @{ Port = [int]$port; Token = $token })
    $iexScript = Join-Path $root 'scripts\desktop-iex.ps1'
    @{
        instance='desktop-example'; name='Desktop Lab (Elixir)'; port=$port
        token=$token; desktop_context='1'; desktop_hotkey='1'
        release_root=$nook.Release
        stream='1'; capture_stream='0'
        capture_keys='0'; capture_mouse='0'; capture_windows='0'; capture_system='0'
        console_cmd=('powershell.exe -NoExit -ExecutionPolicy Bypass -File "{0}" -ReplaceDemo' -f $iexScript)
    }.GetEnumerator() | ForEach-Object {
        if (![NookLifecycle]::WritePrivateProfileString($section, $_.Key, $_.Value, $nook.Ini)) {
            throw 'Could not write the demo enrollment.'
        }
    }
}

$programs = [Environment]::GetFolderPath('Programs')
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut((Join-Path $programs 'Menu Nook.lnk'))
$shortcut.TargetPath = $nook.Tray
$shortcut.WorkingDirectory = $nook.Install
$shortcut.IconLocation = "$($nook.Tray),0"
$shortcut.Save()

$shortcut = $shell.CreateShortcut((Join-Path $programs 'Menu Nook Control.lnk'))
$shortcut.TargetPath = $nook.Tray
$shortcut.Arguments = '--control'
$shortcut.WorkingDirectory = $nook.Install
$shortcut.IconLocation = "$($nook.Tray),0"
$shortcut.Save()

$startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'Menu Nook Jarvis.lnk'
if ($paired) {
    $login = $shell.CreateShortcut($startup)
    $login.TargetPath = $nook.Tray
    $login.Arguments = ''
    $login.WorkingDirectory = $nook.Install
    $login.IconLocation = "$($nook.Tray),0"
    $login.Save()
    $saved = $shell.CreateShortcut($startup)
    if ($saved.TargetPath -ne $nook.Tray -or $saved.Arguments) { throw 'Menu Nook startup shortcut did not match.' }
}

if ($Start) {
    Start-NookTray $nook
    if ($paired) { Wait-NookJarvisReady $nook }
}
"Installed Menu Nook and Menu Nook Control at $($nook.Install)"
