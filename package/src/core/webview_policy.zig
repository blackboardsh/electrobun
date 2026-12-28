//! Opt-in permissions belong to one immutable native view/session. Neither
//! credentials nor document identity come from the page or legacy RPC.
const std = @import("std");
const Status = @import("api.zig").Status;
const lifecycle = @import("webview_lifecycle.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const C = ?[*:0]const u8;
pub const Current = *const fn (u32, C, bool) callconv(.c) u64;
pub const Grant = *const fn (u32, u64, C, bool, C) callconv(.c) Status;
pub const Request = *const fn (u32, u64, C, bool, u64, C, C) callconv(.c) Status;
pub const Install = *const fn (u32, [*:0]const u8, u32, Current, Grant, Request) callconv(.c) Status;
pub const Reply = *const fn (u32, u64, u64, bool, [*:0]const u8) callconv(.c) Status;
pub const max_id = (1 << 53) - 1;
const max_pending = 32;
const max_bytes = 256 * 1024;
const max_json = 32768;

pub fn bounded(value: C, max: usize) ?Str {
    const p = value orelse return null;
    var n: usize = 0;
    while (n <= max and p[n] != 0) : (n += 1) {}
    if (n > max) return null;
    return p[0..n];
}

pub fn validJSON(a: A, value: Str) bool {
    if (value.len > max_json) return false;
    var scanner = std.json.Scanner.initCompleteInput(a, value);
    defer scanner.deinit();
    var depth: usize = 0;
    while (true) switch (scanner.next() catch return false) {
        .object_begin, .array_begin => {
            depth += 1;
            if (depth > 64) return false;
        },
        .object_end, .array_end => depth -= 1,
        .end_of_document => return true,
        else => {},
    };
}

pub fn validOrigin(origin: Str) bool {
    if (origin.len > 280) return false;
    const https = std.mem.startsWith(u8, origin, "https://");
    if (!https and !std.mem.startsWith(u8, origin, "views://")) return false;
    var parts = std.mem.splitScalar(u8, origin[8..], ':');
    const host = parts.first();
    if (host.len == 0 or host.len > 253) return false;
    if (parts.next()) |port| {
        if (!https or parts.next() != null or port.len == 0 or port[0] == '0') return false;
        for (port) |ch| if (!std.ascii.isDigit(ch)) return false;
        const number = std.fmt.parseInt(u16, port, 10) catch return false;
        if (number == 443) return false;
    }
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    }
    return true;
}

fn grantBit(name: Str) u32 {
    if (std.mem.eql(u8, name, "camera")) return 2;
    if (std.mem.eql(u8, name, "microphone")) return 4;
    if (std.mem.eql(u8, name, "geolocation")) return 8;
    return 0;
}

const Pending = struct {
    id: u64,
    native: u64,
    epoch: u64,
    data: ?[]u8,
};

pub const Delivery = struct { epoch: u64, native: u64 };

