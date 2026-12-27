// Icons and small thumbnails only. Synchronous desktop imports never pass a
// Core image handle or a path to the guest, or keep guest pointers alive.
const std = @import("std");
const eb = @import("electrobun");
const status = @import("windows.zig").status;

const edge = 512;
const max_bytes = edge * edge * 4;
const Slot = struct { id: i32 = 0, image: eb.NativeImage = undefined, info: eb.NativeImage.Info = undefined };

fn small(width: u32, height: u32) bool {
    return width > 0 and height > 0 and width <= edge and height <= edge;
}

// Bound source dimensions before synchronous decoding, even for thumbnails.
// Core owns full validation and codecs. Reject unrecognized headers here.
fn smallSource(bytes: []const u8) bool {
    if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")) {
        return small(std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big));
    }
    if (!std.mem.startsWith(u8, bytes, "\xff\xd8")) return false;
    var rest = bytes[2..];
    while (rest.len >= 4 and rest[0] == 0xff) {
        rest = std.mem.trimStart(u8, rest, "\xff");
        if (rest.len < 3) return false;
        const size = std.mem.readInt(u16, rest[1..3], .big);
        if (size < 2 or size >= rest.len) return false;
        switch (rest[0]) {
            0xc0...0xc2 => return size >= 8 and small(std.mem.readInt(u16, rest[6..8], .big), std.mem.readInt(u16, rest[4..6], .big)),
            0xe0...0xef, 0xfe, 0xdb, 0xc4, 0xdd => rest = rest[1..][size..],
            else => return false,
        }
    }
    return false;
}

fn range(memory: []u8, ptr: i32, len: i32) ![]u8 {
    if (ptr <= 0 or len <= 0 or len > max_bytes) return error.InvalidArgument;
    const start: usize = @intCast(ptr);
    const n: usize = @intCast(len);
    if (start > memory.len or n > memory.len - start) return error.InvalidArgument;
    return memory[start..][0..n];
}

// Keep tentative output private until Core reports success. The encoder can
// still fail after the callback, or report a result too large for the guest.
const Capture = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    bytes: []u8 = &.{},
    used: u32 = 0,
    called: bool = false,

    fn receive(ctx: *anyopaque, data: ?[*]const u8, len: u32) callconv(.c) u32 {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        const duplicate = self.called;
        self.called = true;
        self.used = 0;
        if (duplicate or data == null or len == 0) return 4;
        if (len > self.capacity) return 7;
        self.bytes = self.allocator.dupe(u8, data.?[0..len]) catch return 4;
        self.used = len;
        return 0;
    }
};

fn copyTo(slot: *const Slot, out: []u8, format: i32, quality: i32) !i32 {
    switch (format) {
        1, 2 => if (quality != 0) return error.InvalidArgument,
        3 => if (quality < 1 or quality > 100) return error.InvalidArgument,
        else => return error.InvalidArgument,
    }
    const image = slot.image;
    const api = image.owner.image_api.?;
    if (api.copy_to == null and api.copy == null) return error.Unavailable;
    const capacity: usize = if (format == 1) slot.info.width * slot.info.height * 4 else out.len;
    if (capacity > out.len) return error.BufferTooSmall;

    // NativeImage.copy allows larger host allocations and probes legacy
    // codecs for size. Use the SDK's loaded calls once with Spark's limit.
    const allocator = image.owner.allocator;
    var capture = Capture{ .allocator = allocator, .capacity = capacity };
    defer allocator.free(capture.bytes);
    const result = if (api.copy_to) |send|
        send(image.id, @intCast(format), @intCast(quality), &capture, Capture.receive)
    else legacy: {
        capture.bytes = try allocator.alloc(u8, capacity);
        break :legacy api.copy.?(image.id, @intCast(format), @intCast(quality), capture.bytes.ptr, @intCast(capacity), &capture.used);
    };
    if (result > 9) return error.ElectrobunCoreFailure;
    if (result != 0) return -@as(i32, @intCast(result));
    const n = capture.used;
    if (n == 0 or n > capacity or (format == 1 and n != capacity)) return error.ElectrobunCoreFailure;
    @memcpy(out[0..n], capture.bytes[0..n]);
    return @intCast(n);
}

