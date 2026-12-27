//! Native network configuration is immutable and installed before the first
//! user of a partition. No request URL or header ever crosses into Core.
const std = @import("std");
const Status = @import("api.zig").Status;
const json = @import("webview_policy.zig");
const Mutex = @import("synchronization.zig").Mutex;
const A = std.mem.Allocator;
const Str = []const u8;
const Z = [*:0]const u8;
const eql = std.mem.eql;

const max_profiles = 32;
const max_rules = 64;
const max_partition = 56;
const max_count = (1 << 53) - 1;
const Rule = extern struct {
    origin: Z,
    method: Z,
    name: Z,
    value: Z,
    action: u32,
};
const Hit = *const fn (u32, u32) callconv(.c) void;
pub const Install = *const fn (Z, Z, ?[*]const Rule, u32, u32, Hit) callconv(.c) Status;

fn oneOf(s: Str, values: []const Str) bool {
    for (values) |value| if (eql(u8, s, value)) return true;
    return false;
}

pub fn partitionKey(p: ?Z) ?Str {
    const key = json.bounded(p, max_partition) orelse return null;
    const name = if (std.mem.startsWith(u8, key, "persist:")) key[8..] else key;
    if (name.len == 0 or name.len > 48 or !std.ascii.isLower(name[0])) return null;
    if (oneOf(name, &.{ "default", "system", "private" })) return null;
    for (name) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') return null;
    return key;
}

fn numeric(s: Str) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn validHost(host: Str) bool {
    if (host.len == 0 or host.len > 253) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    var count: usize = 0;
    var ipv4 = true;
    var last: Str = "";
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
        last = label;
        count += 1;
        if (!numeric(label) or label.len > 3 or (label.len > 1 and label[0] == '0') or (std.fmt.parseInt(u16, label, 10) catch return false) > 255) ipv4 = false;
    }
    // Reject alternate browser interpretations of numeric hostnames.
    if (numeric(last)) return ipv4 and count == 4;
    if (std.mem.startsWith(u8, last, "0x")) {
        for (last[2..]) |c| if (!std.ascii.isHex(c)) return true;
        return false;
    }
    return true;
}

fn endpoint(value: Str, proxy: bool) bool {
    const https = std.mem.startsWith(u8, value, "https://");
    if (https and proxy) return false;
    if (!https and !std.mem.startsWith(u8, value, "http://")) return false;
    const start: usize = if (https) 8 else 7;
    var parts = std.mem.splitScalar(u8, value[start..], ':');
    if (!validHost(parts.first())) return false;
    const port = parts.next() orelse return !proxy;
    if (parts.next() != null or port.len > 5 or !numeric(port) or port[0] == '0') return false;
    const n = std.fmt.parseInt(u16, port, 10) catch return false;
    return proxy or n != @as(u16, if (https) 443 else 80);
}

const Invalid = error.InvalidNetwork;
fn string(obj: std.json.Value, key: Str) !Str {
    const field = obj.object.get(key) orelse return Invalid;
    if (field != .string or field.string.len == 0) return Invalid;
    return field.string;
}