pub const Policy = struct {
    arena: std.heap.ArenaAllocator,
    origin: [:0]const u8,
    flags: u32,
    methods: []const Str,
    wake: ?lifecycle.Wake,
    reply: ?Reply = null,
    epoch: u64 = 0,
    phase: enum { suspended, loading, committed, ready, gone } = .suspended,
    pending: std.ArrayList(Pending) = .empty,
    bytes: usize = 0,
    waking: ?std.Thread.Id = null,
    notify: bool = false,
    destroy_after_wake: bool = false,

    pub fn create(a: A, json: Str, wake: ?lifecycle.Wake) !*Policy {
        if (json.len > 8192 or !validJSON(a, json)) return error.InvalidPolicy;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const own = arena.allocator();
        const obj = try std.json.parseFromSliceLeaky(std.json.Value, own, json, .{ .allocate = .alloc_always });
        if (obj != .object) return error.InvalidPolicy;
        const origin = obj.object.get("origin") orelse return error.InvalidPolicy;
        if (origin != .string or !validOrigin(origin.string)) return error.InvalidPolicy;
        var flags: u32 = 0;
        var methods: std.ArrayList(Str) = .empty;
        for (obj.object.keys()) |key| {
            if (std.mem.eql(u8, key, "origin")) continue;
            const list = obj.object.get(key).?;
            if (list != .array) return error.InvalidPolicy;
            if (std.mem.eql(u8, key, "methods")) {
                if (list.array.items.len > 64) return error.InvalidPolicy;
                for (list.array.items) |method| {
                    if (wake == null or method != .string or method.string.len == 0 or method.string.len > 64) return error.InvalidPolicy;
                    for (method.string) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.' and ch != '-') return error.InvalidPolicy;
                    for (methods.items) |prev| if (std.mem.eql(u8, prev, method.string)) return error.InvalidPolicy;
                    try methods.append(own, method.string);
                    flags |= 1;
                }
            } else if (std.mem.eql(u8, key, "grants")) {
                for (list.array.items) |name| {
                    if (name != .string) return error.InvalidPolicy;
                    const bit = grantBit(name.string);
                    if (bit == 0 or (flags & bit) != 0) return error.InvalidPolicy;
                    flags |= bit;
                }
            } else return error.InvalidPolicy;
        }
        if (flags == 0) return error.InvalidPolicy;
        const frozen = try own.dupeSentinel(u8, origin.string, 0);
        const self = try a.create(Policy);
        self.* = .{ .arena = arena, .origin = frozen, .methods = methods.items, .flags = flags, .wake = wake };
        return self;
    }

    pub fn destroy(self: *Policy) void {
        const a = self.arena.child_allocator;
        self.revoke();
        self.pending.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }

    fn revoke(self: *Policy) void {
        self.phase = .suspended;
        self.notify = false;
        for (self.pending.items) |entry| if (entry.data) |data| self.arena.child_allocator.free(data);
        self.pending.clearRetainingCapacity();
        self.bytes = 0;
    }

    pub fn transition(self: *Policy, phase: lifecycle.Phase, url: C) void {
        if (self.phase == .gone) return;
        switch (phase) {
            .started => {
                self.revoke();
                self.phase = .loading;
            },
            .redirected => if (self.phase != .loading) self.revoke(),
            .committed => {
                const loading = self.phase == .loading;
                self.revoke();
                if (!loading or self.epoch == max_id) return;
                self.epoch += 1;
                const target = bounded(url, 16384) orelse return;
                if (!std.mem.startsWith(u8, target, self.origin)) return;
                if (target.len != self.origin.len and std.mem.indexOfScalar(u8, "/?#", target[self.origin.len]) == null) return;
                self.phase = .committed;
            },
            .cancelled, .failed => self.revoke(),
            .@"renderer-gone", .destroyed => {
                self.revoke();
                self.phase = .gone;
            },
            .blocked, .finished => {},
        }
    }

    pub fn current(self: *Policy, origin: C, main: bool) u64 {
        if (self.phase != .committed or !main or !std.mem.eql(u8, self.origin, bounded(origin, 280) orelse return 0)) return 0;
        self.phase = .ready;
        return self.epoch;
    }

    fn matches(self: *Policy, epoch: u64, origin: C, main: bool) bool {
        return main and self.phase == .ready and self.epoch == epoch and std.mem.eql(u8, self.origin, bounded(origin, 280) orelse return false);
    }

    pub fn grant(self: *Policy, epoch: u64, origin: C, main: bool, name: C) Status {
        if (!self.matches(epoch, origin, main)) return .denied;
        const bit = grantBit(bounded(name, 32) orelse return .denied);
        return if ((self.flags & bit) != 0) .ok else .denied;
    }

    pub fn enqueue(self: *Policy, view: u32, epoch: u64, origin: C, main: bool, native: u64, method_z: C, params_z: C, serial: *u64) Status {
        if (!self.matches(epoch, origin, main)) return .denied;
        const method = bounded(method_z, 64) orelse return .denied;
        for (self.methods) |allowed| {
            if (std.mem.eql(u8, allowed, method)) break;
        } else return .denied;
        if (native == 0) return .invalid_argument;
        for (self.pending.items) |entry| if (entry.native == native) return .denied;
        if (self.pending.items.len >= max_pending or serial.* >= max_id) return .would_block;
        const a = self.arena.child_allocator;
        const params = bounded(params_z, max_json) orelse return .invalid_argument;
        if (!validJSON(a, params)) return .invalid_argument;
        // Origin and method are restricted to a JSON-safe ASCII alphabet.
        const id = serial.* + 1;
        const data = std.fmt.allocPrint(a,
            \\{{"webviewId":{d},"requestId":{d},"documentEpoch":{d},"origin":"{s}","method":"{s}","params":{s}}}
        , .{ view, id, epoch, self.origin, method, params }) catch return .failed;
        if (self.bytes + data.len > max_bytes) {
            a.free(data);
            return .would_block;
        }
        self.pending.append(a, .{ .id = id, .native = native, .epoch = epoch, .data = data }) catch {
            a.free(data);
            return .failed;
        };
        serial.* = id;
        self.bytes += data.len;
        self.notify = true;
        return .ok;
    }

    pub fn read(self: *Policy, dst: ?[*]u8, capacity: u32, length: *u32) Status {
        length.* = 0;
        if (self.phase == .gone) return .closed;
        for (self.pending.items) |*entry| {
            const data = entry.data orelse continue;
            if (self.phase != .ready or self.epoch != entry.epoch) return .denied;
            length.* = @intCast(data.len);
            if (dst == null or capacity < data.len) return .buffer_too_small;
            @memcpy(dst.?[0..data.len], data);
            self.bytes -= data.len;
            self.arena.child_allocator.free(data);
            entry.data = null;
            return .ok;
        }
        return .would_block;
    }

    pub fn take(self: *Policy, id: u64) ?Delivery {
        if (self.phase != .ready) return null;
        for (self.pending.items, 0..) |entry, i| {
            if (entry.id != id or entry.epoch != self.epoch or entry.data != null) continue;
            _ = self.pending.orderedRemove(i);
            return .{ .epoch = entry.epoch, .native = entry.native };
        }
        return null;
    }
};

