//! Optional sidecar stdio protocol v1. Both peers must opt in. Keep stderr
//! for diagnostics and drain it concurrently. The ordinary byte API is unchanged.
//!
//! Each stdin/stdout frame is "EB", version byte 1, kind byte, little-endian
//! u32 correlation ID and u32 payload size, then at most 1 MiB of payload.
//! bytes (0) carries arbitrary bytes with ID 0. All RPC IDs are nonzero and
//! caller-assigned, unique while outstanding. request (1) carries a JSON
//! object {method, params}, result (2) a direct JSON value, failure (3) a
//! {code, message} string pair. cancel (4) has no payload and is advisory.
//! Peers may race a reply with cancellation. JSON is UTF-8 with at most 64
//! nested containers. A method is 1..128 UTF-8 bytes without NUL.
//!
//! Use one Decoder and serialize Encoder writes per stream. On WouldBlock,
//! retain state and retry after child.ready(.stdout) or child.ready(.stdin)
//! on a worker. Drain outputs independently of writes. Call child.cancel()
//! for process cancellation. Discard state on malformed input or transport
//! failure. No implicit workers, registry, waiting or process ownership.
const std = @import("std");
pub const max_payload = 1024 * 1024;
pub const Kind = enum(u8) { bytes, request, result, failure, cancel };
pub const Failure = struct { code: []const u8, message: []const u8 };
pub fn Request(comptime T: type) type {
    return struct { method: []const u8, params: T };
}

/// Borrows payload until decoder storage is reused or outbound storage changes.
/// Each parsed value owns its data. Call deinit on the returned Parsed.
pub const Frame = struct {
    kind: Kind,
    id: u32,
    payload: []const u8,

    pub fn parseRequest(self: Frame, comptime T: type, allocator: std.mem.Allocator) !std.json.Parsed(Request(T)) {
        if (self.kind != .request) return error.WrongKind;
        return parse(Request(T), allocator, self.payload);
    }
    pub fn parseResult(self: Frame, comptime T: type, allocator: std.mem.Allocator, id: u32) !std.json.Parsed(T) {
        if (self.id != id) return error.WrongId;
        if (self.kind != .result) return error.WrongKind;
        return parse(T, allocator, self.payload);
    }
    pub fn parseFailure(self: Frame, allocator: std.mem.Allocator, id: u32) !std.json.Parsed(Failure) {
        if (self.id != id) return error.WrongId;
        if (self.kind != .failure) return error.WrongKind;
        return parse(Failure, allocator, self.payload);
    }
    fn parse(comptime T: type, allocator: std.mem.Allocator, data: []const u8) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, allocator, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    }
};

fn check(kind: Kind, id: u32, len: usize) !void {
    if (len > max_payload) return error.FrameTooLarge;
    if ((kind == .bytes) != (id == 0)) return error.InvalidId;
    switch (kind) {
        .bytes => {},
        .cancel => if (len != 0) return error.InvalidLength,
        else => if (len == 0) return error.InvalidLength,
    }
}

pub fn request(storage: []u8, id: u32, method: []const u8, params: anytype) !Encoder {
    return json(storage, .request, id, .{ .method = method, .params = params });
}
pub fn result(storage: []u8, id: u32, value: anytype) !Encoder {
    return json(storage, .result, id, value);
}
pub fn failure(storage: []u8, id: u32, value: Failure) !Encoder {
    return json(storage, .failure, id, value);
}
pub fn cancel(id: u32) !Encoder {
    return Encoder.init(.{ .kind = .cancel, .id = id, .payload = "" });
}
pub fn bytes(data: []const u8) !Encoder {
    return Encoder.init(.{ .kind = .bytes, .id = 0, .payload = data });
}
fn json(storage: []u8, kind: Kind, id: u32, value: anytype) !Encoder {
    var w = std.Io.Writer.fixed(storage[0..@min(storage.len, max_payload)]);
    std.json.Stringify.value(value, .{}, &w) catch return error.NoSpaceLeft;
    return Encoder.init(.{ .kind = kind, .id = id, .payload = w.buffered() });
}

/// Borrows the outbound buffer through the final write. Keep that buffer
/// separate from receive storage when pumping both directions concurrently.
pub const Encoder = struct {
    header: [12]u8 = undefined,
    body: []const u8,
    sent: usize = 0,

    pub fn init(frame: Frame) !Encoder {
        try check(frame.kind, frame.id, frame.payload.len);
        try validate(frame);
        var enc: Encoder = .{ .body = frame.payload };
        enc.header[0..4].* = .{ 'E', 'B', 1, @backingInt(frame.kind) };
        std.mem.writeInt(u32, enc.header[4..8], frame.id, .little);
        std.mem.writeInt(u32, enc.header[8..12], @intCast(frame.payload.len), .little);
        return enc;
    }
    pub fn pending(self: *const Encoder) []const u8 {
        return if (self.sent < 12) self.header[self.sent..] else self.body[self.sent - 12 ..];
    }
    pub fn advance(self: *Encoder, n: usize) !void {
        if (n == 0 or n > self.pending().len) return error.InvalidTransfer;
        self.sent += n;
    }
    pub fn write(self: *Encoder, child: anytype) !void {
        while (self.pending().len != 0) try self.advance(try child.write(self.pending()));
    }
};

