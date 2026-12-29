//! Bounded, first-frame WebP previews using the system decoder. Inspect the
//! canvas and actual bitstream dimensions before entering a native codec.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const A = std.mem.Allocator;
const S = []const u8;
const Decoded = common.Decoded;
pub const Error = error{ InvalidImage, ImageTooLarge, WebPUnavailable, OutOfMemory };
const invalid = error.InvalidImage;
const read = std.mem.readInt;

pub fn isWebP(data: S) bool {
    return data.len >= 12 and eq(data[0..4], "RIFF") and eq(data[8..12], "WEBP");
}

fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}

const Chunk = struct { tag: S, body: S };
fn next(rest: *S) Error!?Chunk {
    const b = rest.*;
    if (b.len == 0) return null;
    if (b.len < 8) return invalid;
    const n: usize = read(u32, b[4..8], .little);
    if (n > b.len - 8 or (n & 1 != 0 and n == b.len - 8)) return invalid;
    rest.* = b[8 + n + (n & 1) ..];
    return .{ .tag = b[0..4], .body = b[8..][0..n] };
}

const Size = struct { w: u32, h: u32 };
fn bitstream(chunk: Chunk) Error!Size {
    const b = chunk.body;
    if (eq(chunk.tag, "VP8L")) {
        if (b.len < 6 or b[0] != 0x2f or b[4] & 0xe0 != 0) return invalid;
        const size = read(u32, b[1..5], .little);
        return .{ .w = (size & 0x3fff) + 1, .h = ((size >> 14) & 0x3fff) + 1 };
    }
    if (!eq(chunk.tag, "VP8 ") or b.len < 11 or b[0] & 1 != 0 or !eq(b[3..6], "\x9d\x01\x2a")) return invalid;
    const w = read(u16, b[6..8], .little) & 0x3fff;
    const h = read(u16, b[8..10], .little) & 0x3fff;
    if (w == 0 or h == 0) return invalid;
    return .{ .w = w, .h = h };
}

fn extendedSize(b: S) Size {
    return .{ .w = 1 + @as(u32, read(u24, b[0..3], .little)), .h = 1 + @as(u32, read(u24, b[3..6], .little)) };
}

const Frame = struct { x: u32, y: u32, size: Size, data: S };
pub const Header = struct {
    size: Size,
    data: S,
    frame: ?Frame = null,
    orientation: u8 = 1,

    pub fn decode(info: Header, gpa: A) Error!Decoded {
        if (info.frame) |f| {
            const riff = try frameRiff(gpa, f);
            defer gpa.free(riff);
            return info.finish(gpa, try still(gpa, riff, f.size));
        }
        return info.finish(gpa, try still(gpa, info.data, info.size));
    }

    // Takes ownership of the decoded frame, including on failure.
    fn finish(info: Header, gpa: A, img: Decoded) Error!Decoded {
        const picture = if (info.frame) |f| try onCanvas(gpa, info.size, f, img) else img;
        errdefer gpa.free(picture.px);
        return common.orient(gpa, picture, info.orientation);
    }
};

