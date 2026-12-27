//! Opt-in, per-application and per-profile launch ownership. A secondary
//! forwards its original argv and cwd, including duplicate values, in order.
//! No paths are interpreted or commands executed by this layer.
const std = @import("std");
const builtin = @import("builtin");
const Status = @import("api.zig").Status;
const Transport = switch (builtin.os.tag) {
    .macos, .linux => @import("single_instance_unix.zig").Transport,
    .windows => @import("single_instance_windows.zig").Transport,
    else => @compileError("Unsupported desktop platform"),
};
const Io = std.Io;
const String = []const u8;
pub const Enqueue = *const fn ([]const String, String) Status;
const Token = [16]u8;
const max_args = 4096;
const max_bytes = 256 * 1024;
const header_len = 4 + @sizeOf(Token) + 4;

pub const Identity = struct {
    identifier: String,
    channel: String,
    profile: String,

    fn key(self: Identity) ![32]u8 {
        if (self.identifier.len == 0) return error.InvalidIdentity;
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        digest.update("electrobun-instance-v1");
        for ([_]String{ self.identifier, self.channel, self.profile }) |field| {
            if (field.len > 4096 or !validText(field)) return error.InvalidIdentity;
            var length: [4]u8 = undefined;
            std.mem.writeInt(u32, &length, @intCast(field.len), .little);
            digest.update(&length);
            digest.update(field);
        }
        return digest.finalResult();
    }
};

fn validText(bytes: String) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

fn putField(dest: []u8, field: String) usize {
    std.mem.writeInt(u32, dest[0..4], @intCast(field.len), .little);
    @memcpy(dest[4..][0..field.len], field);
    return field.len + 4;
}

fn encode(a: std.mem.Allocator, io: Io, argv: []const String, cwd: String) ![]u8 {
    if (argv.len > max_args or cwd.len > max_bytes or !validText(cwd)) return error.InvalidArguments;
    var size = cwd.len;
    for (argv) |arg| {
        if (arg.len > max_bytes - size or !validText(arg)) return error.InvalidArguments;
        size += arg.len;
    }
    const frame = try a.alloc(u8, header_len + (argv.len + 1) * 4 + size);
    errdefer a.free(frame);
    @memcpy(frame[0..4], "EBI1");
    try io.randomSecure(frame[4..20]);
    std.mem.writeInt(u32, frame[20..24], @intCast(argv.len), .little);
    var index = header_len + putField(frame[header_len..], cwd);
    for (argv) |arg| index += putField(frame[index..], arg);
    return frame;
}

fn nextField(frame: *String, remaining: *usize) ?String {
    if (frame.len < 4) return null;
    const n = std.mem.readInt(u32, frame.*[0..4], .little);
    if (n > remaining.* or n > frame.len - 4) return null;
    const bytes = frame.*[4..][0..n];
    if (!validText(bytes)) return null;
    remaining.* -= n;
    frame.* = frame.*[4 + n ..];
    return bytes;
}

// The transport serializes receive calls. Never evict a live token when
// saturated: a delayed ACK must not turn an accepted launch into two events.
const Receipt = struct { id: Token, expires: i64 };
const retention_ms = 30_000;
const receipt_count = 512;

