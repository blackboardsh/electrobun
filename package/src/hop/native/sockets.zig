// One worker owns both TLS directions. Only pump() calls guest code.
// Bounded mailboxes avoid tying up the UI thread behind socket I/O.
const std = @import("std");
const Io = std.Io;
const a = std.heap.c_allocator;
const Connection = std.http.Client.Connection;
const max_message = 1048576;
const Event = enum(i32) { open = 1, text, binary, close, failure };
const Message = struct { event: Event, bytes: []const u8 = "" };
const Queue = Io.Queue(Message);
const prefix = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const mailbox_size = 4;

// Give a waiting read priority after each write. When the peer is silent,
// a burst can drain one mailbox without sleeping between its messages.
// A continuously refilled mailbox must still yield to the normal wait.
const WriteBurst = struct {
    sent: usize = 0,

    fn readTimeout(burst: *WriteBurst, wrote: bool) i32 {
        if (wrote) {
            burst.sent += 1;
            if (burst.sent < mailbox_size) return 0;
        }
        burst.sent = 0;
        return 16;
    }
};

// Keep both descriptors alive until the session and watchdog have joined.
// A full pipe is already readable. Its bytes are hints to recheck the queues,
// never message counts. If no descriptors are available keep polling as before.
const WakePipe = struct {
    pending: std.atomic.Value(bool) = .init(false),
    fds: [2]c_int = .{ -1, -1 },

    fn init() WakePipe {
        if (@import("builtin").os.tag == .windows) return .{};
        var pipe = WakePipe{};
        if (@import("builtin").os.tag == .linux) {
            if (std.c.pipe2(&pipe.fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return .{};
        } else {
            if (std.c.pipe(&pipe.fds) != 0) return .{};
            for (pipe.fds) |fd| {
                const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
                const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
                if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0 or
                    std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0)
                {
                    pipe.deinit();
                    return .{};
                }
            }
        }
        return pipe;
    }

    fn deinit(pipe: WakePipe) void {
        if (@import("builtin").os.tag == .windows) return;
        for (pipe.fds) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
    }

    fn notify(pipe: *WakePipe) void {
        if (@import("builtin").os.tag == .windows or pipe.fds[1] < 0) return;
        if (pipe.pending.swap(true, .acq_rel)) return;
        while (true) switch (std.c.errno(std.c.write(pipe.fds[1], "x", 1))) {
            .SUCCESS, .AGAIN => return,
            .INTR => continue,
            else => {
                pipe.pending.store(false, .release);
                return;
            },
        };
    }

    fn wait(pipe: *WakePipe, fd: c_int, timeout_ms: i32) !bool {
        var f = [_]std.c.pollfd{
            .{ .fd = fd, .events = 1, .revents = 0 },
            .{ .fd = pipe.fds[0], .events = 1, .revents = 0 },
        };
        const ready = std.c.poll(&f, f.len, timeout_ms);
        if (ready < 0) {
            if (std.c.errno(ready) == .INTR) return false;
            return error.PollFailed;
        }
        if (f[1].revents != 0) {
            // Writers racing with the read either publish before this
            // exchange (rechecked next iteration) or signal a new byte.
            var hint: [1]u8 = undefined;
            if (std.c.read(pipe.fds[0], &hint, hint.len) == 1)
                _ = pipe.pending.swap(false, .acq_rel);
        }
        return f[0].revents != 0;
    }
};

// Zig opens native AFD endpoints directly. They are not Winsock SOCKETs,
// so WSAPoll rejects them even after WSAStartup. Use the same cancellable
// device operation as std.Io.Threaded's Windows stream reader.
fn windowsReadable(io: Io, fd: std.os.windows.HANDLE, timeout_ms: i32) !bool {
    const windows = std.os.windows;
    const PollInfo = extern struct {
        timeout: i64,
        count: u32 = 1,
        exclusive: u32 = 0,
        handle: windows.HANDLE,
        events: u32 = 0x01 | 0x08 | 0x10 | 0x20, // RECEIVE, DISCONNECT, ABORT, LOCAL_CLOSE
        status: windows.NTSTATUS = .SUCCESS,
    };
    // NT relative timeouts are negative 100 ns intervals.
    var info = PollInfo{ .timeout = -@as(i64, timeout_ms) * 10_000, .handle = fd };
    const bytes = std.mem.asBytes(&info);
    const result = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = fd, .flags = .{ .nonblocking = true } },
        .code = windows.IOCTL.AFD.POLL,
        .in = bytes,
        .out = bytes,
    } });
    switch (result.device_io_control.u.Status) {
        .TIMEOUT => return false,
        .SUCCESS => return info.count != 0 and info.events != 0,
        else => return error.PollFailed,
    }
}