pub const Images = struct {
    slots: [16]Slot = @splat(.{}),
    serial: i32 = 0,

    fn lookup(self: *Images, id: i32) !*Slot {
        if (id <= 0) return error.InvalidHandle;
        for (&self.slots) |*slot| if (slot.id == id) return slot;
        return error.InvalidHandle;
    }

    // The import accepts six i32s. Creation uses (op, ptr, len, scale,
    // width, height) for RGBA or (op, ptr, len, maxEdge, scale, 0) for
    // encoded bytes. Transforms use (op, localId, x, y, width, height)
    // or (8, localId, 0, 0, scale, 0) to preserve logical dimensions.
    fn make(self: *Images, core: *eb.Core, memory: []u8, op: i32, id: i32, x: i32, y: i32, w: i32, h: i32) !eb.NativeImage {
        if (x < 0 or y < 0 or w < 0 or h < 0) return error.InvalidArgument;
        if (op == 1) {
            const encoded = try range(memory, id, x);
            if (y > edge or !smallSource(encoded)) return error.InvalidArgument;
            return core.decodeImage(encoded, .{ .max_edge = if (y == 0) edge else @intCast(y), .scale = @intCast(w) });
        }
        if (op == 8) {
            if (x != 0 or y != 0 or h != 0 or w == 0 or w > 16000) return error.InvalidArgument;
            const source = try self.lookup(id);
            const info = source.info;
            const scale: u32 = @intCast(w);
            // Mirror Core's nearest-pixel rounding before it allocates.
            const longest = @max(info.width, info.height);
            if ((longest * scale + info.scale / 2) / info.scale > edge) return error.InvalidArgument;
            return source.image.scaleVariant(scale);
        }
        if (!small(@intCast(w), @intCast(h))) return error.InvalidArgument;
        const width: u32 = @intCast(w);
        const height: u32 = @intCast(h);
        if (op == 0) return core.createImage(try range(memory, id, x), .{ .width = width, .height = height, .scale = @intCast(y) });
        const source = try self.lookup(id);
        if (op == 2) return source.image.resize(width, height);
        if (x > edge or y > edge or x + w > source.info.width or y + h > source.info.height) return error.InvalidArgument;
        return source.image.crop(@intCast(x), @intCast(y), width, height);
    }

    fn execute(self: *Images, core: *eb.Core, ownsTray: *const fn (i32) bool, memory: []u8, op: i32, id: i32, x: i32, y: i32, w: i32, h: i32) !i32 {
        if ((op >= 0 and op <= 3) or op == 8) {
            if (self.serial == std.math.maxInt(i32)) return error.WouldBlock;
            for (&self.slots) |*slot| {
                if (slot.id != 0) continue;
                const image = try self.make(core, memory, op, id, x, y, w, h);
                errdefer image.release() catch {};
                const info = try image.info();
                if (!small(info.width, info.height)) return error.InvalidArgument;
                self.serial += 1;
                slot.* = .{ .id = self.serial, .image = image, .info = info };
                return self.serial;
            }
            return error.WouldBlock;
        }
        const slot = try self.lookup(id);
        switch (op) {
            4 => {
                const out = try range(memory, x, 12);
                const info = slot.info;
                const fields = [3]u32{ info.width, info.height, info.scale };
                @memcpy(out, std.mem.asBytes(&fields));
            },
            5 => {
                if (x <= 0 or !ownsTray(x)) return error.InvalidHandle;
                try core.setTrayNativeImage(@intCast(x), slot.image);
            },
            6 => try core.writeClipboardImage(slot.image),
            7 => {
                try slot.image.release();
                slot.* = .{};
            },
            // (9, localId, dst, capacity, format, quality) returns a byte
            // count or a negative status. Never probe or retry an encoder.
            9 => return copyTo(slot, try range(memory, x, y), w, h),
            else => return error.InvalidArgument,
        }
        return 0;
    }

    pub fn command(self: *Images, core: *eb.Core, ownsTray: *const fn (i32) bool, memory: []u8, op: i32, id: i32, x: i32, y: i32, w: i32, h: i32) i32 {
        return self.execute(core, ownsTray, memory, op, id, x, y, w, h) catch |err| -status(err);
    }

    pub fn shutdown(self: *Images) void {
        for (&self.slots) |*slot| {
            if (slot.id != 0) slot.image.release() catch {};
            slot.* = .{};
        }
    }
};