pub const Instance = struct {
    transport: Transport = undefined,
    startup: @import("synchronization.zig").Mutex = .init,
    ready: bool = false,
    enqueue: Enqueue,
    io: Io,
    receipts: [receipt_count]Receipt = undefined,
    head: usize = 0,
    count: usize = 0,

    /// The address of self must remain stable until stop() returns. Null
    /// means this process owns the profile. Any status means a secondary
    /// launch; only .ok means its payload reached the primary's queue.
    pub fn elect(self: *Instance, allocator: std.mem.Allocator, io: Io, identity: Identity, argv: []const String, cwd: String, enqueue: Enqueue) !?Status {
        return self.electWithInitial(allocator, io, identity, argv, cwd, enqueue, false);
    }

    /// Hold back competing opens until the primary has queued its own
    /// initial association. Secondary processes never dispatch locally.
    pub fn electWithInitial(self: *Instance, allocator: std.mem.Allocator, io: Io, identity: Identity, argv: []const String, cwd: String, enqueue: Enqueue, deliver_initial: bool) !?Status {
        const key = try identity.key();
        const frame = try encode(allocator, io, argv, cwd);
        defer allocator.free(frame);
        self.* = .{ .io = io, .enqueue = enqueue };
        self.startup.lockUncancelable(io);
        const role = self.transport.elect(allocator, io, &key, self, receive, frame) catch |err| {
            self.startup.unlock(io);
            return err;
        };
        if (role) |status| {
            self.startup.unlock(io);
            return status;
        }
        const opened = if (deliver_initial) enqueue(argv, cwd) else Status.ok;
        self.ready = opened == .ok;
        self.startup.unlock(io);
        if (opened != .ok) {
            self.stop();
            return opened;
        }
        return null;
    }

    /// Primary-only, exactly once after approval and before queue teardown.
    /// Joins the listener. Never invoke from its enqueue/wakeup callback.
    pub fn stop(self: *Instance) void {
        self.transport.stop();
        self.* = undefined;
    }

    fn receive(context: *anyopaque, frame: String) Status {
        const self: *Instance = @ptrCast(@alignCast(context));
        if (frame.len < header_len or !std.mem.eql(u8, frame[0..4], "EBI1")) return .invalid_argument;
        const id = frame[4..20].*;
        const n = std.mem.readInt(u32, frame[20..24], .little);
        if (n > max_args) return .invalid_argument;
        var argv: [max_args]String = undefined;
        var remaining: usize = max_bytes;
        var bytes = frame[header_len..];
        const cwd = nextField(&bytes, &remaining) orelse return .invalid_argument;
        for (argv[0..n]) |*arg| arg.* = nextField(&bytes, &remaining) orelse return .invalid_argument;
        if (bytes.len != 0) return .invalid_argument;

        const now = Io.Timestamp.now(self.io, .awake).toMilliseconds();
        while (self.count != 0 and self.receipts[self.head].expires <= now) {
            self.head = (self.head + 1) % receipt_count;
            self.count -= 1;
        }
        for (0..self.count) |i| {
            if (std.mem.eql(u8, &id, &self.receipts[(self.head + i) % receipt_count].id)) return .ok;
        }
        if (self.count == receipt_count) return .would_block;
        self.startup.lockUncancelable(self.io);
        const ready = self.ready;
        self.startup.unlock(self.io);
        if (!ready) return .closed;
        const status = self.enqueue(argv[0..n], cwd);
        if (status == .ok) {
            self.receipts[(self.head + self.count) % receipt_count] = .{ .id = id, .expires = now + retention_ms };
            self.count += 1;
        }
        return status;
    }
};

const Sample = struct {
    const cwd = "/private/working 📘";
    const args = [_]String{ "program name", "", "one://target", "one://target", "--file=one à" };
    var count: std.atomic.Value(usize) = .init(0);
    fn enqueue(argv: []const String, directory: String) Status {
        if (args.len != argv.len or !std.mem.eql(u8, cwd, directory)) return .failed;
        for (args, argv) |expected, actual| if (!std.mem.eql(u8, expected, actual)) return .failed;
        _ = count.fetchAdd(1, .monotonic);
        return .ok;
    }
};

test "primary receives a second launch while channels and profiles remain independent" {
    const t = std.testing;
    var nonce: Token = undefined;
    try t.io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const identity: Identity = .{ .identifier = &name, .channel = "beta", .profile = "default" };
    Sample.count.store(0, .monotonic);
    var first: Instance = undefined;
    var other: Instance = undefined;
    {
        try t.expect(try first.elect(t.allocator, t.io, identity, &.{}, "", Sample.enqueue) == null);
        defer first.stop();
        const ack = try other.elect(t.allocator, t.io, identity, &Sample.args, Sample.cwd, Sample.enqueue);
        try t.expectEqual(@as(?Status, .ok), ack);
        try t.expectEqual(@as(usize, 1), Sample.count.load(.monotonic));
        var distinct = identity;
        distinct.profile = "other";
        try t.expect(try other.elect(t.allocator, t.io, distinct, &.{}, "", Sample.enqueue) == null);
        other.stop();
        distinct = identity;
        distinct.channel = "stable";
        try t.expect(try other.elect(t.allocator, t.io, distinct, &.{}, "", Sample.enqueue) == null);
        other.stop();
    }
    try t.expect(try first.elect(t.allocator, t.io, identity, &.{}, "", Sample.enqueue) == null);
    first.stop();
}

