using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

// A live file's current EOF is not the end of a UTF-8 stream. Keep decoder
// state across polls so a multibyte character split across writes is intact.
public sealed class ElectrobunUtf8Tail : IDisposable {
    readonly FileStream stream;
    readonly Decoder decoder = new UTF8Encoding(false).GetDecoder();
    readonly byte[] bytes = new byte[8192];
    readonly char[] chars = new char[8196];
    bool firstText = true;
    public ElectrobunUtf8Tail(string path) { stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
    public bool HasAvailableData { get { return stream.Position < stream.Length; } }
    public string ReadAvailable() {
        var result = new StringBuilder();
        // A producer may write indefinitely. Return regularly so the parent
        // still observes cancellation and the command's original deadline.
        long end = Math.Min(stream.Length, stream.Position + 65536);
        while (stream.Position < end) {
            int count = stream.Read(bytes, 0, (int)Math.Min(bytes.Length, end - stream.Position));
            if (count == 0) break;
            int length = decoder.GetChars(bytes, 0, count, chars, 0, false);
            if (length == 0) continue;
            int offset = firstText && chars[0] == '\ufeff' ? 1 : 0;
            firstText = false;
            result.Append(chars, offset, length - offset);
        }
        return result.ToString();
    }
    public void Dispose() { stream.Dispose(); }
}

// The parent owns the only job handle. The harness starts no command until the
// parent has validated and assigned it, so cancellation closes the whole tree.
public sealed class ElectrobunInteractiveJob : IDisposable {
    [StructLayout(LayoutKind.Sequential)] struct BasicLimits {
        public long ProcessTime, JobTime; public uint Flags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet; public uint ActiveProcesses;
        public UIntPtr Affinity; public uint Priority, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] struct IoCounters {
        public ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
    }
    [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {
        public BasicLimits Basic; public IoCounters Io;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateJobObjectW(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits limits, int length);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint rights, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessTimes(IntPtr process, out long created, out long exited, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool ProcessIdToSessionId(int pid, out int session);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    IntPtr job; IntPtr process;
    public ElectrobunInteractiveJob() {
        job = CreateJobObjectW(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Win32Exception();
        var limits = new ExtendedLimits();
        // KILL_ON_JOB_CLOSE plus BREAKAWAY_OK. Do not silently break ordinary
        // children away or prevent an application's explicit breakaway request.
        limits.Basic.Flags = 0x2000 | 0x0800;
        if (!SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(typeof(ExtendedLimits)))) {
            int error = Marshal.GetLastWin32Error(); Dispose(); throw new Win32Exception(error);
        }
    }
    public void Attach(int pid, int expectedSession, long expectedCreated) {
        if (process != IntPtr.Zero) throw new InvalidOperationException("Harness already assigned");
        process = OpenProcess(0x0100 | 0x0001 | 0x1000 | 0x00100000, false, pid);
        if (process == IntPtr.Zero) throw new Win32Exception();
        long created, exited, kernel, user; int session;
        if (!GetProcessTimes(process, out created, out exited, out kernel, out user) || !ProcessIdToSessionId(pid, out session)) throw new Win32Exception();
        if (created != expectedCreated || session != expectedSession || expectedSession <= 0) throw new InvalidOperationException("Harness process identity did not match its handshake");
        if (!AssignProcessToJobObject(job, process)) throw new Win32Exception();
    }
    public bool IsHarnessAlive { get { return process != IntPtr.Zero && WaitForSingleObject(process, 0) == 258; } }
    public void Stop(uint code) { if (job != IntPtr.Zero && !TerminateJobObject(job, code)) throw new Win32Exception(); }
    public void Dispose() {
        if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; }
        if (process != IntPtr.Zero) { CloseHandle(process); process = IntPtr.Zero; }
    }
}

// Direct inherited file handles preserve both streams without shell quoting,
// buffering deadlocks, or readers waiting on a detached child's pipe.
public static class ElectrobunInteractiveCommand {
    [StructLayout(LayoutKind.Sequential)] struct SecurityAttributes {
        public int Length; public IntPtr Descriptor; [MarshalAs(UnmanagedType.Bool)] public bool Inherit;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct StartupInfo {
        public int Size; public string Reserved, Desktop, Title;
        public uint X, Y, Width, Height, XChars, YChars, Fill, Flags;
        public ushort ShowWindow, ReservedSize; public IntPtr ReservedPointer, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)] struct ProcessInfo {
        public IntPtr Process, Thread; public int ProcessId, ThreadId;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateFileW(string path, uint access, uint share, ref SecurityAttributes security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool CreateProcessW(string executable, StringBuilder commandLine, IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags, IntPtr environment, string directory, ref StartupInfo startup, out ProcessInfo process);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    public static string Quote(string value) {
        var result = new StringBuilder("\""); int slashes = 0;
        foreach (char c in value) {
            if (c == '\\') { slashes++; continue; }
            result.Append('\\', c == '"' ? slashes * 2 + 1 : slashes);
            result.Append(c); slashes = 0;
        }
        result.Append('\\', slashes * 2); return result.Append('"').ToString();
    }
    public static int Run(string executable, string[] arguments, string directory, string outputPath, string errorPath, out int processId) {
        var security = new SecurityAttributes { Length = Marshal.SizeOf(typeof(SecurityAttributes)), Inherit = true };
        IntPtr output = CreateFileW(outputPath, 0x40000000, 1 | 2 | 4, ref security, 2, 0x80, IntPtr.Zero);
        if (output == new IntPtr(-1)) throw new Win32Exception();
        IntPtr standardError = CreateFileW(errorPath, 0x40000000, 1 | 2 | 4, ref security, 2, 0x80, IntPtr.Zero);
        if (standardError == new IntPtr(-1)) { CloseHandle(output); throw new Win32Exception(); }
        IntPtr input = CreateFileW("NUL", 0x80000000, 1 | 2, ref security, 3, 0x80, IntPtr.Zero);
        if (input == new IntPtr(-1)) { CloseHandle(output); CloseHandle(standardError); throw new Win32Exception(); }
        var startup = new StartupInfo { Size = Marshal.SizeOf(typeof(StartupInfo)), Flags = 0x100 | 1, ShowWindow = 0, Input = input, Output = output, Error = standardError };
        var command = new StringBuilder(Quote(executable));
        foreach (string argument in arguments) command.Append(' ').Append(Quote(argument));
        ProcessInfo process;
        bool started = CreateProcessW(executable, command, IntPtr.Zero, IntPtr.Zero, true, 0, IntPtr.Zero, directory, ref startup, out process);
        int error = Marshal.GetLastWin32Error();
        CloseHandle(input); CloseHandle(output); CloseHandle(standardError);
        if (!started) throw new Win32Exception(error);
        processId = process.ProcessId;
        CloseHandle(process.Thread);
        try {
            if (WaitForSingleObject(process.Process, 0xffffffff) != 0) throw new Win32Exception();
            uint code; if (!GetExitCodeProcess(process.Process, out code)) throw new Win32Exception();
            return unchecked((int)code);
        } finally { CloseHandle(process.Process); }
    }
}
