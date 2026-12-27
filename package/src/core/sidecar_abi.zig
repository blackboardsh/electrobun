//! Optional trusted-main-process bridge. Only the packaged executable's
//! sibling Resources directory can supply launch policy and executables.
const std = @import("std");
const builtin = @import("builtin");
const Owner = @import("sidecar_owner.zig");
const manifest = @import("sidecar_manifest.zig");
const sidecar = @import("sidecar.zig");
const sync = @import("synchronization.zig");
const Status = @import("api.zig").Status;
const Io = std.Io;
const String = []const u8;
const allocator = std.heap.c_allocator;
const max_request = 64 * 1024;

// This lock protects publication and call leases only. Never hold it while
// spawning helpers, joining workers or waiting for a child to exit.
var gate: sync.Mutex = .init;
var changed: sync.Condition = .init;
var state: enum { cold, initializing, live, stopping, stopped } = .cold;
var calls: usize = 0;
var threaded: Io.Threaded = undefined;
var supervisor: sidecar.Supervisor = undefined;

fn initialize() !void {
    threaded = .init(allocator, .{});
    errdefer threaded.deinit();
    const io = threaded.io();
    const root = try resourcesPath(io);
    defer allocator.free(root);
    const enabled = builtin.os.tag != .windows and try Owner.enabled(allocator, io, root);
    supervisor = try .init(allocator, io, root, 1);
    if (builtin.os.tag != .windows) supervisor.paired = Owner.Client.fromTicket(enabled);
}

fn resourcesPath(io: Io) !String {
    const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(exe_dir);
    const parent = std.fs.path.dirname(exe_dir) orelse return error.InvalidPath;
    return try std.fs.path.join(allocator, &.{ parent, "Resources" });
}

fn acquire(starting: bool) Status {
    const io = Io.Threaded.global_single_threaded.io();
    gate.lockUncancelable(io);
    defer gate.unlock(io);
    while (state == .initializing and starting) changed.waitUncancelable(io, &gate);
    if (state == .stopping or state == .stopped) return .closed;
    if (state != .live) {
        if (!starting) return .invalid_handle;
        state = .initializing;
        gate.unlock(io);
        const result = initialize();
        gate.lockUncancelable(io);
        changed.broadcast(io);
        result catch {
            state = .cold;
            return .failed;
        };
        state = .live;
    }
    calls += 1;
    return .ok;
}

fn drop() void {
    const io = Io.Threaded.global_single_threaded.io();
    gate.lockUncancelable(io);
    defer gate.unlock(io);
    calls -= 1;
    if (state == .stopping and calls == 0) changed.broadcast(io);
}

// Zig's default []u8 JSON decoder also accepts arrays of numbers. Require
// actual strings, including when decoding argument and environment values.
const Text = struct {
    value: String,

    pub fn jsonParse(a: std.mem.Allocator, scanner: anytype, options: std.json.ParseOptions) !Text {
        switch (try scanner.nextAlloc(a, options.allocate.?)) {
            inline .string, .allocated_string => |bytes| {
                if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.UnexpectedToken;
                return .{ .value = bytes };
            },
            else => return error.UnexpectedToken,
        }
    }
};

const Request = struct {
    name: Text,
    args: []const Text = &.{},
    env: std.json.ArrayHashMap(Text) = .{},
};

fn launchError(err: anyerror) Status {
    return switch (err) {
        error.InvalidName, error.InvalidArgument, error.InvalidEnvironment, error.LaunchTooLarge => .invalid_argument,
        error.ArgumentsDenied, error.EnvironmentDenied, error.UndeclaredSidecar, error.AccessDenied, error.PermissionDenied => .denied,
        error.IncompatibleManifest, error.FileNotFound => .unavailable,
        error.TooManyChildren => .would_block,
        error.Closed => .closed,
        else => .failed,
    };
}

const Parsed = struct { name: String, args: []const String, env: []const sidecar.Environment };

fn parseRequest(a: std.mem.Allocator, bytes: String) !Parsed {
    const request = try std.json.parseFromSliceLeaky(Request, a, bytes, .{});
    if (request.args.len > 1024 or request.env.map.count() > 256) return error.LaunchTooLarge;
    const args = try a.alloc(String, request.args.len);
    for (args, request.args) |*dst, arg| dst.* = arg.value;
    const env = try a.alloc(sidecar.Environment, request.env.map.count());
    for (env, request.env.map.keys(), request.env.map.values()) |*dst, key, value| {
        dst.* = .{ .name = key, .value = value.value };
    }
    return .{ .name = request.name.value, .args = args, .env = env };
}

