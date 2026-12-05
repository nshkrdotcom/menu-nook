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

Add-Type -AssemblyName System.Windows.Forms
[Windows.Forms.Application]::EnableVisualStyles()

$form = [Windows.Forms.Form]::new()
$form.Text = 'Menu Nook Control'
$form.Font = [Drawing.Font]::new('Segoe UI', 10)
$form.AutoScaleMode = 'Font'
$form.ClientSize = [Drawing.Size]::new(494, 242)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
if (Test-Path -LiteralPath $nook.Tray) {
    $form.Icon = [Drawing.Icon]::ExtractAssociatedIcon($nook.Tray)
}

function Add-ControlLabel([string]$Text, [int]$X, [int]$Y) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.AutoSize = $true
    $label.Location = [Drawing.Point]::new($X, $Y)
    $form.Controls.Add($label)
    $label
}

function Add-ControlButton([string]$Text, [string]$Command, [int]$X, [int]$Y, [int]$Width = 140) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.Tag = $Command
    $button.Location = [Drawing.Point]::new($X, $Y)
    $button.Size = [Drawing.Size]::new($Width, 34)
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
    $form.Controls.Add($button)
    $button
}

$trayStatus = Add-ControlLabel 'Menu Nook tray' 20 18
$trayStart = Add-ControlButton 'Start tray' 'StartTray' 20 47
$trayStop = Add-ControlButton 'Stop tray' 'StopTray' 169 47
$dashboardPrefix = 'Dashboard: '
$dashboardStatus = [Windows.Forms.LinkLabel]::new()
$dashboardStatus.AutoSize = $true
$dashboardStatus.Location = [Drawing.Point]::new(20, 99)
$dashboardStatus.TabStop = $false
$form.Controls.Add($dashboardStatus)
$dashboardStart = Add-ControlButton 'Start dashboard' 'StartDashboard' 20 128
$dashboardStop = Add-ControlButton 'Stop dashboard' 'StopDashboard' 169 128
$dashboardOpen = Add-ControlButton 'Open dashboard' 'OpenDashboard' 318 128 155
$dashboardStatus.Add_LinkClicked({ $dashboardOpen.PerformClick() })
$startBoth = Add-ControlButton 'Start both' 'StartBoth' 20 187
[void](Add-ControlButton 'Refresh' 'Status' 363 187 110)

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

$form.Add_Shown({ Update-ControlWindow })
$form.Add_Activated({ Update-ControlWindow })
try {
    [void]$form.ShowDialog()
} finally {
    $form.Dispose()
}