const test_origin = "https://app.test";
const test_json =
    \\{"origin":"https://app.test","methods":["getTheme"],"grants":["camera"]}
;
fn testWake(_: u32) callconv(.c) void {}

test "policy accepts exact origins and unambiguous allow lists only" {
    const t = std.testing;
    for ([_]Str{
        "http://app.test",        "https://app.test/",    "https://.app.test",    "https://*.app.test",
        "https://APP.test",       "https://app.test:443", "https://app.test:080", "https://name@app.test",
        "https://app.test:65536", "views://app:12",       "https://app.test?",    "https://app.test#",
    }) |origin| try t.expect(!validOrigin(origin));
    for ([_]Str{ "https://app.test", "https://app.test:8443", "views://app" }) |origin| try t.expect(validOrigin(origin));
    for ([_]Str{
        \\{"origin":"https://app.test","methods":[]}
        ,
        \\{"origin":"https://app.test","methods":[[65]]}
        ,
        \\{"origin":"https://app.test","methods":["*"]}
        ,
        \\{"origin":"https://app.test","methods":["a","a"]}
        ,
        \\{"origin":"https://app.test","grants":["unknown"]}
        ,
        \\{"origin":"https://app.test","grants":["camera","camera"]}
        ,
        \\{"origin":"https://app.test","grants":["camera"],"all":true}
        ,
    }) |bad| try t.expectError(error.InvalidPolicy, Policy.create(t.allocator, bad, testWake));
    try t.expectError(error.InvalidPolicy, Policy.create(t.allocator, test_json, null));
    const grants = try Policy.create(t.allocator,
        \\{"origin":"views://app","grants":["microphone","geolocation"]}
    , null);
    defer grants.destroy();
    try t.expectEqual(12, grants.flags);
}

