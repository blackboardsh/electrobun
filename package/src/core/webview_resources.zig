//! Per-view, single-document resource streams. The registry mutex protects
//! all changes; callbacks carry IDs only and run outside the lock.
const std = @import("std");
const policy = @import("webview_policy.zig");
const lifecycle = @import("webview_lifecycle.zig");
const Status = @import("api.zig").Status;
const Str = []const u8;
const C = ?[*:0]const u8;
const A = std.mem.Allocator;
pub const Ready = *const fn (u64) callconv(.c) void;
pub const Open = *const fn (u32, C, bool, C, C, ?Ready, ?*u64) callconv(.c) Status;
pub const Read = *const fn (u64, ?*Headers, ?[*]u8, u32, ?*u32) callconv(.c) Status;
pub const Close = *const fn (u64) callconv(.c) void;
pub const Install = *const fn (u32, [*:0]const u8, Open, Read, Close) callconv(.c) u32;
const prefix = "/__electrobun_resource/";
pub const max_chunk = 65536;
const buffer_limit = 4 * max_chunk;
const max_streams = 32;

pub const Headers = extern struct {
    total: u64,
    offset: u64,
    length: u64,
    status: u32,
    mime: [128]u8,
};

fn decimal(s: Str) ?u64 {
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(u64, s, 10) catch return null;
    return if (n <= policy.max_id) n else null;
}

const Range = struct {
    first: ?u64 = null,
    last: ?u64 = null,

    fn parse(raw: Str) ?Range {
        if (raw.len == 0) return .{};
        if (!std.ascii.startsWithIgnoreCase(raw, "bytes=")) return null;
        const dash = std.mem.indexOfScalarPos(u8, raw, 6, '-') orelse return null;
        if (dash == 6) return .{ .last = decimal(raw[7..]) orelse return null };
        const first = decimal(raw[6..dash]) orelse return null;
        if (dash == raw.len - 1) return .{ .first = first };
        const last = decimal(raw[dash + 1 ..]) orelse return null;
        if (last < first) return null;
        return .{ .first = first, .last = last };
    }

    fn resolve(self: Range, code: u32, total: u64, mime: Str) ?Headers {
        if (total > policy.max_id or (code != 200 and (code < 400 or code > 599 or code == 416))) return null;
        const slash = std.mem.indexOfScalar(u8, mime, '/') orelse return null;
        if (slash == 0 or slash == mime.len - 1 or mime.len > 127) return null;
        for (mime, 0..) |ch, i| if (i != slash and !std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "!#$&^_.+-", ch) == null) return null;
        var h: Headers = .{ .total = total, .length = total, .offset = 0, .status = code, .mime = @splat(0) };
        @memcpy(h.mime[0..mime.len], mime);
        if (code != 200 or (self.first == null and self.last == null)) return h;
        h.offset = self.first orelse total -| self.last.?;
        if (h.offset >= total) {
            h.offset = 0;
            h.length = 0;
            h.status = 416;
        } else {
            const end = if (self.first != null and self.last != null) @min(self.last.? + 1, total) else total;
            h.length = end - h.offset;
            h.status = 206;
        }
        return h;
    }
};

fn resourcePath(raw: Str, out: []u8) ?Str {
    if (raw.len == 0 or raw.len > out.len) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var ch = raw[i];
        if (ch == '%') {
            if (raw.len - i < 3) return null;
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return null;
            ch = (hi << 4) | lo;
            if (ch == '/' or ch == '%') return null;
            i += 2;
        }
        if (std.ascii.isControl(ch) or std.mem.indexOfScalar(u8, "\\:?#", ch) != null) return null;
        out[n] = ch;
        n += 1;
    }
    const result = out[0..n];
    if (!std.unicode.utf8ValidateSlice(result)) return null;
    var parts = std.mem.splitScalar(u8, result, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return result;
}