pub const Decoder = struct {
    storage: []u8,
    header: [12]u8 = undefined,
    used: usize = 0,
    len: usize = 0,
    kind: Kind = .bytes,
    id: u32 = 0,

    pub fn writable(self: *Decoder) []u8 {
        return if (self.used < 12) self.header[self.used..] else self.storage[self.used - 12 .. self.len];
    }
    pub fn advance(self: *Decoder, n: usize) !?Frame {
        if (n == 0 or n > self.writable().len) return error.InvalidTransfer;
        errdefer self.used = 0;
        self.used += n;
        if (self.used == 12) {
            if (!std.mem.eql(u8, self.header[0..3], "EB\x01")) return error.InvalidHeader;
            self.kind = std.enums.fromInt(Kind, self.header[3]) orelse return error.InvalidKind;
            self.id = std.mem.readInt(u32, self.header[4..8], .little);
            self.len = std.mem.readInt(u32, self.header[8..12], .little);
            try check(self.kind, self.id, self.len);
            if (self.len > self.storage.len) return error.NoSpaceLeft;
        }
        if (self.used != 12 + self.len) return null;
        self.used = 0;
        const frame: Frame = .{ .kind = self.kind, .id = self.id, .payload = self.storage[0..self.len] };
        try validate(frame);
        return frame;
    }
    pub fn end(self: *const Decoder) !void {
        if (self.used != 0) return error.TruncatedFrame;
    }
    pub fn read(self: *Decoder, child: anytype) !Frame {
        while (true) {
            const n = child.read(.stdout, self.writable()) catch |err| {
                if (err == error.Closed) try self.end();
                return err;
            };
            if (try self.advance(n)) |frame| return frame;
        }
    }
};

// Validate nesting before skipValue can descend into an unknown subtree.
// Neither pass allocates a JSON tree or buffers unbounded strings.
fn validate(frame: Frame) !void {
    if (frame.kind == .bytes or frame.kind == .cancel) return;
    var buf: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), frame.payload);
    defer scanner.deinit();
    while (try scanner.next() != .end_of_document) {
        if (scanner.stackHeight() > 64) return error.TooDeep;
    }
    if (frame.kind == .result) return;
    try envelope(frame, fixed.allocator());
}

fn envelope(frame: Frame, allocator: std.mem.Allocator) !void {
    var s = std.json.Scanner.initCompleteInput(allocator, frame.payload);
    defer s.deinit();
    if (try s.next() != .object_begin) return error.InvalidEnvelope;
    var first = false;
    var second = false;
    const req = frame.kind == .request;
    while (try s.peekNextTokenType() != .object_end) {
        var buffer: [128]u8 = undefined;
        const key = try shortString(&s, &buffer);
        if (std.mem.eql(u8, key, if (req) "method" else "code")) {
            if (first or try s.peekNextTokenType() != .string) return error.InvalidEnvelope;
            first = true;
            if (req) {
                const method = try shortString(&s, &buffer);
                if (method.len == 0 or std.mem.indexOfScalar(u8, method, 0) != null) return error.InvalidMethod;
                continue;
            }
        } else if (std.mem.eql(u8, key, if (req) "params" else "message")) {
            if (second or (!req and try s.peekNextTokenType() != .string)) return error.InvalidEnvelope;
            second = true;
        }
        try s.skipValue();
    }
    if (!first or !second) return error.InvalidEnvelope;
}

// A longer key is unknown and a longer method is invalid. Consume the
// complete string, including escapes, returning an empty sentinel for both.
fn shortString(s: *std.json.Scanner, buf: []u8) ![]const u8 {
    var used: usize = 0;
    while (true) {
        const token = try s.next();
        const part: []const u8 = switch (token) {
            .string, .partial_string => |v| v,
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |*v| v,
            else => return error.InvalidEnvelope,
        };
        if (used + part.len <= buf.len) @memcpy(buf[used..][0..part.len], part);
        used += part.len;
        if (token == .string) return if (used > buf.len) "" else buf[0..used];
    }
}

const testing = std.testing;
fn fragmented(data: []const u8, storage: []u8) !Frame {
    var d: Decoder = .{ .storage = storage };
    for (data, 0..) |b, i| {
        d.writable()[0] = b;
        if (try d.advance(1)) |f| {
            try testing.expectEqual(data.len, i + 1);
            try d.end();
            return f;
        }
    }
    try d.end();
    return error.NoFrame;
}

