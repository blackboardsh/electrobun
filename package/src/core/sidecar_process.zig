//! Own the process tree from spawn to reap. POSIX waits without reaping,
//! so concurrent cancellation cannot signal a reused process group ID.
const std = @import("std");
const builtin = @import("builtin");
const Child = std.process.Child;
const windows = std.os.windows;
const win = builtin.os.tag == .windows;
const Handle = windows.HANDLE;

pub const Tree = if (win) Job else Group;

const Group = struct {
    pid: std.posix.pid_t,
    extern "c" fn waitid(c_int, std.posix.pid_t, *std.c.siginfo_t, c_int) c_int;

    pub fn init(child: Child) !Group {
        return .{ .pid = child.id.? };
    }

    pub fn waitForExit(self: Group) !void {
        var info: std.c.siginfo_t = undefined;
        // P_PID and WEXITED | WNOWAIT. Darwin's waitid flags differ from waitpid.
        const flags = if (builtin.os.tag == .macos) 0x04 | 0x20 else std.os.linux.W.EXITED | std.os.linux.W.NOWAIT;
        while (true) switch (std.posix.errno(waitid(1, self.pid, &info, flags))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.WaitFailed,
        };
    }

    pub fn terminate(self: Group) void {
        std.posix.kill(-self.pid, .KILL) catch {};
    }

    pub fn deinit(self: Group) void {
        self.terminate();
    }
};

const Job = struct {
    handle: Handle,
    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION on 64-bit Windows.
    const Limits = extern struct {
        per_process_time: i64 = 0,
        per_job_time: i64 = 0,
        flags: u32 = 0x2000, // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
        io_counters: [6]u64 = @splat(0),
        memory: [4]usize = @splat(0),
    };

    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetInformationJobObject(Handle, u32, *const Limits, u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;

    pub fn init(child: Child) !Job {
        const handle = CreateJobObjectW(null, null) orelse return error.JobCreationFailed;
        errdefer windows.CloseHandle(handle);
        if (!SetInformationJobObject(handle, 9, &.{}, @sizeOf(Limits)).toBool()) return error.JobCreationFailed;
        if (!AssignProcessToJobObject(handle, child.id.?).toBool()) return error.JobAssignmentFailed;
        if (ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.ResumeFailed;
        return .{ .handle = handle };
    }

    pub fn terminate(self: Job) void {
        _ = TerminateJobObject(self.handle, 1);
    }

    pub fn deinit(self: Job) void {
        windows.CloseHandle(self.handle);
    }
};