const Scope = struct {
    origin: Str,
    wake: lifecycle.Wake,
    phase: enum { blank, loading, active, revoked } = .blank,

    fn local(self: Scope, url: Str) bool {
        return url.len > self.origin.len and std.mem.startsWith(u8, url, self.origin) and url[self.origin.len] == '/';
    }

    fn transition(self: *Scope, phase: lifecycle.Phase, raw: C) void {
        if (self.phase == .revoked) return;
        const url = policy.bounded(raw, 16384) orelse "";
        // CEF's initial blank commit can be ordered after OnBeforeBrowse
        // for the first local URL. The lifecycle adapter then synthesizes
        // another start for the real commit. Grant nothing until that commit.
        if (self.phase != .active and std.mem.eql(u8, url, "about:blank")) switch (phase) {
            .started, .redirected, .committed, .finished => return,
            else => {},
        };
        switch (phase) {
            .started => self.phase = if (self.phase != .active and self.local(url)) .loading else .revoked,
            .committed => self.phase = if (self.phase == .loading and self.local(url)) .active else .revoked,
            .blocked, .finished => {},
            else => self.phase = .revoked,
        }
    }
};

pub const Stream = struct {
    view: u32,
    id: u64,
    ready: Ready,
    range: Range,
    request: ?[]u8,
    notify_host: bool = true,
    notify_native: bool = false,
    waiting: bool = false,
    writable: bool = false,
    blocked: usize = 0,
    aborted: bool = false,
    cancelled_event: bool = false,
    native_closed: bool = false,
    headers: ?Headers = null,
    ring: []u8 = &.{},
    head: usize = 0,
    used: usize = 0,
    sent: u64 = 0,

    fn clear(self: *Stream, a: A) void {
        if (self.request) |data| a.free(data);
        self.request = null;
        a.free(self.ring);
        self.ring = &.{};
        self.used = 0;
    }

    fn wakeReader(self: *Stream) void {
        if (self.waiting) self.notify_native = true;
        self.waiting = false;
    }

    pub fn begin(self: *Stream, code: u32, mime: Str, total: u64, off: *u64, len: *u64) Status {
        if (self.aborted) return .cancelled;
        if (self.headers != null or self.request != null) return .denied;
        const h = self.range.resolve(code, total, mime) orelse return .invalid_argument;
        self.headers = h;
        off.* = h.offset;
        len.* = h.length;
        self.wakeReader();
        return .ok;
    }

    pub fn write(self: *Stream, a: A, data: []const u8) Status {
        if (self.aborted) return .cancelled;
        const h = self.headers orelse return .denied;
        if (data.len == 0 or data.len > max_chunk or data.len > h.length - self.sent) return .invalid_argument;
        if (self.ring.len == 0) self.ring = a.alloc(u8, @intCast(@min(buffer_limit, h.length))) catch return .failed;
        if (data.len > self.ring.len - self.used) {
            self.blocked = data.len;
            return .would_block;
        }
        const tail = (self.head + self.used) % self.ring.len;
        const first = @min(self.ring.len - tail, data.len);
        @memcpy(self.ring[tail..][0..first], data[0..first]);
        @memcpy(self.ring[0 .. data.len - first], data[first..]);
        self.used += data.len;
        self.sent += data.len;
        self.blocked = 0;
        self.writable = false;
        self.wakeReader();
        return .ok;
    }

    pub fn read(self: *Stream, headers: ?*Headers, buf: ?[*]u8, capacity: u32, len: *u32) Status {
        len.* = 0;
        if (self.aborted) return .cancelled;
        if (headers == null and (buf == null or capacity == 0 or capacity > max_chunk)) return .invalid_argument;
        const h = self.headers orelse {
            self.waiting = true;
            return .would_block;
        };
        if (headers) |out| {
            out.* = h;
            return .ok;
        }
        if (self.used == 0) {
            if (self.sent == h.length) return .ok;
            self.waiting = true;
            return .would_block;
        }
        const count = @min(capacity, self.used);
        const first = @min(count, self.ring.len - self.head);
        @memcpy(buf.?[0..first], self.ring[self.head..][0..first]);
        @memcpy(buf.?[first..count], self.ring[0 .. count - first]);
        self.used -= count;
        self.head = (self.head + count) % self.ring.len;
        len.* = @intCast(count);
        if (self.blocked != 0 and self.ring.len - self.used >= self.blocked) {
            self.blocked = 0;
            self.writable = true;
            self.notify_host = true;
        }
        return .ok;
    }
};

