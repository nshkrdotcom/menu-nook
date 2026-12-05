param(
    [string]$RepositoryRoot = (Split-Path $PSScriptRoot),
    [ValidateSet('Window', 'Status', 'StartBoth', 'StartTray', 'StopTray', 'StartDashboard',
        'StopDashboard', 'OpenDashboard')]
    [string]$Action = 'Window'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'nook-lifecycle.ps1')
$nook = New-NookContext $RepositoryRoot

function Get-ControlState {
    $enrollment = Get-NookDemoEnrollment $nook
    $view = Get-NookDemoView $enrollment
    [pscustomobject]@{
        TrayRunning = [bool](Get-NookTrayProcess (Get-NookTrayWindow))
        DashboardEnrolled = [bool]$enrollment
        ProviderRunning = [bool]$view
        DashboardUrl = Get-NookDashboardUrl $view
    }
}

function Invoke-ControlAction([string]$Command) {
    switch ($Command) {
        'StartBoth' {
            $enrollment = Get-NookDemoEnrollment $nook
            [void](Start-NookDemo $nook $enrollment)
            Start-NookTray $nook
        }
        'StartTray' { Start-NookTray $nook }
        'StopTray' { Stop-NookTray $nook }
        'StartDashboard' { [void](Start-NookDemo $nook (Get-NookDemoEnrollment $nook)) }
        'StopDashboard' { Stop-NookDemo $nook (Get-NookDemoEnrollment $nook) }
        'OpenDashboard' {
            $view = Start-NookDemo $nook (Get-NookDemoEnrollment $nook)
            $url = Get-NookDashboardUrl $view
            if (!$url) { throw 'Desktop Lab is running, but its dashboard is unavailable.' }
            $browser = [Diagnostics.ProcessStartInfo]::new($url)
            $browser.UseShellExecute = $true
            $opened = [Diagnostics.Process]::Start($browser)
            if ($opened) { $opened.Dispose() }
        }
    }
}

if ($Action -ne 'Window') {
    Invoke-ControlAction $Action
    Get-ControlState
    return
}

# Opt this UI thread into per-monitor DPI awareness before creating any windows.
$previousDpiContext = [NookLifecycle]::SetThreadDpiAwarenessContext([IntPtr](-4))
Add-Type -AssemblyName System.Windows.Forms
[Windows.Forms.Application]::EnableVisualStyles()

$form = [Windows.Forms.Form]::new()
$form.Text = 'Menu Nook Control'
$form.Font = [Drawing.Font]::new('Segoe UI', 10)
$form.AutoScaleMode = 'Font'
$form.AutoSize = $true
$form.AutoSizeMode = 'GrowAndShrink'
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$layout = [Windows.Forms.TableLayoutPanel]::new()
$layout.AutoSize = $true
$layout.AutoSizeMode = 'GrowAndShrink'
$layout.Dock = 'Fill'
$layout.Padding = [Windows.Forms.Padding]::new(14, 12, 14, 12)
$layout.ColumnCount = 3
$layout.RowCount = 5
foreach ($column in 1..3) {
    [void]$layout.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
}
foreach ($row in 1..5) {
    [void]$layout.RowStyles.Add([Windows.Forms.RowStyle]::new('AutoSize'))
}
$form.Controls.Add($layout)
$iconPath = Join-Path $nook.Install 'menu-nook.ico'
$controlIcons = @([IntPtr]::Zero, [IntPtr]::Zero)

function Update-ControlIcon {
    if (!(Test-Path -LiteralPath $iconPath -PathType Leaf)) { return }
    $window = $form.Handle
    $dpi = [NookLifecycle]::GetDpiForWindow($window)

    # Set the small title-bar icon and large taskbar icon independently.
    $metrics = @(49, 11) # SM_CXSMICON, SM_CXICON
    foreach ($kind in 0, 1) {
        $size = [NookLifecycle]::GetSystemMetricsForDpi($metrics[$kind], $dpi)
        $icon = [NookLifecycle]::LoadImage([IntPtr]::Zero, $iconPath, 1, $size, $size, 16) # IMAGE_ICON, LR_LOADFROMFILE
        if ($icon -eq [IntPtr]::Zero) { continue }
        [void][NookLifecycle]::SendMessageW($window, 0x80, [IntPtr]$kind, $icon) # WM_SETICON
        if ($controlIcons[$kind] -ne [IntPtr]::Zero) { [void][NookLifecycle]::DestroyIcon($controlIcons[$kind]) }
        $controlIcons[$kind] = $icon
    }
}

function Add-ControlLabel([string]$Text, [int]$Row) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.AutoSize = $true
    $label.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 6)
    $layout.Controls.Add($label, 0, $Row)
    $layout.SetColumnSpan($label, 3)
    $label
}

