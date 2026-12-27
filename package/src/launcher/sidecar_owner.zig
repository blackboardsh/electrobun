//! Only paired POSIX releases enter this path. The existing launcher pins
//! its own supervisor before starting the runtime. No public role, command
//! line, external address, or owner PID wait exists in the runtime.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Prepare = *const fn (*[2]c_int, *const [16]u8) callconv(.c) c_int;
const Run = *const fn (c_int, std.posix.pid_t) callconv(.c) void;
const Stop = *const fn (c_int) callconv(.c) void;
pub const key = "ELECTROBUN_SIDECAR_OWNER_V1";

pub const Session = struct {
    lib: std.DynLib,
    local: c_int,
    inherited: [1]Io.File,
    thread: ?std.Thread = null,
    run_owner: Run,
    stop: Stop,

    pub fn open(a: std.mem.Allocator, io: Io, exe_dir: []const u8, env: *std.process.Environ.Map) !Session {
        if (std.c.getuid() != std.c.geteuid() or std.c.getgid() != std.c.getegid()) return error.AccessDenied;
        const name = if (builtin.os.tag == .macos) "libElectrobunSidecars.dylib" else "libElectrobunSidecars.so";
        const path = try std.fs.path.join(a, &.{ exe_dir, name });
        if ((try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidPath;
        var lib = try std.DynLib.open(path);
        errdefer lib.close();
        const prepare = lib.lookup(Prepare, "electrobunSidecarOwnerPrepareV1") orelse return error.IncompatibleOwner;
        const run = lib.lookup(Run, "electrobunSidecarOwnerRunV1") orelse return error.IncompatibleOwner;
        const stop = lib.lookup(Stop, "electrobunSidecarOwnerStopV1") orelse return error.IncompatibleOwner;
        var cookie: [16]u8 = undefined;
        try io.randomSecure(&cookie);
        var sockets: [2]c_int = undefined;
        if (prepare(&sockets, &cookie) != 0) return error.OwnerUnavailable;
        errdefer {
            for (sockets) |fd| _ = std.c.close(fd);
        }
        const ticket = try std.fmt.allocPrint(a, "{d}:{d}:{s}", .{ sockets[1], std.c.getpid(), std.fmt.bytesToHex(cookie, .lower) });
        try env.put(key, ticket);
        return .{
            .lib = lib,
            .local = sockets[0],
            .inherited = .{.{ .handle = sockets[1], .flags = .{ .nonblocking = false } }},
            .run_owner = run,
            .stop = stop,
        };
    }

    fn serve(run: Run, fd: c_int, pid: std.posix.pid_t) void {
        run(fd, pid);
    }

    pub fn afterSpawn(self: *Session, pid: std.posix.pid_t) void {
        self.closeClient();
        self.thread = std.Thread.spawn(.{}, serve, .{ self.run_owner, self.local, pid }) catch {
            self.stop(self.local);
            return;
        };
    }

    fn closeClient(self: *Session) void {
        const client = &self.inherited[0].handle;
        if (client.* >= 0) _ = std.c.close(client.*);
        client.* = -1;
    }

    // wait(runtime) has returned. A fork-only descendant retaining the
    // client fd cannot keep this generation alive during relaunch.
    pub fn deinit(self: *Session) void {
        self.closeClient();
        self.stop(self.local);
        if (self.thread) |worker| worker.join();
        _ = std.c.close(self.local);
        self.lib.close();
    }
};
