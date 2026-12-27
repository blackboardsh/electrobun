//! A blocking listener plus a wake pipe so shutdown can interrupt partial
//! frames. There is no timer or advisory-lock polling while idle.
const std = @import("std");
const c = std.c;
const posix = std.posix;
const Io = std.Io;
const Status = @import("api.zig").Status;
const is_mac = @import("builtin").os.tag == .macos;
const max_frame = 280 * 1024;
const Receive = *const fn (*anyopaque, []const u8) Status;

extern "c" fn getpeereid(c_int, *c.uid_t, *c.gid_t) c_int;

fn peerPid(fd: c_int) ?c.pid_t {
    if (is_mac) {
        var uid: c.uid_t = undefined;
        var gid: c.gid_t = undefined;
        if (getpeereid(fd, &uid, &gid) != 0 or uid != c.geteuid()) return null;
        var pid: c.pid_t = undefined;
        var size: c.socklen_t = @sizeOf(c.pid_t);
        // Darwin SOL_LOCAL, LOCAL_PEERPID.
        if (c.getsockopt(fd, 0, 2, &pid, &size) != 0 or size != @sizeOf(c.pid_t)) return null;
        return pid;
    }
    const Credentials = extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t };
    var peer: Credentials = undefined;
    var len: c.socklen_t = @sizeOf(Credentials);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &peer, &len) != 0 or len != @sizeOf(Credentials) or peer.uid != c.geteuid()) return null;
    return peer.pid;
}

fn configure(fd: c_int) !void {
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.ConfigureFailed;
    const flags = c.fcntl(fd, c.F.GETFL);
    const nonblocking: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblocking) < 0) return error.ConfigureFailed;
}

// Linux can set these flags atomically with descriptor creation. A
// concurrent spawn must not extend an abstract socket's lifetime.
const socket_flags = if (is_mac) 0 else c.SOCK.CLOEXEC | c.SOCK.NONBLOCK;

fn socket() !c_int {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | socket_flags, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (is_mac) try configure(fd);
    return fd;
}