function Add-ControlButton([string]$Text, [string]$Command, [int]$Column, [int]$Row, [int]$TopMargin = 0) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.Tag = $Command
    $button.AutoSize = $true
    $button.AutoSizeMode = 'GrowAndShrink'
    $button.Padding = [Windows.Forms.Padding]::new(9, 3, 9, 3)
    $rightMargin = if ($Column -eq 2) { 0 } else { 7 }
    $button.Margin = [Windows.Forms.Padding]::new(0, $TopMargin, $rightMargin, 0)
    $button.Anchor = 'Left, Right'
    $button.Add_Click({
        param($sender, $eventArgs)
        $form.UseWaitCursor = $true
        try {
            Invoke-ControlAction $sender.Tag
        } catch {
            [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Menu Nook Control',
                'OK', 'Warning')
        } finally {
            Update-ControlWindow
            $form.UseWaitCursor = $false
        }
    })
    $layout.Controls.Add($button, $Column, $Row)
    $button
}

$trayStatus = Add-ControlLabel 'Menu Nook tray' 0
$trayStart = Add-ControlButton 'Start tray' 'StartTray' 0 1
$trayStop = Add-ControlButton 'Stop tray' 'StopTray' 1 1
$dashboardPrefix = 'Dashboard: '
$dashboardStatus = [Windows.Forms.LinkLabel]::new()
$dashboardStatus.AutoSize = $true
$dashboardStatus.Margin = [Windows.Forms.Padding]::new(0, 12, 0, 6)
$dashboardStatus.TabStop = $false
$layout.Controls.Add($dashboardStatus, 0, 2)
$layout.SetColumnSpan($dashboardStatus, 3)
$dashboardStart = Add-ControlButton 'Start dashboard' 'StartDashboard' 0 3
$dashboardStop = Add-ControlButton 'Stop dashboard' 'StopDashboard' 1 3
$dashboardOpen = Add-ControlButton 'Open dashboard' 'OpenDashboard' 2 3
$dashboardStatus.Add_LinkClicked({ $dashboardOpen.PerformClick() })
$startBoth = Add-ControlButton 'Start both' 'StartBoth' 0 4 12
[void](Add-ControlButton 'Refresh' 'Status' 2 4 12)

function Update-ControlWindow {
    $trayRunning = [bool](Get-NookTrayProcess (Get-NookTrayWindow))
    $trayStatus.Text = if ($trayRunning) { 'Menu Nook tray: running' } else { 'Menu Nook tray: stopped' }
    $trayStart.Enabled = !$trayRunning
    $trayStop.Enabled = $trayRunning
    $dashboardStatus.Links.Clear()
    $dashboardStatus.TabStop = $false

    try {
        $enrollment = Get-NookDemoEnrollment $nook
        $view = Get-NookDemoView $enrollment
        $url = Get-NookDashboardUrl $view
        $managed = $false
        if ($view) {
            $owners = @(Get-NookDemoListener $enrollment)
            if ($owners.Count -eq 1) {
                $managed = Test-NookPackagedDemo $nook (Get-Process -Id $owners[0] -ErrorAction SilentlyContinue)
            }
        }
        $dashboardStatus.Text = if ($url) { "$dashboardPrefix$url" }
        elseif ($view) { 'Dashboard: provider running, page unavailable' }
        elseif ($enrollment) { 'Dashboard: stopped or unreachable' }
        else { 'Dashboard: Desktop Lab is not installed' }
        $dashboardStart.Enabled = [bool]$enrollment -and !$view
        if ($view -and !$managed) { $dashboardStatus.Text += ' (started elsewhere)' }
        if ($url) {
            [void]$dashboardStatus.Links.Add($dashboardPrefix.Length, $url.Length)
            $dashboardStatus.TabStop = $true
        }
        $dashboardStop.Enabled = $managed
        $dashboardOpen.Enabled = [bool]$enrollment -and (!$view -or [bool]$url)
        $startBoth.Enabled = [bool]$enrollment -and (!$trayRunning -or !$view)
    } catch {
        $dashboardStatus.Text = 'Dashboard: enrollment is invalid'
        $dashboardStart.Enabled = $dashboardStop.Enabled = $dashboardOpen.Enabled = $startBoth.Enabled = $false
    }
}

$form.Add_Shown({ Update-ControlIcon; Update-ControlWindow })
$form.Add_DpiChanged({ Update-ControlIcon })
$form.Add_Activated({ Update-ControlWindow })
try {
    [void]$form.ShowDialog()
} finally {
    $form.Dispose()
    foreach ($icon in $controlIcons) {
        if ($icon -ne [IntPtr]::Zero) { [void][NookLifecycle]::DestroyIcon($icon) }
    }
    if ($previousDpiContext -ne [IntPtr]::Zero) {
        [void][NookLifecycle]::SetThreadDpiAwarenessContext($previousDpiContext)
    }
}