test "source budget is checked before decoding PNG and JPEG" {
    const t = std.testing;
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x00\x00\x00\x00\x01";
    try t.expect(smallSource(png));
    for (0..png.len) |n| try t.expect(!smallSource(png[0..n]));
    try t.expect(!smallSource(png[0..19] ++ "\x01\x00\x00\x00\x01"));
    const jpeg = "\xff\xd8\xff\xe0\x00\x04ab\xff\xc2\x00\x0b\x08\x00\x01\x02\x00\x01\x01\x11\x00";
    try t.expect(smallSource(jpeg));
    for (0..jpeg.len) |n| try t.expect(!smallSource(jpeg[0..n]));
    try t.expect(!smallSource(jpeg[0..16] ++ "\x01\x01\x01\x11\x00"));
    try t.expect(!smallSource("\xff\xd8\xff\xe0\xff\xff"));
}

test "app images use private slots, optional operations and isolated tray targets" {
    const t = std.testing;
    const Fake = struct {
        var serial: u32 = 100;
        var live: u32 = 0;
        var tray: u32 = 0;
        var writes: u32 = 0;
        fn owns(id: i32) bool {
            return id == 8;
        }
        fn issue(out: *u32) u32 {
            live += 1;
            serial += 1;
            out.* = serial;
            return 0;
        }
        fn create(rgba: [*]const u8, len: u32, w: u32, h: u32, scale: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(len == 8 and w == 2 and h == 1 and scale == 2000 and rgba[0] == 99);
            return issue(out);
        }
        fn decode(_: [*]const u8, _: u32, max_edge: u32, scale: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(max_edge == 64 and scale == 2000);
            return issue(out);
        }
        fn info(id: u32, out: *[3]u32) callconv(.c) u32 {
            std.debug.assert(id > 100);
            out.* = .{ 2, 1, 2000 };
            return 0;
        }
        fn transform(id: u32, op: u32, x: u32, y: u32, w: u32, h: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(id > 100 and x == 0 and y == 0 and w == 2 and h == 1 and (op == 1 or op == 2));
            return issue(out);
        }
        fn setTray(target: u32, id: u32) callconv(.c) u32 {
            std.debug.assert(target == 8 and id > 100);
            tray = id;
            return 0;
        }
        fn write(id: u32) callconv(.c) u32 {
            std.debug.assert(id > 100);
            writes += 1;
            return 0;
        }
        fn release(id: u32) callconv(.c) u32 {
            std.debug.assert(id > 100);
            live -= 1;
            return 0;
        }
    };
    var core: eb.Core = undefined;
    core.image_api = .{ .release = Fake.release, .create = Fake.create };
    var api = Images{};
    defer api.shutdown();
    var mem: [40]u8 = @splat(99);
    try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 0, 35, 8, 2000, 2, 1));
    try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 0, 1, 8, 2000, -1, 1));
    try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 1, 1, 1 << 21, 0, 1000, 0));
    try t.expectEqual(-1, api.command(&core, Fake.owns, &mem, 0, 1, 8, 2000, 2, 1));
    try t.expectEqual(0, Fake.live);
    core.image_api.?.inspect = Fake.info;
    const id = api.command(&core, Fake.owns, &mem, 0, 1, 8, 2000, 2, 1);
    try t.expectEqual(1, id);
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 4, 102, 1, 0, 0, 0));
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 4, id, 1, 0, 0, 0));
    try t.expectEqual([3]u32{ 2, 1, 2000 }, std.mem.bytesToValue([3]u32, mem[1..13]));
    try t.expectEqual(-1, api.command(&core, Fake.owns, &mem, 5, id, 8, 0, 0, 0));
    try t.expectEqual(-1, api.command(&core, Fake.owns, &mem, 6, id, 0, 0, 0, 0));
    core.image_api.?.tray = Fake.setTray;
    core.image_api.?.clipboard = Fake.write;
    core.image_api.?.transform = Fake.transform;
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 5, id, 9, 0, 0, 0));
    try t.expectEqual(0, Fake.tray);
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 5, id, 8, 0, 0, 0));
    try t.expectEqual(102, Fake.tray);
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 6, id, 0, 0, 0, 0));
    try t.expectEqual(1, Fake.writes);
    try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 3, id, 1, 0, 2, 1));
    try t.expectEqual(2, api.command(&core, Fake.owns, &mem, 3, id, 0, 0, 2, 1));
    try t.expectEqual(3, api.command(&core, Fake.owns, &mem, 2, id, 0, 0, 2, 1));
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 7, id, 0, 0, 0, 0));
    core.image_api.?.decode = Fake.decode;
    @memcpy(mem[1..25], "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x01");
    for (4..18) |i| try t.expectEqual(@as(i32, @intCast(i)), api.command(&core, Fake.owns, &mem, 1, 1, 24, 64, 2000, 0));
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 7, id, 0, 0, 0, 0));
    try t.expectEqual(-8, api.command(&core, Fake.owns, &mem, 1, 1, 24, 64, 2000, 0));
    try t.expectEqual(-8, api.command(&core, Fake.owns, &mem, 8, 2, 0, 0, 1000, 0));
    try t.expectEqual(16, Fake.live);
    api.shutdown();
    try t.expectEqual(0, Fake.live);
}

