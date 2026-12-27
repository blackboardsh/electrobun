//! Host-only clipboard transfer. One native publish owns every requested
//! format together. A read explicitly requests one format; never enumerate
//! file paths when reading text, markup or image data.
const std = @import("std");
const Status = @import("api.zig").Status;
const paths = @import("file_paths.zig");
const drag = @import("file_drag.zig");
const A = std.mem.Allocator;
const C = ?[*:0]const u8;
const Bytes = ?[*]const u8;
const Emit = *const fn (*anyopaque, Bytes, u32) callconv(.c) u32;
const Write = *const fn (C, C, Bytes, u32, ?drag.PathList, u32) callconv(.c) u32;
const Read = *const fn (u32, *anyopaque, Emit) callconv(.c) u32;

const Format = enum(u32) { text = 1, html = 2, png = 4, files = 8 };
const max_text = 4 << 20;
const max_png = 32 << 20;

fn validHeader(b: []const u8) bool {
    if (b.len != 13 or b[10] != 0 or b[11] != 0 or b[12] > 1) return false;
    const w = std.mem.readInt(u32, b[0..4], .big);
    const h = std.mem.readInt(u32, b[4..8], .big);
    if (w == 0 or h == 0 or w > 16384 or h > 16384 or w * h > 64 * 1024 * 1024) return false;
    return switch (b[9]) {
        0 => b[8] == 1 or b[8] == 2 or b[8] == 4 or b[8] == 8 or b[8] == 16,
        3 => b[8] == 1 or b[8] == 2 or b[8] == 4 or b[8] == 8,
        2, 4, 6 => b[8] == 8 or b[8] == 16,
        else => false,
    };
}