pub fn inspect(data: S) Error!Header {
    if (!isWebP(data)) return invalid;
    const n: usize = read(u32, data[4..8], .little);
    if (n < 12 or n > data.len - 8) return invalid;
    const riff = data[0 .. 8 + n];
    var rest = riff[12..];
    const first = try next(&rest) orelse return invalid;
    const extended = eq(first.tag, "VP8X");
    if (extended and first.body.len != 10) return invalid;
    const size = if (extended) extendedSize(first.body[4..]) else try bitstream(first);
    if (!common.validDims(size.w, size.h)) return error.ImageTooLarge;
    var info = Header{ .size = size, .data = riff };
    const is_animation = extended and first.body[0] & 2 != 0;
    var anim_header = false;
    var found = !extended;
    while (try next(&rest)) |chunk| {
        const b = chunk.body;
        if (eq(chunk.tag, "EXIF")) {
            info.orientation = common.exifOrientation(b) orelse info.orientation;
        } else if (eq(chunk.tag, "VP8 ") or eq(chunk.tag, "VP8L")) {
            if (is_animation or found or !std.meta.eql(try bitstream(chunk), size)) return invalid;
            found = true;
        } else if (eq(chunk.tag, "ANIM")) {
            if (!is_animation or anim_header or b.len != 6) return invalid;
            anim_header = true;
        } else if (eq(chunk.tag, "ANMF")) {
            if (!anim_header or b.len < 16) return invalid;
            const x = @as(u32, read(u24, b[0..3], .little)) * 2;
            const y = @as(u32, read(u24, b[3..6], .little)) * 2;
            const rect = extendedSize(b[6..12]);
            if (x + rect.w > size.w or y + rect.h > size.h) return invalid;
            if (found) continue;
            var parts = b[16..];
            var part = try next(&parts) orelse return invalid;
            if (eq(part.tag, "ALPH")) part = try next(&parts) orelse return invalid;
            if (!std.meta.eql(try bitstream(part), rect)) return invalid;
            info.frame = .{ .x = x, .y = y, .size = rect, .data = b[16 .. b.len - parts.len] };
            found = true;
        } else if (eq(chunk.tag, "VP8X")) return invalid;
    }
    if (!found) return invalid;
    return info;
}

// The public still-image API of libwebp cannot decode an animation. Rewrap
// only the first frame, then place its rectangle on a transparent canvas.
fn frameRiff(gpa: A, frame: Frame) Error![]u8 {
    const has_alpha = eq(frame.data[0..4], "ALPH");
    const header: usize = if (has_alpha) 30 else 12;
    if (frame.data.len > std.math.maxInt(u32) - header) return invalid;
    const riff = try gpa.alloc(u8, header + frame.data.len);
    @memcpy(riff[0..4], "RIFF");
    std.mem.writeInt(u32, riff[4..8], @intCast(riff.len - 8), .little);
    @memcpy(riff[8..12], "WEBP");
    if (has_alpha) {
        @memcpy(riff[12..24], "VP8X\x0a\x00\x00\x00\x10\x00\x00\x00");
        std.mem.writeInt(u24, riff[24..27], @intCast(frame.size.w - 1), .little);
        std.mem.writeInt(u24, riff[27..30], @intCast(frame.size.h - 1), .little);
    }
    @memcpy(riff[header..], frame.data);
    return riff;
}

fn onCanvas(gpa: A, size: Size, frame: Frame, img: Decoded) Error!Decoded {
    if (std.meta.eql(size, frame.size)) return img;
    defer gpa.free(img.px);
    const out = common.allocRgba(gpa, size.w, size.h) orelse return error.OutOfMemory;
    const stride = frame.size.w * 4;
    for (0..frame.size.h) |row| {
        const start = ((row + frame.y) * size.w + frame.x) * 4;
        @memcpy(out[start..][0..stride], img.px[row * stride ..][0..stride]);
    }
    return .{ .w = size.w, .h = size.h, .px = out };
}

fn still(gpa: A, data: S, size: Size) Error!Decoded {
    switch (builtin.os.tag) {
        .macos, .ios, .maccatalyst => {
            const img = @import("../platform/image_mac.zig").decodeImpl(gpa, data, false) orelse return invalid;
            if (img.w == size.w and img.h == size.h) return img;
            gpa.free(img.px);
            return invalid;
        },
        .windows => return @import("../platform/image_wic.zig").decode(gpa, data, size.w, size.h),
        .linux => {
            for ([_]S{ "libwebp.so.7", "libwebpdecoder.so.3", "libwebp.so.6", "libwebpdecoder.so.2" }) |name| {
                var lib = std.DynLib.open(name) catch continue;
                defer lib.close();
                return decodeLibrary(gpa, data, size, &lib);
            }
            return error.WebPUnavailable;
        },
        else => return error.WebPUnavailable,
    }
}

