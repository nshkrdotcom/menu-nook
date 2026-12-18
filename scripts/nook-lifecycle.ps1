if (-not ('NookLifecycle' -as [type])) {
    Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class NookLifecycle {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
    [DllImport("user32.dll")]
    public static extern IntPtr SendMessageW(IntPtr window, uint message, IntPtr w, IntPtr l);
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")]
    public static extern int GetSystemMetricsForDpi(int metric, uint dpi);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr LoadImage(IntPtr instance, string name, uint type, int width, int height, uint flags);
    [DllImport("user32.dll")]
    public static extern bool DestroyIcon(IntPtr icon);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern uint GetPrivateProfileString(string section, string key, string fallback,
        StringBuilder value, uint size, string path);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern bool WritePrivateProfileString(string section, string key, string value, string path);
}
'@
}

. "$PSScriptRoot\paired-release.ps1"

function New-NookContext([string]$RepositoryRoot) {
    $root = [IO.Path]::GetFullPath($RepositoryRoot)
    $install = Join-Path $env:LOCALAPPDATA 'Programs\Menu Nook'
    $context = [pscustomobject]@{
        Root = $root
        Install = $install
        Tray = Join-Path $install 'menu-nook.exe'
        Ini = Join-Path $install 'tray.ini'
        Release = $null
    }
    $section = Get-NookDemoSection $context
    $enrolled = if ($section) { Get-NookSetting $context $section 'release_root' }
                else { Join-Path $root 'out\desktop-provider' }
    $context.Release = Get-NookReleaseRoot $root $enrolled
    $context
}

function Get-NookSetting($Nook, [string]$Section, [string]$Key) {
    $value = [Text.StringBuilder]::new(1024)
    [void][NookLifecycle]::GetPrivateProfileString($Section, $Key, '', $value, $value.Capacity, $Nook.Ini)
    $value.ToString()
}

function Get-NookDemoSection($Nook) {
    1..8 | ForEach-Object { "provider$_" } | Where-Object {
        (Get-NookSetting $Nook $_ 'instance') -eq 'desktop-example'
    } | Select-Object -First 1
}

function Get-NookDemoEnrollment($Nook) {
    $section = Get-NookDemoSection $Nook
    if (!$section) { return }
    $port = 0
    $portText = Get-NookSetting $Nook $section 'port'
    $token = Get-NookSetting $Nook $section 'token'
    if (![int]::TryParse($portText, [ref]$port) -or $port -notin 1..65535 -or
        $token -notmatch '^[A-Za-z0-9_.-]{32,63}$') {
        throw 'The Desktop Lab enrollment has an invalid port or credential. Reinstall with -Demo.'
    }
    [pscustomobject]@{ Port = $port; Token = $token }
}

function Get-NookDemoView($Enrollment) {
    if (!$Enrollment) { return }
    try {
        $request = @{
            Uri = "http://127.0.0.1:$($Enrollment.Port)/nook/v1/views"
            Headers = @{ Authorization = "Bearer $($Enrollment.Token)" }
            TimeoutSec = 1
            MaximumRedirection = 0
        }
        $view = Invoke-RestMethod @request
        if ($view.version -eq 1 -and $view.instance -eq 'desktop-example') { $view }
    } catch {
        return
    }
}

function Get-NookDashboardUrl($View) {
    $port = 0
    if ($View -and [int]::TryParse([string]$View.dashboard_port, [ref]$port) -and $port -in 1..65535) {
        "http://127.0.0.1:$port/"
    }
}

function Get-NookDemoListener($Enrollment) {
    @(Get-NetTCPConnection -State Listen -LocalPort $Enrollment.Port -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique)
}

function Test-NookPackagedDemo($Nook, $Process) {
    if (!$Process -or $Process.ProcessName -ne 'erl' -or !$Process.Path) { return $false }
    $runtime = Split-Path (Split-Path $Process.Path)
    (Split-Path $runtime) -eq $Nook.Release -and
        (Split-Path $runtime -Leaf) -like 'erts-*' -and
        $Process.Path -eq (Join-Path $runtime 'bin\erl.exe')
}

function Get-NookTrayWindow {
    [NookLifecycle]::FindWindow('MenuNookWindow', 'Menu Nook')
}

function Get-NookTrayProcess([IntPtr]$Window) {
    if ($Window -eq [IntPtr]::Zero) { return }
    $owner = [uint32]0
    [void][NookLifecycle]::GetWindowThreadProcessId($Window, [ref]$owner)
    if ($owner) { Get-Process -Id $owner -ErrorAction SilentlyContinue }
}

