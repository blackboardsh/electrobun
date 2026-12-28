// Run with zig test -lc -OReleaseFast bench_wire.zig --test-filter 'wire cost'
const std = @import("std");
const messages = @import("host_message.zig");
const A = std.mem.Allocator;
const t = std.testing;
const iv: [12]u8 = @splat(0xbd);
const tag: [16]u8 = @splat(0x6c);
const allocator = std.heap.c_allocator;

fn base64(a: A, input: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const result = try a.alloc(u8, enc.calcSize(input.len));
    _ = enc.encode(result, input);
    return result;
}

fn baseline(a: A, payload: []const u8) ![]u8 {
    const data = try base64(a, payload);
    defer a.free(data);
    const nonce = try base64(a, &iv);
    defer a.free(nonce);
    const trailer = try base64(a, &tag);
    defer a.free(trailer);
    return std.json.Stringify.valueAlloc(a, .{
        .encryptedData = data,
        .iv = nonce,
        .tag = trailer,
    }, .{});
}

fn candidate(a: A, payload: []const u8) ![]u8 {
    return messages.encodePacket(a, payload, &iv, &tag);
}

fn stamp() i64 {
    return @intCast(std.Io.Timestamp.now(t.io, .awake).toNanoseconds());
}

fn run(comptime encode: anytype, buf: []u8, count: usize) !u64 {
    const start = stamp();
    for (0..count) |i| {
        buf[0] = @truncate(i);
        const json = try encode(allocator, buf);
        defer allocator.free(json);
        std.mem.doNotOptimizeAway(json.ptr);
        std.mem.doNotOptimizeAway(json[i % json.len]);
    }
    return @intCast(@divTrunc(stamp() - start, @as(i64, @intCast(count))));
}

test "wire cost" {
    for ([_]usize{ 64, 512, 16384, 1048576 }) |size| {
        const bytes = try allocator.alloc(u8, size);
        defer allocator.free(bytes);
        for (bytes, 0..) |*byte, i| byte.* = @truncate(7 * i + 187);
        var old = t.FailingAllocator.init(allocator, .{});
        var current = t.FailingAllocator.init(allocator, .{});
        const a = try baseline(old.allocator(), bytes);
        const b = try candidate(current.allocator(), bytes);
        try t.expectEqualStrings(a, b);
        std.debug.print("WIRE_BYTES {d} {d} {d} {d} {d} {d}\n", .{ size, a.len, old.allocations, old.allocated_bytes, current.allocations, current.allocated_bytes });
        old.allocator().free(a);
        current.allocator().free(b);
        try t.expectEqual(old.allocated_bytes, old.freed_bytes);
        try t.expectEqual(current.allocated_bytes, current.freed_bytes);
        const count = @min(50000, 1024 * 1024 * 5 / size);
        _ = try run(baseline, bytes, count);
        _ = try run(candidate, bytes, count);
        for (0..8) |round| {
            const reverse = round % 2 == 1;
            const first = if (reverse) try run(candidate, bytes, count) else try run(baseline, bytes, count);
            const second = if (reverse) try run(baseline, bytes, count) else try run(candidate, bytes, count);
            std.debug.print("WIRE_NS {d} {d} {d} {d}\n", .{ size, round, if (reverse) second else first, if (reverse) first else second });
        }
    }
}
