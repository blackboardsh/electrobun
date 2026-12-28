const std = @import("std");
const Allocator = std.mem.Allocator;
const Message = @This();

// Field names and order are the wire format for popQueuedHostMessageBatch.
webviewId: u32,
message: [:0]u8,

pub const Plaintext = union(enum) { borrowed: []const u8, owned: [:0]u8 };

pub fn init(a: Allocator, id: u32, plaintext: Plaintext) !Message {
    return switch (plaintext) {
        .borrowed => |bytes| copy(a, id, std.mem.sliceTo(bytes, 0)),
        .owned => |bytes| take(a, id, bytes),
    };
}

pub fn copy(a: Allocator, id: u32, bytes: []const u8) !Message {
    return .{ .webviewId = id, .message = try a.dupeSentinel(u8, bytes, 0) };
}

// Consumes the decrypted allocation on every path. Both pop APIs historically
// stop at the first NUL. freeCoreString also needs that exact allocation size.
fn take(a: Allocator, id: u32, bytes: [:0]u8) !Message {
    if (std.mem.indexOfScalar(u8, bytes, 0)) |end| {
        defer a.free(bytes);
        return copy(a, id, bytes[0..end]);
    }
    return .{ .webviewId = id, .message = bytes };
}

// Borrow queue entries until the entire result can be returned. On failure
// the caller can retry the same batch without consuming any messages.
pub fn encodeBatch(a: Allocator, entries: []const Message, raw_bytes: usize) ![:0]u8 {
    // Reserve space for the envelope and common JSON escapes. The writer
    // still grows for heavily escaped strings and unusual payloads.
    var output = try std.Io.Writer.Allocating.initCapacity(a, raw_bytes +| (40 * entries.len + 2));
    defer output.deinit();
    std.json.Stringify.value(entries, .{}, &output.writer) catch return error.OutOfMemory;
    return output.toOwnedSliceSentinel(0);
}

// All three variable fields are standard Base64. Its alphabet and padding
// never need JSON escaping. Write into the final queue allocation directly.
// The transport bounds its input to 32 MiB before building a packet.
pub fn encodePacket(a: Allocator, data: []const u8, iv: []const u8, tag: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const prefixes = .{ "{\"encryptedData\":\"", "\",\"iv\":\"", "\",\"tag\":\"" };
    const fields = .{ data, iv, tag };
    const end = "\"}";
    var size: usize = end.len;
    inline for (prefixes, fields) |prefix, bytes| size += prefix.len + encoder.calcSize(bytes.len);
    const output = try a.alloc(u8, size);
    var rest = output;
    inline for (prefixes, fields) |prefix, bytes| {
        @memcpy(rest[0..prefix.len], prefix);
        rest = rest[prefix.len..];
        const encoded = encoder.encode(rest, bytes);
        rest = rest[encoded.len..];
    }
    @memcpy(rest, end);
    return output;
}

test "outgoing packet matches standard JSON with a single exact allocation" {
    const t = std.testing;
    const enc = std.base64.standard.Encoder;
    var input: [4097]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i + 251);
    const iv = input[10..22];
    const tag = input[54..70];
    var data_text: [enc.calcSize(input.len)]u8 = undefined;
    var iv_text: [enc.calcSize(iv.len)]u8 = undefined;
    var tag_text: [enc.calcSize(tag.len)]u8 = undefined;
    for ([_]usize{ 0, 1, 2, 3, 4, 15, 16, 17, 255, 4096, 4097 }) |n| {
        const expected = try std.json.Stringify.valueAlloc(t.allocator, .{
            .encryptedData = enc.encode(&data_text, input[0..n]),
            .iv = enc.encode(&iv_text, iv),
            .tag = enc.encode(&tag_text, tag),
        }, .{});
        defer t.allocator.free(expected);
        var storage = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
        const output = try encodePacket(storage.allocator(), input[0..n], iv, tag);
        defer storage.allocator().free(output);
        try t.expectEqualStrings(expected, output);
        try t.expectEqual(1, storage.allocations);
        try t.expectEqual(expected.len, storage.allocated_bytes);
    }
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, encodePacket(failing.allocator(), &input, iv, tag));
}