test "scale variants enforce rounded dimensions before allocation and own independent handles" {
    const t = std.testing;
    const Fake = struct {
        var transforms: u32 = 0;
        var released: u32 = 0;
        fn owns(_: i32) bool {
            return false;
        }
        fn transform(id: u32, op: u32, x: u32, y: u32, w: u32, h: u32, out: *u32) callconv(.c) u32 {
            std.debug.assert(id == 40 and op == 3 and x == 0 and y == 0 and w == 2001 and h == 0);
            transforms += 1;
            out.* = 40 + transforms;
            return 0;
        }
        fn inspect(id: u32, out: *[3]u32) callconv(.c) u32 {
            // Even a successful transform is discarded if Core exceeds the limit.
            out.* = .{ 2, if (id == 41) 513 else 512, 2001 };
            return 0;
        }
        fn release(id: u32) callconv(.c) u32 {
            const bit = @as(u32, 1) << @intCast(id - 40);
            std.debug.assert(released & bit == 0);
            released |= bit;
            return 0;
        }
    };
    var core: eb.Core = undefined;
    core.image_api = .{ .inspect = Fake.inspect, .release = Fake.release };
    var api = Images{ .serial = 1 };
    defer api.shutdown();
    api.slots[0] = .{ .id = 1, .image = .{ .owner = &core, .id = 40 }, .info = .{ .width = 1, .height = 256 } };
    var mem: [13]u8 = undefined;
    try t.expectEqual(-1, api.command(&core, Fake.owns, &mem, 8, 1, 0, 0, 2001, 0));
    core.image_api.?.transform = Fake.transform;
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 8, 40, 0, 0, 2001, 0));
    // 256 * 2.001 rounds to 512, while 256 * 2.002 rounds to 513.
    for ([_]i32{ -1, 0, 2002, 16001, std.math.maxInt(i32) }) |scale| {
        try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 8, 1, 0, 0, scale, 0));
    }
    try t.expectEqual(0, Fake.transforms);
    try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 8, 1, 0, 0, 2001, 0));
    try t.expectEqual(2, Fake.released);
    try t.expectEqual(2, api.command(&core, Fake.owns, &mem, 8, 1, 0, 0, 2001, 0));
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 7, 1, 0, 0, 0, 0));
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 8, 1, 0, 0, 2001, 0));
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 4, 2, 1, 0, 0, 0));
    try t.expectEqual([3]u32{ 2, 512, 2001 }, std.mem.bytesToValue([3]u32, mem[1..13]));
    api.shutdown();
    try t.expectEqual(7, Fake.released);
}