pub const Notice = union(enum) {
    host: struct { wake: lifecycle.Wake, view: u32 },
    native: struct { ready: Ready, id: u64 },

    pub fn run(self: Notice) void {
        switch (self) {
            .host => |n| n.wake(n.view),
            .native => |n| n.ready(n.id),
        }
    }
};

pub const Registry = struct {
    allocator: A,
    scopes: std.AutoHashMapUnmanaged(u32, Scope) = .empty,
    slots: [max_streams]?Stream = @splat(null),
    serial: u64 = 0,
    cursor: usize = 0,
    dispatch_thread: ?std.Thread.Id = null,
    dispatch_view: u32 = 0,
    closed: bool = false,

    pub fn add(self: *Registry, id: u32, origin: Str, wake: lifecycle.Wake) Status {
        if (self.closed) return .closed;
        if (self.scopes.contains(id)) return .denied;
        const copy = self.allocator.dupe(u8, origin) catch return .failed;
        self.scopes.put(self.allocator, id, .{ .origin = copy, .wake = wake }) catch {
            self.allocator.free(copy);
            return .failed;
        };
        return .ok;
    }

    pub fn remove(self: *Registry, view: u32) void {
        const item = self.scopes.fetchRemove(view) orelse return;
        self.allocator.free(item.value.origin);
        if (self.scopes.count() == 0) self.scopes.clearAndFree(self.allocator);
        for (&self.slots) |*slot| if (slot.*) |*s| {
            if (s.view != view) continue;
            s.clear(self.allocator);
            slot.* = null;
        };
    }

    pub fn transition(self: *Registry, view: u32, phase: lifecycle.Phase, url: C) void {
        const scope = self.scopes.getPtr(view) orelse return;
        if (scope.phase == .revoked) return;
        scope.transition(phase, url);
        if (scope.phase == .revoked) {
            for (&self.slots) |*slot| if (slot.*) |*s| {
                if (s.view == view) self.abort(s, true);
            };
        }
    }

    pub fn open(self: *Registry, view: u32, origin: C, trusted: bool, url_z: C, range_z: C, ready: Ready, out: *u64) Status {
        out.* = 0;
        const scope = self.scopes.get(view) orelse return .denied;
        if (!trusted or scope.phase != .active or !std.mem.eql(u8, scope.origin, policy.bounded(origin, 280) orelse return .denied)) return .denied;
        const url = policy.bounded(url_z, 4500) orelse return .invalid_argument;
        if (!scope.local(url)) return .denied;
        const rest = url[scope.origin.len..];
        if (!std.mem.startsWith(u8, rest, prefix)) return .denied;
        var storage: [4096]u8 = undefined;
        const path = resourcePath(rest[prefix.len..], &storage) orelse return .invalid_argument;
        const raw = policy.bounded(range_z orelse "", 64) orelse return .invalid_argument;
        const range = Range.parse(raw) orelse return .invalid_argument;
        if (self.serial >= policy.max_id) return .closed;
        var view_count: usize = 0;
        var empty: ?*?Stream = null;
        for (&self.slots) |*slot| {
            if (slot.*) |s| {
                if (s.view == view) view_count += 1;
            } else empty = slot;
        }
        if (view_count >= 8) return .would_block;
        const slot = empty orelse return .would_block;
        const id = self.serial + 1;
        const request = std.json.Stringify.valueAlloc(self.allocator, .{ .kind = "request", .requestId = id, .path = path, .range = raw }, .{}) catch return .failed;
        slot.* = .{ .view = view, .id = id, .ready = ready, .range = range, .request = request };
        self.serial = id;
        out.* = id;
        return .ok;
    }

    fn findSlot(self: *Registry, id: u64) ?*?Stream {
        for (&self.slots) |*slot| if (slot.*) |s| {
            if (s.id == id) return slot;
        };
        return null;
    }

    pub fn find(self: *Registry, id: u64) ?*Stream {
        const slot = self.findSlot(id) orelse return null;
        return &slot.*.?;
    }

    pub fn owned(self: *Registry, view: u32, id: u64) ?*Stream {
        const s = self.find(id) orelse return null;
        return if (s.view == view) s else null;
    }

    pub fn abort(self: *Registry, s: *Stream, tell_host: bool) void {
        if (s.aborted) return;
        const incomplete = if (s.headers) |h| h.length != s.sent else true;
        s.cancelled_event = tell_host and incomplete and s.request == null;
        s.notify_host = s.cancelled_event;
        s.notify_native = !s.native_closed;
        s.aborted = true;
        s.writable = false;
        s.clear(self.allocator);
    }

    pub fn close(self: *Registry, id: u64) void {
        const slot = self.findSlot(id) orelse return;
        const s = &slot.*.?;
        s.native_closed = true;
        s.notify_native = false;
        self.abort(s, true);
        if (!s.cancelled_event) slot.* = null;
    }

    pub fn nextNotice(self: *Registry) ?Notice {
        for (&self.slots) |*slot| if (slot.*) |*s| {
            if (s.notify_native) {
                s.notify_native = false;
                return .{ .native = .{ .ready = s.ready, .id = s.id } };
            }
            if (s.notify_host) {
                s.notify_host = false;
                const scope = self.scopes.get(s.view) orelse continue;
                return .{ .host = .{ .wake = scope.wake, .view = s.view } };
            }
        };
        return null;
    }

    pub fn event(self: *Registry, view: u32, dst: ?[*]u8, capacity: u32, len: *u32) Status {
        len.* = 0;
        const scope = self.scopes.get(view) orelse return .invalid_handle;
        for (0..self.slots.len) |i| {
            const index = (self.cursor + i) % self.slots.len;
            const slot = &self.slots[index];
            const s = if (slot.*) |*stream| stream else continue;
            if (s.view != view or (s.request == null and !s.writable and !s.cancelled_event)) continue;
            var buffer: [128]u8 = undefined;
            const data = s.request orelse std.fmt.bufPrint(&buffer,
                \\{{"kind":"{s}","requestId":{d}}}
            , .{ if (s.cancelled_event) @as(Str, "cancelled") else "writable", s.id }) catch return .failed;
            len.* = @intCast(data.len);
            if (dst == null or capacity < data.len) return .buffer_too_small;
            @memcpy(dst.?[0..data.len], data);
            if (s.request) |request| self.allocator.free(request);
            s.request = null;
            s.notify_host = false;
            s.writable = false;
            s.cancelled_event = false;
            if (s.native_closed) slot.* = null;
            self.cursor = (index + 1) % self.slots.len;
            return .ok;
        }
        return if (scope.phase == .revoked) .closed else .would_block;
    }
};