fn readable(io: Io, conn: *Connection, pipe: *WakePipe, timeout_ms: i32) !bool {
    if (conn.reader().bufferedLen() > 0 or conn.stream_reader.interface.bufferedLen() > 0) return true;
    const fd = conn.stream_reader.stream.socket.handle;
    if (@import("builtin").os.tag == .windows) return windowsReadable(io, fd, timeout_ms);
    return pipe.wait(fd, timeout_ms);
}

fn validateUpgrade(head: std.http.Client.Response.Head, key: []const u8) !void {
    if (@backingInt(head.status) != 101) return error.UpgradeRejected;
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(prefix);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var buf: [28]u8 = undefined;
    const accept = std.base64.standard.Encoder.encode(&buf, &digest);
    var matched = false;
    var upgrade = false;
    var connection = false;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(h.name, "upgrade")) upgrade = eq(h.value, "websocket");
        if (eq(h.name, "connection")) {
            var tokens = std.mem.tokenizeAny(u8, h.value, ", \t");
            while (tokens.next()) |t| if (eq(t, "upgrade")) {
                connection = true;
            };
        }
        if (eq(h.name, "sec-websocket-accept")) {
            if (matched or !std.mem.eql(u8, accept, h.value)) return error.BadAccept;
            matched = true;
        }
        if (eq(h.name, "sec-websocket-extensions") or eq(h.name, "sec-websocket-protocol")) return error.UnsupportedExtension;
    }
    if (!matched or !connection or !upgrade) return error.InvalidUpgrade;
}

fn send(io: Io, conn: *Connection, op: u8, data: []u8) !void {
    const writer = conn.writer();
    try writer.writeByte(0x80 | op);
    if (data.len < 126) {
        try writer.writeByte(0x80 | @as(u8, @intCast(data.len)));
    } else if (data.len <= 65535) {
        try writer.writeByte(0xfe);
        try writer.writeInt(u16, @intCast(data.len), .big);
    } else {
        try writer.writeByte(0xff);
        try writer.writeInt(u64, data.len, .big);
    }
    var mask: [4]u8 = undefined;
    io.random(&mask);
    try writer.writeAll(&mask);
    for (data, 0..) |*b, i| b.* ^= mask[i % 4];
    try writer.writeAll(data);
    try conn.flush();
}

