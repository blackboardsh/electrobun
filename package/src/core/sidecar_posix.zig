//! Restrict inheritance at spawn. std.process.spawn in the pinned Zig
//! also passes unrelated host descriptors with FD_CLOEXEC clear.
const std = @import("std");
const Child = std.process.Child;
const Environment = std.process.Environ.Map;

extern "c" fn electrobun_sidecar_spawn(
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: [*:0]const u8,
    pid: *std.posix.pid_t,
    parent: *[3]c_int,
) c_int;

pub fn spawn(arena: std.mem.Allocator, argv: []const []const u8, env: *const Environment, cwd: []const u8) !Child {
    const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| args[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const block = try env.createPosixBlock(arena, .{ .zig_progress_fd = -1 });
    var pid: std.posix.pid_t = undefined;
    var pipes: [3]c_int = undefined;
    const rc = electrobun_sidecar_spawn(args.ptr, block.slice.ptr, try arena.dupeSentinel(u8, cwd, 0), &pid, &pipes);
    switch (@as(std.c.E, @fromBackingInt(@intCast(rc)))) {
        .SUCCESS => {},
        .ACCES, .PERM => return error.AccessDenied,
        .NOENT => return error.FileNotFound,
        .NOMEM => return error.OutOfMemory,
        else => return error.SpawnFailed,
    }
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = .{ .handle = pipes[0], .flags = .{ .nonblocking = false } },
        .stdout = .{ .handle = pipes[1], .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = pipes[2], .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

test "a deliberately inheritable host descriptor stays private and unchanged" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = Environment.init(a);
    const source = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
    defer source.close(io);
    // F_DUPFD clears CLOEXEC. A high index avoids runtime startup reusing it.
    const fd = std.c.fcntl(source.handle, std.c.F.DUPFD, @as(c_int, 64));
    try std.testing.expect(fd >= 64);
    defer _ = std.c.close(fd);
    const path = try std.fmt.allocPrint(a, "/dev/fd/{d}", .{fd});
    try std.Io.Dir.accessAbsolute(io, path, .{});
    try std.testing.expectError(error.FileNotFound, spawn(a, &.{"/bin/electrobun-missing-sidecar-fixture"}, &env, "/"));
    var child = try spawn(a, &.{ "/bin/test", "!", "-e", path }, &env, "/");
    defer child.kill(io);
    for ([_]std.Io.File{ child.stdin.?, child.stdout.?, child.stderr.? }) |pipe| {
        try std.testing.expectEqual(1, std.c.fcntl(pipe.handle, std.c.F.GETFD, @as(c_int, 0)));
    }
    try std.testing.expectEqual(Child.Term{ .exited = 0 }, try child.wait(io));
    try std.testing.expectEqual(0, std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0)));
}
