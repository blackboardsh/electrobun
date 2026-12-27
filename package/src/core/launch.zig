//! One trusted application consumer. Native strings are borrowed only during
//! ingress. A wake carries no pointer and may safely be posted to another loop.
const std = @import("std");
const sync = @import("synchronization.zig");
const Status = @import("api.zig").Status;

pub const Wake = *const fn () callconv(.c) void;
pub const Legacy = *const fn ([*:0]const u8) callconv(.c) void;
pub const max_events = 128;
pub const max_bytes = 2 << 20;
pub const max_input = 256 << 10;
pub const max_event = 1 << 20;

const Entry = struct {
    json: []u8,
    url: ?[:0]u8,

    fn bytes(self: Entry) usize {
        return self.json.len + if (self.url) |url| url.len + 1 else 0;
    }
    fn deinit(self: Entry, a: std.mem.Allocator) void {
        a.free(self.json);
        if (self.url) |url| a.free(url);
    }
};

fn valid(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, 0) == null and std.unicode.utf8ValidateSlice(value);
}

pub fn marked(argv: []const []const u8) bool {
    return argv.len >= 2 and std.mem.eql(u8, argv[0], "--electrobun-open") and std.mem.eql(u8, argv[1], "--");
}

// The platform may pass an absolute native filename or an already escaped
// URI. Never decode and re-encode a redirect, including its query string.
fn associationURL(a: std.mem.Allocator, arg: []const u8, windows: bool) ![]const u8 {
    if (arg.len == 0 or !valid(arg)) return error.InvalidOpen;
    const drive = windows and arg.len >= 3 and std.ascii.isAlphabetic(arg[0]) and arg[1] == ':' and (arg[2] == '\\' or arg[2] == '/');
    const unc = windows and std.mem.startsWith(u8, arg, "\\\\");
    if (!drive and !unc and (windows or arg[0] != '/')) {
        const colon = std.mem.indexOfScalar(u8, arg, ':') orelse return error.InvalidOpen;
        if (colon == 0 or !std.ascii.isAlphabetic(arg[0]) or (windows and colon == 1)) return error.InvalidOpen;
        for (arg[1..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return error.InvalidOpen;
        for (arg) |c| if (std.ascii.isControl(c)) return error.InvalidOpen;
        return arg;
    }
    if (unc and (arg.len <= 2 or arg[2] == '?' or arg[2] == '.')) return error.InvalidOpen;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (drive) "file:///" else if (unc) "file:" else "file://");
    const hex = "0123456789ABCDEF";
    for (arg, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-._~", c) != null or (drive and i == 1)) {
            try out.append(a, c);
        } else if (windows and c == '\\') {
            try out.append(a, '/');
        } else {
            try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
    return out.items;
}

pub const Queue = struct {
    allocator: std.mem.Allocator,
    mutex: sync.Mutex = .init,
    changed: sync.Condition = .init,
    entries: std.ArrayList(Entry) = .empty,
    used: usize = 0,
    closed: bool = false,
    legacy: ?Legacy = null,
    wake: ?Wake = null,
    signaled: bool = false,
    dispatch_thread: ?std.Thread.Id = null,
    active_legacy: ?Legacy = null,
    active_wake: ?Wake = null,

    pub fn close(self: *Queue, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.wake = null;
        self.legacy = null;
        while (self.dispatch_thread != null and self.dispatch_thread != std.Thread.getCurrentId())
            self.changed.waitUncancelable(io, &self.mutex);
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.clearAndFree(self.allocator);
        self.used = 0;
    }

    pub fn setWake(self: *Queue, io: std.Io, handler: ?Wake) Status {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return .closed;
        if (self.wake != handler) self.signaled = false;
        self.wake = handler;
        while (self.active_wake != null and self.active_wake != handler and self.dispatch_thread != std.Thread.getCurrentId())
            self.changed.waitUncancelable(io, &self.mutex);
        self.dispatch(io);
        return .ok;
    }

    pub fn setLegacy(self: *Queue, io: std.Io, handler: ?Legacy) Status {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return .closed;
        self.legacy = handler;
        while (self.active_legacy != null and self.active_legacy != handler and self.dispatch_thread != std.Thread.getCurrentId())
            self.changed.waitUncancelable(io, &self.mutex);
        self.dispatch(io);
        return .ok;
    }

    pub fn openURL(self: *Queue, io: std.Io, url: []const u8) Status {
        if (url.len == 0 or url.len > max_input or !valid(url)) return .invalid_argument;
        const kind: []const u8 = if (std.ascii.startsWithIgnoreCase(url, "file:")) "file" else "url";
        return self.push(io, .{ .kind = kind, .url = url }, url);
    }

    // Admit the whole group or none. A partial enqueue would duplicate
    // earlier documents when a sender retries a failed request.
    pub fn associations(self: *Queue, io: std.Io, args: []const []const u8, windows: bool) Status {
        if (args.len == 0) return .ok;
        if (args.len > max_events) return .invalid_argument;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var staged: Queue = .{ .allocator = self.allocator };
        defer staged.close(io);
        var remaining: usize = max_input;
        for (args) |arg| {
            if (arg.len > remaining) return .invalid_argument;
            remaining -= arg.len;
            const url = associationURL(arena.allocator(), arg, windows) catch |err| return if (err == error.OutOfMemory) .failed else .invalid_argument;
            const status = staged.openURL(io, url);
            if (status != .ok) return status;
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return .closed;
        if (args.len > max_events - self.entries.items.len or staged.used > max_bytes - self.used) return .would_block;
        self.entries.appendSlice(self.allocator, staged.entries.items) catch return .failed;
        self.used += staged.used;
        staged.entries.clearRetainingCapacity();
        self.dispatch(io);
        return .ok;
    }

    pub fn secondInstance(self: *Queue, io: std.Io, argv: []const []const u8, cwd: []const u8) Status {
        if (argv.len > 4096 or cwd.len > max_input or !valid(cwd)) return .invalid_argument;
        var remaining = max_input - cwd.len;
        for (argv) |arg| {
            if (arg.len > remaining or !valid(arg)) return .invalid_argument;
            remaining -= arg.len;
        }
        return self.push(io, .{ .kind = "second-instance", .argv = argv, .cwd = cwd }, null);
    }

    fn push(self: *Queue, io: std.Io, value: anytype, url: ?[]const u8) Status {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return .closed;
        if (self.entries.items.len == max_events) return .would_block;
        const a = self.allocator;
        const json = std.json.Stringify.valueAlloc(a, value, .{}) catch return .failed;
        const size = json.len + if (url) |u| u.len + 1 else 0;
        if (json.len > max_event or size > max_bytes - self.used) {
            a.free(json);
            return if (json.len > max_event) .invalid_argument else .would_block;
        }
        const owned = if (url) |u| a.dupeSentinel(u8, u, 0) catch {
            a.free(json);
            return .failed;
        } else null;
        const entry: Entry = .{ .json = json, .url = owned };
        self.entries.append(a, entry) catch {
            entry.deinit(a);
            return .failed;
        };
        self.used += size;
        self.dispatch(io);
        return .ok;
    }

    fn take(self: *Queue, index: usize) Entry {
        const entry = self.entries.orderedRemove(index);
        self.used -= entry.bytes();
        if (self.entries.items.len == 0) self.signaled = false;
        return entry;
    }

    // Enter and leave locked. Only one thread calls out, even when a callback
    // immediately reads, detaches or causes another open.
    fn dispatch(self: *Queue, io: std.Io) void {
        if (self.dispatch_thread != null or self.entries.items.len == 0) return;
        self.dispatch_thread = std.Thread.getCurrentId();
        defer {
            self.dispatch_thread = null;
            self.changed.broadcast(io);
        }
        while (self.entries.items.len != 0) {
            if (self.wake) |callback| {
                if (self.signaled) break;
                self.signaled = true;
                self.active_wake = callback;
                self.mutex.unlock(io);
                callback();
                self.mutex.lockUncancelable(io);
                self.active_wake = null;
            } else if (self.legacy) |callback| {
                // Legacy callbacks cannot represent second-instance events.
                const index = for (self.entries.items, 0..) |entry, i| {
                    if (entry.url != null) break i;
                } else break;
                const entry = self.take(index);
                self.active_legacy = callback;
                self.mutex.unlock(io);
                callback(entry.url.?.ptr);
                entry.deinit(self.allocator);
                self.mutex.lockUncancelable(io);
                self.active_legacy = null;
            } else break;
            self.changed.broadcast(io);
        }
    }

    pub fn read(self: *Queue, io: std.Io, dest: []u8, out_length: *u32) Status {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        out_length.* = 0;
        if (self.closed) return .closed;
        if (self.entries.items.len == 0) return .would_block;
        const json = self.entries.items[0].json;
        out_length.* = @intCast(json.len);
        if (json.len > dest.len) return .buffer_too_small;
        @memcpy(dest[0..json.len], json);
        self.take(0).deinit(self.allocator);
        return .ok;
    }
};

test "launch payloads own caller bytes, probes preserve data and duplicate URLs survive" {
    const io = std.testing.io;
    var queue: Queue = .{ .allocator = std.testing.allocator };
    defer queue.close(io);
    var url = "file:///tmp/caf%C3%A9%20docs".*;
    try std.testing.expectEqual(.ok, queue.openURL(io, &url));
    try std.testing.expectEqual(.ok, queue.openURL(io, &url));
    @memset(&url, 'x');
    var arg = "a b".*;
    try std.testing.expectEqual(.ok, queue.secondInstance(io, &.{ &arg, "", "--", "é" }, "/tmp/案"));
    @memset(&arg, 'x');
    var buf: [256]u8 = @splat(0xcc);
    var len: u32 = 99;
    for (0..2) |_| {
        const expected = "{\"kind\":\"file\",\"url\":\"file:///tmp/caf%C3%A9%20docs\"}";
        try std.testing.expectEqual(.buffer_too_small, queue.read(io, &.{}, &len));
        try std.testing.expectEqual(expected.len, len);
        buf[0] = 0xcc;
        try std.testing.expectEqual(.buffer_too_small, queue.read(io, buf[0 .. len - 1], &len));
        try std.testing.expectEqual(0xcc, buf[0]);
        try std.testing.expectEqual(.ok, queue.read(io, &buf, &len));
        try std.testing.expectEqualStrings(expected, buf[0..len]);
    }
    try std.testing.expectEqual(.ok, queue.read(io, &buf, &len));
    try std.testing.expectEqualStrings("{\"kind\":\"second-instance\",\"argv\":[\"a b\",\"\",\"--\",\"é\"],\"cwd\":\"/tmp/案\"}", buf[0..len]);
    try std.testing.expectEqual(.would_block, queue.read(io, &buf, &len));
    try std.testing.expectEqual(0, len);
}

test "launch wake coalesces until empty and handoff never duplicates legacy delivery" {
    const io = std.testing.io;
    var queue: Queue = .{ .allocator = std.testing.allocator };
    defer queue.close(io);
    const Capture = struct {
        var wakes: usize = 0;
        var legacy_calls: usize = 0;
        fn wake() callconv(.c) void {
            wakes += 1;
        }
        fn legacy(url: [*:0]const u8) callconv(.c) void {
            std.debug.assert(std.mem.eql(u8, std.mem.span(url), "app://legacy"));
            legacy_calls += 1;
        }
    };
    try std.testing.expectEqual(.ok, queue.openURL(io, "app://cold"));
    try std.testing.expectEqual(.ok, queue.setWake(io, Capture.wake));
    try std.testing.expectEqual(.ok, queue.setLegacy(io, Capture.legacy));
    try std.testing.expectEqual(.ok, queue.openURL(io, "app://warm"));
    try std.testing.expectEqual(1, Capture.wakes);
    var buf: [128]u8 = undefined;
    var len: u32 = 0;
    for (0..2) |_| try std.testing.expectEqual(.ok, queue.read(io, &buf, &len));
    try std.testing.expectEqual(.ok, queue.secondInstance(io, &.{}, "/path"));
    try std.testing.expectEqual(2, Capture.wakes);
    try std.testing.expectEqual(.ok, queue.openURL(io, "app://legacy"));
    try std.testing.expectEqual(0, Capture.legacy_calls);
    try std.testing.expectEqual(.ok, queue.setWake(io, null));
    try std.testing.expectEqual(1, Capture.legacy_calls);
    try std.testing.expectEqual(.ok, queue.read(io, &buf, &len));
    try std.testing.expectEqualStrings("{\"kind\":\"second-instance\",\"argv\":[],\"cwd\":\"/path\"}", buf[0..len]);
    try std.testing.expectEqual(.would_block, queue.read(io, &buf, &len));
}

test "launch handlers can drain, enqueue and unregister from a callback" {
    const io = std.testing.io;
    var queue: Queue = .{ .allocator = std.testing.allocator };
    defer queue.close(io);
    const Capture = struct {
        var current: *Queue = undefined;
        var calls: usize = 0;
        fn wake() callconv(.c) void {
            var bytes: [128]u8 = undefined;
            var n: u32 = 0;
            std.debug.assert(current.read(std.testing.io, &bytes, &n) == .ok);
            calls += 1;
            if (calls == 1) {
                std.debug.assert(current.openURL(std.testing.io, "app://nested") == .ok);
            } else {
                std.debug.assert(current.setWake(std.testing.io, null) == .ok);
            }
        }
    };
    Capture.current = &queue;
    try std.testing.expectEqual(.ok, queue.setWake(io, Capture.wake));
    try std.testing.expectEqual(.ok, queue.openURL(io, "app://initial"));
    try std.testing.expectEqual(2, Capture.calls);
    try std.testing.expectEqual(0, queue.used);
}

test "launch admission is bounded, rejects invalid text and closes deterministically" {
    const io = std.testing.io;
    var queue: Queue = .{ .allocator = std.testing.allocator };
    defer queue.close(io);
    try std.testing.expectEqual(.invalid_argument, queue.openURL(io, "file:\x00"));
    try std.testing.expectEqual(.invalid_argument, queue.secondInstance(io, &.{"\xff"}, "/"));
    for (0..max_events) |_| try std.testing.expectEqual(.ok, queue.openURL(io, "app://same"));
    try std.testing.expectEqual(.would_block, queue.openURL(io, "app://last"));
    var buf: [128]u8 = undefined;
    var len: u32 = 0;
    for (0..max_events) |_| try std.testing.expectEqual(.ok, queue.read(io, &buf, &len));
    const data = try std.testing.allocator.alloc(u8, max_input);
    defer std.testing.allocator.free(data);
    @memset(data, 'a');
    for (0..3) |_| try std.testing.expectEqual(.ok, queue.openURL(io, data));
    try std.testing.expectEqual(.would_block, queue.openURL(io, data));
    queue.close(io);
    try std.testing.expectEqual(.closed, queue.openURL(io, "app://closed"));
    try std.testing.expectEqual(.closed, queue.read(io, &buf, &len));
    try std.testing.expectEqual(0, queue.used);
}

test "association batches preserve redirect escapes, encode filenames and reject partial admission" {
    const t = std.testing;
    const io = t.io;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.close(io);
    try t.expect(!marked(&.{ "--", "file:///example" }));
    try t.expect(marked(&.{ "--electrobun-open", "--", "file:///example" }));
    try t.expectEqual(.invalid_argument, q.associations(io, &.{ "app:doc", "--delete" }, false));
    try t.expectEqual(0, q.entries.items.len);
    try t.expectEqual(.ok, q.associations(io, &.{ "app://oauth?code=a%2Bb", "/名 #%.txt", "file:///x%20y" }, false));
    try t.expectEqual(.ok, q.associations(io, &.{ "C:\\A #%.txt", "\\\\files\\a b" }, true));
    for ([_][]const u8{ "app://oauth?code=a%2Bb", "file:///%E5%90%8D%20%23%25.txt", "file:///x%20y", "file:///C:/A%20%23%25.txt", "file://files/a%20b" }, q.entries.items) |expected, entry| {
        try t.expectEqualStrings(expected, entry.url.?);
    }
    while (q.entries.items.len < max_events - 1) try t.expectEqual(.ok, q.openURL(io, "app:a"));
    try t.expectEqual(.would_block, q.associations(io, &.{ "app:a", "app:b" }, false));
    try t.expectEqual(max_events - 1, q.entries.items.len);
}