fn decodeLibrary(gpa: A, data: S, size: Size, lib: *std.DynLib) Error!Decoded {
    const getInfo = lib.lookup(*const fn ([*]const u8, usize, *c_int, *c_int) callconv(.c) c_int, "WebPGetInfo") orelse return error.WebPUnavailable;
    const decodeInto = lib.lookup(*const fn ([*]const u8, usize, [*]u8, usize, c_int) callconv(.c) ?[*]u8, "WebPDecodeRGBAInto") orelse return error.WebPUnavailable;
    var w: c_int = 0;
    var h: c_int = 0;
    if (getInfo(data.ptr, data.len, &w, &h) == 0 or w != size.w or h != size.h) return invalid;
    const out = try gpa.alloc(u8, @as(usize, size.w) * size.h * 4);
    errdefer gpa.free(out);
    _ = decodeInto(data.ptr, data.len, out.ptr, out.len, w * 4) orelse return invalid;
    common.premultiply(out);
    return .{ .w = size.w, .h = size.h, .px = out };
}

const t = std.testing;
fn hex(comptime text: S) [text.len / 2]u8 {
    var bytes: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}
// Synthetic 2 x 1 red and half-transparent green pixels.
const lossless = hex("5249464620000000574542505650384c130000002f010000100f30fffb1f0ffc0f071588e87f0000");
const lossy = hex("524946463c000000574542505650382030000000b001009d012a0200010001402625a00274010efe02ec00ce3f5a17758823fff4d23ffe9a47ffd348f98b2b49a4920000");
const alpha = hex("524946465e00000057454250565038580a00000010000000010000000000414c50480300000000ff800056503820340000003002009d012a0200010001402625a00274ba01f800032106fdec00ce3f5a17758823fff3f33bb717f55bff9e99af307f85800000");
const animated = hex("524946468c00000057454250565038580a00000012000000010000000000414e494d06000000ffffffff0100414e4d462c000000000000000000010000000000640000025650384c130000002f010000100f30fffb1f0ffc0f071588e87f0000414e4d462c000000000000000000010000000000640000005650384c130000002f010000000f30fff3bffff31f3ca84044ff0300");
const pixels = [_]u8{ 255, 0, 0, 255, 0, 128, 0, 128 };

test "WebP rejects bad RIFF, bitstreams, frame boundaries, canvas and input truncation" {
    for ([_]S{ &lossless, &lossy, &alpha, &animated }) |data| {
        for (0..data.len) |i| try t.expectError(invalid, inspect(data[0..i]));
        const header = try inspect(data);
        try t.expectEqual(Size{ .w = 2, .h = 1 }, header.size);
    }
    var bad = animated;
    bad[52] = 2; // first frame beyond canvas
    try t.expectError(invalid, inspect(&bad));
    bad = animated;
    bad[58] = 0; // frame says one pixel, encoded stream says two
    try t.expectError(invalid, inspect(&bad));
    bad = animated;
    bad[24] = 0xff;
    bad[25] = 0xff;
    try t.expectError(error.ImageTooLarge, inspect(&bad));
    var truncated = alpha;
    truncated[34] = 255; // chunk length exceeds RIFF
    try t.expectError(invalid, inspect(&truncated));
    var conflict = alpha;
    conflict[24] = 0;
    try t.expectError(invalid, inspect(&conflict));
    var bad_lossless = lossless;
    bad_lossless[20] = 0;
    try t.expectError(invalid, inspect(&bad_lossless));
    var bad_lossy = lossy;
    bad_lossy[23] = 0;
    try t.expectError(invalid, inspect(&bad_lossy));
}

test {
    _ = @import("../platform/image_wic.zig");
}