fn take(q: *Queue, io: Io) ?Message {
    var items: [1]Message = undefined;
    if ((q.getUncancelable(io, &items, 0) catch 0) == 0) return null;
    return items[0];
}
fn give(q: *Queue, io: Io, event: Event, bytes: []const u8) bool {
    const copy = a.dupe(u8, bytes) catch return false;
    if ((q.putUncancelable(io, &.{.{ .event = event, .bytes = copy }}, 0) catch 0) == 1) return true;
    a.free(copy);
    return false;
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

// A single outstanding post covers every mailbox. Keep its ticket while
// running guest callbacks, including nested native event loops. If a producer
// published anything during the drain, take another turn after releasing
// the UI lock. A mailbox holds four messages and pump consumes up to eight.
pub const Wake = struct {
    tickets: std.atomic.Value(u32) = .init(0),

    pub fn signal(self: *Wake) bool {
        return self.tickets.fetchAdd(1, .acq_rel) == 0;
    }
    pub fn begin(self: *Wake) u32 {
        return self.tickets.load(.acquire);
    }
    pub fn finish(self: *Wake, started: u32) bool {
        return self.tickets.fetchSub(started, .acq_rel) != started;
    }
};

const Socket = struct {
    notify: ?*const fn () void = null,
    url: []u8,
    handler: []u8,
    io: Io,
    id: i32,
    active: bool = false,
    wake: WakePipe = .{},
    expired: std.atomic.Value(bool) = .init(false),
    closing: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    success: bool = false,
    progress: std.atomic.Value(i64),
    incoming: Queue = undefined,
    outgoing: Queue = undefined,
    inbox: [4]Message = undefined,
    outbox: [mailbox_size]Message = undefined,

    fn session(s: *Socket) !void {
        var client = std.http.Client{ .allocator = a, .io = s.io };
        defer client.deinit();
        var random: [16]u8 = undefined;
        s.io.random(&random);
        var base64: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&base64, &random);
        var req = try client.request(.GET, try std.Uri.parse(s.url), .{
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .redirect_behavior = .not_allowed,
            .extra_headers = &.{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
                .{ .name = "Sec-WebSocket-Key", .value = key },
            },
        });
        const conn = req.connection.?;
        defer {
            conn.closing = true;
            req.deinit();
        }
        try req.sendBodiless();
        const response = try req.receiveHead(&.{});
        try validateUpgrade(response.head, key);
        if (!give(&s.incoming, s.io, .open, "")) return error.Full;
        if (s.notify) |notify| notify();
        const r = conn.reader();
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(a);
        var opcode: u8 = 0;
        var sent_close = false;
        var burst = WriteBurst{};
        while (true) {
            try s.io.checkCancel();
            if (s.expired.load(.acquire)) return error.Timeout;
            var wrote = false;
            if (!sent_close) {
                s.progress.store(now(s.io), .release);
                if (take(&s.outgoing, s.io)) |msg| {
                    defer a.free(msg.bytes);
                    try send(s.io, conn, if (msg.event == .text) 1 else 2, @constCast(msg.bytes));
                    wrote = true;
                } else if (s.closing.load(.acquire)) {
                    var normal = [_]u8{ 3, 232 };
                    try send(s.io, conn, 8, &normal);
                    sent_close = true;
                }
            }
            // Sleep until network input or a local request. Bound the wait so
            // progress is refreshed even on a completely silent connection.
            const timeout = burst.readTimeout(wrote);
            // During a burst, poll only the network so producers cannot
            // interrupt the yield after one full mailbox.
            var disabled = WakePipe{};
            const wake = if (wrote) &disabled else &s.wake;
            if (!try readable(s.io, conn, wake, if (wake.fds[0] >= 0) 1000 else timeout)) continue;
            const first = try r.takeByte();
            const second = try r.takeByte();
            if (first & 0x70 != 0 or second & 0x80 != 0) return error.BadFrame;
            const op = first & 15;
            const fin = first & 0x80 != 0;
            const len: usize = switch (second) {
                126 => blk: {
                    var bytes: [2]u8 = undefined;
                    try r.readSliceAll(&bytes);
                    const n = std.mem.readInt(u16, &bytes, .big);
                    if (n < 126) return error.BadLength;
                    break :blk n;
                },
                127 => blk: {
                    var bytes: [8]u8 = undefined;
                    try r.readSliceAll(&bytes);
                    const n = std.mem.readInt(u64, &bytes, .big);
                    if (n <= 65535 or n > max_message) return error.BadLength;
                    break :blk @intCast(n);
                },
                else => second,
            };
            if (op >= 8) {
                if (!fin or len > 125) return error.BadControl;
                var control: [125]u8 = undefined;
                try r.readSliceAll(control[0..len]);
                switch (op) {
                    8 => {
                        if (len == 1) return error.BadClose;
                        if (len >= 2) {
                            const code = std.mem.readInt(u16, control[0..2], .big);
                            if (code < 1000 or code >= 5000 or code == 1004 or code == 1005 or code == 1006 or (code > 1014 and code < 3000) or !std.unicode.utf8ValidateSlice(control[2..len])) return error.BadClose;
                        }
                        if (!sent_close) try send(s.io, conn, 8, control[0..len]);
                        return;
                    },
                    9 => try send(s.io, conn, 10, control[0..len]),
                    10 => {},
                    else => return error.BadControl,
                }
                continue;
            }
            if (op > 2 or (op == 0) != (opcode != 0)) return error.BadOpcode;
            if (op != 0) opcode = op;
            if (data.items.len + len > max_message) return error.TooLarge;
            try r.readSliceAll(try data.addManyAsSlice(a, len));
            if (!fin) continue;
            if (opcode == 1 and !std.unicode.utf8ValidateSlice(data.items)) return error.InvalidText;
            // Apply inbound backpressure without blocking the UI. The watchdog
            // cancels a stalled exchange if the guest stops consuming messages.
            const payload = try data.toOwnedSlice(a);
            s.incoming.putOne(s.io, .{ .event = if (opcode == 1) .text else .binary, .bytes = payload }) catch |err| {
                a.free(payload);
                return err;
            };
            if (s.notify) |notify| notify();
            data.clearRetainingCapacity();
            opcode = 0;
        }
    }

    fn exchange(s: *Socket) bool {
        s.session() catch return false;
        return true;
    }
    fn watchdog(s: *Socket) void {
        while (true) {
            Io.sleep(s.io, .fromMilliseconds(250), .awake) catch return;
            const elapsed = now(s.io) - s.progress.load(.acquire);
            if (elapsed >= 30000 or (s.closing.load(.acquire) and elapsed >= 5000)) {
                s.expired.store(true, .release);
                s.wake.notify();
                return;
            }
        }
    }
    fn run(s: *Socket) bool {
        const Result = union(enum) { exchange: bool, timeout: void };
        var events: [2]Result = undefined;
        var select = Io.Select(Result).init(s.io, &events);
        defer select.cancelDiscard();
        select.concurrent(.timeout, watchdog, .{s}) catch return false;
        select.concurrent(.exchange, exchange, .{s}) catch return false;
        return switch (select.await() catch return false) {
            .timeout => false,
            .exchange => |success| success,
        };
    }
    fn work(s: *Socket) void {
        s.success = s.run();
        // The consumer can destroy s immediately after publication.
        const wake = s.notify;
        s.done.store(true, .release);
        if (wake) |notify| notify();
    }
    fn destroy(s: *Socket) void {
        s.wake.deinit();
        while (take(&s.incoming, s.io)) |m| a.free(m.bytes);
        while (take(&s.outgoing, s.io)) |m| a.free(m.bytes);
        a.free(s.url);
        a.free(s.handler);
        a.destroy(s);
    }
};

