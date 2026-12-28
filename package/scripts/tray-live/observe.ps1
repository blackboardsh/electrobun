# Private CI diagnostic. The launcher is the sole process started here.
param(
    [Parameter(Mandatory)][string] $Bundle,
    [Parameter(Mandatory)][string] $Scratch,
    [Parameter(Mandatory)][string] $Report,
    [switch] $ExpectAbsent
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true') { throw 'Requires the disposable Windows CI desktop' }

# Managed P/Invoke calls only. In particular, do not open a shell menu, inspect
# taskbar buttons, send messages to another process or synthesize input.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SparkTrayProbe {
    [StructLayout(LayoutKind.Sequential)]
    struct NotifyID { public uint cbSize; public IntPtr hWnd; public uint uID; public Guid guidItem; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int left, top, right, bottom; }

    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();
    [DllImport("user32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string text);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern int GetClassNameW(IntPtr hwnd, StringBuilder text, int capacity);
    [DllImport("user32.dll", ExactSpelling=true)] static extern uint GetWindowLongW(IntPtr hwnd, int index);
    [DllImport("shell32.dll", ExactSpelling=true)]
    static extern int Shell_NotifyIconGetRect(ref NotifyID id, out Rect rect);

    [DllImport("kernel32.dll", SetLastError=true)]
    static extern uint GetProcessId(SafeHandle process);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern uint WaitForSingleObject(SafeHandle process, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetExitCodeProcess(SafeHandle process, out uint code);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetProcessTimes(SafeHandle process, out long created, out long exited,
                                      out long kernel, out long user);

    public static long[] ChildExit(SafeHandle process, uint pid) {
        if (GetProcessId(process) != pid) throw new InvalidOperationException("Spark PID mismatch");
        uint wait = WaitForSingleObject(process, 3000);
        if (wait == 258) throw new TimeoutException("Spark did not exit after the launcher");
        if (wait != 0 || !GetExitCodeProcess(process, out uint code) ||
            !GetProcessTimes(process, out long created, out long exited, out _, out _))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        if (created <= 0 || exited < created) throw new InvalidOperationException("Invalid Spark process times");
        return new long[] { code, created, exited };
    }

    static bool Owns(IntPtr h, uint pid) {
        return h != IntPtr.Zero && GetWindowThreadProcessId(h, out uint owner) != 0 && owner == pid;
    }
    public static bool Frameless(IntPtr h, uint pid) {
        if (!Owns(h, pid) || !IsWindowVisible(h)) return false;
        var name = new StringBuilder(64);
        if (GetClassNameW(h, name, 64) == 0 || name.ToString() != "BasicWindowClass") return false;
        uint style = GetWindowLongW(h, -16);
        return (style & 0x80000000u) != 0 && (style & 0x00c80000u) == 0; // WS_POPUP, no caption or system menu
    }
    public static IntPtr TrayWindow(uint pid) {
        // NativeWrapper creates an HWND_MESSAGE, absent from EnumWindows.
        // Filter by its exact class and title, then retain only our own PID.
        IntPtr h = IntPtr.Zero;
        for (int i = 0; i < 128; ++i) {
            h = FindWindowExW(new IntPtr(-3), h, "TrayWindowClass", "TrayWindow");
            if (h == IntPtr.Zero || Owns(h, pid)) return h;
        }
        throw new InvalidOperationException("Too many matching notification windows");
    }
    public static int[] Bounds(IntPtr hwnd, uint pid) {
        if (!Owns(hwnd, pid)) throw new InvalidOperationException("Tray owner changed");
        var id = new NotifyID { cbSize = (uint)Marshal.SizeOf<NotifyID>(), hWnd = hwnd, uID = 1, guidItem = Guid.Empty };
        int hr = Shell_NotifyIconGetRect(ref id, out Rect r);
        return new int[]{ hr, r.left, r.top, r.right, r.bottom };
    }
}
'@

$bin = Join-Path $Bundle 'bin'
$launcherPath = (Resolve-Path -LiteralPath (Join-Path $bin 'launcher.exe')).Path
$sparkPath = (Resolve-Path -LiteralPath (Join-Path $bin 'spark.exe')).Path
$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
$evidence = [ordered]@{
    status = 'failed'
    session = $session
    launcherPid = $null
    sparkPid = $null
    sparkExitCode = $null
    sparkCreatedFiletime = $null
    sparkExitedFiletime = $null
    sparkElapsedMs = $null
    frameless = $false
    trayWindow = $null
    trayId = 1
    probes = 0
    samples = 0
    lastHresult = $null
    lastRect = $null
    exitCode = $null
}
$launcher = $null
$spark = $null
$sparkHandle = $null
try {
    if ($session -eq 0 -or [SparkTrayProbe]::GetShellWindow() -eq [IntPtr]::Zero) {
        $evidence.status = 'inconclusive-no-interactive-shell'
        throw 'Run in the disposable interactive Explorer session'
    }
    $start = [Diagnostics.ProcessStartInfo]::new($launcherPath)
    $start.WorkingDirectory = $bin
    $start.UseShellExecute = $false
    foreach ($key in @('APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP')) {
        $folder = Join-Path $Scratch $key
        [void][IO.Directory]::CreateDirectory($folder)
        $start.Environment[$key] = $folder
    }
    # Refuse a loose payload or an install that would trigger shell integration.
    $version = Get-Content -LiteralPath (Join-Path $Bundle 'Resources/version.json') -Raw | ConvertFrom-Json
    $root = Join-Path -Path ($start.Environment['LOCALAPPDATA']) -ChildPath $version.identifier -AdditionalChildPath $version.channel
    if ($Bundle -ne (Join-Path $root 'app')) { throw 'Unexpected staged install path' }
    foreach ($record in @('uninstall.exe', '.electrobun-uninstall.json')) {
        if (!(Test-Path -LiteralPath (Join-Path $root $record) -PathType Leaf)) {
            throw "Missing staged install record: $record"
        }
    }
    $launcher = [Diagnostics.Process]::Start($start)
    $evidence.launcherPid = $launcher.Id
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 35 -and !$launcher.HasExited) {
        if ($null -eq $spark) {
            $filter = "ParentProcessId=$($launcher.Id) AND Name='spark.exe'"
            $children = @(Get-CimInstance -ClassName Win32_Process -Filter $filter -Property ProcessId,ExecutablePath -OperationTimeoutSec 3)
            if ($children.Count -gt 1) { throw 'Ambiguous launcher child' }
            if ($children.Count -eq 1) {
                if ($children[0].ExecutablePath -ne $sparkPath) { throw 'Wrong child path' }
                $candidate = [Diagnostics.Process]::GetProcessById($children[0].ProcessId)
                # GetProcessById alone need not retain an OS handle. Open it while
                # Spark is alive so its exit record survives the launcher's exit.
                # The Process object owns this handle until Dispose in finally.
                try {
                    $sparkHandle = $candidate.SafeHandle
                    if ($candidate.SessionId -ne $session -or $candidate.MainModule.FileName -ne $sparkPath) { throw 'Wrong process identity' }
                } catch {
                    $candidate.Dispose()
                    throw
                }
                $spark = $candidate
                $evidence.sparkPid = $spark.Id
            }
        }
        if ($null -ne $spark) {
            $spark.Refresh()
            if ($spark.HasExited) { break }
            if ([SparkTrayProbe]::Frameless($spark.MainWindowHandle, $spark.Id)) {
                $evidence.frameless = $true
                $evidence.probes++
                $icon = [SparkTrayProbe]::TrayWindow($spark.Id)
                if ($icon -ne [IntPtr]::Zero) {
                    if ($null -ne $evidence.trayWindow -and $evidence.trayWindow -ne $icon.ToInt64()) { throw 'Tray owner changed' }
                    $evidence.trayWindow = $icon.ToInt64()
                    $r = [SparkTrayProbe]::Bounds($icon, $spark.Id)
                    $evidence.lastHresult = $r[0]
                    $evidence.lastRect = $r[1..4]
                    if ($r[0] -eq 0 -and $r[3] -gt $r[1] -and $r[4] -gt $r[2]) {
                        $evidence.samples++
                        if ($evidence.samples -eq 3) { break }
                    } else {
                        $evidence.samples = 0
                    }
                }
            }
        }
        Start-Sleep -Milliseconds 250
    }
    # The guest requests a normal quit itself. No interaction with the icon.
    if (!$launcher.WaitForExit(20000)) { throw 'Timed out waiting for guest-initiated exit' }
    $evidence.exitCode = $launcher.ExitCode
    if ($null -eq $spark) { throw 'No Spark child observed' }
    $result = [SparkTrayProbe]::ChildExit($sparkHandle, $spark.Id)
    $evidence.sparkExitCode = $result[0]
    # Keep the launcher's FILETIME precision across the JSON round trip.
    $evidence.sparkCreatedFiletime = $result[1].ToString()
    $evidence.sparkExitedFiletime = $result[2].ToString()
    $evidence.sparkElapsedMs = ($result[2] - $result[1]) / 10000
    if ($launcher.ExitCode -ne 0) { throw "Launcher exited $($launcher.ExitCode)" }
    if ($evidence.sparkExitCode -ne 0) { throw "Spark exited $($evidence.sparkExitCode)" }
    if (!$evidence.frameless) { throw 'No visible frameless Hello Spark window' }
    if ($ExpectAbsent) {
        if ($null -ne $evidence.trayWindow -or $evidence.samples -ne 0 -or $evidence.probes -lt 3) {
            throw 'Expected the control to have no tray in a visible, frameless app'
        }
        $evidence.status = 'passed'
        return
    }
    if ($null -eq $evidence.trayWindow) { throw 'No fallback tray window for this Spark PID' }
    if ($evidence.samples -lt 3) {
        $evidence.status = 'inconclusive-no-shell-rectangle'
        throw 'The shell did not confirm icon bounds. A hidden owner window alone is insufficient.'
    }
    $evidence.status = 'passed'
} finally {
    # Only this directly launched, unique application tree is ever eligible.
    if ($null -ne $launcher -and !$launcher.HasExited) {
        $launcher.Kill($true)
        [void]$launcher.WaitForExit(5000)
    }
    if ($null -ne $spark -and !$spark.HasExited -and $spark.MainModule.FileName -eq $sparkPath) {
        $spark.Kill()
        [void]$spark.WaitForExit(5000)
    }
    if ($null -ne $spark) { $spark.Dispose() }
    if ($null -ne $launcher) { $launcher.Dispose() }
    $evidence | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Report -Encoding utf8
}