const test_origin = "views://app";
const test_doc = test_origin ++ "/index.html";
const test_url = test_origin ++ prefix ++ "assets/%F0%9F%8C%B1.txt";
fn testWake(_: u32) callconv(.c) void {}
fn testReady(_: u64) callconv(.c) void {}

test "resource origin, frame, document and path checks reject crossed and stale requests" {
    const t = std.testing;
    var registry: Registry = .{ .allocator = t.allocator };
    try t.expectEqual(Status.ok, registry.add(7, test_origin, testWake));
    defer registry.remove(7);
    var token: u64 = 0;
    try t.expectEqual(Status.denied, registry.open(7, test_origin, true, test_url, null, testReady, &token));
    registry.transition(7, .started, "about:blank");
    registry.transition(7, .committed, "about:blank");
    registry.transition(7, .started, test_doc);
    registry.transition(7, .redirected, "about:blank");
    registry.transition(7, .committed, "about:blank");
    try t.expectEqual(Status.denied, registry.open(7, test_origin, true, test_url, null, testReady, &token));
    registry.transition(7, .started, test_doc);
    registry.transition(7, .committed, test_doc);
    try t.expectEqual(Status.denied, registry.open(7, test_origin, false, test_url, null, testReady, &token));
    try t.expectEqual(Status.denied, registry.open(8, test_origin, true, test_url, null, testReady, &token));
    try t.expectEqual(Status.denied, registry.open(7, "views://app.evil", true, test_url, null, testReady, &token));
    try t.expectEqual(Status.denied, registry.open(7, test_origin, true, "views://app.evil" ++ prefix ++ "x", null, testReady, &token));
    try t.expectEqual(Status.denied, registry.open(7, test_origin, true, test_doc, null, testReady, &token));
    for ([_]Str{ "", "/", "path//file", "/file", ".", "..", "%2e%2e/test", "%2Fdir", "%5c", "C:foo", "%25", "%00", "%ff", "a?", "a#b", "%xy" }) |bad| {
        var scratch: [64]u8 = undefined;
        try t.expect(resourcePath(bad, &scratch) == null);
    }
    try t.expectEqual(Status.ok, registry.open(7, test_origin, true, test_url, null, testReady, &token));
    var length: u32 = 0;
    var buffer: [512]u8 = undefined;
    try t.expectEqual(Status.buffer_too_small, registry.event(7, null, 0, &length));
    try t.expectEqual(Status.ok, registry.event(7, &buffer, length, &length));
    try t.expect(std.mem.indexOf(u8, buffer[0..length], "assets/🌱.txt") != null);
    try t.expect(registry.owned(8, token) == null);
    registry.transition(7, .started, test_doc);
    registry.transition(7, .committed, test_doc);
    try t.expectEqual(Status.cancelled, registry.find(token).?.read(null, &buffer, 1, &length));
    registry.close(token);
    try t.expectEqual(Status.ok, registry.event(7, &buffer, buffer.len, &length));
    try t.expect(std.mem.indexOf(u8, buffer[0..length], "cancelled") != null);
    try t.expect(registry.find(token) == null);
    try t.expectEqual(Status.closed, registry.event(7, &buffer, buffer.len, &length));
    try t.expectEqual(Status.denied, registry.open(7, test_origin, true, test_url, null, testReady, &token));
}