test "lost acknowledgments are idempotent, rejected requests are retryable" {
    const t = std.testing;
    const frame = try encode(t.allocator, t.io, &Sample.args, Sample.cwd);
    @memset(frame[4..8], 0);
    defer t.allocator.free(frame);
    const Busy = struct {
        fn reject(_: []const String, _: String) Status {
            return .would_block;
        }
    };
    var instance: Instance = .{ .io = t.io, .ready = true, .enqueue = Busy.reject };
    Sample.count.store(0, .monotonic);
    try t.expectEqual(Status.would_block, Instance.receive(&instance, frame));
    instance.enqueue = Sample.enqueue;
    try t.expectEqual(Status.ok, Instance.receive(&instance, frame));
    try t.expectEqual(Status.ok, Instance.receive(&instance, frame));
    try t.expectEqual(@as(usize, 1), Sample.count.load(.monotonic));
    for (1..receipt_count) |i| {
        std.mem.writeInt(u32, frame[4..8], @intCast(i), .little);
        try t.expectEqual(Status.ok, Instance.receive(&instance, frame));
    }
    const last_id = frame[4..20].*;
    std.mem.writeInt(u32, frame[4..8], 9000, .little);
    try t.expectEqual(Status.would_block, Instance.receive(&instance, frame));
    @memcpy(frame[4..20], &last_id);
    try t.expectEqual(Status.ok, Instance.receive(&instance, frame));
    try t.expectEqual(@as(usize, receipt_count), Sample.count.load(.monotonic));
    instance.receipts[0].expires = 0;
    std.mem.writeInt(u32, frame[4..8], 9000, .little);
    try t.expectEqual(Status.ok, Instance.receive(&instance, frame));
}

test "reject invalid text, oversized launches and malformed or truncated frames" {
    const t = std.testing;
    try t.expectError(error.InvalidArguments, encode(t.allocator, t.io, &.{"x\x00y"}, "/"));
    try t.expectError(error.InvalidArguments, encode(t.allocator, t.io, &.{}, "\xff"));
    const large = try t.allocator.alloc(u8, max_bytes);
    defer t.allocator.free(large);
    @memset(large, 'a');
    try t.expectError(error.InvalidArguments, encode(t.allocator, t.io, &.{large}, "/"));
    const frame = try encode(t.allocator, t.io, &Sample.args, Sample.cwd);
    @memset(frame[4..8], 0);
    defer t.allocator.free(frame);
    var instance: Instance = .{ .io = t.io, .enqueue = Sample.enqueue };
    for (0..frame.len) |len| try t.expectEqual(Status.invalid_argument, Instance.receive(&instance, frame[0..len]));
    std.mem.writeInt(u32, frame[20..24], max_args + 1, .little);
    try t.expectEqual(Status.invalid_argument, Instance.receive(&instance, frame));
    std.mem.writeInt(u32, frame[20..24], 0, .little);
    try t.expectEqual(Status.invalid_argument, Instance.receive(&instance, frame));
    std.mem.writeInt(u32, frame[24..28], 0xffffffff, .little);
    try t.expectEqual(Status.invalid_argument, Instance.receive(&instance, frame));
}

test "initial admission failure releases ownership and only the elected primary dispatches" {
    const t = std.testing;
    var nonce: Token = undefined;
    try t.io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const identity: Identity = .{ .identifier = &name, .channel = "stable", .profile = "" };
    const Reject = struct {
        fn enqueue(_: []const String, _: String) Status {
            return .would_block;
        }
    };
    var first: Instance = undefined;
    var other: Instance = undefined;
    Sample.count.store(0, .monotonic);
    try t.expectEqual(@as(?Status, .would_block), try first.electWithInitial(t.allocator, t.io, identity, &Sample.args, Sample.cwd, Reject.enqueue, true));
    try t.expect(try first.electWithInitial(t.allocator, t.io, identity, &Sample.args, Sample.cwd, Sample.enqueue, true) == null);
    defer first.stop();
    try t.expectEqual(1, Sample.count.load(.monotonic));
    try t.expectEqual(@as(?Status, .ok), try other.electWithInitial(t.allocator, t.io, identity, &Sample.args, Sample.cwd, Reject.enqueue, true));
    try t.expectEqual(2, Sample.count.load(.monotonic));
}
