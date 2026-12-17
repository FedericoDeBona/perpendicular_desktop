# The hidden Windows 11 Start panel can retain mapped D3D11 resources.
# Ask only its own cloaked CoreWindow to close normally. Windows manages
# its replacement. Never terminate a process or close a visible window.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class StartPanel {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, IntPtr title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr window, int key, out int value, int size);
    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr window, int message, IntPtr wp, IntPtr lp);
}
'@
$expected = Join-Path ([Environment]::GetFolderPath('Windows')) 'SystemApps\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\StartMenuExperienceHost.exe'
$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
$zero = [IntPtr]::Zero
$window = $zero
for ($i = 0; $i -lt 128; $i++) {
    $window = [StartPanel]::FindWindowEx($zero, $window, 'Windows.UI.Core.CoreWindow', $zero)
    if ($window -eq $zero) { break }
    [uint32]$owner = 0
    if (![StartPanel]::GetWindowThreadProcessId($window, [ref]$owner)) { continue }
    $process = Get-Process -Id $owner -ErrorAction SilentlyContinue
    if (!$process -or $process.SessionId -ne $session -or $process.Path -ne $expected) { continue }

    # DWMWA_CLOAKED must report DWM_CLOAKED_SHELL. Fail closed on any race.
    $flags = 0
    if ([StartPanel]::DwmGetWindowAttribute($window, 14, [ref]$flags, 4) -ne 0 -or
        $flags -ne 2 -or [StartPanel]::GetForegroundWindow() -eq $window) { break }
    [uint32]$current = 0
    if (![StartPanel]::GetWindowThreadProcessId($window, [ref]$current) -or
        $current -ne $owner -or $process.HasExited) { break }
    if ([StartPanel]::PostMessage($window, 0x0010, $zero, $zero) -and $process.WaitForExit(2000)) {
        'released'
    }
    break
}