test "resource single ranges clamp, honor suffixes and reject ambiguous metadata" {
    const t = std.testing;
    const Case = struct { Str, u32, u64, u64 };
    for ([_]Case{ .{ "", 200, 0, 10 }, .{ "bytes=3-5", 206, 3, 3 }, .{ "bytes=8-", 206, 8, 2 }, .{ "bytes=-4", 206, 6, 4 }, .{ "bytes=-50", 206, 0, 10 }, .{ "bytes=9-200", 206, 9, 1 }, .{ "bytes=10-", 416, 0, 0 }, .{ "bytes=-0", 416, 0, 0 } }) |c| {
        const range = Range.parse(c[0]).?;
        const h = range.resolve(200, 10, "text/plain").?;
        try t.expectEqual(c[1], h.status);
        try t.expectEqual(c[2], h.offset);
        try t.expectEqual(c[3], h.length);
        try t.expectEqual(404, range.resolve(404, 10, "text/plain").?.status);
    }
    try t.expectEqual(416, Range.parse("bytes=0-").?.resolve(200, 0, "text/plain").?.status);
    for ([_]Str{ "bytes=", "bytes=-", "items=1-2", "bytes=1-2,3-4", "bytes=-1-2", "bytes=5-2", "bytes=1_2-", "bytes=9007199254740992-", "bytes=3-\n" }) |bad|
        try t.expect(Range.parse(bad) == null);
    for ([_]Str{ "", "/", "text/", "text/plain\r\nInjected: x", "*/*", "text/plain; p=" }) |bad| try t.expect(Range.parse("").?.resolve(200, 10, bad) == null);
    for ([_]u32{ 0, 101, 206, 302, 416, 600 }) |bad| try t.expect(Range.parse("").?.resolve(bad, 10, "text/plain") == null);
}

