//! Regression for the worker's lifetime when its preparation owner is killed.
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;

extern "kernel32" fn OpenProcess(access: u32, inherit_handle: windows.BOOL, pid: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;

fn readPid(io: Io, file: Io.File) !u32 {
    var buffer: [32]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const pid = try std.fmt.parseUnsigned(u32, line, 10);
    if (pid == 0) return error.InvalidTestWorkerIdentity;
    return pid;
}

pub fn run(worker_path: []const u8) !void {
    const io = std.testing.io;
    // This outer process is intentionally outside the production Job. The
    // worker below belongs only to the Job owned by this ordinary child.
    var outer = try std.process.spawn(io, .{
        .argv = &.{ worker_path, "--update-http-worker-owner" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
        .create_no_window = true,
    });
    const output = outer.stdout.?;
    outer.stdout = null;
    defer output.close(io);
    const Outcome = union(enum) { pid: anyerror!u32, timer: Io.Cancelable!void };
    var outcomes: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &outcomes);
    defer select.cancelDiscard();
    // Terminate before joining a blocked readiness reader on every error path.
    defer outer.kill(io);
    try select.concurrent(.pid, readPid, .{ io, output });
    try select.concurrent(.timer, Io.sleep, .{ io, Io.Duration.fromSeconds(10), Io.Clock.awake });
    const pid = switch (try select.await()) {
        .pid => |value| try value,
        .timer => return error.TestWorkerStartupTimeout,
    };
    // Retain this exact process identity before killing its owner. The PID is
    // never used for a later termination action, so reuse cannot target others.
    const inner = OpenProcess(0x00100000, .FALSE, pid) orelse return error.TestWorkerIdentityUnavailable;
    defer windows.CloseHandle(inner);
    try std.testing.expectEqual(@as(u32, 0x00000102), WaitForSingleObject(inner, 0));
    outer.kill(io);
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(inner, 5000));
}
