param([switch]$Start, [switch]$Demo)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext $root
$artifact = Join-Path $root 'out\menu-nook.exe'
if (!(Test-Path -LiteralPath $artifact)) { throw 'Run build.ps1 first.' }

New-Item -ItemType Directory -Force $nook.Install | Out-Null
if (!(Test-Path -LiteralPath $nook.Ini)) {
    Copy-Item -LiteralPath (Join-Path $root 'tray.ini') -Destination $nook.Ini
}

if ($Demo) {
    $release = Join-Path $nook.Release 'bin\nook_desktop.bat'
    if (!(Test-Path -LiteralPath $release)) { throw 'Build the desktop example release first.' }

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
    [void](Start-NookDemo $nook @{ Port = [int]$port; Token = $token })

    $iexScript = Join-Path $root 'scripts\desktop-iex.ps1'
    @{
        instance='desktop-example'; name='Desktop Lab (Elixir)'; port=$port
        token=$token; desktop_context='1'; desktop_hotkey='1'
        stream='1'; capture_stream='0'
        capture_keys='0'; capture_mouse='0'; capture_windows='0'; capture_system='0'
        console_cmd=('powershell.exe -NoExit -ExecutionPolicy Bypass -File "{0}" -ReplaceDemo' -f $iexScript)
    }.GetEnumerator() | ForEach-Object {
        if (![NookLifecycle]::WritePrivateProfileString($section, $_.Key, $_.Value, $nook.Ini)) {
            throw 'Could not write the demo enrollment.'
        }
    }
}

Stop-NookTray $nook
Copy-Item -LiteralPath $artifact -Destination $nook.Tray -Force
if ((Get-FileHash $artifact).Hash -ne (Get-FileHash -LiteralPath $nook.Tray).Hash) {
    throw 'Installed executable did not match the build.'
}

foreach ($file in 'nook-control.ps1', 'nook-lifecycle.ps1') {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $nook.Install -Force
}
$icon = Join-Path $nook.Install 'menu-nook.ico'
Copy-Item -LiteralPath (Join-Path $root 'res\menu-nook.ico') -Destination $icon -Force

$programs = [Environment]::GetFolderPath('Programs')
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut((Join-Path $programs 'Menu Nook.lnk'))
$shortcut.TargetPath = $nook.Tray
$shortcut.WorkingDirectory = $nook.Install
$shortcut.IconLocation = "$($nook.Tray),0"
$shortcut.Save()

$shortcut = $shell.CreateShortcut((Join-Path $programs 'Menu Nook Control.lnk'))
$shortcut.TargetPath = $nook.Tray
$shortcut.Arguments = '--control "{0}"' -f $nook.Root
$shortcut.WorkingDirectory = $nook.Install
$shortcut.IconLocation = "$icon,0"
$shortcut.Save()

if ($Start) { Start-NookTray $nook }
"Installed Menu Nook and Menu Nook Control at $($nook.Install)"