var sockets: [4]?*Socket = @splat(null);
var serial: i32 = 0;
var current_id: i32 = 0;
var current_bytes: []const u8 = "";
pub fn connect(io: Io, url: []const u8, handler: []const u8) i32 {
    return connectNotifying(io, url, handler, null);
}
pub fn connectNotifying(io: Io, url: []const u8, handler: []const u8, notify: ?*const fn () void) i32 {
    if (handler.len == 0 or handler.len > 256) return 0;
    for (url) |c| if (c <= 32 or c == 127 or c == '\\') return 0;
    const uri = std.Uri.parse(url) catch return 0;
    if (uri.user != null or uri.password != null or uri.fragment != null) return 0;
    const host = uri.host orelse return 0;
    const eq = std.mem.eql;
    if (!eq(u8, uri.scheme, "wss")) {
        if (!eq(u8, uri.scheme, "ws")) return 0;
        const raw = host.percent_encoded;
        if (!eq(u8, raw, "127.0.0.1") and !eq(u8, raw, "[::1]")) return 0;
    }
    for (&sockets) |*slot| {
        if (slot.* != null) continue;
        const s = a.create(Socket) catch return 0;
        const path = a.dupe(u8, url) catch {
            a.destroy(s);
            return 0;
        };
        const name = a.dupe(u8, handler) catch {
            a.free(path);
            a.destroy(s);
            return 0;
        };
        serial = if (serial == std.math.maxInt(i32)) 1 else serial + 1;
        s.* = .{ .notify = notify, .id = serial, .io = io, .url = path, .handler = name, .progress = .init(now(io)) };
        s.incoming = .init(&s.inbox);
        s.outgoing = .init(&s.outbox);
        s.wake = WakePipe.init();
        const thread = std.Thread.spawn(.{}, Socket.work, .{s}) catch {
            s.destroy();
            return 0;
        };
        slot.* = s;
        thread.detach();
        return s.id;
    }
    return 0;
}
pub fn write(id: i32, bytes: []const u8, binary: bool) bool {
    if (bytes.len > max_message or (!binary and !std.unicode.utf8ValidateSlice(bytes))) return false;
    for (sockets) |slot| {
        const s = slot orelse continue;
        if (id == s.id and s.active and !s.closing.load(.acquire) and !s.done.load(.acquire)) {
            if (!give(&s.outgoing, s.io, if (binary) .binary else .text, bytes)) return false;
            s.wake.notify();
            return true;
        }
    }
    return false;
}
pub fn close(id: i32) void {
    for (sockets) |slot| {
        const s = slot orelse continue;
        if (id == s.id and !s.closing.swap(true, .acq_rel)) s.wake.notify();
    }
}
pub fn read(id: i32) []const u8 {
    return if (id == current_id) current_bytes else "";
}
pub fn hasConnections() bool {
    for (sockets) |slot| if (slot != null) return true;
    return false;
}
pub fn pump(callback: *const fn ([]const u8, i32, i32) void) bool {
    var active = false;
    for (&sockets) |*slot| {
        const s = slot.* orelse continue;
        for (0..8) |_| {
            const done = s.done.load(.acquire);
            const msg = take(&s.incoming, s.io) orelse {
                if (done) {
                    slot.* = null;
                    callback(s.handler, s.id, @backingInt(if (s.success) Event.close else Event.failure));
                    s.destroy();
                }
                break;
            };
            defer a.free(msg.bytes);
            if (!s.closing.load(.acquire)) {
                if (msg.event == .open) s.active = true;
                current_id = s.id;
                current_bytes = msg.bytes;
                callback(s.handler, s.id, @backingInt(msg.event));
                current_id = 0;
                current_bytes = "";
            }
        }
        if (slot.* != null) active = true;
    }
    if (!active) for (sockets) |slot| {
        if (slot != null) return true;
    };
    return active;
}

