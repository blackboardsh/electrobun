//! Test-only modes for operation cleanup before disposable Windows process exit.
const std = @import("std");
const Io = std.Io;

extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
var task_started: std.atomic.Value(bool) = .init(false);

fn uncancellableTask() void {
    task_started.store(true, .release);
    Sleep(std.math.maxInt(u32));
}

fn operation(io: Io, fail: bool) !void {
    defer Io.File.stdout().writeStreamingAll(io, "cleanup completed\n") catch {};
    try Io.File.stdout().writeStreamingAll(io, "operation started\n");
    if (fail) return error.TestDisposableFailure;
}

pub const Completion = struct { result: anyerror!void, normal_return: bool = false };

pub fn dispatch(init: std.process.Init, mode: []const u8) ?Completion {
    const control = std.mem.eql(u8, mode, "--update-exit-return-control");
    const failure = std.mem.eql(u8, mode, "--update-exit-failure");
    if (!control and !failure and !std.mem.eql(u8, mode, "--update-exit-success")) return null;
    // Deliberately abandon this test-only task. Returning from main must block
    // in std.start's global Threaded.deinit; a scoped process exit must not.
    _ = Io.concurrent(init.io, uncancellableTask, .{}) catch |err| return .{ .result = err };
    while (!task_started.load(.acquire)) Io.sleep(init.io, .fromMilliseconds(1), .awake) catch |err| return .{ .result = err };
    const result = operation(init.io, failure);
    if (control) {
        result catch |err| return .{ .result = err };
        Io.File.stdout().writeStreamingAll(init.io, "returned normally\n") catch |err| return .{ .result = err };
        return .{ .result = {}, .normal_return = true };
    }
    // The operation's deferred marker has already been written on both paths.
    return .{ .result = result };
}