test "resource stream applies byte backpressure, wraps without loss and releases after native close" {
    const t = std.testing;
    var r: Registry = .{ .allocator = t.allocator };
    try t.expectEqual(Status.ok, r.add(7, test_origin, testWake));
    defer r.remove(7);
    r.transition(7, .started, test_doc);
    r.transition(7, .committed, test_doc);
    var token: u64 = 0;
    try t.expectEqual(Status.ok, r.open(7, test_origin, true, test_url, null, testReady, &token));
    const stream = r.find(token).?;
    var n: u32 = 0;
    var data: [max_chunk]u8 = undefined;
    var h: Headers = undefined;
    try t.expectEqual(Status.would_block, stream.read(&h, null, 0, &n));
    try t.expectEqual(Status.ok, r.event(7, &data, data.len, &n));
    var off: u64 = 0;
    var len: u64 = 0;
    try t.expectEqual(Status.ok, stream.begin(200, "application/octet-stream", buffer_limit + max_chunk, &off, &len));
    try t.expect(r.nextNotice().? == .native);
    try t.expectEqual(Status.ok, stream.read(&h, null, 0, &n));
    try t.expectEqual(Status.would_block, stream.read(null, &data, data.len, &n));
    for (1..5) |i| {
        @memset(&data, @intCast(i));
        try t.expectEqual(Status.ok, stream.write(t.allocator, &data));
    }
    try t.expect(r.nextNotice().? == .native);
    try t.expectEqual(Status.would_block, stream.write(t.allocator, &data));
    try t.expectEqual(Status.ok, stream.read(null, &data, max_chunk - 1, &n));
    try t.expectEqual(1, data[0]);
    try t.expect(r.nextNotice() == null);
    try t.expectEqual(Status.ok, stream.read(null, &data, 2, &n));
    try t.expectEqualSlices(u8, &.{ 1, 2 }, data[0..n]);
    try t.expect(r.nextNotice().? == .host);
    try t.expectEqual(Status.ok, r.event(7, &data, data.len, &n));
    try t.expect(std.mem.indexOf(u8, data[0..n], "writable") != null);
    @memset(&data, 5);
    try t.expectEqual(Status.ok, stream.write(t.allocator, &data));
    try t.expectEqual(Status.invalid_argument, stream.write(t.allocator, "x"));
    var position: usize = max_chunk + 1;
    while (true) {
        try t.expectEqual(Status.ok, stream.read(null, &data, 3019, &n));
        if (n == 0) break;
        for (data[0..n]) |byte| {
            try t.expectEqual(position / max_chunk + 1, byte);
            position += 1;
        }
    }
    try t.expectEqual(len, position);
    r.close(token);
    try t.expect(r.find(token) == null);
}

test "resource admission and cancellation keep bounded slots available across views" {
    const t = std.testing;
    var r: Registry = .{ .allocator = t.allocator };
    defer for (1..6) |id| r.remove(@intCast(id));
    var token: u64 = 0;
    var last: u64 = 0;
    for (1..6) |i| {
        const id: u32 = @intCast(i);
        try t.expectEqual(Status.ok, r.add(id, test_origin, testWake));
        r.transition(id, .started, test_doc);
        r.transition(id, .committed, test_doc);
        if (i < 5) for (0..8) |_| {
            try t.expectEqual(Status.ok, r.open(id, test_origin, true, test_url, null, testReady, &token));
            last = token;
        };
        try t.expectEqual(Status.would_block, r.open(id, test_origin, true, test_url, null, testReady, &token));
        try t.expectEqual(0, token);
    }
    // Abort before the host receives the open. No spurious cancellation event.
    r.close(last);
    r.close(last);
    try t.expectEqual(Status.ok, r.open(5, test_origin, true, test_url, null, testReady, &token));
    var buf: [512]u8 = undefined;
    var n: u32 = 0;
    try t.expectEqual(Status.ok, r.event(5, &buf, buf.len, &n));
    const stream = r.find(token).?;
    r.abort(stream, false);
    try t.expectEqual(Status.cancelled, stream.write(t.allocator, "late"));
    try t.expectEqual(Status.cancelled, stream.read(null, &buf, buf.len, &n));
    r.close(token);
    try t.expectEqual(Status.would_block, r.event(5, &buf, buf.len, &n));
    try t.expect(r.find(token) == null);
}
