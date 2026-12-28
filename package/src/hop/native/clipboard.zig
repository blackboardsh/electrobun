// Native desktop only. The guest cannot supply format tags, file lists, or
// native pointers. Only the requested HTML fragment crosses on a read.
const std = @import("std");
const eb = @import("electrobun");

// Leave room for UTF-16 strings and UTF-8 staging in a 16 MiB guest.
const text_limit = 1 << 20;
const png_limit = 16 << 20;

fn argument(memory: []const u8, ptr: i32, length: i32, limit: usize) ?[]const u8 {
    if (ptr <= 0 or length < 0 or length > limit) return null;
    const start: usize = @intCast(ptr);
    const n: usize = @intCast(length);
    if (start > memory.len or n > memory.len - start) return null;
    return memory[start..][0..n];
}

pub fn write(core: *eb.Core, memory: []const u8, html: i32, html_len: i32, fallback: i32, fallback_len: i32, png: i32, png_len: i32) i32 {
    const fragment = argument(memory, html, html_len, text_limit) orelse return 0;
    const text = argument(memory, fallback, fallback_len, text_limit) orelse return 0;
    const image = if (png == 0 and png_len == 0) null else argument(memory, png, png_len, png_limit) orelse return 0;
    // The SDK validates UTF-8, embedded NULs and the PNG signature. Core
    // checks image structure before publishing the entire item in one call.
    core.writeClipboard(.{ .text = text, .html = fragment, .png = image }) catch return 0;
    return 1;
}

// Return the required byte count without a partial copy on a short buffer.
// A negative result distinguishes unavailable data from a valid empty string.
pub fn read(core: *eb.Core, out: []u8) i32 {
    if (out.len > text_limit) return -1;
    const data = core.readClipboard(.html) catch return -1;
    defer core.allocator.free(data);
    if (data.len > text_limit) return -1;
    if (data.len <= out.len) @memcpy(out[0..data.len], data);
    return @intCast(data.len);
}

test "only complete HTML and fallback pairs reach one SDK write and files stay omitted" {
    const Fake = struct {
        var count: usize = 0;
        fn put(text: ?[*:0]const u8, html: ?[*:0]const u8, png: ?[*]const u8, len: u32, files: ?[*]const [*:0]const u8, paths: u32) callconv(.c) u32 {
            const t = std.testing;
            t.expectEqualStrings(if (count == 1) "" else "ok", std.mem.span(text.?)) catch unreachable;
            t.expectEqualStrings("<b>ok</b>", std.mem.span(html.?)) catch unreachable;
            t.expect(files == null and paths == 0) catch unreachable;
            if (count == 0) {
                t.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png.?[0..len]) catch unreachable;
            } else t.expect(png == null and len == 0) catch unreachable;
            count += 1;
            return if (count == 3) 1 else 0;
        }
    };
    const t = std.testing;
    var core: eb.Core = undefined;
    core.allocator = t.allocator;
    core.symbols.write_clipboard = Fake.put;
    const mem = "_<b>ok</b>ok\x89PNG\r\n\x1a\n\x00\xff";
    try t.expectEqual(1, write(&core, mem, 1, 9, 10, 2, 12, 8));
    // Empty fallback is explicit. A missing fallback is invalid.
    try t.expectEqual(1, write(&core, mem, 1, 9, 10, 0, 0, 0));
    try t.expectEqual(0, write(&core, mem, 1, 9, 0, 0, 0, 0));
    for ([_][2]i32{ .{ -1, 1 }, .{ 1, -1 }, .{ 1, text_limit + 1 }, .{ 20, 1 }, .{ 21, 1 }, .{ 22, 1 } }) |bad| {
        try t.expectEqual(0, write(&core, mem, bad[0], bad[1], 10, 2, 0, 0));
        try t.expectEqual(0, write(&core, mem, 1, 9, bad[0], bad[1], 0, 0));
    }
    try t.expectEqual(0, write(&core, mem, 1, 9, 10, 2, 0, 8));
    try t.expectEqual(0, write(&core, mem, 1, 9, 10, 2, 1, 8));
    try t.expectEqual(0, write(&core, mem, 1, 9, 10, 2, 12, 0));
    try t.expectEqual(2, Fake.count);
    // Unsupported combination never retries as a sequence of writes.
    try t.expectEqual(0, write(&core, mem, 1, 9, 10, 2, 0, 0));
    try t.expectEqual(3, Fake.count);
}

test "HTML reads request only that format, reject invalid data, and never copy prefixes" {
    const Fake = struct {
        var data: []const u8 = "<p>π</p>";
        fn get(format: u32, out: ?[*]u8, capacity: u32, length: *u32) callconv(.c) u32 {
            std.testing.expectEqual(2, format) catch unreachable;
            length.* = @intCast(data.len);
            if (capacity < data.len) return 7;
            if (data.len > 0) @memcpy(out.?[0..data.len], data);
            return 0;
        }
    };
    const t = std.testing;
    var core: eb.Core = undefined;
    core.allocator = t.allocator;
    core.symbols.read_clipboard = Fake.get;
    var out: [16]u8 = @splat(0xcc);
    try t.expectEqual(@as(i32, @intCast(Fake.data.len)), read(&core, out[0..3]));
    try t.expectEqual(0xcc, out[0]);
    try t.expectEqual(@as(i32, @intCast(Fake.data.len)), read(&core, &out));
    try t.expectEqualStrings(Fake.data, out[0..Fake.data.len]);
    Fake.data = "";
    try t.expectEqual(0, read(&core, &out));
    Fake.data = "\xff";
    try t.expectEqual(-1, read(&core, &out));
    const large = try t.allocator.alloc(u8, text_limit + 1);
    defer t.allocator.free(large);
    @memset(large, 'x');
    Fake.data = large;
    try t.expectEqual(-1, read(&core, &out));
    core.symbols.read_clipboard = null;
    try t.expectEqual(-1, read(&core, &out));
}