test "a silent peer cannot pace each write and a busy producer still yields" {
    var burst = WriteBurst{};
    for (0..2) |_| {
        for (1..mailbox_size) |_| try std.testing.expectEqual(0, burst.readTimeout(true));
        try std.testing.expectEqual(16, burst.readTimeout(true));
    }
    try std.testing.expectEqual(0, burst.readTimeout(true));
    try std.testing.expectEqual(16, burst.readTimeout(false));
    try std.testing.expectEqual(16, burst.readTimeout(false));
    try std.testing.expectEqual(0, burst.readTimeout(true));
}

test "one post covers a burst and publications during guest callbacks request a new turn" {
    var wake = Wake{};
    try std.testing.expect(wake.signal());
    try std.testing.expect(!wake.signal());
    const before = wake.begin();
    try std.testing.expect(!wake.signal());
    try std.testing.expect(wake.finish(before));
    try std.testing.expect(!wake.finish(wake.begin()));
    try std.testing.expect(wake.signal());
}

test "worker wakeups coalesce and preserve simultaneous network readiness" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    for (0..50) |_| {
        var wake = WakePipe.init();
        defer wake.deinit();
        var network = WakePipe.init();
        defer network.deinit();
        try std.testing.expect(wake.fds[0] >= 0 and network.fds[0] >= 0);
        for (0..mailbox_size) |_| wake.notify();
        try std.testing.expect(!try wake.wait(network.fds[0], 0));
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(std.c.E.AGAIN, std.c.errno(std.c.read(wake.fds[0], &buf, buf.len)));
        network.notify();
        wake.notify();
        try std.testing.expect(try wake.wait(network.fds[0], 0));
    }
}

test "loopback client" {
    const io = std.testing.io;
    try std.testing.expect(connect(io, "ws://example.com/ws", "go") == 0);
    try std.testing.expect(connect(io, "wss://yoav:password@example.com", "go") == 0);
    const url = std.process.Environ.getAlloc(std.testing.environ, a, "SPARK_SOCKET_TEST_URL") catch return error.SkipZigTest;
    defer a.free(url);
    const Driver = struct {
        var wake = Wake{};
        fn signal() void {
            _ = wake.signal();
        }
        fn drain(io_: Io, cb: *const fn ([]const u8, i32, i32) void) !void {
            const start = now(io_);
            while (true) {
                if (now(io_) - start > 15000) return error.MissingSocketWake;
                const pending = wake.begin();
                if (pending == 0) {
                    try Io.sleep(io_, .fromMilliseconds(1), .awake);
                    continue;
                }
                const active = pump(cb);
                _ = wake.finish(pending);
                if (!active) return;
            }
        }
    };
    const Check = struct {
        var event: i32 = 0;
        var count: i32 = 0;
        fn callback(_: []const u8, handle: i32, kind: i32) void {
            if (kind == 2 and event == 2) {
                std.debug.assert(std.mem.eql(u8, read(handle), "burst"));
                count += 1;
                return;
            }
            std.debug.assert(kind == event + 1);
            event = kind;
            if (kind == 1) {
                // The peer waits for the whole outbound burst before replying.
                for ([_][]const u8{ "one", "two", "three", "spark" }) |part| {
                    if (!write(handle, part, false)) @panic("burst write failed");
                }
            }
            if (kind == 2) {
                std.debug.assert(std.mem.eql(u8, read(handle), "東京"));
                std.debug.assert(write(handle, &.{ 0, 255 }, true));
            }
            if (kind == 3) {
                std.debug.assert(std.mem.eql(u8, read(handle), &.{ 0, 255 }));
                close(handle);
            }
        }
    };
    for (0..5) |_| {
        Check.event = 0;
        Check.count = 0;
        try std.testing.expect(connectNotifying(io, url, "go", Driver.signal) != 0);
        try Driver.drain(io, Check.callback);
        try std.testing.expectEqual(4, Check.event);
        try std.testing.expectEqual(20, Check.count);
    }

    const rejected = try std.fmt.allocPrint(a, "{s}&reject=1", .{url});
    defer a.free(rejected);
    try std.testing.expect(connectNotifying(io, rejected, "bad", Driver.signal) != 0);
    const Reject = struct {
        var seen = false;
        fn callback(_: []const u8, _: i32, event: i32) void {
            std.debug.assert(event == 5);
            seen = true;
        }
    };
    try Driver.drain(io, Reject.callback);
    try std.testing.expect(Reject.seen);
}
