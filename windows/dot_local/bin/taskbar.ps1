# Hide or restore the Windows taskbar (Zebar + Flow Launcher replace it).
#   taskbar.ps1 hide   - hide the taskbar on all monitors
#   taskbar.ps1 show   - stop any watcher and restore the normal taskbar
#   taskbar.ps1 watch  - hide, and keep it hidden while GlazeWM runs; once GlazeWM is gone,
#                        restore the taskbar and exit. Also restarts Zebar and re-applies the
#                        wallpaper once the monitor setup has settled after a change, after
#                        applying the desktop's monitor layout (see ApplyLayout, RestartZebar,
#                        ApplyWallpaper), and starts Zebar again if it has crashed
#
# Hiding = auto-hide (frees the work area) + hidden taskbar windows. A hidden auto-hide taskbar
# does not slide back in at the screen edge. Re-sending the auto-hide state, however, makes
# Explorer show the taskbar, so it is only sent when auto-hide is actually off.
param([ValidateSet('hide', 'show', 'watch')][string]$Action = 'hide')

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Management -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Management;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

public static class Taskbar {
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    struct APPBARDATA { public int cbSize; public IntPtr hWnd; public uint uCallbackMessage; public uint uEdge; public RECT rc; public IntPtr lParam; }
    delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);

    [DllImport("shell32.dll")] static extern IntPtr SHAppBarMessage(uint msg, ref APPBARDATA data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder name, int max);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc fn, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr hook);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    delegate bool MonitorEnumProc(IntPtr monitor, IntPtr hdc, ref RECT rect, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc fn, IntPtr data);

    const uint ABM_GETSTATE = 0x4, ABM_SETSTATE = 0xA;
    const int ABS_AUTOHIDE = 1, ABS_ALWAYSONTOP = 2, SW_HIDE = 0, SW_SHOW = 5;
    const uint EVENT_OBJECT_SHOW = 0x8002, WINEVENT_OUTOFCONTEXT = 0;

    // Zebar's systray provider creates its own "Shell_TrayWnd" to receive tray icons,
    // so only windows owned by explorer.exe are the real taskbar.
    static bool IsExplorer(IntPtr hwnd) {
        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        try { return Process.GetProcessById((int)pid).ProcessName.Equals("explorer", StringComparison.OrdinalIgnoreCase); }
        catch { return false; }
    }

    static IntPtr MainTray() {
        IntPtr w = IntPtr.Zero;
        while ((w = FindWindowEx(IntPtr.Zero, w, "Shell_TrayWnd", null)) != IntPtr.Zero)
            if (IsExplorer(w)) return w;
        return IntPtr.Zero;
    }

    static List<IntPtr> Windows() {
        var list = new List<IntPtr>();
        IntPtr tray = MainTray();
        if (tray != IntPtr.Zero) list.Add(tray);
        IntPtr w = IntPtr.Zero;
        while ((w = FindWindowEx(IntPtr.Zero, w, "Shell_SecondaryTrayWnd", null)) != IntPtr.Zero)
            if (IsExplorer(w)) list.Add(w);
        return list;
    }

    static bool IsTaskbar(IntPtr hwnd) {
        var sb = new StringBuilder(64);
        GetClassName(hwnd, sb, sb.Capacity);
        string c = sb.ToString();
        return c == "Shell_TrayWnd" || c == "Shell_SecondaryTrayWnd";
    }

    static APPBARDATA Data() {
        var d = new APPBARDATA();
        d.cbSize = Marshal.SizeOf(d);
        d.hWnd = MainTray();
        return d;
    }

    static void SetAutoHide(bool on) {
        var d = Data();
        if (d.hWnd == IntPtr.Zero) return;
        bool isOn = (SHAppBarMessage(ABM_GETSTATE, ref d).ToInt64() & ABS_AUTOHIDE) != 0;
        if (isOn == on) return;  // re-sending pops the taskbar up
        d.lParam = (IntPtr)(on ? ABS_AUTOHIDE : ABS_ALWAYSONTOP);
        SHAppBarMessage(ABM_SETSTATE, ref d);
    }

    public static void Hide() {
        SetAutoHide(true);
        foreach (var w in Windows()) ShowWindow(w, SW_HIDE);
    }

    public static void Show() {
        foreach (var w in Windows()) ShowWindow(w, SW_SHOW);
        SetAutoHide(false);
    }

    static readonly WinEventProc OnShow = (hook, ev, hwnd, idObject, idChild, thread, time) => {
        if (idObject == 0 && hwnd != IntPtr.Zero && IsTaskbar(hwnd)) ShowWindow(hwnd, SW_HIDE);
    };

    static bool PortInUse(int port) {
        foreach (var ep in IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners())
            if (ep.Port == port) return true;
        return false;
    }

    // Monitor rectangles; changes when a monitor is (dis)connected, rearranged or rescaled
    static string Displays() {
        var sb = new StringBuilder();
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr m, IntPtr hdc, ref RECT r, IntPtr d) => {
            sb.AppendFormat("{0},{1},{2},{3};", r.Left, r.Top, r.Right, r.Bottom);
            return true;
        }, IntPtr.Zero);
        return sb.ToString();
    }

    // Zebar's bar reserves the top of its monitor (an appbar), which GlazeWM tiles around. Zebar
    // re-creates the bar when it sees a monitor change, but it may do so before Windows has
    // finished switching (e.g. the laptop screen becoming primary when an external monitor is
    // unplugged), reserving space at stale coordinates and never correcting it: windows then
    // cover the bar. A restart once things have settled re-creates it in the right place.
    // Helpers Zebar's widgets start (clickwatch/power/bluetooth.ps1) inherit its server socket
    // (127.0.0.1:6124). One still running when the new Zebar starts keeps it from opening its
    // server, and its widgets then show "can't reach this page": stop them and wait for the port.
    static void RestartZebar() {
        foreach (var p in Process.GetProcessesByName("zebar")) {
            try { p.Kill(); p.WaitForExit(3000); } catch { }
        }
        try {
            using (var search = new ManagementObjectSearcher("SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name='powershell.exe'"))
                foreach (ManagementObject o in search.Get()) {
                    string cmd = o["CommandLine"] as string ?? "";
                    if (!Regex.IsMatch(cmd, @"[\\/]\.local[\\/]bin[\\/](clickwatch|power|bluetooth)\.ps1")) continue;
                    try { Process.GetProcessById(Convert.ToInt32(o["ProcessId"])).Kill(); } catch { }
                }
        } catch { }
        for (int i = 0; i < 50 && PortInUse(6124); i++) Thread.Sleep(200);
        string exe = Environment.ExpandEnvironmentVariables(@"%ProgramFiles%\glzr.io\Zebar\zebar.exe");
        try { Process.Start(new ProcessStartInfo(exe) { UseShellExecute = true }); } catch { }
    }

    // Wallpapers are per monitor, and wallpaper.ps1 only sets the monitors attached when it runs:
    // a monitor seen for the first time (e.g. the XREAL glasses) gets Windows' default (Spotlight).
    // Re-applying the current selection covers it, and picks portrait/landscape after a rotation.
    static void ApplyWallpaper() {
        string script = Environment.ExpandEnvironmentVariables(@"%USERPROFILE%\.local\bin\wallpaper.ps1");
        try {
            Process.Start(new ProcessStartInfo("powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\" apply") {
                UseShellExecute = false, CreateNoWindow = true });
        } catch { }
    }

    // The desktop's monitor layout (display.ps1; not deployed on the laptop): e.g. the XREAL glasses
    // as the only display while they are connected. Waits for it, so the layout has settled after.
    static void ApplyLayout() {
        string script = Environment.ExpandEnvironmentVariables(@"%USERPROFILE%\.local\bin\display.ps1");
        if (!File.Exists(script)) return;
        try {
            using (var p = Process.Start(new ProcessStartInfo("powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"") {
                UseShellExecute = false, CreateNoWindow = true }))
                p.WaitForExit(30000);
        } catch { }
    }

    // Re-hides the taskbar the moment Explorer shows it, until GlazeWM exits
    public static void Watch() {
        Hide();
        uint hookedPid = 0;
        IntPtr hook = IntPtr.Zero;

        // The monitors may have changed while nothing was watching (e.g. glasses plugged in before logon)
        ApplyLayout();
        string displays = Displays();
        var displaysChangedAt = DateTime.MinValue;  // MinValue: no restart pending
        var zebarSeenAt = DateTime.Now;
        var lastCheck = DateTime.MinValue;
        while (true) {
            Application.DoEvents();  // delivers the WinEvent callbacks
            Thread.Sleep(20);
            if ((DateTime.Now - lastCheck).TotalSeconds < 1) continue;
            lastCheck = DateTime.Now;
            if (Process.GetProcessesByName("glazewm").Length == 0) break;

            // (Re)hook Explorer's show events when it (re)starts; only Explorer's events
            uint pid = 0;
            IntPtr tray = MainTray();
            if (tray != IntPtr.Zero) GetWindowThreadProcessId(tray, out pid);
            if (pid != 0 && pid != hookedPid) {
                if (hook != IntPtr.Zero) UnhookWinEvent(hook);
                hook = SetWinEventHook(EVENT_OBJECT_SHOW, EVENT_OBJECT_SHOW, IntPtr.Zero, OnShow, pid, 0, WINEVENT_OUTOFCONTEXT);
                hookedPid = pid;
                Hide();
            }

            // Safety net (e.g. new taskbar windows after an Explorer restart)
            SetAutoHide(true);
            foreach (var w in Windows()) if (IsWindowVisible(w)) ShowWindow(w, SW_HIDE);

            // Apply the monitor layout, then restart Zebar and re-apply the wallpaper, 6 s after the
            // last monitor change (once for a burst of changes). If the layout changed the monitors,
            // wait for that change to settle instead.
            string now = Displays();
            if (now != displays) { displays = now; displaysChangedAt = DateTime.Now; }
            if (displaysChangedAt != DateTime.MinValue && (DateTime.Now - displaysChangedAt).TotalSeconds >= 6) {
                ApplyLayout();
                now = Displays();
                if (now != displays) { displays = now; displaysChangedAt = DateTime.Now; continue; }
                displaysChangedAt = DateTime.MinValue;
                RestartZebar();
                ApplyWallpaper();
                zebarSeenAt = DateTime.Now;
            }

            // Zebar can crash (it once did on going to sleep) and nothing else starts it again:
            // restart it once it has been gone for 10 s (GlazeWM starts it at logon, so not sooner)
            if (Process.GetProcessesByName("zebar").Length > 0) zebarSeenAt = DateTime.Now;
            else if (displaysChangedAt == DateTime.MinValue && (DateTime.Now - zebarSeenAt).TotalSeconds >= 10) {
                RestartZebar();
                zebarSeenAt = DateTime.Now;
            }
        }
        if (hook != IntPtr.Zero) UnhookWinEvent(hook);
        Show();
    }
}
'@

function Stop-Watchers {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'taskbar\.ps1"?\s+watch' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

switch ($Action) {
    'hide' { [Taskbar]::Hide() }
    'show' { Stop-Watchers; [Taskbar]::Show() }
    'watch' { Stop-Watchers; [Taskbar]::Watch() }
}
