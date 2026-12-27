//! POSIX-only channel for bundles paired with their existing launcher.
//! No separate owner process. Only a validated request starts helper code.
const std = @import("std");
const Io = std.Io;
const Child = std.process.Child;
const Pid = std.posix.pid_t;
const String = []const u8;
const Launch = *const fn ([*]const u8, u32, *Pid, *[3]c_int) callconv(.c) u8;

pub extern "c" fn eb_owner_pair(*[2]c_int, *const [16]u8) c_int;
pub extern "c" fn eb_owner_interrupt(c_int) void;
extern "c" fn eb_owner_take(c_int, Pid, *const [16]u8) c_int;
extern "c" fn eb_owner_start(c_int, [*]const u8, u32, *[4]c_int) c_int;
extern "c" fn eb_owner_cancel(c_int) void;
extern "c" fn eb_owner_status(c_int, *c_int) c_int;
pub extern "c" fn eb_owner_loop(c_int, Pid, Launch) void;

pub fn enabled(a: std.mem.Allocator, io: Io, resources: String) !bool {
    var dir = try Io.Dir.openDirAbsolute(io, resources, .{ .follow_symlinks = false });
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, "build.json", a, .limited(10 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return false,
        else => return err,
    };
    defer a.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (std.mem.indexOf(u8, bytes, "sidecarOwnerVersion") != null) return error.IncompatibleManifest;
        return false;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const value = parsed.value.object.get("sidecarOwnerVersion") orelse return false;
    if (value != .integer or value.integer != 1) return error.IncompatibleManifest;
    return true;
}

pub const Client = struct {
    fd: c_int = -1,
    // Prove the inherited endpoint before touching it. A stale or forged
    // environment entry alone must never give control over an unrelated fd.
    pub fn fromTicket(marked: bool) ?Client {
        const fd = take() catch return if (marked) .{} else null;
        return .{ .fd = fd };
    }

    fn take() !c_int {
        const ticket = std.mem.span(std.c.getenv("ELECTROBUN_SIDECAR_OWNER_V1") orelse return error.IncompatibleManifest);
        var tokens = std.mem.splitScalar(u8, ticket, ':');
        const fd = std.fmt.parseInt(c_int, tokens.next() orelse return error.IncompatibleManifest, 10) catch return error.IncompatibleManifest;
        const parent = std.fmt.parseInt(Pid, tokens.next() orelse return error.IncompatibleManifest, 10) catch return error.IncompatibleManifest;
        const hex = tokens.next() orelse return error.IncompatibleManifest;
        if (hex.len != 32 or tokens.next() != null) return error.IncompatibleManifest;
        var cookie: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&cookie, hex) catch return error.IncompatibleManifest;
        if (eb_owner_take(fd, parent, &cookie) < 0) return error.IncompatibleManifest;
        return fd;
    }

    pub fn deinit(self: *Client) void {
        if (self.fd >= 0) close(self.fd);
        self.* = .{};
    }

    pub fn start(self: *Client, request: String, control: *?c_int) !Child {
        if (request.len == 0 or request.len > 65536) return error.InvalidArgument;
        if (self.fd < 0) return error.IncompatibleManifest;
        var fds: [4]c_int = undefined;
        switch (eb_owner_start(self.fd, request.ptr, @intCast(request.len), &fds)) {
            0 => {},
            1 => return error.FileNotFound,
            2 => return error.AccessDenied,
            4 => return error.SpawnFailed,
            5 => return error.InvalidArgument,
            8 => return error.TooManyChildren,
            else => return error.SpawnFailed,
        }
        control.* = fds[3];
        return .{
            .id = null, // Only the launcher owns a PID.
            .thread_handle = {},
            .stdin = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .stdout = .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
            .stderr = .{ .handle = fds[2], .flags = .{ .nonblocking = false } },
            .request_resource_usage_statistics = false,
        };
    }
};

pub fn cancel(fd: c_int) void {
    eb_owner_cancel(fd);
}

pub fn wait(fd: c_int) ?Child.Term {
    var status: c_int = undefined;
    if (eb_owner_status(fd, &status) != 0) return null;
    return Io.Threaded.statusToTerm(@bitCast(status));
}

pub fn close(fd: c_int) void {
    _ = std.c.close(fd);
}

test "only paired metadata enables the owner" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.expect(!try enabled(t.allocator, t.io, root));
    for ([_][]const u8{ "{}", "{\"sidecarOwnerVersion\":1}", "{\"sidecarOwnerVersion\":2}" }, 0..) |json, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "build.json", .data = json });
        if (i == 2) try t.expectError(error.IncompatibleManifest, enabled(t.allocator, t.io, root)) else try t.expectEqual(i == 1, try enabled(t.allocator, t.io, root));
    }
}