test "WebP frame extraction, offset compositing and EXIF orientation are codec-independent" {
    const gpa = t.allocator;
    const exif = hex("455849461a00000049492a0008000000010012010300010000000600000000000000");
    var data = animated ++ exif;
    data[4] = data.len - 8;
    data[20] |= 8;
    data[24] = 3; // four-pixel-wide canvas
    data[52] = 1; // two-pixel offset
    const info = try inspect(&data);
    const riff = try frameRiff(gpa, info.frame.?);
    defer gpa.free(riff);
    try t.expectEqualSlices(u8, &lossless, riff);
    try t.expectError(error.OutOfMemory, frameRiff(t.failing_allocator, info.frame.?));
    // Lossy frames with a separate ALPH chunk require a VP8X header.
    var with_alpha = info.frame.?;
    with_alpha.data = alpha[30..];
    const wrapped = try frameRiff(gpa, with_alpha);
    defer gpa.free(wrapped);
    try t.expectEqualSlices(u8, &alpha, wrapped);
    const result = try info.finish(gpa, .{ .w = 2, .h = 1, .px = try gpa.dupe(u8, &pixels) });
    defer gpa.free(result.px);
    try t.expectEqual(1, result.w);
    try t.expectEqual(4, result.h);
    try t.expectEqualSlices(u8, &(@as([8]u8, @splat(0)) ++ pixels), result.px);
}

test "WebP still and animated first frame, alpha, orientation and offset canvas" {
    const gpa = t.allocator;
    const header = try inspect(&lossless);
    const direct = header.decode(gpa) catch |err| switch (err) {
        error.WebPUnavailable => {
            // WebP is an optional system codec. Verify consistent behavior of
            // the public image API and the animated first-frame path without it.
            try t.expectEqual(null, @import("../images.zig").decodeBytes(gpa, &lossless));
            try t.expectError(error.WebPUnavailable, (try inspect(&animated)).decode(gpa));
            return;
        },
        else => return err,
    };
    defer gpa.free(direct.px);
    try t.expectEqualSlices(u8, &pixels, direct.px);
    for ([_]S{ &lossy, &alpha, &animated }) |data| {
        const img = @import("../images.zig").decodeBytes(gpa, data) orelse return error.InvalidImage;
        defer gpa.free(img.px);
        try t.expectEqual(2, img.w);
        try t.expectEqual(1, img.h);
        try t.expectEqual(255, img.px[3]);
        try t.expectEqual(@as(u8, if (data.len == lossy.len) 255 else 128), img.px[7]);
        if (data.len == animated.len) try t.expectEqualSlices(u8, &pixels, img.px);
    }
    var offset = animated;
    offset[24] = 3;
    offset[52] = 1;
    const wide = try (try inspect(&offset)).decode(gpa);
    defer gpa.free(wide.px);
    try t.expectEqual(4, wide.w);
    try t.expectEqualSlices(u8, &(@as([8]u8, @splat(0)) ++ pixels), wide.px);
    const exif = hex("455849461a00000049492a0008000000010012010300010000000600000000000000");
    var photo = alpha ++ exif;
    photo[4] = photo.len - 8;
    photo[20] |= 8;
    const upright = try (try inspect(&photo)).decode(gpa);
    defer gpa.free(upright.px);
    try t.expectEqual(1, upright.w);
    try t.expectEqual(2, upright.h);
    try t.expectEqual(128, upright.px[7]);
}

test "WebP libwebp decode ABI, premultiplication, invalid data and allocation failure" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var lib = std.DynLib.open(if (builtin.os.tag == .macos) "libwebp.dylib" else "libwebp.so.7") catch return error.SkipZigTest;
    defer lib.close();
    const size = Size{ .w = 2, .h = 1 };
    const img = try decodeLibrary(t.allocator, &lossless, size, &lib);
    defer t.allocator.free(img.px);
    try t.expectEqualSlices(u8, &pixels, img.px);
    try t.expectError(invalid, decodeLibrary(t.allocator, &lossless, .{ .w = 1, .h = 1 }, &lib));
    try t.expectError(invalid, decodeLibrary(t.allocator, lossless[0..24], size, &lib));
    try t.expectError(error.OutOfMemory, decodeLibrary(t.failing_allocator, &lossless, size, &lib));
}