// The launcher pins its adjacent library and the release generation before
// starting the app. Reject a delayed launch from a replaced installation.
comptime {
    if (builtin.os.tag != .windows) {
        @export(&ownerPrepare, .{ .name = "electrobunSidecarOwnerPrepareV1" });
        @export(&ownerRun, .{ .name = "electrobunSidecarOwnerRunV1" });
        @export(&ownerStop, .{ .name = "electrobunSidecarOwnerStopV1" });
    }
}

const Identity = struct {
    inode: Io.File.INode,
    modified: i128,
    changed: i128,

    fn file(io: Io, dir: String, name: String) !Identity {
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(path);
        const st = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (st.kind != .file) return error.InvalidPath;
        return .{ .inode = st.inode, .modified = st.mtime.nanoseconds, .changed = st.ctime.nanoseconds };
    }

    fn generation(io: Io, root: String) ![3]Identity {
        const bin = try std.process.executableDirPathAlloc(io, allocator);
        defer allocator.free(bin);
        const lib = if (builtin.os.tag == .macos) "libElectrobunSidecars.dylib" else "libElectrobunSidecars.so";
        return .{ try file(io, bin, lib), try file(io, root, "build.json"), try file(io, root, "sidecars/sidecars.json") };
    }
};

// One synchronous launch generation at a time, joined before relaunch.
var owner_identity: [3]Identity = undefined;

fn ownerPrepare(sockets: *[2]c_int, cookie: *const [16]u8) callconv(.c) c_int {
    const io = Io.Threaded.global_single_threaded.io();
    const root = resourcesPath(io) catch return 1;
    defer allocator.free(root);
    if (!(Owner.enabled(allocator, io, root) catch false)) return 1;
    owner_identity = Identity.generation(io, root) catch return 1;
    return Owner.eb_owner_pair(sockets, cookie);
}

fn ownerRun(fd: c_int, host: std.posix.pid_t) callconv(.c) void {
    Owner.eb_owner_loop(fd, host, ownerLaunch);
    Owner.eb_owner_interrupt(fd);
}

fn ownerStop(fd: c_int) callconv(.c) void {
    Owner.eb_owner_interrupt(fd);
}

fn ownerLaunch(json: [*]const u8, len: u32, pid: *std.posix.pid_t, pipes: *[3]c_int) callconv(.c) u8 {
    if (len == 0 or len > max_request) return @backingInt(Status.invalid_argument);
    const io = Io.Threaded.global_single_threaded.io();
    const root = resourcesPath(io) catch return @backingInt(Status.failed);
    defer allocator.free(root);
    const current = Identity.generation(io, root) catch return @backingInt(Status.unavailable);
    if (!std.meta.eql(owner_identity, current)) return @backingInt(Status.unavailable);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = parseRequest(arena.allocator(), json[0..len]) catch return @backingInt(Status.invalid_argument);
    const child = manifest.spawn(allocator, io, root, parsed.name, parsed.args, parsed.env) catch |err| return @intCast(@backingInt(launchError(err)));
    pid.* = child.id.?;
    pipes.* = .{ child.stdin.?.handle, child.stdout.?.handle, child.stderr.?.handle };
    return 0;
}

export fn electrobunSidecarStart(json: ?[*]const u8, len: u32, out_id: ?*u64) Status {
    const id = out_id orelse return .invalid_argument;
    id.* = 0;
    if (json == null or len == 0 or len > max_request) return .invalid_argument;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = json.?[0..len];
    const parsed = parseRequest(a, bytes) catch |err| return if (err == error.OutOfMemory) .failed else .invalid_argument;
    const status = acquire(true);
    if (status != .ok) return status;
    defer drop();
    id.* = supervisor.startJson(parsed.name, parsed.args, parsed.env, bytes) catch |err| return launchError(err);
    return .ok;
}

export fn electrobunSidecarRead(id: u64, output: u32, dst: ?[*]u8, len: u32, used: ?*u32) Status {
    const count = used orelse return .invalid_argument;
    count.* = 0;
    if (dst == null or len == 0) return .invalid_argument;
    const stream: sidecar.Output = switch (output) {
        1 => .stdout,
        2 => .stderr,
        else => return .invalid_argument,
    };
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    var n: usize = 0;
    const result = supervisor.read(id, stream, dst.?[0..len], &n);
    count.* = @intCast(n);
    return result;
}

