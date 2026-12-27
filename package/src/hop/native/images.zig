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
    // encoded bytes. Transforms use (op, localId, x, y, width, height).
    fn make(self: *Images, core: *eb.Core, memory: []u8, op: i32, id: i32, x: i32, y: i32, w: i32, h: i32) !eb.NativeImage {
        if (x < 0 or y < 0 or w < 0 or h < 0) return error.InvalidArgument;
        if (op == 1) {
            const encoded = try range(memory, id, x);
            if (y > edge or !smallSource(encoded)) return error.InvalidArgument;
            return core.decodeImage(encoded, .{ .max_edge = if (y == 0) edge else @intCast(y), .scale = @intCast(w) });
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
        if (op >= 0 and op <= 3) {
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
    try t.expectEqual(16, Fake.live);
    api.shutdown();
    try t.expectEqual(0, Fake.live);
}