fn compileRule(a: A, obj: std.json.Value) !Rule {
    if (obj != .object) return Invalid;
    const origin = try string(obj, "origin");
    if (!endpoint(origin, false)) return Invalid;
    const action = try string(obj, "action");
    const code: u32 = if (eql(u8, action, "observe")) 1 else if (eql(u8, action, "block")) 2 else if (eql(u8, action, "setHeader")) 3 else return Invalid;
    var method: Str = "";
    if (obj.object.contains("method")) {
        method = try string(obj, "method");
        if (!oneOf(method, &.{ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" })) return Invalid;
    }
    var name: Str = "";
    var value: Str = "";
    if (code == 3) {
        if (!std.mem.startsWith(u8, origin, "https://")) return Invalid;
        name = try string(obj, "name");
        value = try string(obj, "value");
        if (!oneOf(name, &.{ "X-Electrobun-Client", "X-Electrobun-Channel" }) or value.len > 64) return Invalid;
        for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return Invalid;
    }
    // Reject every extra field, including hidden credential options.
    const required_fields: usize = if (code == 3) 4 else 2;
    if (obj.object.count() != required_fields + @as(usize, @intFromBool(method.len != 0))) return Invalid;
    return .{
        .origin = (try a.dupeSentinel(u8, origin, 0)).ptr,
        .method = (try a.dupeSentinel(u8, method, 0)).ptr,
        .name = (try a.dupeSentinel(u8, name, 0)).ptr,
        .value = (try a.dupeSentinel(u8, value, 0)).ptr,
        .action = code,
    };
}

const Profile = struct {
    arena: std.heap.ArenaAllocator,
    key: [:0]const u8,
    proxy: Z,
    rules: []Rule,
    ready: bool = false,

    fn create(a: A, key: Str, raw: Str) !*Profile {
        if (!json.validJSON(a, raw)) return Invalid;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        const obj = parsed.value;
        if (obj != .object) return Invalid;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const own = arena.allocator();
        var proxy: Z = "";
        var rules: []Rule = &.{};
        for (obj.object.keys()) |field| {
            if (eql(u8, field, "proxy")) {
                const url = try string(obj, field);
                if (!endpoint(url, true)) return Invalid;
                proxy = (try own.dupeSentinel(u8, url, 0)).ptr;
            } else if (eql(u8, field, "rules")) {
                const list = obj.object.get(field).?;
                if (list != .array or list.array.items.len > max_rules) return Invalid;
                rules = try own.alloc(Rule, list.array.items.len);
                for (list.array.items, rules) |item, *rule| rule.* = try compileRule(own, item);
            } else return Invalid;
        }
        if (rules.len == 0 and proxy[0] == 0) return Invalid;
        const p = try own.create(Profile);
        const partition = try own.dupeSentinel(u8, key, 0);
        p.* = .{ .arena = arena, .key = partition, .proxy = proxy, .rules = rules };
        return p;
    }

    fn destroy(self: *Profile) void {
        var arena = self.arena;
        arena.deinit();
    }
};

// A token names a row of counters, never a pointer. Only a pre-install
// failure can recycle a row. No native locks or SDK callbacks on a hit.
const Counts = struct {
    values: [max_rules]std.atomic.Value(u64) = @splat(.init(0)),
    observable: std.atomic.Value(bool) = .init(true),
    fn record(self: *Counts, index: u32) void {
        if (index == std.math.maxInt(u32)) {
            self.observable.store(false, .monotonic);
            return;
        }
        if (index >= max_rules) return;
        const value = &self.values[index];
        var old = value.load(.monotonic);
        while (old < max_count) old = value.cmpxchgWeak(old, old + 1, .monotonic, .monotonic) orelse return;
    }
};
var counts: [max_profiles]Counts = @splat(.{});
fn hit(token: u32, index: u32) callconv(.c) void {
    if (token == 0 or token > max_profiles) return;
    counts[token - 1].record(index);
}

pub const Registry = struct {
    mutex: Mutex = .init,
    entries: [max_profiles]?*Profile = @splat(null),
    // Remember prior uses even after view removal. Fingerprint collisions
    // can only refuse a late configuration, never grant one. Legacy use
    // remains unrestricted when this fixed-size history is exhausted.
    prior: [256]u64 = undefined,
    prior_len: usize = 0,
    overflow: bool = false,

    fn find(self: *Registry, key: Str) ?usize {
        for (self.entries, 0..) |maybe, i| {
            const p = maybe orelse continue;
            if (eql(u8, p.key, key)) return i;
        }
        return null;
    }

    pub fn use(self: *Registry, io: std.Io, partition: Z, cef: bool) bool {
        const key = partitionKey(partition) orelse return true;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.find(key)) |i| return !cef and self.entries[i].?.ready;
        if (!self.overflow) {
            const fingerprint = std.hash.Wyhash.hash(0, key);
            if (std.mem.findScalar(u64, self.prior[0..self.prior_len], fingerprint) != null) return true;
            if (self.prior_len == self.prior.len) {
                self.overflow = true;
            } else {
                self.prior[self.prior_len] = fingerprint;
                self.prior_len += 1;
            }
        }
        return true;
    }

    fn reserve(self: *Registry, io: std.Io, p: *Profile) ?usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.overflow or self.find(p.key) != null) return null;
        if (std.mem.findScalar(u64, self.prior[0..self.prior_len], std.hash.Wyhash.hash(0, p.key)) != null) return null;
        for (&self.entries, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = p;
                counts[i] = .{};
                return i;
            }
        }
        return null;
    }

    pub fn configure(self: *Registry, io: std.Io, a: A, partition: ?Z, config: ?Z, install: ?Install) Status {
        const key = partitionKey(partition) orelse return .invalid_argument;
        const raw = json.bounded(config, 32768) orelse return .invalid_argument;
        const bind = install orelse return .unavailable;
        const p = Profile.create(a, key, raw) catch |err| return if (err == error.OutOfMemory) .failed else .invalid_argument;
        const slot = self.reserve(io, p) orelse {
            p.destroy();
            return .denied;
        };
        // A native installation may dispatch to the UI thread. A competing
        // create must fail closed until the engine has committed the policy.
        const result = bind(p.key.ptr, p.proxy, if (p.rules.len == 0) null else p.rules.ptr, @intCast(p.rules.len), @intCast(slot + 1), hit);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (result == .ok) p.ready = true else {
            self.entries[slot] = null;
            p.destroy();
        }
        return result;
    }

    pub fn read(self: *Registry, io: std.Io, partition: ?Z, dst: ?[*]u8, capacity: u32, out: ?*u32) Status {
        const n = out orelse return .invalid_argument;
        n.* = 0;
        if (dst == null and capacity != 0) return .invalid_argument;
        const key = partitionKey(partition) orelse return .invalid_argument;
        const slot, const len = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const slot = self.find(key) orelse return .invalid_handle;
            const p = self.entries[slot].?;
            if (!p.ready) return .would_block;
            break :blk .{ slot, p.rules.len };
        };
        var matches: [max_rules]?u64 = @splat(null);
        if (counts[slot].observable.load(.monotonic)) {
            for (matches[0..len], 0..) |*value, i| value.* = counts[slot].values[i].load(.monotonic);
        }
        var buf: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        std.json.Stringify.value(.{ .matches = matches[0..len] }, .{}, &writer) catch unreachable;
        const data = writer.buffered();
        n.* = @intCast(data.len);
        if (capacity < n.*) return .buffer_too_small;
        @memcpy(dst.?[0..data.len], data);
        return .ok;
    }
};