// Validate the bounded PNG envelope without decompressing untrusted pixels
// or allocating a second copy of the encoded image.
pub fn validPNG(data: []const u8) bool {
    if (data.len > max_png or !std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return false;
    var remaining = data[8..];
    var color: ?u8 = null;
    var palette = false;
    var idat = false;
    var ended = false;
    var nonempty = false;
    var count: usize = 0;
    while (remaining.len >= 12) {
        count += 1;
        if (count > 65536) return false;
        const len: usize = std.mem.readInt(u32, remaining[0..4], .big);
        if (len > remaining.len - 12) return false;
        const tag = remaining[4..8];
        for (tag) |c| if (!std.ascii.isAlphabetic(c)) return false;
        const body = remaining[8..][0..len];
        const crc = std.mem.readInt(u32, remaining[8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(remaining[4 .. 8 + len]) != crc) return false;
        remaining = remaining[12 + len ..];
        if (color == null) {
            if (!std.mem.eql(u8, tag, "IHDR") or !validHeader(body)) return false;
            color = body[9];
        } else if (std.mem.eql(u8, tag, "PLTE")) {
            if (palette or idat or color == 0 or color == 4 or len == 0 or len > 768 or len % 3 != 0) return false;
            palette = true;
        } else if (std.mem.eql(u8, tag, "IDAT")) {
            if (ended or (color == 3 and !palette)) return false;
            idat = true;
            nonempty = nonempty or len != 0;
        } else if (std.mem.eql(u8, tag, "IEND")) {
            return nonempty and len == 0 and remaining.len == 0;
        } else {
            if (!std.ascii.isLower(tag[0])) return false;
            if (idat) ended = true;
        }
    }
    return false;
}

pub fn write(text: C, html: C, png: Bytes, size: u32, files: ?drag.PathList, count: u32, comptime lookup: anytype) Status {
    if (text == null and html != null) return .invalid_argument;
    if (text == null and png == null and files == null) return .invalid_argument;
    for ([_]C{ text, html }) |item| {
        const value = item orelse continue;
        if (!std.unicode.utf8ValidateSlice(paths.bounded(value, max_text) orelse return .invalid_argument)) return .invalid_argument;
    }
    if ((png == null) != (size == 0) or size > max_png) return .invalid_argument;
    if (png) |bytes| if (!validPNG(bytes[0..size])) return .invalid_argument;
    if ((files == null) != (count == 0)) return .invalid_argument;
    if (files) |list| if (!drag.valid(list, count)) return .invalid_argument;
    const publish = lookup(Write, "electrobunNativeWriteClipboard") orelse return .unavailable;
    return std.enums.fromInt(Status, publish(text, html, png, size, files, count)) orelse .failed;
}

const Reader = struct {
    a: A,
    format: Format,
    dst: ?[*]u8,
    capacity: u32,
    length: ?u32 = null,
    invalid: bool = false,
    files: [drag.limit][]const u8 = undefined,
    count: usize = 0,
    remaining: usize = drag.byte_limit,

    fn deinit(self: *Reader) void {
        for (self.files[0..self.count]) |path| self.a.free(path);
    }

    fn copy(self: *Reader, bytes: []const u8) void {
        self.length = @intCast(bytes.len);
        if (bytes.len != 0 and self.capacity >= bytes.len)
            @memcpy(self.dst.?[0..bytes.len], bytes);
    }

    fn accept(self: *Reader, ptr: Bytes, size: u32) bool {
        const limit: usize = switch (self.format) {
            .text, .html => max_text,
            .png => max_png,
            .files => @min(paths.max_path, self.remaining),
        };
        if (self.invalid or self.length != null or size > limit) return false;
        const data: []const u8 = if (ptr) |p| p[0..size] else if (size == 0) "" else return false;
        switch (self.format) {
            .files => {
                if (self.count >= self.files.len or
                    std.mem.indexOfScalar(u8, data, 0) != null or !paths.validPath(data)) return false;
                self.files[self.count] = self.a.dupe(u8, data) catch return false;
                self.count += 1;
                self.remaining -= size;
                return true;
            },
            .text, .html => {
                if (std.mem.indexOfScalar(u8, data, 0) != null or !std.unicode.utf8ValidateSlice(data)) return false;
            },
            .png => if (!validPNG(data)) return false,
        }
        self.copy(data);
        return true;
    }

    fn emit(context: *anyopaque, ptr: Bytes, size: u32) callconv(.c) u32 {
        const self: *Reader = @ptrCast(@alignCast(context));
        if (self.accept(ptr, size)) return @backingInt(Status.ok);
        self.invalid = true;
        return @backingInt(Status.failed);
    }
};

pub fn read(a: A, raw: u32, dst: ?[*]u8, capacity: u32, out_length: ?*u32, comptime lookup: anytype) Status {
    const length = out_length orelse return .invalid_argument;
    length.* = 0;
    if (capacity != 0 and dst == null) return .invalid_argument;
    const format = std.enums.fromInt(Format, raw) orelse return .invalid_argument;
    const receive = lookup(Read, "electrobunNativeReadClipboard") orelse return .unavailable;
    var reader: Reader = .{ .a = a, .format = format, .dst = dst, .capacity = capacity };
    defer reader.deinit();
    const status = std.enums.fromInt(Status, receive(raw, &reader, Reader.emit)) orelse return .failed;
    if (reader.invalid or status == .buffer_too_small) return .failed;
    if (status != .ok) return status;
    if (format == .files and reader.count != 0) {
        const json = std.json.Stringify.valueAlloc(a, reader.files[0..reader.count], .{}) catch return .failed;
        defer a.free(json);
        reader.copy(json);
    }
    length.* = reader.length orelse return .unavailable;
    return if (capacity < length.*) .buffer_too_small else .ok;
}

const Mock = struct {
    const image = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0bIDAT\x78\x9c\x63\x60\x00\x02\x00\x00\x05\x00\x01\x7a\x5e\xab\x3f\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const directory = if (@import("builtin").os.tag == .windows) "C:\\city\\" else "/city/";
    const file = directory ++ "東京 🌿.txt";
    const second = directory ++ "space in name";
    const fallback = "東京";
    const fragment = "<em>東京</em>";
    var writes: usize = 0;

    fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
        if (comptime std.mem.eql(u8, name, "electrobunNativeWriteClipboard")) return publish;
        if (comptime std.mem.eql(u8, name, "electrobunNativeReadClipboard")) return receive;
        return null;
    }
    fn absent(comptime T: type, comptime _: [:0]const u8) ?T {
        return null;
    }
    fn publish(text: C, html: C, png: Bytes, n: u32, files: ?drag.PathList, count: u32) callconv(.c) u32 {
        writes += 1;
        if (count != 2 or !std.mem.eql(u8, std.mem.span(files.?[0].?), file) or
            !std.mem.eql(u8, std.mem.span(files.?[1].?), second) or
            !std.mem.eql(u8, png.?[0..n], image) or !std.mem.eql(u8, std.mem.span(text.?), fallback) or
            !std.mem.eql(u8, std.mem.span(html.?), fragment)) return 4;
        return 0;
    }
    fn receive(format: u32, ctx: *anyopaque, emit: Emit) callconv(.c) u32 {
        switch (format) {
            1 => return emit(ctx, fallback, fallback.len),
            2 => return emit(ctx, fragment, fragment.len),
            4 => return emit(ctx, image, image.len),
            8 => {
                var path = file.*;
                const status = emit(ctx, &path, path.len);
                @memset(&path, 0);
                if (status != 0) return status;
                return emit(ctx, second, second.len);
            },
            else => return 5,
        }
    }
};

test "clipboard publishes all formats once and rejects invalid items before touching native state" {
    const t = std.testing;
    const files = [_]C{ Mock.file, Mock.second };
    try t.expectEqual(Status.ok, write(Mock.fallback, Mock.fragment, Mock.image, Mock.image.len, &files, 2, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write(null, null, null, 0, null, 0, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write(null, Mock.fragment, null, 0, null, 0, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write("ok", "\xff", null, 0, null, 0, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write("ok", null, null, 1, null, 0, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write("ok", null, Mock.image, max_png + 1, null, 0, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write("ok", null, null, 0, &.{ Mock.file, "relative" }, 2, Mock.lookup));
    try t.expectEqual(Status.invalid_argument, write("ok", null, null, 0, &files, 65, Mock.lookup));
    try t.expectEqual(Status.unavailable, write("ok", null, null, 0, null, 0, Mock.absent));
    try t.expectEqual(1, Mock.writes);
}

test "clipboard reads caller-owned bytes, probes safely and copies borrowed file paths" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var len: u32 = 7;
    try t.expectEqual(Status.invalid_argument, read(t.allocator, 3, null, 0, &len, Mock.lookup));
    try t.expectEqual(0, len);
    try t.expectEqual(Status.invalid_argument, read(t.allocator, 1, null, 2, &len, Mock.lookup));
    try t.expectEqual(Status.unavailable, read(t.allocator, 1, null, 0, &len, Mock.absent));
    for ([_]u32{ 1, 2, 4, 8 }) |format| {
        try t.expectEqual(Status.buffer_too_small, read(t.allocator, format, null, 0, &len, Mock.lookup));
        @memset(&buf, 0xa5);
        try t.expectEqual(Status.buffer_too_small, read(t.allocator, format, &buf, len - 1, &len, Mock.lookup));
        for (buf) |byte| try t.expectEqual(0xa5, byte);
        try t.expectEqual(Status.ok, read(t.allocator, format, &buf, len, &len, Mock.lookup));
        try t.expectEqual(0xa5, buf[len]);
        if (format == 8) {
            const list = try std.json.parseFromSlice([]const []const u8, t.allocator, buf[0..len], .{});
            defer list.deinit();
            try t.expectEqual(2, list.value.len);
            try t.expectEqualStrings(Mock.file, list.value[0]);
            try t.expectEqualStrings(Mock.second, list.value[1]);
        } else try t.expectEqualSlices(u8, switch (format) {
            1 => Mock.fallback,
            2 => Mock.fragment,
            else => Mock.image,
        }, buf[0..len]);
    }
}

test "clipboard rejects malformed PNG envelopes and limits dimensions without decoding" {
    const t = std.testing;
    for (0..Mock.image.len) |i| try t.expect(!validPNG(Mock.image[0..i]));
    try t.expect(!validPNG(Mock.image ++ "\x00"));
    var image = Mock.image.*;
    image[44] ^= 1;
    try t.expect(!validPNG(&image));
    image = Mock.image.*;
    std.mem.writeInt(u32, image[16..20], 16384, .big);
    std.mem.writeInt(u32, image[20..24], 16384, .big);
    std.mem.writeInt(u32, image[29..33], std.hash.Crc32.hash(image[12..29]), .big);
    try t.expect(!validPNG(&image));
    image = Mock.image.*;
    std.mem.writeInt(u32, image[33..37], 0xffffffff, .big);
    try t.expect(!validPNG(&image));
}

test "clipboard treats empty text as present and refuses malformed or duplicate native payloads" {
    const t = std.testing;
    var reader: Reader = .{ .a = t.allocator, .format = .text, .dst = null, .capacity = 0 };
    defer reader.deinit();
    try t.expect(!reader.accept("a\x00b", 3));
    try t.expect(!reader.accept("\xff", 1));
    try t.expect(!reader.accept(null, 1));
    try t.expect(!reader.accept("", max_text + 1));
    try t.expect(reader.accept(null, 0));
    try t.expectEqual(@as(?u32, 0), reader.length);
    try t.expect(!reader.accept("a", 1));
    var files: Reader = .{ .a = t.allocator, .format = .files, .dst = null, .capacity = 0 };
    defer files.deinit();
    try t.expect(!files.accept("file://bad", 10));
    for (0..64) |_| try t.expect(files.accept(Mock.file, Mock.file.len));
    try t.expect(!files.accept(Mock.file, Mock.file.len));
}

test "clipboard discards partial file lists if the wrapper fails or sends malformed data" {
    const Broken = struct {
        var malformed = false;
        fn lookup(comptime T: type, comptime _: [:0]const u8) ?T {
            return receive;
        }
        fn receive(_: u32, ctx: *anyopaque, emit: Emit) callconv(.c) u32 {
            if (emit(ctx, Mock.file, Mock.file.len) != 0) return 4;
            if (!malformed) return 4;
            _ = emit(ctx, "relative", 8);
            return 0;
        }
    };
    var buf: [512]u8 = @splat(0xaf);
    var len: u32 = 0;
    for ([_]bool{ false, true }) |malformed| {
        Broken.malformed = malformed;
        try std.testing.expectEqual(Status.failed, read(std.testing.allocator, 8, &buf, buf.len, &len, Broken.lookup));
        try std.testing.expectEqual(0, len);
        for (buf) |byte| try std.testing.expectEqual(0xaf, byte);
    }
}
