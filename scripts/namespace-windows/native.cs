using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class NamespaceDesktopNative {
    [StructLayout(LayoutKind.Sequential)] struct WtsSession {
        public int Id; public IntPtr Station; public int State;
    }
    public sealed class Session {
        public int Id; public string Station; public int State;
        public string User; public string Domain;
    }
    [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);
    [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSQuerySessionInformationW(IntPtr server, int session, int kind, out IntPtr buffer, out int bytes);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr memory);
    [DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern IntPtr GetProcessWindowStation();
    [DllImport("user32.dll")] static extern IntPtr GetThreadDesktop(uint thread);
    [DllImport("user32.dll", SetLastError=true)] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool GetUserObjectInformationW(IntPtr handle, int index, StringBuilder value, int length, out int needed);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowW(string className, string title);
    [StructLayout(LayoutKind.Sequential)] struct SystemInfo {
        public ushort Architecture, Reserved; public uint PageSize;
        public IntPtr MinimumAddress, MaximumAddress; public UIntPtr ProcessorMask;
        public uint ProcessorCount, ProcessorType, AllocationGranularity;
        public ushort ProcessorLevel, ProcessorRevision;
    }
    [DllImport("kernel32.dll")] static extern void GetNativeSystemInfo(out SystemInfo info);
    public static string NativeArchitecture() {
        SystemInfo info; GetNativeSystemInfo(out info);
        return info.Architecture == 9 ? "x64" : info.Architecture == 12 ? "arm64" : "architecture-" + info.Architecture;
    }
    static string Query(int session, int kind) {
        IntPtr buffer; int bytes;
        if (!WTSQuerySessionInformationW(IntPtr.Zero, session, kind, out buffer, out bytes)) return "";
        try { return Marshal.PtrToStringUni(buffer) ?? ""; } finally { WTSFreeMemory(buffer); }
    }
    public static Session[] Sessions() {
        IntPtr buffer; int count;
        if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out buffer, out count)) throw new Win32Exception();
        try {
            var result = new List<Session>();
            int size = Marshal.SizeOf(typeof(WtsSession));
            for (int i = 0; i < count; i++) {
                var value = (WtsSession)Marshal.PtrToStructure(IntPtr.Add(buffer, i * size), typeof(WtsSession));
                result.Add(new Session { Id = value.Id, Station = Marshal.PtrToStringUni(value.Station), State = value.State, User = Query(value.Id, 5), Domain = Query(value.Id, 7) });
            }
            return result.ToArray();
        } finally { WTSFreeMemory(buffer); }
    }
    static string ObjectName(IntPtr handle) {
        var value = new StringBuilder(512); int needed;
        return GetUserObjectInformationW(handle, 2, value, value.Capacity * 2, out needed) ? value.ToString() : "error:" + Marshal.GetLastWin32Error();
    }
    public static string WindowStation() { return ObjectName(GetProcessWindowStation()); }
    public static string ThreadDesktop() { return ObjectName(GetThreadDesktop(GetCurrentThreadId())); }
    public static string InputDesktop() {
        IntPtr desktop = OpenInputDesktop(0, false, 1);
        if (desktop == IntPtr.Zero) return "error:" + Marshal.GetLastWin32Error();
        try { return ObjectName(desktop); } finally { CloseDesktop(desktop); }
    }
    [StructLayout(LayoutKind.Sequential)] struct KeyboardInput {
        public ushort Key, Scan; public uint Flags, Time; public UIntPtr Extra;
    }
    [StructLayout(LayoutKind.Sequential)] struct MouseInput {
        public int X, Y; public uint Data, Flags, Time; public UIntPtr Extra;
    }
    [StructLayout(LayoutKind.Explicit)] struct InputUnion {
        [FieldOffset(0)] public KeyboardInput Keyboard;
        [FieldOffset(0)] public MouseInput Mouse;
    }
    [StructLayout(LayoutKind.Sequential)] struct Input { public uint Kind; public InputUnion Value; }
    [DllImport("user32.dll", SetLastError=true)] static extern uint SendInput(uint count, Input[] inputs, int size);
    public static void TypeText(string text) {
        var events = new List<Input>();
        foreach (char character in text) {
            events.Add(new Input { Kind = 1, Value = new InputUnion { Keyboard = new KeyboardInput { Scan = character, Flags = 4 } } });
            events.Add(new Input { Kind = 1, Value = new InputUnion { Keyboard = new KeyboardInput { Scan = character, Flags = 6 } } });
        }
        if (SendInput((uint)events.Count, events.ToArray(), Marshal.SizeOf(typeof(Input))) != events.Count) throw new Win32Exception(Marshal.GetLastWin32Error(), "Keyboard SendInput did not insert all events");
    }
    public static void Click(int x, int y) {
        if (!SetCursorPos(x, y)) throw new Win32Exception();
        var events = new Input[] {
            new Input { Kind = 0, Value = new InputUnion { Mouse = new MouseInput { Flags = 2 } } },
            new Input { Kind = 0, Value = new InputUnion { Mouse = new MouseInput { Flags = 4 } } }
        };
        if (SendInput(2, events, Marshal.SizeOf(typeof(Input))) != 2) throw new Win32Exception(Marshal.GetLastWin32Error(), "Mouse SendInput did not insert both events");
    }
}
