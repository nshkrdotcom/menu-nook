$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class NookSmokeInput {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr processId);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint first, uint second, bool attach);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
}
'@
$form = [Windows.Forms.Form]::new()
$form.Text = 'Menu Nook input verification'
$form.Width = 420
$form.Height = 175
$label = [Windows.Forms.Label]::new()
$label.Dock = 'Top'
$label.Text = 'Temporary input test window'
$form.Controls.Add($label)
$box = [Windows.Forms.TextBox]::new()
$box.Dock = 'Bottom'
$form.Controls.Add($box)
$form.TopMost = $true
$initialPosition = [Windows.Forms.Cursor]::Position
function Focus-TestWindow {
    $form.Show()
    $other = [NookSmokeInput]::GetWindowThreadProcessId([NookSmokeInput]::GetForegroundWindow(), [IntPtr]::Zero)
    $current = [NookSmokeInput]::GetCurrentThreadId()
    $attached = $other -and $other -ne $current -and [NookSmokeInput]::AttachThreadInput($current, $other, $true)
    try {
        [void][NookSmokeInput]::SetForegroundWindow($form.Handle)
        $form.Activate()
        [Windows.Forms.Application]::DoEvents()
    } finally {
        if ($attached) { [void][NookSmokeInput]::AttachThreadInput($current, $other, $false) }
    }
    [NookSmokeInput]::GetForegroundWindow() -eq $form.Handle -and $box.Focus()
}
function Wait-TestWindowFocus {
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        if (Focus-TestWindow) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}
try {
    if (!(Wait-TestWindowFocus)) {
        throw 'The temporary test window was not focused.'
    }
    [Windows.Forms.SendKeys]::SendWait(('a' * 116))
    [Windows.Forms.SendKeys]::SendWait('^+p')
    $form.Text = 'Menu Nook input verification changed title'
    [Windows.Forms.Application]::DoEvents()
    [Windows.Forms.Cursor]::Position = $form.PointToScreen([Drawing.Point]::new(60, 60))
    if ([NookSmokeInput]::GetForegroundWindow() -eq $form.Handle) {
        [NookSmokeInput]::mouse_event(1, 5, 5, 0, [UIntPtr]::Zero)
        [NookSmokeInput]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
        [NookSmokeInput]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
    }
    [Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 250
    $form.Hide()
    [Windows.Forms.Application]::DoEvents()
    Start-Sleep -Seconds 2
    if (Wait-TestWindowFocus) {
        [Windows.Forms.SendKeys]::SendWait('b')
    }
} finally {
    $form.Dispose()
    [Windows.Forms.Cursor]::Position = $initialPosition
}