test "queued messages outlive borrowed frames and consume owned frames without a second allocation" {
    const t = std.testing;
    const a = t.allocator;
    var frame = "first\x00tail".*;
    const borrowed = try Message.init(a, 42, .{ .borrowed = &frame });
    defer a.free(borrowed.message);
    @memset(&frame, '?');
    try t.expectEqualStrings("first", std.mem.span(borrowed.message.ptr));

    var counter = t.FailingAllocator.init(a, .{ .fail_index = 1 });
    const owned = try counter.allocator().dupeSentinel(u8, "second", 0);
    const queued = try Message.init(counter.allocator(), 12, .{ .owned = owned });
    try t.expectEqual(owned.ptr, queued.message.ptr);
    try t.expectEqual(1, counter.allocations);
    counter.allocator().free(queued.message);
    try t.expectEqual(counter.allocated_bytes, counter.freed_bytes);
}

test "embedded NUL truncates the allocation itself even on an empty prefix" {
    const t = std.testing;
    const a = t.allocator;
    for ([_][]const u8{ "", "\x00tail", "before\x00after", "trailing\x00" }) |input| {
        const queued = try Message.take(a, 9, try a.dupeSentinel(u8, input, 0));
        defer a.free(std.mem.span(queued.message.ptr));
        try t.expectEqualStrings(std.mem.sliceTo(input, 0), queued.message);
    }
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 1 });
    const frame = try failing.allocator().dupeSentinel(u8, "prefix\x00tail", 0);
    try t.expectError(error.OutOfMemory, Message.take(failing.allocator(), 9, frame));
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "cancelled batch retries in order with original data and exact wire encoding" {
    const t = std.testing;
    const a = t.allocator;
    const first = try Message.copy(a, 17, "⚡\n\"\\");
    defer a.free(first.message);
    const last = try Message.copy(a, 4294967295, "");
    defer a.free(last.message);
    const entries = [_]Message{ first, last };
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, Message.encodeBatch(failing.allocator(), &entries, first.message.len));
    const json = try Message.encodeBatch(a, &entries, first.message.len);
    defer a.free(std.mem.span(json.ptr));
    try t.expectEqualStrings(
        \\[{"webviewId":17,"message":"⚡\n\"\\"},{"webviewId":4294967295,"message":""}]
    , json);
    try t.expectEqual(0, json[json.len]);
}

test "failed growth drops only scratch storage, queued payload can still be serialized" {
    const t = std.testing;
    const a = t.allocator;
    const message = try Message.copy(a, 99, &@as([1024]u8, @splat(10)));
    defer a.free(message.message);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 1, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, Message.encodeBatch(failing.allocator(), &.{message}, message.message.len));
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    const retry = try Message.encodeBatch(a, &.{message}, message.message.len);
    defer a.free(retry);
    try t.expectEqual("[{\"webviewId\":99,\"message\":\"\"}]".len + 2048, retry.len);
}

test "typical 256-message batch requires only its output allocation" {
    const t = std.testing;
    const packet = try Message.copy(t.allocator, 7, "{\"type\":\"message\",\"payload\":\"hello\"}");
    defer t.allocator.free(packet.message);
    const entries: [256]Message = @splat(packet);
    // Allow in-place resizes as with the Core C allocator.
    var space: [24 * 1024]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&space);
    var counter = t.FailingAllocator.init(arena.allocator(), .{ .fail_index = 1 });
    const batch = try Message.encodeBatch(counter.allocator(), &entries, entries.len * packet.message.len);
    defer counter.allocator().free(batch);
    try t.expectEqual(1, counter.allocations);
    try t.expectEqual(0, batch[batch.len]);
}