test "policy requires two independent native proofs and never inherits grants after navigation" {
    const t = std.testing;
    const p = try Policy.create(t.allocator, test_json, testWake);
    defer p.destroy();
    try t.expectEqual(0, p.current(test_origin, true));
    for ([_][*:0]const u8{ "https://app.test.evil/", "https://app.test@another.test", "https://app.test:123", "views://app" }) |url| {
        p.transition(.started, null);
        p.transition(.committed, url);
        try t.expectEqual(0, p.current(test_origin, true));
    }
    p.transition(.started, null);
    p.transition(.committed, test_origin ++ "/home");
    try t.expectEqual(0, p.current("https://elsewhere", true));
    try t.expectEqual(0, p.current(test_origin, false));
    const epoch = p.current(test_origin, true);
    try t.expect(epoch != 0);
    try t.expectEqual(0, p.current(test_origin, true));
    try t.expectEqual(Status.denied, p.grant(epoch, test_origin, false, "camera"));
    try t.expectEqual(Status.denied, p.grant(epoch, "https://elsewhere", true, "camera"));
    try t.expectEqual(Status.denied, p.grant(epoch, test_origin, true, "microphone"));
    p.transition(.blocked, null);
    try t.expectEqual(Status.ok, p.grant(epoch, test_origin, true, "camera"));
    p.transition(.started, test_origin);
    try t.expectEqual(Status.denied, p.grant(epoch, test_origin, true, "camera"));
    p.transition(.cancelled, null);
    p.transition(.committed, test_origin);
    try t.expectEqual(0, p.current(test_origin, true));
    p.transition(.@"renderer-gone", null);
    p.transition(.started, null);
    p.transition(.committed, test_origin);
    try t.expectEqual(0, p.current(test_origin, true));
}

test "policy bounds requests including consumed requests awaiting reply" {
    const t = std.testing;
    const p = try Policy.create(t.allocator, test_json, testWake);
    defer p.destroy();
    p.transition(.started, null);
    p.transition(.committed, test_origin);
    const epoch = p.current(test_origin, true);
    var serial: u64 = 0;
    try t.expectEqual(Status.denied, p.enqueue(1, epoch, test_origin, true, 1, "other", "{}", &serial));
    try t.expectEqual(Status.denied, p.enqueue(1, epoch, test_origin, false, 1, "getTheme", "{}", &serial));
    try t.expectEqual(Status.invalid_argument, p.enqueue(1, epoch, test_origin, true, 1, "getTheme", "null,null", &serial));
    var len: u32 = 0;
    var buf: [1024]u8 = undefined;
    for (1..max_pending + 1) |id| {
        try t.expectEqual(Status.ok, p.enqueue(1, epoch, test_origin, true, id, "getTheme", "{\"key\":42}", &serial));
        try t.expect(p.take(serial) == null);
        try t.expectEqual(Status.buffer_too_small, p.read(null, 0, &len));
        try t.expectEqual(Status.ok, p.read(&buf, buf.len, &len));
        try t.expect(validJSON(t.allocator, buf[0..len]));
    }
    try t.expectEqual(Status.would_block, p.enqueue(1, epoch, test_origin, true, 100, "getTheme", "null", &serial));
    try t.expectEqual(1, p.take(1).?.native);
    try t.expect(p.take(1) == null);
    try t.expectEqual(Status.ok, p.enqueue(1, epoch, test_origin, true, 100, "getTheme", "null", &serial));
    p.transition(.failed, null);
    try t.expectEqual(Status.would_block, p.read(&buf, buf.len, &len));
    try t.expect(p.take(2) == null);
    try t.expectEqual(0, p.bytes);
}
