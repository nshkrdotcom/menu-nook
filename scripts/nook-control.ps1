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

if (!(Test-Path -LiteralPath $nook.Tray -PathType Leaf)) { throw 'Install Menu Nook first.' }
& $nook.Tray --control