test "shared wire fixtures in single-byte fragments, exact encoder output" {
    const Fixture = struct { name: []const u8, hex: []const u8, kind: u8, id: u32, valid: bool };
    const fixtures = try std.json.parseFromSlice([]const Fixture, testing.allocator, @embedFile("sidecar-protocol-v1.json"), .{});
    defer fixtures.deinit();
    var storage: [256]u8 = undefined;
    var data: [268]u8 = undefined;
    for (fixtures.value) |fixture| {
        errdefer std.debug.print("fixture {s}\n", .{fixture.name});
        const wire = try std.fmt.hexToBytes(&data, fixture.hex);
        const f = fragmented(wire, &storage) catch |err| {
            if (fixture.valid) return err;
            if (err == error.TruncatedFrame or err == error.NoSpaceLeft or err == error.OutOfMemory) return err;
            continue;
        };
        try testing.expect(fixture.valid);
        try testing.expectEqual(fixture.id, f.id);
        try testing.expectEqual(fixture.kind, @backingInt(f.kind));
        const enc = try Encoder.init(f);
        try testing.expectEqualSlices(u8, wire[0..12], &enc.header);
        try testing.expectEqualSlices(u8, wire[12..], enc.body);
    }
}

const Pipe = struct {
    data: [512]u8 = undefined,
    written: usize = 0,
    consumed: usize = 0,
    budget: usize = 0,
    cancelled: bool = false,
    fn write(p: *Pipe, b: []const u8) !usize {
        if (p.cancelled) return error.Cancelled;
        if (p.budget == 0) return error.WouldBlock;
        const n = @min(p.budget, b.len);
        @memcpy(p.data[p.written..][0..n], b[0..n]);
        p.written += n;
        p.budget -= n;
        return n;
    }
    fn read(p: *Pipe, _: enum { stdout }, b: []u8) !usize {
        if (p.cancelled) return error.Cancelled;
        if (p.consumed == p.written) return error.Closed;
        if (p.budget == 0) return error.WouldBlock;
        const n = @min(p.budget, p.written - p.consumed, b.len);
        @memcpy(b[0..n], p.data[p.consumed..][0..n]);
        p.consumed += n;
        p.budget -= n;
        return n;
    }
};
test "backpressure resumes without replay or swallowing the next frame" {
    var p: Pipe = .{ .budget = 7 };
    var storage: [256]u8 = undefined;
    var d: Decoder = .{ .storage = &storage };
    const Params = struct { text: []const u8 };
    var enc = try request(&storage, 5, "echo", Params{ .text = "🐇" });
    try testing.expectError(error.WouldBlock, enc.write(&p));
    p.budget = 8;
    try testing.expectError(error.WouldBlock, enc.write(&p));
    p.budget = 512;
    try enc.write(&p);
    var done = try result(&storage, 5, @as(u32, 123));
    try done.write(&p);
    var fail = try failure(&storage, 6, .{ .code = "BAD", .message = "oops" });
    try fail.write(&p);
    var stop = try cancel(5);
    try stop.write(&p);
    p.budget = 13;
    try testing.expectError(error.WouldBlock, d.read(&p));
    p.budget = 512;
    const call = try (try d.read(&p)).parseRequest(Params, testing.allocator);
    defer call.deinit();
    const response = try d.read(&p);
    try testing.expectError(error.WrongId, response.parseResult(u32, testing.allocator, 6));
    const parsed = try response.parseResult(u32, testing.allocator, 5);
    defer parsed.deinit();
    try testing.expectEqual(123, parsed.value);
    const failure_value = try (try d.read(&p)).parseFailure(testing.allocator, 6);
    defer failure_value.deinit();
    try testing.expectEqualStrings("BAD", failure_value.value.code);
    try testing.expectEqual(Kind.cancel, (try d.read(&p)).kind);
    try testing.expectError(error.Closed, d.read(&p));
    try testing.expectEqualStrings("echo", call.value.method);
    try testing.expectEqualStrings("🐇", call.value.params.text);
}

test "cancellation, short buffers, truncated EOF and bounded envelopes" {
    var p: Pipe = .{ .budget = 13 };
    var storage: [512]u8 = undefined;
    var d: Decoder = .{ .storage = &storage };
    var enc = try bytes("hello");
    try testing.expectError(error.WouldBlock, enc.write(&p));
    p.cancelled = true;
    try testing.expectError(error.Cancelled, enc.write(&p));
    try testing.expectError(error.Cancelled, d.read(&p));
    p.cancelled = false;
    p.budget = 100;
    try testing.expectError(error.TruncatedFrame, d.read(&p));
    try testing.expectError(error.TruncatedFrame, fragmented(enc.header[0..7], &storage));
    try testing.expectError(error.NoSpaceLeft, fragmented(&enc.header, storage[0..4]));
    try testing.expectError(error.NoSpaceLeft, result(storage[0..1], 1, true));
    try testing.expectError(error.InvalidMethod, request(&storage, 1, "\x00", null));
    try testing.expectError(error.InvalidMethod, request(&storage, 1, &@as([129]u8, @splat('x')), null));
    _ = try request(&storage, 1, &@as([128]u8, @splat('x')), null);
    _ = try Encoder.init(.{ .kind = .request, .id = 1, .payload = "{\"meth\\u006fd\":\"hi\\u2603\",\"params\":null}" });
}