const t = std.testing;
const sample =
    \\{"proxy":"http://127.0.0.1:8080","rules":[
    \\{"origin":"https://app.test","method":"GET","action":"observe"},
    \\{"origin":"http://ads.test:8080","action":"block"},
    \\{"origin":"https://api.test","action":"setHeader","name":"X-Electrobun-Client","value":"desktop"}]}
;
test "session network compiles immutable rules, prevents late use, isolates counters and recovers from native rejection" {
    const Mock = struct {
        var registry: *Registry = undefined;
        var token: u32 = 0;
        var callback: Hit = undefined;
        var refuse = true;
        var retained: [*]const Rule = undefined;
        fn install(partition: Z, proxy: Z, rules: ?[*]const Rule, count: u32, key: u32, record: Hit) callconv(.c) Status {
            if (registry.use(t.io, partition, false)) return .failed;
            if (count != 3 or rules == null or !eql(u8, std.mem.span(proxy), "http://127.0.0.1:8080")) return .failed;
            if (refuse) return .unavailable;
            token = key;
            callback = record;
            retained = rules.?;
            return .ok;
        }
    };
    var registry: Registry = .{};
    defer for (registry.entries) |entry| if (entry) |p| p.destroy();
    Mock.registry = &registry;
    try t.expect(registry.use(t.io, "guest", false));
    try t.expectEqual(Status.denied, registry.configure(t.io, t.allocator, "guest", sample, Mock.install));
    try t.expectEqual(Status.unavailable, registry.configure(t.io, t.allocator, "persist:office", sample, Mock.install));
    Mock.refuse = false;
    try t.expectEqual(Status.ok, registry.configure(t.io, t.allocator, "persist:office", sample, Mock.install));
    try t.expectEqual(Status.denied, registry.configure(t.io, t.allocator, "persist:office", sample, Mock.install));
    try t.expect(registry.use(t.io, "persist:office", false));
    try t.expect(!registry.use(t.io, "persist:office", true));
    try t.expect(registry.use(t.io, "persist:default", true));
    try t.expectEqualStrings("GET", std.mem.span(Mock.retained[0].method));
    try t.expectEqualStrings("http://ads.test:8080", std.mem.span(Mock.retained[1].origin));
    try t.expectEqualStrings("desktop", std.mem.span(Mock.retained[2].value));
    try t.expectEqual(@as(u32, 3), Mock.retained[2].action);
    const token = Mock.token;
    try t.expectEqual(Status.ok, registry.configure(t.io, t.allocator, "office", sample, Mock.install));
    Mock.callback(token, 1);
    Mock.callback(token, 1);
    Mock.callback(token, 2);
    var n: u32 = 0;
    var data: [2048]u8 = undefined;
    try t.expectEqual(Status.buffer_too_small, registry.read(t.io, "persist:office", null, 0, &n));
    try t.expectEqual(Status.ok, registry.read(t.io, "persist:office", &data, n, &n));
    try t.expectEqualStrings("{\"matches\":[0,2,1]}", data[0..n]);
    try t.expectEqual(Status.ok, registry.read(t.io, "office", &data, data.len, &n));
    try t.expectEqualStrings("{\"matches\":[0,0,0]}", data[0..n]);
    Mock.callback(Mock.token, std.math.maxInt(u32));
    try t.expectEqual(Status.ok, registry.read(t.io, "office", &data, data.len, &n));
    try t.expectEqualStrings("{\"matches\":[null,null,null]}", data[0..n]);
}

