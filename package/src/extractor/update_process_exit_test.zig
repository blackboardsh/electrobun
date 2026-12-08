//! Exercise actual process shutdown, not merely a successful returned value.
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;

extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

const Capture = struct {
    bytes: [16 * 1024]u8 = undefined,
    len: usize = 0,
    cleanup_seen: std.atomic.Value(bool) = .init(false),
    normal_return_seen: std.atomic.Value(bool) = .init(false),

    fn read(self: *Capture, io: Io, file: Io.File) anyerror!void {
        var buffer: [1024]u8 = undefined;
        while (true) {
            const count = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            if (count == 0) return;
            if (count > self.bytes.len - self.len) return error.TestProcessOutputTooLarge;
            @memcpy(self.bytes[self.len..][0..count], buffer[0..count]);
            self.len += count;
            const text = self.bytes[0..self.len];
            if (std.mem.indexOf(u8, text, "cleanup completed\n") != null)
                self.cleanup_seen.store(true, .release);
            if (std.mem.indexOf(u8, text, "returned normally\n") != null)
                self.normal_return_seen.store(true, .release);
        }
    }
};

fn runMode(worker_path: []const u8, mode: []const u8, control: bool, failure: bool) !void {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ worker_path, mode },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    const output = child.stdout.?;
    const errors = child.stderr.?;
    child.stdout = null;
    child.stderr = null;
    var captured: Capture = .{};
    var diagnostics: Capture = .{};
    var output_task: ?Io.Future(anyerror!void) = null;
    var errors_task: ?Io.Future(anyerror!void) = null;
    defer {
        // Exact process handle ownership: never kill by PID or process name.
        child.kill(io);
        if (output_task) |*task| task.cancel(io) catch {};
        if (errors_task) |*task| task.cancel(io) catch {};
        output.close(io);
        errors.close(io);
    }
    output_task = try Io.concurrent(io, Capture.read, .{ &captured, io, output });
    errors_task = try Io.concurrent(io, Capture.read, .{ &diagnostics, io, errors });
    const started = GetTickCount64();
    var marker_at: ?u64 = null;
    while (true) {
        try io.checkCancel();
        const now = GetTickCount64();
        if (marker_at == null and captured.cleanup_seen.load(.acquire) and
            (!control or captured.normal_return_seen.load(.acquire))) marker_at = now;
        const waited = WaitForSingleObject(child.id.?, 10);
        if (waited == 0) {
            // The negative control must remain alive after returning from main:
            // otherwise this fixture did not exercise the global shutdown join.
            try std.testing.expect(!control);
            const term = try child.wait(io);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = if (failure) 1 else 0 }, term);
            break;
        }
        if (waited != 0x00000102) return error.TestProcessWaitFailed;
        if (control) {
            if (marker_at) |at| if (now -% at >= 1000) {
                child.kill(io);
                break;
            };
        } else if (marker_at) |at| {
            if (now -% at >= 5000) return error.TestDisposableExitTimeout;
        }
        if (now -% started >= 15_000) return error.TestDisposableStartupTimeout;
    }
    try output_task.?.await(io);
    try errors_task.?.await(io);
    try std.testing.expectEqualStrings(if (control)
        "operation started\ncleanup completed\nreturned normally\n"
    else
        "operation started\ncleanup completed\n", captured.bytes[0..captured.len]);
    const stderr = diagnostics.bytes[0..diagnostics.len];
    if (failure) {
        try std.testing.expect(std.mem.indexOf(u8, stderr, "TestDisposableFailure") != null);
    } else try std.testing.expectEqualStrings("", stderr);
}

pub fn run(worker_path: []const u8) !void {
    try runMode(worker_path, "--update-exit-return-control", true, false);
    try runMode(worker_path, "--update-exit-success", false, false);
    try runMode(worker_path, "--update-exit-failure", false, true);
}
