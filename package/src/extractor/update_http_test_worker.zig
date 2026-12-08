//! Only built for tests. Production accepts no stall/failure injection modes.
const std = @import("std");
const http = @import("prepare_update_http.zig");
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn GetProcessId(process: *anyopaque) callconv(.winapi) u32;

const NativeChild = extern struct {
    process: ?*anyopaque = null,
    job: ?*anyopaque = null,
    input: ?*anyopaque = null,
    output: ?*anyopaque = null,
    err: ?*anyopaque = null,
};
extern "c" fn electrobun_http_spawn(executable: [*:0]const u16, mode: [*:0]const u16, child: *NativeChild) u32;
extern "c" fn electrobun_http_terminate(child: *NativeChild) void;
extern "c" fn electrobun_http_close(child: *NativeChild) void;

pub fn main(init: std.process.Init) u8 {
    if (http.workerDispatch(init)) |code| return code;
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return 2;
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return 2;
    if (args.next() != null) return 2;
    if (std.mem.eql(u8, mode, "--update-http-worker-owner")) {
        ownerDeathFixture(init) catch return 2;
        return 2;
    }
    if (std.mem.eql(u8, mode, "--update-http-https-smoke")) {
        @import("update_http_https_smoke.zig").run(init) catch |err| {
            std.debug.print("Windows update HTTPS worker smoke failed: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, mode, "--update-http-worker-stall")) {
        std.Io.File.stdout().writeStreamingAll(init.io, "ready") catch return 2;
        // An actual uncancellable wait, like a wedged networking task.
        Sleep(std.math.maxInt(u32));
        return 2;
    }
    if (std.mem.eql(u8, mode, "--update-http-worker-exit-failure")) {
        std.Io.File.stdout().writeStreamingAll(init.io, "complete body") catch return 2;
        std.Io.File.stderr().writeStreamingAll(init.io, "ELECTROBUN_UPDATE_HTTP_RESULT_V1:OK\n") catch return 2;
        return 1;
    }
    return 2;
}

fn ownerDeathFixture(init: std.process.Init) !void {
    const path = try std.process.executablePathAlloc(init.io, init.gpa);
    defer init.gpa.free(path);
    const wide_path = try std.unicode.wtf8ToWtf16LeAllocZ(init.gpa, path);
    defer init.gpa.free(wide_path);
    var child: NativeChild = .{};
    if (electrobun_http_spawn(wide_path, std.unicode.utf8ToUtf16LeStringLiteral("--update-http-worker-stall"), &child) != 0)
        return error.TestWorkerSpawnFailed;
    defer electrobun_http_close(&child);
    defer electrobun_http_terminate(&child);
    const pid = GetProcessId(child.process.?);
    if (pid == 0) return error.TestWorkerIdentityUnavailable;
    var buffer: [32]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buffer, "{d}\n", .{pid}));
    // The outer test terminates this process abruptly. It cannot execute the
    // defers above; only closing its noninherited Job handle can kill the child.
    Sleep(std.math.maxInt(u32));
}