test "session network rejects reserved aliases, credentials, ambiguous hosts, invalid methods and unsafe headers" {
    for ([_]?Z{ null, "", "default", "system", "persist:private", "persist:default", "persist:", "persist:Guest", "persist:../guest", "guest ", "123" }) |p| try t.expect(partitionKey(p) == null);
    for ([_]Str{ "http://user:pw@host:80", "https://proxy:80", "http://proxy", "http://host:80/", "http://proxy:0", "http://host:65536", "http://127.1:80", "http://0x7f000001:80", "http://023.1.2.3:80", "http://999.1.2.3:80", "http://host:80?token=1" }) |p| try t.expect(!endpoint(p, true));
    for ([_]Str{
        \\{}
        ,
        \\{"proxy":"http://app.test:80","proxy":"http://other.test:80"}
        ,
        \\{"rules":[{"origin":"https://host:443","action":"block"}]}
        ,
        \\{"rules":[{"origin":"https://host","action":"observe","method":"CONNECT"}]}
        ,
        \\{"rules":[{"origin":"https://host","action":"observe","method":""}]}
        ,
        \\{"rules":[{"origin":"https://host","action":"observe","headers":true}]}
        ,
        \\{"rules":[{"origin":"https://host","action":"setHeader","name":"Authorization","value":"test"}]}
        ,
        \\{"rules":[{"origin":"https://host","action":"setHeader","name":"X-Electrobun-Client","value":"test\r\n"}]}
        ,
        \\{"rules":[{"origin":"http://host","action":"setHeader","name":"X-Electrobun-Client","value":"test"}]}
        ,
        \\{"proxy":"http://host:80","insecure":true}
    }) |raw| {
        if (Profile.create(t.allocator, "office", raw)) |p| {
            p.destroy();
            return error.AcceptedInvalidSettings;
        } else |_| {}
    }
}

test "session network bounds registry and rule counts without blocking unconfigured sessions" {
    const Mock = struct {
        fn install(_: Z, proxy: Z, rules: ?[*]const Rule, count: u32, _: u32, _: Hit) callconv(.c) Status {
            if (rules != null or count != 0 or proxy[0] == 0) return .failed;
            return .ok;
        }
    };
    var registry: Registry = .{};
    defer for (registry.entries) |entry| if (entry) |p| p.destroy();
    const proxy = "{\"proxy\":\"http://proxy.test:80\"}";
    var name: [30]u8 = undefined;
    for (0..max_profiles) |i| {
        const key = try std.fmt.bufPrintSentinel(&name, "office{d}", .{i}, 0);
        try t.expectEqual(Status.ok, registry.configure(t.io, t.allocator, key.ptr, proxy, Mock.install));
    }
    try t.expectEqual(Status.denied, registry.configure(t.io, t.allocator, "extra", proxy, Mock.install));
    try t.expect(registry.use(t.io, "extra", false));
    var earlier: Registry = .{};
    for (0..earlier.prior.len + 1) |i| {
        const key = try std.fmt.bufPrintSentinel(&name, "guest{d}", .{i}, 0);
        try t.expect(earlier.use(t.io, key.ptr, false));
    }
    try t.expectEqual(Status.denied, earlier.configure(t.io, t.allocator, "new", proxy, Mock.install));
    const item = "{\"action\":\"block\",\"origin\":\"https://ads.test\"}";
    const too_many = comptime blk: {
        var items: Str = item;
        for (0..max_rules) |_| items = items ++ "," ++ item;
        break :blk "{\"rules\":[" ++ items ++ "]}";
    };
    try t.expectError(Invalid, Profile.create(t.allocator, "office", too_many));
    var count: Counts = .{};
    count.values[0].store(max_count - 1, .monotonic);
    count.record(0);
    count.record(0);
    try t.expectEqual(max_count, count.values[0].load(.monotonic));
}
