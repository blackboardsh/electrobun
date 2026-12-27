//! AssemblyScript references point past a little-endian byte length. Never
//! borrow from the guest across a call that might grow or reuse its memory.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn view(bytes: ?[]const u8, offset: i32) ![]const u16 {
    const mem = bytes orelse return error.NoMemory;
    const p: usize = @as(u32, @bitCast(offset));
    if (p < 4 or p > mem.len or p % 2 != 0 or @intFromPtr(mem.ptr) % 2 != 0) return error.InvalidPointer;
    const len = std.mem.readInt(u32, mem[p - 4 ..][0..4], .little);
    if (len > mem.len - p or len % 2 != 0 or len > 8192) return error.InvalidString;
    return @alignCast(std.mem.bytesAsSlice(u16, mem[p..][0..len]));
}

fn check(str: []const u8) !void {
    if (std.mem.indexOfScalar(u8, str, 0) != null) return error.InvalidString;
}

fn copy(a: Allocator, units: []const u16) ![]u8 {
    const str = try std.unicode.utf16LeToUtf8Alloc(a, units);
    errdefer a.free(str);
    try check(str);
    return str;
}

pub fn owned(a: Allocator, bytes: ?[]const u8, offset: i32) ![]u8 {
    return copy(a, try view(bytes, offset));
}

/// Dedicated storage for a single synchronous argument. Binding names and
/// short text need no allocator. Retained values must still take a copy.
pub const Temporary = struct {
    // At most three UTF-8 bytes per UTF-16 unit, including surrogate pairs.
    buffer: [64 * 3]u8 = undefined,
    heap: ?[]u8 = null,

    pub fn decode(self: *Temporary, a: Allocator, bytes: ?[]const u8, offset: i32) ![]const u8 {
        std.debug.assert(self.heap == null);
        const units = try view(bytes, offset);
        if (units.len > self.buffer.len / 3) {
            self.heap = try copy(a, units);
            return self.heap.?;
        }
        const len = try std.unicode.utf16LeToUtf8(&self.buffer, units);
        const str = self.buffer[0..len];
        try check(str);
        return str;
    }

    pub fn deinit(self: *Temporary, a: Allocator) void {
        if (self.heap) |str| a.free(str);
        self.heap = null;
    }
};

test "temporary binding strings are independent of mutable guest bytes and of each other" {
    const t = std.testing;
    var no_alloc = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const a = no_alloc.allocator();
    var memory: [4 + 128]u8 align(2) = undefined;
    var name: Temporary = .{};
    defer name.deinit(a);
    var value: Temporary = .{};
    defer value.deinit(a);
    const words: []u16 = @alignCast(std.mem.bytesAsSlice(u16, memory[4..]));
    const n = try std.unicode.utf8ToUtf16Le(words, "guest🐇");
    std.mem.writeInt(u32, memory[0..4], @intCast(n * 2), .little);
    const key = try name.decode(a, &memory, 4);
    std.mem.writeInt(u32, memory[0..4], 128, .little);
    const dense: [64][3]u8 = @splat("界".*);
    _ = try std.unicode.utf8ToUtf16Le(words, std.mem.asBytes(&dense));
    const text = try value.decode(a, &memory, 4);
    @memset(&memory, 0);
    try t.expectEqualStrings("guest🐇", key);
    try t.expectEqualStrings(std.mem.asBytes(&dense), text);
    try t.expectEqualStrings("", try name.decode(a, memory[0..4], 4));
    try t.expectEqual(0, no_alloc.allocations);
}

test "large temporary and owned strings share the ABI size bound and reject NUL" {
    const t = std.testing;
    var tmp: Temporary = .{};
    defer tmp.deinit(t.allocator);
    var memory: [4 + 8194]u8 align(2) = undefined;
    std.mem.writeInt(u32, memory[0..4], 8192, .little);
    for (0..4096) |i| std.mem.writeInt(u16, memory[4 + 2 * i ..][0..2], 'x', .little);
    const full = try owned(t.allocator, &memory, 4);
    defer t.allocator.free(full);
    try t.expectEqual(4096, full.len);
    try t.expectEqualStrings(full, try tmp.decode(t.allocator, &memory, 4));
    tmp.deinit(t.allocator);
    memory[4] = 0;
    try t.expectError(error.InvalidString, tmp.decode(t.allocator, &memory, 4));
    try t.expectError(error.InvalidString, owned(t.allocator, &memory, 4));
    std.mem.writeInt(u32, memory[0..4], 8194, .little);
    try t.expectError(error.InvalidString, tmp.decode(t.allocator, &memory, 4));
}

test "invalid references and malformed UTF-16 cannot escape temporary storage" {
    const t = std.testing;
    var tmp: Temporary = .{};
    defer tmp.deinit(t.allocator);
    var aligned: [6]u8 align(2) = .{ 2, 0, 0, 0, 0, 0 };
    const bytes = &aligned;
    try t.expectError(error.NoMemory, tmp.decode(t.allocator, null, 4));
    for ([_]i32{ -1, 0, 2, 5, 8 }) |p| try t.expectError(error.InvalidPointer, tmp.decode(t.allocator, bytes, p));
    try t.expectError(error.InvalidString, tmp.decode(t.allocator, bytes, 4));
    bytes[5] = 0xd8;
    try t.expectError(error.DanglingSurrogateHalf, tmp.decode(t.allocator, bytes, 4));
    bytes[0] = 3;
    try t.expectError(error.InvalidString, tmp.decode(t.allocator, bytes, 4));
    bytes[0] = 4;
    try t.expectError(error.InvalidString, tmp.decode(t.allocator, bytes, 4));
}
