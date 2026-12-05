param([switch]$Start, [switch]$Demo)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$install = Join-Path $env:LOCALAPPDATA 'Programs\Menu Nook'
$exe = Join-Path $install 'menu-nook.exe'
$config = Join-Path $install 'tray.ini'
$artifact = Join-Path $root 'out\menu-nook.exe'
if (!(Test-Path -LiteralPath $artifact)) { throw 'Run build.ps1 first.' }

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class NookInstall {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern uint GetPrivateProfileString(string section, string key, string fallback,
        StringBuilder value, int length, string path);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern bool WritePrivateProfileString(string section, string key, string value, string path);
}
"@

function Read-Setting($section, $key) {
    $value = [Text.StringBuilder]::new(256)
    [void][NookInstall]::GetPrivateProfileString($section, $key, '', $value, $value.Capacity, $config)
    $value.ToString()
}

New-Item -ItemType Directory -Force $install | Out-Null
if (!(Test-Path -LiteralPath $config)) { Copy-Item -LiteralPath (Join-Path $root 'tray.ini') -Destination $config }

if ($Demo) {
    $release = Join-Path $root 'out\desktop-provider\bin\nook_desktop.bat'
    if (!(Test-Path -LiteralPath $release)) { throw 'Build the desktop example release first.' }

    $section = 1..8 | ForEach-Object { "provider$_" } | Where-Object {
        (Read-Setting $_ 'instance') -eq 'desktop-example'
    } | Select-Object -First 1
    if (!$section) {
        $section = 1..8 | ForEach-Object { "provider$_" } | Where-Object {
            !(Read-Setting $_ 'instance') -and !(Read-Setting $_ 'port')
        } | Select-Object -First 1
    }
    if (!$section) { throw 'No free provider slots in tray.ini.' }
    $token = Read-Setting $section 'token'
    if ($token -notmatch '^[A-Za-z0-9_.-]{32,63}$') {
        $bytes = New-Object byte[] 24
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
        $token = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    }

    $port = Read-Setting $section 'port'
    if (!$port) { $port = '43127' }
    if ($port -notmatch '^\d{1,5}$' -or [int]$port -notin 1..65535) { throw 'Invalid enrolled demo port.' }
    $url = "http://127.0.0.1:$port/nook/v1/views"
    $headers = @{ Authorization = "Bearer $token" }
    function Get-Demo {
        try { Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 1 -MaximumRedirection 0 }
        catch { $null }
    }
    $running = Get-Demo
    if (!$running) {
        $env:RELEASE_DISTRIBUTION = 'none'
        $output = Join-Path $root 'out\desktop-provider.log'
        $errors = Join-Path $root 'out\desktop-provider-errors.log'
        $cmd = "cmd.exe /c `"set RELEASE_DISTRIBUTION=none&& set NOOK_EXAMPLE_TOKEN=$token&& set NOOK_EXAMPLE_PORT=$port&& set NOOK_EXAMPLE_INSTANCE=desktop-example&& set ERL_AFLAGS=+S 2:2 +SDcpu 1 +SDio 1&& `"$release`" start 1>`"$output`" 2>`"$errors`"`""
        $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine = $cmd; CurrentDirectory = $root
        }
        if ($res.ReturnValue -ne 0) {
            throw "Could not launch desktop provider detached (Win32_Process.Create returned $($res.ReturnValue))."
        }
        foreach ($attempt in 1..30) {
            $running = Get-Demo
            if ($running) { break }
            Start-Sleep -Milliseconds 150
        }
    }
    if ($running.instance -ne 'desktop-example' -or $running.version -ne 1) {
        throw 'The demo endpoint did not start. Check out\desktop-provider-errors.log and whether the port is occupied.'
    }
    $iexScript = Join-Path $root 'scripts\desktop-iex.ps1'
    @{
        instance='desktop-example'; name='Desktop Lab (Elixir)'; port=$port
        token=$token; desktop_context='1'; desktop_hotkey='1'
        stream='1'; capture_stream='0'
        capture_keys='0'; capture_mouse='0'; capture_windows='0'; capture_system='0'
        console_cmd="powershell.exe -NoExit -ExecutionPolicy Bypass -File `"$iexScript`" -ReplaceDemo"
    }.GetEnumerator() | ForEach-Object {
        if (![NookInstall]::WritePrivateProfileString($section, $_.Key, $_.Value, $config)) {
            throw 'Could not write the demo enrollment.'
        }
    }
}

$window = [NookInstall]::FindWindow('MenuNookWindow', 'Menu Nook')
if ($window -ne [IntPtr]::Zero) {
    $owner = [uint32]0
    [void][NookInstall]::GetWindowThreadProcessId($window, [ref]$owner)
    $current = Get-Process -Id $owner
    if ($current.Path -ne $exe) { throw 'Close the other Menu Nook instance first.' }
    if (![NookInstall]::PostMessage($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) -or
        !$current.WaitForExit(6000)) { throw 'Could not close the installed Menu Nook.' }
}
Copy-Item -LiteralPath $artifact -Destination $exe -Force
if ((Get-FileHash $artifact).Hash -ne (Get-FileHash -LiteralPath $exe).Hash) {
    throw 'Installed executable did not match the build.'
}

$link = Join-Path ([Environment]::GetFolderPath('Programs')) 'Menu Nook.lnk'
$shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
$shortcut.TargetPath = $exe
$shortcut.WorkingDirectory = $install
$shortcut.IconLocation = "$exe,0"
$shortcut.Save()

if ($Start) {
    $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = "`"$exe`""; CurrentDirectory = $install
    }
    if ($res.ReturnValue -ne 0) {
        throw "Could not launch Menu Nook detached (Win32_Process.Create returned $($res.ReturnValue))."
    }
    $launchedPid = [uint32]$res.ProcessId
    $owner = [uint32]0
    foreach ($attempt in 1..30) {
        $handle = [NookInstall]::FindWindow('MenuNookWindow', 'Menu Nook')
        if ($handle -ne [IntPtr]::Zero) {
            [void][NookInstall]::GetWindowThreadProcessId($handle, [ref]$owner)
            if ($owner -eq $launchedPid) { break }
        }
        Start-Sleep -Milliseconds 100
    }
    if ($owner -ne $launchedPid) { throw 'Installed tray did not start.' }
}
"Installed Menu Nook at $exe"
