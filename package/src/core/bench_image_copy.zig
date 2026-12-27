// Run from src/core with a freshly built trusted wrapper on macOS or Linux.
// Set DYLD_LIBRARY_PATH (macOS) or LD_LIBRARY_PATH (Linux) to the kit directory for libasar.
// EB_BENCH_WRAPPER=/absolute/path/libNativeWrapper.dylib zig test -lc -OReleaseFast bench_image_copy.zig --test-filter "image copy benchmark"
const std = @import("std");
const im = @import("native_image.zig");
const t = std.testing;
const allocator = std.heap.c_allocator;
const rounds = 11;

fn io() std.Io {
    return t.io;
}

var native: im.Encode = undefined;
var calls: usize = 0;

fn encode(pixels: [*]const u8, w: u32, h: u32, format: u32, quality: u32, ctx: *anyopaque, emit: im.Emit) callconv(.c) u32 {
    calls += 1;
    return native(pixels, w, h, format, quality, ctx, emit);
}

fn stamp() i64 {
    return std.Io.Timestamp.now(t.io, .awake).toMicroseconds();
}

fn legacy(store: *im.Store, id: u32, format: u32, quality: u32) ![]u8 {
    var n: u32 = 0;
    try t.expect(store.copy(id, format, quality, null, 0, &n, encode) == .buffer_too_small);
    const bytes = try allocator.alloc(u8, n);
    errdefer allocator.free(bytes);
    try t.expect(store.copy(id, format, quality, bytes.ptr, n, &n, encode) == .ok);
    try t.expectEqual(n, bytes.len);
    return bytes;
}

fn receive(ctx: *anyopaque, data: [*]const u8, n: u32) callconv(.c) u32 {
    const output: *[]u8 = @ptrCast(@alignCast(ctx));
    output.* = allocator.dupe(u8, data[0..n]) catch return 4;
    return 0;
}

fn direct(store: *im.Store, id: u32, format: u32, quality: u32) ![]u8 {
    var result: []u8 = &.{};
    errdefer allocator.free(result);
    try t.expect(store.copyTo(id, format, quality, @ptrCast(&result), receive, encode) == .ok);
    return result;
}

test "image copy benchmark" {
    const path = std.c.getenv("EB_BENCH_WRAPPER") orelse return error.MissingWrapperPath;
    var lib = try std.DynLib.open(std.mem.span(path));
    defer lib.close();
    native = lib.lookup(im.Encode, "electrobunNativeImageEncode") orelse return error.MissingEncoder;
    var store: im.Store = .{ .gpa = allocator, .io = io };
    for ([_]u32{ 128, 1024 }) |width| {
        const pixels = try allocator.alloc(u8, width * width * 4);
        defer allocator.free(pixels);
        for (pixels, 0..) |*byte, i| {
            const x = i / 4 % width;
            const y = i / 4 / width;
            byte.* = @truncate(switch (i % 4) {
                0 => x + 3 * y,
                1 => x * y,
                2 => x ^ y,
                else => i / 64,
            });
        }
        var id: u32 = 0;
        try t.expect(store.create(pixels.ptr, @intCast(pixels.len), width, width, 1000, &id) == .ok);
        defer _ = store.release(id);
        for ([_]u32{ 2, 3 }) |format| {
            const quality: u32 = if (format == 3) 90 else 0;
            const expected = try legacy(&store, id, format, quality);
            defer allocator.free(expected);
            allocator.free(try direct(&store, id, format, quality));
            var samples: [2][rounds]i64 = undefined;
            // Warm both paths and alternate first position. Compare the
            // complete owned byte span outside the measured interval.
            for (0..rounds) |i| for (0..2) |j| {
                const which = (i + j) % 2;
                calls = 0;
                const start = stamp();
                const bytes = if (which == 0) try legacy(&store, id, format, quality) else try direct(&store, id, format, quality);
                defer allocator.free(bytes);
                samples[which][i] = stamp() - start;
                try t.expectEqual(2 - which, calls);
                try t.expectEqualSlices(u8, expected, bytes);
            };
            for (&samples, 0..) |*times, i| {
                std.mem.sort(i64, times, {}, std.sort.asc(i64));
                std.debug.print("{s} {d}x{d} {s}, {d} bytes, {d} encode(s), median {d} us\n", .{
                    if (format == 2) "PNG" else "JPEG", width,        width,
                    if (i == 0) "probe" else "sink",    expected.len, 2 - i,
                    times[rounds / 2],
                });
            }
        }
    }
}