export fn electrobunSidecarWrite(id: u64, data: ?[*]const u8, len: u32, used: ?*u32) Status {
    const count = used orelse return .invalid_argument;
    count.* = 0;
    if (data == null or len == 0) return .invalid_argument;
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    var n: usize = 0;
    const result = supervisor.write(id, data.?[0..len], &n);
    count.* = @intCast(n);
    return result;
}

export fn electrobunSidecarReady(id: u64, stream: u32) Status {
    if (stream > 2) return .invalid_argument;
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    return supervisor.waitReady(id, stream);
}

export fn electrobunSidecarCloseInput(id: u64) Status {
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    return supervisor.closeInput(id);
}

export fn electrobunSidecarWait(id: u64, timeout_ms: u32, kind: ?*u32, code: ?*u32) Status {
    if (kind == null or code == null or kind == code) return .invalid_argument;
    kind.?.* = 0;
    code.?.* = 0;
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    var term: sidecar.Term = undefined;
    const result = supervisor.wait(id, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) } }, &term);
    if (result != .ok) return result;
    if (@import("builtin").os.tag == .windows) {
        kind.?.* = 1;
        code.?.* = term.exited;
        return .ok;
    }
    kind.?.* = switch (term) {
        .exited => 1,
        .signal => 2,
        .stopped => 3,
        .unknown => 4,
    };
    code.?.* = switch (term) {
        .exited => |n| n,
        .signal, .stopped => |sig| @intCast(@backingInt(sig)),
        .unknown => |n| n,
    };
    return .ok;
}

export fn electrobunSidecarCancel(id: u64) Status {
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    return supervisor.cancel(id);
}

export fn electrobunSidecarRelease(id: u64) Status {
    const status = acquire(false);
    if (status != .ok) return status;
    defer drop();
    return supervisor.release(id);
}

export fn electrobunSidecarShutdown(grace_ms: u32) Status {
    const io = Io.Threaded.global_single_threaded.io();
    gate.lockUncancelable(io);
    defer gate.unlock(io);
    while (state == .initializing or state == .stopping) changed.waitUncancelable(io, &gate);
    if (state == .live) {
        state = .stopping;
        gate.unlock(io);
        // Unblock in-flight waits before waiting for their call leases.
        supervisor.shutdown(@min(grace_ms, 5000));
        gate.lockUncancelable(io);
        while (calls != 0) changed.waitUncancelable(io, &gate);
        gate.unlock(io);
        supervisor.deinit();
        threaded.deinit();
        gate.lockUncancelable(io);
    }
    state = .stopped;
    changed.broadcast(io);
    return .ok;
}

test "sidecar ABI rejects malformed requests, sizes and pointers before loading the supervisor" {
    const t = std.testing;
    var id: u64 = 99;
    var used: u32 = 99;
    try t.expectEqual(Status.invalid_argument, electrobunSidecarStart(null, 1, &id));
    try t.expectEqual(0, id);
    try t.expectEqual(Status.invalid_argument, electrobunSidecarStart("", max_request + 1, &id));
    try t.expectEqual(Status.invalid_argument, electrobunSidecarStart("{}", 2, null));
    for ([_]String{
        \\{}
        ,
        \\{"name":"reader","executable":"/tmp/untrusted"}
        ,
        \\{"name":"reader","name":"other"}
        ,
        \\{"name":[97]}
        ,
        \\{"name":"reader","args":[[97]]}
        ,
        \\{"name":"reader","args":["\u0000"]}
        ,
        \\{"name":"reader","env":{"MODE":"x","MODE":"y"}}
        ,
        \\{"name":"reader","env":{"MODE":4}}
    }) |json| {
        try t.expectEqual(Status.invalid_argument, electrobunSidecarStart(json.ptr, @intCast(json.len), &id));
    }
    try t.expectEqual(Status.invalid_argument, electrobunSidecarWrite(1, null, 1, &used));
    try t.expectEqual(0, used);
    try t.expectEqual(Status.invalid_argument, electrobunSidecarRead(1, 1, null, 1, &used));
    try t.expectEqual(Status.invalid_argument, electrobunSidecarReady(1, 3));
    try t.expectEqual(Status.invalid_argument, electrobunSidecarWait(1, 0, &used, &used));
    try t.expectEqual(Status.invalid_handle, electrobunSidecarCloseInput(1));
    try t.expect(state == .cold);
}