// Linux abstract addresses disappear with the socket. On Darwin lock a
// private directory while serving to reclaim stale paths after a crash.
const Address = struct {
    raw: c.sockaddr.un = .{ .path = @splat(0) },
    directory: [96]u8 = @splat(0),
    lock: c_int = -1,

    fn init(key: *const [32]u8) !Address {
        var address: Address = .{};
        const id = std.fmt.bytesToHex(key.*, .lower);
        if (is_mac) {
            const dir = try std.fmt.bufPrintSentinel(&address.directory, "/tmp/eb-{d}-{s}", .{ c.geteuid(), id }, 0);
            _ = try std.fmt.bufPrintSentinel(&address.raw.path, "{s}/open", .{dir}, 0);
        } else {
            _ = try std.fmt.bufPrint(address.raw.path[1..], "electrobun-{d}-{s}", .{ c.geteuid(), id });
        }
        return address;
    }

    fn acquire(self: *Address, fd: c_int) !bool {
        if (!is_mac) return switch (posix.errno(c.bind(fd, @ptrCast(&self.raw), @sizeOf(c.sockaddr.un)))) {
            .SUCCESS => true,
            .ADDRINUSE => false,
            else => error.BindFailed,
        };
        const dir: [*:0]const u8 = @ptrCast(&self.directory);
        switch (posix.errno(c.mkdir(dir, 0o700))) {
            .SUCCESS, .EXIST => {},
            else => return error.DirectoryFailed,
        }
        const lock = try posix.openat(c.AT.FDCWD, std.mem.span(dir), .{ .NOFOLLOW = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        var keep = false;
        defer if (!keep) {
            _ = c.close(lock);
        };
        var st: c.Stat = undefined;
        if (c.fstat(lock, &st) != 0 or st.uid != c.geteuid() or st.mode & 0o077 != 0) return error.AccessDenied;
        switch (posix.errno(c.flock(lock, c.LOCK.EX | c.LOCK.NB))) {
            .SUCCESS => {},
            .AGAIN => return false,
            else => return error.LockFailed,
        }
        // An exiting owner may have removed the directory after our open.
        if (c.fstat(lock, &st) != 0 or st.nlink == 0) return error.StaleDirectory;
        _ = c.unlink(@ptrCast(&self.raw.path));
        if (c.bind(fd, @ptrCast(&self.raw), @sizeOf(c.sockaddr.un)) != 0) return error.BindFailed;
        self.lock = lock;
        keep = true;
        return true;
    }

    fn release(self: *Address) void {
        if (is_mac) {
            _ = c.unlink(@ptrCast(&self.raw.path));
            _ = c.rmdir(@ptrCast(&self.directory));
            _ = c.close(self.lock);
        }
    }
};

fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

const Connection = struct {
    io: Io,
    fd: c_int,
    wake: c_int = -1,
    deadline: ?i64,

    fn ready(self: Connection, events: i16) !void {
        var fds = [_]c.pollfd{
            .{ .fd = self.fd, .events = events },
            .{ .fd = self.wake, .events = c.POLL.IN },
        };
        while (true) {
            const timeout: c_int = if (self.deadline) |end| blk: {
                const left = end - now(self.io);
                if (left <= 0) return error.Timeout;
                break :blk @intCast(left);
            } else -1;
            const result = c.poll(&fds, fds.len, timeout);
            if (result == 0) return error.Timeout;
            if (result < 0 and posix.errno(result) == .INTR) continue;
            if (result < 0) return error.PollFailed;
            if (fds[1].revents != 0) return error.Stopping;
            if (fds[0].revents & events == 0) return error.Disconnected;
            return;
        }
    }

    fn transfer(self: Connection, comptime write: bool, bytes: if (write) []const u8 else []u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.ready(if (write) c.POLL.OUT else c.POLL.IN);
            const n = if (write)
                c.send(self.fd, bytes[offset..].ptr, bytes.len - offset, c.MSG.NOSIGNAL)
            else
                c.recv(self.fd, bytes[offset..].ptr, bytes.len - offset, 0);
            if (n == 0) return error.Disconnected;
            if (n < 0) switch (posix.errno(n)) {
                .INTR, .AGAIN => continue,
                else => return error.Disconnected,
            };
            offset += @intCast(n);
        }
    }
};

fn deliver(io: Io, addr: *const Address, frame: []const u8) !Status {
    const deadline = now(io) + 4000;
    var sends: u8 = 0;
    var original: ?c.pid_t = null;
    while (now(io) < deadline and sends < 2) {
        const fd = try socket();
        defer _ = c.close(fd);
        switch (posix.errno(c.connect(fd, @ptrCast(&addr.raw), @sizeOf(c.sockaddr.un)))) {
            .SUCCESS => {},
            .NOENT, .CONNREFUSED, .AGAIN, .INPROGRESS, .INTR => {
                // Only during election before listen() or when the backlog
                // is full. Never become the primary after sending a request.
                try Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            .ACCES => return .denied,
            else => return .failed,
        }
        const pid = peerPid(fd) orelse return .denied;
        // An unrelated primary will not have the original receipt cache.
        if (original != null and original.? != pid) return .failed;
        original = pid;
        const conn: Connection = .{ .fd = fd, .io = io, .deadline = @min(deadline, now(io) + 1800) };
        sends += 1;
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(frame.len), .little);
        conn.transfer(true, &header) catch continue;
        conn.transfer(true, frame) catch continue;
        conn.transfer(false, &header) catch continue;
        return std.enums.fromInt(Status, std.mem.readInt(u32, &header, .little)) orelse .failed;
    }
    return .would_block;
}

pub const Transport = struct {
    allocator: std.mem.Allocator,
    io: Io,
    context: *anyopaque,
    receive: Receive,
    addr: Address,
    fd: c_int,
    wake: [2]c_int,
    thread: std.Thread = undefined,

    pub fn elect(self: *Transport, allocator: std.mem.Allocator, io: Io, key: *const [32]u8, context: *anyopaque, receive: Receive, frame: []const u8) !?Status {
        var addr = try Address.init(key);
        const fd = try socket();
        errdefer _ = c.close(fd);
        if (!try addr.acquire(fd)) {
            const result = try deliver(io, &addr, frame);
            _ = c.close(fd);
            return result;
        }
        errdefer addr.release();
        if (c.listen(fd, 32) != 0) return error.ListenFailed;
        var wake: [2]c_int = undefined;
        const result = if (is_mac) c.pipe(&wake) else c.pipe2(&wake, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (result != 0) return error.WakeupFailed;
        errdefer for (wake) |end| {
            _ = c.close(end);
        };
        if (is_mac) for (wake) |end| try configure(end);
        self.* = .{ .allocator = allocator, .io = io, .context = context, .receive = receive, .addr = addr, .fd = fd, .wake = wake };
        self.thread = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, run, .{self});
        return null;
    }

    fn run(self: *Transport) void {
        const listener: Connection = .{ .io = self.io, .fd = self.fd, .wake = self.wake[0], .deadline = null };
        while (true) {
            listener.ready(c.POLL.IN) catch return;
            const fd = if (is_mac) c.accept(self.fd, null, null) else c.accept4(self.fd, null, null, socket_flags);
            if (fd < 0) switch (posix.errno(fd)) {
                .INTR, .AGAIN, .CONNABORTED => continue,
                else => return,
            };
            defer _ = c.close(fd);
            if (is_mac) configure(fd) catch continue;
            _ = peerPid(fd) orelse continue;
            const conn: Connection = .{ .io = self.io, .fd = fd, .wake = self.wake[0], .deadline = now(self.io) + 1500 };
            var header: [4]u8 = undefined;
            conn.transfer(false, &header) catch continue;
            const n = std.mem.readInt(u32, &header, .little);
            if (n == 0 or n > max_frame) continue;
            const frame = self.allocator.alloc(u8, n) catch continue;
            defer self.allocator.free(frame);
            conn.transfer(false, frame) catch continue;
            std.mem.writeInt(u32, &header, @backingInt(self.receive(self.context, frame)), .little);
            conn.transfer(true, &header) catch continue;
        }
    }

    pub fn stop(self: *Transport) void {
        // A fork may have duplicated the writer. Signal readiness directly
        // rather than waiting for every copy to close. The reader stays open
        // until join, and a full nonblocking pipe is already readable.
        while (posix.errno(c.write(self.wake[1], "x", 1)) == .INTR) {}
        _ = c.close(self.wake[1]);
        self.thread.join();
        _ = c.close(self.wake[0]);
        _ = c.close(self.fd);
        self.addr.release();
    }
};

test "stopping the primary interrupts an incomplete frame" {
    const t = std.testing;
    const Context = struct {
        fn receive(_: *anyopaque, _: []const u8) Status {
            return .ok;
        }
    };
    var key: [32]u8 = undefined;
    try t.io.randomSecure(&key);
    var transport: Transport = undefined;
    try t.expect(try transport.elect(t.allocator, t.io, &key, &key, Context.receive, "x") == null);
    var active = true;
    defer if (active) transport.stop();
    const fd = try socket();
    defer _ = c.close(fd);
    try t.expect(c.connect(fd, @ptrCast(&transport.addr.raw), @sizeOf(c.sockaddr.un)) == 0);
    try t.expectEqual(@as(isize, 1), c.send(fd, "\x01", 1, c.MSG.NOSIGNAL));
    const start = now(t.io);
    transport.stop();
    active = false;
    try t.expect(now(t.io) - start < 1200);
}

test "an inherited wake writer cannot hold primary shutdown open" {
    const t = std.testing;
    const Context = struct {
        fn receive(_: *anyopaque, _: []const u8) Status {
            return .ok;
        }

        fn stop(transport: *Transport, done: *Io.Event) void {
            transport.stop();
            done.set(t.io);
        }
    };
    var key: [32]u8 = undefined;
    try t.io.randomSecure(&key);
    var transport: Transport = undefined;
    try t.expect(try transport.elect(t.allocator, t.io, &key, &key, Context.receive, "x") == null);
    // Simulate a long-running helper inheriting a duplicate at fork.
    const inherited = c.dup(transport.wake[1]);
    if (inherited < 0) {
        transport.stop();
        return error.DuplicateFailed;
    }
    var done: Io.Event = .unset;
    const thread = std.Thread.spawn(.{}, Context.stop, .{ &transport, &done }) catch |err| {
        _ = c.close(inherited);
        transport.stop();
        return err;
    };
    defer thread.join();
    defer _ = c.close(inherited); // Unblock the old EOF-only path on timeout.
    try done.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
}