function Start-NookTray($Nook) {
    if (Get-NookTrayProcess (Get-NookTrayWindow)) { return }
    if (!(Test-Path -LiteralPath $Nook.Tray -PathType Leaf)) { throw 'Install Menu Nook first.' }
    $launch = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = ('"{0}"' -f $Nook.Tray)
        CurrentDirectory = $Nook.Install
    }
    if ($launch.ReturnValue -ne 0) { throw "Could not start Menu Nook (Windows error $($launch.ReturnValue))." }
    for ($i = 0; $i -lt 30; $i++) {
        if (Get-NookTrayProcess (Get-NookTrayWindow)) { return }
        Start-Sleep -Milliseconds 100
    }
    throw 'Menu Nook did not open its tray window.'
}

function Stop-NookTray($Nook) {
    $window = Get-NookTrayWindow
    $process = Get-NookTrayProcess $window
    if (!$process) { return }
    if ($process.Path -ne $Nook.Tray) { throw 'The active tray belongs to a different Menu Nook installation.' }
    if (![NookLifecycle]::PostMessage($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) -or
        !$process.WaitForExit(6000)) { throw 'Could not close the installed Menu Nook tray.' }
}

function Invoke-NookDemoLifecycle([scriptblock]$Operation) {
    $mutex = [Threading.Mutex]::new($false, 'Local\MenuNookDesktopLabLifecycle')
    try {
        try { $acquired = $mutex.WaitOne(10000) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (!$acquired) { throw 'Desktop Lab is busy starting or stopping. Try again in a moment.' }
        try { & $Operation }
        finally { $mutex.ReleaseMutex() }
    } finally {
        $mutex.Dispose()
    }
}

function Assert-NookActivation($Nook) {
    $release = Get-NookReleaseRoot $Nook.Root $Nook.Release
    $output = Split-Path $release
    if ($output -eq (Join-Path $Nook.Root 'out')) { return }
    Assert-NookRelease $output
    if ((Get-FileHash -LiteralPath $Nook.Tray).Hash -ne (Get-FileHash -LiteralPath "$output\menu-nook.exe").Hash) {
        throw 'Installed tray differs from the selected pair.'
    }
}

# A reachable public provider is not proof that the private Jarvis profile opened.
function Wait-NookJarvisReady($Nook) {
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    $enrollment = Get-NookDemoEnrollment $Nook
    do {
        $view = Get-NookDemoView $enrollment
        $url = Get-NookDashboardUrl $view
        if ($url -eq 'http://127.0.0.1:47291/') {
            try {
                $reply = Invoke-WebRequest -Uri ($url + 'jarvis') -UseBasicParsing `
                    -TimeoutSec 5 -MaximumRedirection 0 -ErrorAction Stop
                if ($reply.StatusCode -eq 200) { return }
            } catch { }
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Jarvis private console did not become ready. Open http://127.0.0.1:47291/jarvis for startup status. Do not reset the recorder.'
}

function Start-NookDemo($Nook, $Enrollment) {
    if (!$Enrollment) { throw 'Desktop Lab is not enrolled. Install the desktop example with -Demo first.' }
    Invoke-NookDemoLifecycle {
        $view = Get-NookDemoView $Enrollment
        if ($view) {
            $owners = @(Get-NookDemoListener $Enrollment)
            if ($owners.Count -ne 1 -or !(Test-NookPackagedDemo $Nook (Get-Process -Id $owners[0] -ErrorAction SilentlyContinue))) {
                throw 'The responding provider is not the selected packaged release.'
            }
            return $view
        }
        if (Get-NookDemoListener $Enrollment) {
            throw "Provider port $($Enrollment.Port) is occupied. Close the application using that port first."
        }

        Assert-NookActivation $Nook
        $release = Join-Path $Nook.Release 'bin\nook_desktop.bat'
        if (!(Test-Path -LiteralPath $release -PathType Leaf)) { throw 'Build the Desktop Lab release in out\desktop-provider first.' }
        # A previous child may still hold its inherited stderr handle. Never
        # truncate or reopen a previous launch's log files during a new launch.
        $logs = Join-Path $Nook.Root 'out\provider-startup'
        $attempt = Join-Path $logs ('start-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $attempt -ErrorAction Stop)
        $output = Join-Path $attempt 'stdout.log'
        $errors = Join-Path $attempt 'stderr.log'
        # Only retire our own old log files, best effort; never remove a live log.
        Get-ChildItem -LiteralPath $logs -Directory | Where-Object {
            $_.Name -cmatch '^start-[a-f0-9]{32}$' -and
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        } | Sort-Object CreationTimeUtc -Descending | Select-Object -Skip 4 | ForEach-Object {
            foreach ($name in 'stdout.log','stderr.log') {
                $file = Join-Path $_.FullName $name
                if (Test-Path -LiteralPath $file -PathType Leaf) {
                    Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
                }
            }
            if (!@(Get-ChildItem -LiteralPath $_.FullName -Force).Count) {
                Remove-Item -LiteralPath $_.FullName -ErrorAction SilentlyContinue
            }
        }
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = $env:ComSpec
        $start.Arguments = '/d /s /v:off /c ""%MENU_NOOK_RELEASE%" start 1>"%MENU_NOOK_OUTPUT%" 2>"%MENU_NOOK_ERRORS%""'
        $start.WorkingDirectory = $Nook.Root
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        # A packaged release must not inherit another release's boot paths.
        foreach ($key in @($start.EnvironmentVariables.Keys)) {
            if ($key -match '^RELEASE_') { $start.EnvironmentVariables.Remove($key) }
        }
        $start.EnvironmentVariables['MENU_NOOK_RELEASE'] = $release
        $start.EnvironmentVariables['MENU_NOOK_OUTPUT'] = $output
        $start.EnvironmentVariables['MENU_NOOK_ERRORS'] = $errors
        $start.EnvironmentVariables['RELEASE_DISTRIBUTION'] = 'none'
        $start.EnvironmentVariables['NOOK_EXAMPLE_TOKEN'] = $Enrollment.Token
        $start.EnvironmentVariables['MENU_NOOK_TRACE_DIR'] = Join-Path $Nook.Root 'out'
        $start.EnvironmentVariables['NOOK_EXAMPLE_PORT'] = [string]$Enrollment.Port
        $start.EnvironmentVariables['NOOK_EXAMPLE_INSTANCE'] = 'desktop-example'
        $start.EnvironmentVariables['NOOK_LIVEVIEW_PORT'] = '47291'
        $start.EnvironmentVariables['ERL_AFLAGS'] = '+S 2:2 +SDcpu 1'
        Write-Host "Provider startup logs: $attempt"
        $process = [Diagnostics.Process]::Start($start)
        $outcome = 'readiness deadline exceeded'
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(20)
            do {
                $view = Get-NookDemoView $Enrollment
                if ($view) {
                    $owners = @(Get-NookDemoListener $Enrollment)
                    if ($owners.Count -eq 1 -and (Test-NookPackagedDemo $Nook (Get-Process -Id $owners[0] -ErrorAction SilentlyContinue))) {
                        return $view
                    }
                    $outcome = 'unexpected listener identity'
                    break
                }
                if ($process.HasExited) {
                    $outcome = "launcher exited with code $($process.ExitCode)"
                    break
                }
                Start-Sleep -Milliseconds 200
            } while ([DateTime]::UtcNow -lt $deadline)
            if (!$process.HasExited) {
                # Roll back only the command process and descendants from this failed launch.
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                & $taskkill /PID $process.Id /T /F 2>$null | Out-Null
                [void]$process.WaitForExit(2000)
            }
        } finally {
            $process.Dispose()
        }
        Write-Host "Provider startup failed: $outcome"
        foreach ($path in $output,$errors) {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                Write-Host "=== $(Split-Path $path -Leaf) ($((Get-Item -LiteralPath $path).Length) bytes) ==="
                # Return startup diagnostics, never arbitrary captured evidence.
                Get-Content -LiteralPath $path -Tail 80 | Where-Object {
                    $_ -match 'jarvis_trace|error|failed|exception|crash|panic|cannot|could not|not found|denied|boot|pipe|^Usage:|^\*\* \('
                } | ForEach-Object {
                    Write-Host ($_.Replace($Enrollment.Token, '[redacted]'))
                }
            } else { Write-Host "No launch log created: $(Split-Path $path -Leaf)" }
        }
        throw "Desktop Lab did not start ($outcome). See $attempt."
    }
}

function Stop-NookDemo($Nook, $Enrollment) {
    if (!$Enrollment) { return }
    Invoke-NookDemoLifecycle {
        $owners = @(Get-NookDemoListener $Enrollment)
        if (!$owners) { return }
        if ($owners.Count -ne 1 -or !(Get-NookDemoView $Enrollment)) {
            throw 'The provider port is occupied by an unrecognized process. It was left running.'
        }
        $process = Get-Process -Id $owners[0] -ErrorAction SilentlyContinue
        if (!$process) { return }
        if (!(Test-NookPackagedDemo $Nook $process)) {
            throw 'The running provider is not this packaged Desktop Lab. Close it from the console that launched it.'
        }
        Stop-Process -InputObject $process
        if (!$process.WaitForExit(5000)) { throw 'The packaged Desktop Lab did not stop.' }
    }
}