test "copy exports once per request and publishes only complete bounded results" {
    const t = std.testing;
    const Fake = struct {
        const Sink = *const fn (*anyopaque, ?[*]const u8, u32) callconv(.c) u32;
        var calls: usize = 0;
        var legacy_calls: usize = 0;
        var mode: enum { good, missing, duplicate, late_failure, oversized, truncated } = .good;
        fn owns(_: i32) bool {
            return false;
        }
        fn release(id: u32) callconv(.c) u32 {
            std.debug.assert(id == 41);
            return 0;
        }
        fn send(id: u32, format: u32, quality: u32, ctx: *anyopaque, sink: Sink) callconv(.c) u32 {
            std.debug.assert(id == 41 and (if (format == 3) quality == 75 else quality == 0));
            calls += 1;
            if (mode == .missing) return 0;
            if (mode == .oversized) return sink(ctx, "x", max_bytes + 1);
            var pixels = "12345678".*;
            const bytes: []const u8 = switch (format) {
                1 => if (mode == .truncated) pixels[0..4] else &pixels,
                2 => "png",
                3 => "jpeg",
                else => unreachable,
            };
            const result = sink(ctx, bytes.ptr, @intCast(bytes.len));
            @memset(&pixels, 0);
            if (mode == .duplicate) _ = sink(ctx, bytes.ptr, @intCast(bytes.len));
            return if (mode == .late_failure) 4 else result;
        }
        fn legacy(id: u32, format: u32, quality: u32, dst: ?[*]u8, cap: u32, used: *u32) callconv(.c) u32 {
            std.debug.assert(id == 41 and format == 2 and quality == 0 and dst != null and cap > 0);
            legacy_calls += 1;
            used.* = 3;
            if (cap < 3) return 7;
            @memcpy(dst.?[0..3], "png");
            return if (mode == .late_failure) 4 else 0;
        }
    };
    var core: eb.Core = undefined;
    core.allocator = t.allocator;
    core.image_api = .{ .release = Fake.release };
    var api = Images{ .serial = 1 };
    defer api.shutdown();
    api.slots[0] = .{ .id = 1, .image = .{ .owner = &core, .id = 41 }, .info = .{ .width = 2, .height = 1 } };
    var mem = "__________".*;
    try t.expectEqual(-1, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 1, 0));
    core.image_api.?.copy_to = Fake.send;
    core.image_api.?.copy = Fake.legacy;
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 9, 41, 1, 8, 1, 0));
    for ([_][2]i32{ .{ -1, 8 }, .{ 0, 8 }, .{ 1, 0 }, .{ 1, -1 }, .{ 3, 8 }, .{ std.math.maxInt(i32), 1 } }) |bad| {
        try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 9, 1, bad[0], bad[1], 2, 0));
    }
    const large = try t.allocator.alloc(u8, max_bytes + 2);
    defer t.allocator.free(large);
    try t.expectEqual(-5, api.command(&core, Fake.owns, large, 9, 1, 1, max_bytes + 1, 2, 0));
    for ([_][2]i32{ .{ 0, 0 }, .{ 4, 0 }, .{ 1, 1 }, .{ 2, -1 }, .{ 3, 0 }, .{ 3, 101 } }) |bad| {
        try t.expectEqual(-5, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, bad[0], bad[1]));
    }
    try t.expectEqual(-7, api.command(&core, Fake.owns, &mem, 9, 1, 1, 7, 1, 0));
    try t.expectEqual(0, Fake.calls);
    try t.expectEqual(-7, api.command(&core, Fake.owns, &mem, 9, 1, 1, 2, 2, 0));
    try t.expectEqual(1, Fake.calls);
    Fake.mode = .oversized;
    try t.expectEqual(-7, api.command(&core, Fake.owns, large, 9, 1, 1, max_bytes, 2, 0));
    inline for (.{ .missing, .duplicate, .truncated, .late_failure }) |mode| {
        Fake.mode = mode;
        try t.expectEqual(-4, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 1, 0));
    }
    Fake.mode = .good;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    core.allocator = failing.allocator();
    try t.expectEqual(-4, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 2, 0));
    core.allocator = t.allocator;
    try t.expectEqualStrings("__________", &mem);
    try t.expectEqual(8, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 1, 0));
    try t.expectEqualStrings("_12345678_", &mem);
    try t.expectEqual(3, api.command(&core, Fake.owns, &mem, 9, 1, 2, 8, 2, 0));
    try t.expectEqualStrings("_1png5678_", &mem);
    try t.expectEqual(4, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 3, 75));
    try t.expectEqualStrings("_jpeg5678_", &mem);
    try t.expectEqual(10, Fake.calls);
    try t.expectEqual(0, Fake.legacy_calls);
    core.image_api.?.copy_to = null;
    try t.expectEqual(-7, api.command(&core, Fake.owns, &mem, 9, 1, 1, 2, 2, 0));
    Fake.mode = .late_failure;
    try t.expectEqual(-4, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 2, 0));
    try t.expectEqualStrings("_jpeg5678_", &mem);
    Fake.mode = .good;
    try t.expectEqual(3, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 2, 0));
    try t.expectEqualStrings("_pngg5678_", &mem);
    try t.expectEqual(0, api.command(&core, Fake.owns, &mem, 7, 1, 0, 0, 0, 0));
    try t.expectEqual(-6, api.command(&core, Fake.owns, &mem, 9, 1, 1, 8, 2, 0));
    try t.expectEqual(3, Fake.legacy_calls);
}
