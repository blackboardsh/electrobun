//! Optional trusted host fallback for programs such as the browser renderer
//! that cannot open system font files. Existing OpenType glyphs occupy the
//! low 16 bits. High-bit ids address Unicode scalars or stable sequences
//! through layout, damage snapshots, CPU glyph caching and atlas resets.
const std = @import("std");
const font = @import("font.zig");
const Rect = @import("../geom.zig").Rect;
const Allocator = std.mem.Allocator;

pub const Host = *const fn (
    text: [*]const u8,
    len: usize,
    size: f32,
    flags: u32,
    subpixel: f32,
    box: ?*[4]i32,
    pixels: ?[*]u8,
) callconv(.c) f32;

const platform_id = 1 << 31;
const sequence_id = 1 << 30;
const emoji_id = 1 << 29;
const max_cluster = 96;
const max_sequences = 4096;

pub fn isPlatform(id: u32) bool {
    return id & platform_id != 0;
}

/// Very long unwrapped lines can contain many more glyphs than fit on
/// screen. Host ink is limited to 512 px in each dimension and bearing.
pub fn outside(id: u32, x: f32, y: f32, bounds: Rect, italic: bool) bool {
    if (!isPlatform(id)) return false;
    const pad = 1025;
    // Italic ink is sheared by one fifth of the distance to the baseline.
    const xpad: f32 = if (italic) pad + 205 else pad;
    return y < bounds.y - pad or y > bounds.bottom() + pad or x < bounds.x - xpad or x > bounds.right() + xpad;
}

pub const Cache = struct {
    sequences: std.StringArrayHashMapUnmanaged(void) = .empty,
    advances: std.AutoHashMapUnmanaged(u64, f32) = .empty,

    pub fn deinit(c: *Cache, gpa: Allocator) void {
        for (c.sequences.keys()) |s| gpa.free(s);
        c.sequences.deinit(gpa);
        c.advances.deinit(gpa);
    }

    fn sequence(c: *Cache, gpa: Allocator, text: []const u8) !?u32 {
        if (c.sequences.getIndex(text)) |i| return @intCast(i);
        // Never recycle an id still held by layout or a cached draw. At
        // capacity, new sequences degrade to their individual characters.
        const i = c.sequences.count();
        if (i >= max_sequences or text.len > max_cluster) return null;
        const owned = try gpa.dupe(u8, text);
        errdefer gpa.free(owned);
        try c.sequences.putNoClobber(gpa, owned, {});
        return @intCast(i);
    }

    pub fn measure(c: *Cache, host: Host, gpa: Allocator, fid: font.FontId, size: f32, flags: u32, cp: u21, text: []const u8, joined: bool) !?font.Glyph {
        var id: u32 = platform_id;
        if (flags & 4 != 0) id |= emoji_id;
        if (joined) {
            id |= sequence_id | (try c.sequence(gpa, text) orelse return null);
        } else id |= cp;
        const key = (@as(u64, fid) << 32) | id;
        const width = c.advances.get(key) orelse blk: {
            const w = host(text.ptr, text.len, size, flags, 0, null, null);
            if (!std.math.isFinite(w) or w <= 0) return null;
            if (c.advances.count() >= 4096) c.advances.clearRetainingCapacity();
            c.advances.put(gpa, key, w) catch {};
            break :blk w;
        };
        return .{ .id = id, .font = fid, .cluster = 0, .advance = width };
    }

    pub fn rasterize(c: *const Cache, host: Host, gpa: Allocator, bitmap: *std.ArrayList(u8), id: u32, size: f32, flags: u32, subpixel: f32) ?font.GlyphBitmap {
        const code = id & (emoji_id - 1);
        var buf: [4]u8 = undefined;
        const text = if (id & sequence_id != 0) blk: {
            if (code >= c.sequences.count()) return null;
            break :blk c.sequences.keys()[code];
        } else blk: {
            if (code > 0x10ffff) return null;
            break :blk buf[0 .. std.unicode.utf8Encode(@intCast(code), &buf) catch return null];
        };
        const style = flags | @as(u32, if (id & emoji_id != 0) 4 else 0);
        var box: [4]i32 = @splat(0);
        if (host(text.ptr, text.len, size, style, subpixel, &box, null) <= 0) return null;
        if (box[0] <= 0 or box[1] <= 0 or box[0] > 512 or box[1] > 512) return null;
        if (@abs(box[2]) > 512 or @abs(box[3]) > 512) return null;
        const w: u32 = @intCast(box[0]);
        const h: u32 = @intCast(box[1]);
        bitmap.resize(gpa, w * h * 4) catch return null;
        const channels = host(text.ptr, text.len, size, style, subpixel, &box, bitmap.items.ptr);
        if (channels != 1 and channels != 4) return null;
        const n: u8 = @intFromFloat(channels);
        return .{ .width = w, .height = h, .left = box[2], .top = box[3], .channels = n, .pixels = bitmap.items[0 .. w * h * n] };
    }
};

fn regional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn modifier(cp: u21) bool {
    return cp >= 0x1f3fb and cp <= 0x1f3ff;
}

// Keep common composed emoji, flags, keycaps, combining marks and variation
// selectors together. Limit lookahead on malformed or unbounded join chains.
pub fn clusterEnd(text: []const u8, cp: u21, first: usize) usize {
    var end = first;
    var join = false;
    while (end < @min(text.len, max_cluster)) {
        if (text[end] < 0x80) break;
        const len = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
        if (end + len > @min(text.len, max_cluster)) break;
        const next = std.unicode.utf8Decode(text[end..][0..len]) catch break;
        if (end == first and regional(cp) and regional(next)) return end + len;
        if (join) {
            if (next < 0x2300) break;
            join = false;
        } else if (next == 0x200d) {
            join = true;
        } else if (!(next == 0xfe0e or next == 0xfe0f or modifier(next) or
            (next >= 0x300 and next <= 0x36f) or (next >= 0x1ab0 and next <= 0x1aff) or
            (next >= 0x1dc0 and next <= 0x1dff) or (next >= 0x20d0 and next <= 0x20ff) or
            (next >= 0xfe20 and next <= 0xfe2f) or (next >= 0xe0020 and next <= 0xe007f))) break;
        end += len;
    }
    return if (join) end - 3 else end;
}