test "sidecar ABI enforces manifest policy, delivers binary stdio and interrupts workers on shutdown" {
    const t = std.testing;
    const fixture = t.environ.getAlloc(t.allocator, "ELECTROBUN_SIDECAR_FIXTURE") catch |err| {
        if (err == error.EnvironmentVariableNotFound) return error.SkipZigTest;
        return err;
    };
    defer t.allocator.free(fixture);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, "sidecars/reader");
    try Io.Dir.cwd().copyFile(fixture, tmp.dir, "sidecars/reader/tool.exe", t.io, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sidecars/sidecars.json", .data =
        \\{"schemaVersion":1,"target":"
    ++ @import("sidecar_manifest.zig").target ++
        \\","sidecars":{"reader":{"runtime":"binary","executable":"reader/tool.exe","launch":{"allowArgs":true,"env":["READER_MODE"]}}}}
    });

    // Test binaries run in Zig's cache, so supply an isolated fixture directly.
    // The public ABI has no root override.
    threaded = .init(allocator, .{});
    supervisor = sidecar.Supervisor.init(t.allocator, threaded.io(), root, 1) catch |err| {
        threaded.deinit();
        return err;
    };
    state = .live;
    defer {
        _ = electrobunSidecarShutdown(0);
        state = .cold;
    }
    const denied =
        \\{"name":"reader","env":{"PATH":"x"}}
    ;
    const launch =
        \\{"name":"reader","args":["a b"],"env":{"READER_MODE":"ok"}}
    ;
    var id: u64 = 0;
    try t.expectEqual(Status.denied, electrobunSidecarStart(denied, denied.len, &id));
    try t.expectEqual(0, id);
    try t.expectEqual(Status.ok, electrobunSidecarStart(launch, launch.len, &id));
    try t.expect(id != 0);
    var n: u32 = undefined;
    var buf: [16]u8 = undefined;
    var kind: u32 = undefined;
    var code: u32 = undefined;
    try t.expectEqual(Status.would_block, electrobunSidecarWait(id, 0, &kind, &code));
    try t.expectEqual(Status.ok, electrobunSidecarReady(id, 0));
    try t.expectEqual(Status.ok, electrobunSidecarWrite(id, "a\x00b", 3, &n));
    try t.expectEqual(3, n);
    try t.expectEqual(Status.ok, electrobunSidecarCloseInput(id));
    try t.expectEqual(Status.ok, electrobunSidecarWait(id, 5000, &kind, &code));
    try t.expectEqual(1, kind);
    try t.expectEqual(17, code);
    for ([_]String{ "a\x00b", "a bok" }, 1..) |expected, stream| {
        var offset: u32 = 0;
        while (electrobunSidecarReady(id, @intCast(stream)) == .ok) {
            try t.expectEqual(Status.ok, electrobunSidecarRead(id, @intCast(stream), buf[offset..].ptr, @intCast(buf.len - offset), &n));
            offset += n;
        }
        try t.expectEqual(Status.closed, electrobunSidecarReady(id, @intCast(stream)));
        try t.expectEqualStrings(expected, buf[0..offset]);
    }
    try t.expectEqual(Status.ok, electrobunSidecarRelease(id));
    try t.expectEqual(Status.invalid_handle, electrobunSidecarCancel(id));

    if (@import("builtin").os.tag == .windows) {
        inline for (.{ 256, 0xC0000005 }) |expected| {
            const request = std.fmt.comptimePrint(
                \\{{"name":"reader","args":["exit={d}"]}}
            , .{expected});
            try t.expectEqual(Status.ok, electrobunSidecarStart(request, request.len, &id));
            try t.expectEqual(Status.ok, electrobunSidecarWait(id, 5000, &kind, &code));
            try t.expectEqual(1, kind);
            try t.expectEqual(expected, code);
            try t.expectEqual(Status.ok, electrobunSidecarRelease(id));
        }
    }

    const Worker = struct {
        fn run(handle: u64, status: *Status) void {
            status.* = electrobunSidecarReady(handle, 1);
        }
    };
    try t.expectEqual(Status.ok, electrobunSidecarStart(launch, launch.len, &id));
    var result: Status = .failed;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ id, &result });
    for (0..1000) |_| {
        const io = Io.Threaded.global_single_threaded.io();
        gate.lockUncancelable(io);
        const admitted = calls != 0;
        gate.unlock(io);
        if (admitted) break;
        Io.sleep(t.io, .fromMilliseconds(1), .awake) catch break;
    }
    const stopped = electrobunSidecarShutdown(50);
    worker.join();
    try t.expectEqual(Status.ok, stopped);
    try t.expect(result == .closed or result == .cancelled or result == .invalid_handle);
    try t.expectEqual(Status.closed, electrobunSidecarStart(launch, launch.len, &id));
    try t.expectEqual(Status.ok, electrobunSidecarShutdown(50));
}
