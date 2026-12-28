//! Trusted host images. Immutable pixels let a tray and background work pin
//! the same allocation after its public ID is released. The registry mutex
//! never spans pixel processing, allocation, or a native call.
const std = @import("std");
const Status = @import("api.zig").Status;
const Mutex = @import("synchronization.zig").Mutex;
const clipboard = @import("clipboard.zig");
const A = std.mem.Allocator;

const max_edge = 8192;
const max_encoded = 32 << 20;
const max_live = 256 << 20;
const max_scale = 16000;
const png = 2;
const jpeg = 3;
pub const Emit = *const fn (*anyopaque, ?[*]const u8, u32, u32, u32) callconv(.c) u32;
pub const Decode = *const fn ([*]const u8, u32, u32, *anyopaque, Emit) callconv(.c) u32;
pub const Sink = *const fn (*anyopaque, [*]const u8, u32) callconv(.c) u32;
pub const Encode = *const fn ([*]const u8, u32, u32, u32, u32, *anyopaque, Emit) callconv(.c) u32;
pub const Tray = *const fn (*anyopaque, [*]const u8, u32, u32, u32, u32) callconv(.c) u32;

fn byteCount(w: u32, h: u32) ?u32 {
    if (w == 0 or h == 0 or w > max_edge or h > max_edge or w * h > 1 << 24) return null;
    return w * h * 4;
}

fn validScale(scale: u32) bool {
    return scale >= 1 and scale <= max_scale;
}

// Some OS decoders accept a truncated stream. Inspect bounded marker
// segments before the first scan, without decoding entropy-coded data.
fn validJpeg(bytes: []const u8) bool {
    if (!std.mem.startsWith(u8, bytes, "\xff\xd8") or !std.mem.endsWith(u8, bytes, "\xff\xd9")) return false;
    var rest = bytes[2 .. bytes.len - 2];
    var frame = false;
    var markers: usize = 0;
    while (rest.len >= 4 and markers < 65536) : (markers += 1) {
        if (rest[0] != 0xff) return false;
        rest = std.mem.trimStart(u8, rest, "\xff");
        if (rest.len < 3) return false;
        const tag = rest[0];
        const size = std.mem.readInt(u16, rest[1..3], .big);
        rest = rest[1..];
        if (size < 2 or size > rest.len) return false;
        switch (tag) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                if (frame or size < 11 or rest[7] == 0 or size != 8 + 3 * @as(u16, rest[7])) return false;
                if (byteCount(std.mem.readInt(u16, rest[5..7], .big), std.mem.readInt(u16, rest[3..5], .big)) == null) return false;
                frame = true;
            },
            0xda => return frame and size >= 8 and size == 6 + 2 * @as(u16, rest[2]) and size < rest.len,
            0, 0xd0...0xd9 => return false,
            else => {},
        }
        rest = rest[size..];
    }
    return false;
}

fn validEncoded(format: u32, bytes: []const u8) bool {
    if (bytes.len > max_encoded) return false;
    if (format == jpeg) return validJpeg(bytes);
    if (!clipboard.validPNG(bytes)) return false;
    return byteCount(std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big)) != null;
}

fn nativeStatus(raw: u32) Status {
    return std.enums.fromInt(Status, raw) orelse .failed;
}

pub const Image = struct {
    rgba: []u8,
    width: u32,
    height: u32,
    scale: u32,
    refs: u32 = 1,
    id: u32 = 0,

    pub fn apply(self: *const Image, tray: *anyopaque, template: bool, call: Tray) Status {
        return nativeStatus(call(tray, self.rgba.ptr, self.width, self.height, self.scale, @intFromBool(template)));
    }
};

pub const Store = struct {
    gpa: A,
    io: *const fn () std.Io,
    mutex: Mutex = .init,
    slots: [256]?*Image = @splat(null),
    next: u32 = 1,
    live: usize = 0,

    fn reserve(self: *Store, size: usize) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (size > max_live - self.live) return false;
        self.live += size;
        return true;
    }

    fn unreserve(self: *Store, size: usize) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.live -= size;
    }

    fn allocate(self: *Store, w: u32, h: u32, scale: u32) ?*Image {
        const size = byteCount(w, h) orelse return null;
        if (!self.reserve(size)) return null;
        const image = self.gpa.create(Image) catch {
            self.unreserve(size);
            return null;
        };
        const data = self.gpa.alloc(u8, size) catch {
            self.gpa.destroy(image);
            self.unreserve(size);
            return null;
        };
        image.* = .{ .rgba = data, .width = w, .height = h, .scale = scale };
        return image;
    }

    fn insert(self: *Store, image: *Image) u32 {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        // Never issue the same ID twice, even after exhausting the u32 range.
        if (self.next == 0) return 0;
        for (&self.slots) |*slot| {
            if (slot.* != null) continue;
            image.id = self.next;
            self.next +%= 1;
            slot.* = image;
            return image.id;
        }
        return 0;
    }

    fn publish(self: *Store, image: *Image, out: *u32) Status {
        out.* = self.insert(image);
        if (out.* != 0) return .ok;
        self.drop(image);
        return .failed;
    }

    fn find(self: *Store, id: u32) ?*?*Image {
        for (&self.slots) |*slot| {
            if (slot.*) |image| if (image.id == id) return slot;
        }
        return null;
    }

    pub fn pin(self: *Store, id: u32) ?*Image {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const image = (self.find(id) orelse return null).*.?;
        if (image.refs == std.math.maxInt(u32)) return null;
        image.refs += 1;
        return image;
    }

    pub fn drop(self: *Store, image: *Image) void {
        self.mutex.lockUncancelable(self.io());
        image.refs -= 1;
        const destroy = image.refs == 0;
        self.mutex.unlock(self.io());
        if (destroy) {
            const size = image.rgba.len;
            self.gpa.free(image.rgba);
            self.gpa.destroy(image);
            self.unreserve(size);
        }
    }

    pub fn release(self: *Store, id: u32) Status {
        self.mutex.lockUncancelable(self.io());
        const slot = self.find(id) orelse {
            self.mutex.unlock(self.io());
            return .invalid_handle;
        };
        const image = slot.*.?;
        slot.* = null;
        self.mutex.unlock(self.io());
        self.drop(image);
        return .ok;
    }

    pub fn create(self: *Store, rgba: ?[*]const u8, len: u32, w: u32, h: u32, scale: u32, result: ?*u32) Status {
        const out = result orelse return .invalid_argument;
        out.* = 0;
        if (rgba == null or !validScale(scale) or byteCount(w, h) != len) return .invalid_argument;
        const image = self.allocate(w, h, scale) orelse return .failed;
        @memcpy(image.rgba, rgba.?[0..len]);
        return self.publish(image, out);
    }

    pub fn info(self: *Store, id: u32, result: ?*[3]u32) Status {
        const out = result orelse return .invalid_argument;
        out.* = @splat(0);
        const image = self.pin(id) orelse return .invalid_handle;
        defer self.drop(image);
        out.* = .{ image.width, image.height, image.scale };
        return .ok;
    }

    pub fn transform(self: *Store, id: u32, op: u32, x: u32, y: u32, w: u32, h: u32, result: ?*u32) Status {
        const out = result orelse return .invalid_argument;
        out.* = 0;
        const src = self.pin(id) orelse return .invalid_handle;
        defer self.drop(src);
        var width = w;
        var height = h;
        var scale = src.scale;
        switch (op) {
            1 => if (x != 0 or y != 0) return .invalid_argument,
            2 => if (x >= src.width or y >= src.height or w > src.width - x or h > src.height - y) return .invalid_argument,
            3 => {
                if (x != 0 or y != 0 or h != 0 or !validScale(w)) return .invalid_argument;
                scale = w;
                width = @max(1, (src.width * scale + src.scale / 2) / src.scale);
                height = @max(1, (src.height * scale + src.scale / 2) / src.scale);
            },
            else => return .invalid_argument,
        }
        if (byteCount(width, height) == null) return .invalid_argument;
        const dst = self.allocate(width, height, scale) orelse return .failed;
        if (op == 2 or (width == src.width and height == src.height)) {
            const stride = width * 4;
            for (0..height) |row| {
                const offset = ((row + y) * src.width + x) * 4;
                @memcpy(dst.rgba[row * stride ..][0..stride], src.rgba[offset..][0..stride]);
            }
        } else {
            resize(self.gpa, src, dst) catch {
                self.drop(dst);
                return .failed;
            };
        }
        return self.publish(dst, out);
    }

    pub fn decode(self: *Store, src: ?[*]const u8, len: u32, edge: u32, scale: u32, result: ?*u32, native: ?Decode) Status {
        const out = result orelse return .invalid_argument;
        out.* = 0;
        if (src == null or len == 0 or len > max_encoded or edge > max_edge or !validScale(scale)) return .invalid_argument;
        const bytes = src.?[0..len];
        if (!validEncoded(jpeg, bytes) and !validEncoded(png, bytes)) return .invalid_argument;
        const call = native orelse return .unavailable;
        var capture: Decoder = .{ .store = self, .scale = scale, .edge = if (edge == 0) max_edge else edge };
        const status = nativeStatus(call(bytes.ptr, len, edge, &capture, Decoder.emit));
        if (status != .ok or capture.invalid or capture.image == null) {
            if (capture.image) |image| self.drop(image);
            return if (status == .ok) .failed else status;
        }
        return self.publish(capture.image.?, out);
    }

    pub fn copy(self: *Store, id: u32, format: u32, quality: u32, dst: ?[*]u8, capacity: u32, result: ?*u32, native: ?Encode) Status {
        const used = result orelse return .invalid_argument;
        used.* = 0;
        if ((dst == null) != (capacity == 0)) return .invalid_argument;
        var output: Buffer = .{ .dst = dst, .capacity = capacity };
        const status = self.copyTo(id, format, quality, &output, Buffer.receive, native);
        if (status != .ok) return status;
        used.* = output.size;
        return if (capacity < used.*) .buffer_too_small else .ok;
    }

    // Pin across the synchronous callback. Even a nested release of the
    // public ID cannot invalidate these pixels or a codec's borrowed bytes.
    pub fn copyTo(self: *Store, id: u32, format: u32, quality: u32, context: ?*anyopaque, sink: ?Sink, native: ?Encode) Status {
        const ctx = context orelse return .invalid_argument;
        const send = sink orelse return .invalid_argument;
        const image = self.pin(id) orelse return .invalid_handle;
        defer self.drop(image);
        if (format == 1) {
            if (quality != 0) return .invalid_argument;
            return nativeStatus(send(ctx, image.rgba.ptr, @intCast(image.rgba.len)));
        }
        if ((format != png or quality != 0) and (format != jpeg or quality == 0 or quality > 100)) return .invalid_argument;
        var writer: Encoder = .{ .image = image, .format = format, .context = ctx, .sink = send };
        return writer.run(self, quality, native);
    }

    pub fn writeClipboard(self: *Store, id: u32, native: ?Encode, comptime lookup: anytype) Status {
        var output: Owned = .{ .gpa = self.gpa };
        defer self.gpa.free(output.bytes);
        const status = self.copyTo(id, png, 0, &output, Owned.receive, native);
        if (status != .ok) return status;
        return clipboard.write(null, null, output.bytes.ptr, @intCast(output.bytes.len), null, 0, lookup);
    }
};

const Buffer = struct {
    dst: ?[*]u8,
    capacity: u32,
    size: u32 = 0,

    fn receive(ctx: *anyopaque, data: [*]const u8, len: u32) callconv(.c) u32 {
        const self: *Buffer = @ptrCast(@alignCast(ctx));
        self.size = len;
        if (self.capacity >= len) @memcpy(self.dst.?[0..len], data[0..len]);
        return 0;
    }
};

const Owned = struct {
    gpa: A,
    bytes: []u8 = &.{},

    fn receive(ctx: *anyopaque, data: [*]const u8, len: u32) callconv(.c) u32 {
        const self: *Owned = @ptrCast(@alignCast(ctx));
        self.bytes = self.gpa.dupe(u8, data[0..len]) catch return @backingInt(Status.failed);
        return 0;
    }
};

const Decoder = struct {
    store: *Store,
    edge: u32,
    scale: u32,
    image: ?*Image = null,
    invalid: bool = false,

    fn emit(ctx: *anyopaque, data: ?[*]const u8, len: u32, w: u32, h: u32) callconv(.c) u32 {
        const self: *Decoder = @ptrCast(@alignCast(ctx));
        const duplicate = self.invalid or self.image != null;
        self.invalid = true;
        if (duplicate or data == null or byteCount(w, h) != len or w > self.edge or h > self.edge)
            return @backingInt(Status.failed);
        const image = self.store.allocate(w, h, self.scale) orelse return @backingInt(Status.failed);
        @memcpy(image.rgba, data.?[0..len]);
        self.image = image;
        self.invalid = false;
        return 0;
    }
};

const Encoder = struct {
    image: *const Image,
    format: u32,
    context: *anyopaque,
    sink: Sink,
    result: ?Status = null,

    fn emit(ctx: *anyopaque, data: ?[*]const u8, len: u32, w: u32, h: u32) callconv(.c) u32 {
        const self: *Encoder = @ptrCast(@alignCast(ctx));
        const duplicate = self.result != null;
        self.result = .failed;
        if (duplicate or data == null or len == 0 or len > max_encoded or w != self.image.width or h != self.image.height)
            return @backingInt(Status.failed);
        if (!validEncoded(self.format, data.?[0..len])) return @backingInt(Status.failed);
        self.result = nativeStatus(self.sink(self.context, data.?, len));
        return @backingInt(self.result.?);
    }

    fn run(self: *Encoder, store: *Store, quality: u32, native: ?Encode) Status {
        const call = native orelse return .unavailable;
        const src = self.image.rgba;
        var matte: ?[]u8 = null;
        defer if (matte) |data| {
            store.gpa.free(data);
            store.unreserve(src.len);
        };
        if (self.format == jpeg) {
            if (!store.reserve(src.len)) return .failed;
            const flattened = store.gpa.alloc(u8, src.len) catch {
                store.unreserve(src.len);
                return .failed;
            };
            matte = flattened;
            for (0..src.len / 4) |i| {
                const offset = i * 4;
                const alpha: u32 = src[offset + 3];
                for (0..3) |channel| {
                    const c: u32 = src[offset + channel];
                    flattened[offset + channel] = @intCast((c * alpha + 255 * (255 - alpha) + 127) / 255);
                }
                flattened[offset + 3] = 255;
            }
        }
        const status = nativeStatus(call((matte orelse src).ptr, self.image.width, self.image.height, self.format, quality, self, emit));
        if (status != .ok) return status;
        return self.result orelse .failed;
    }
};

// Pixel-center bilinear interpolation in premultiplied space prevents color
// bleeding from transparent pixels. Integer weights sum to 256 on each axis.
const Sample = struct {
    lo: usize,
    hi: usize,
    fraction: u32,

    fn at(pos: usize, source: u32, target: u32) Sample {
        const center = ((2 * pos + 1) * source) -| target;
        const divisor = 2 * target;
        const lo = center / divisor;
        return .{ .lo = lo, .hi = @min(lo + 1, source - 1), .fraction = @intCast((center % divisor * 256 + target) / divisor) };
    }
};

fn resize(a: A, src: *const Image, dst: *Image) !void {
    const columns = try a.alloc(Sample, dst.width);
    defer a.free(columns);
    for (columns, 0..) |*sample, x| sample.* = Sample.at(x, src.width, dst.width);
    for (0..dst.height) |row| {
        const y = Sample.at(row, src.height, dst.height);
        const top = y.lo * src.width;
        const bottom = y.hi * src.width;
        for (columns, 0..) |x, col| {
            const indices = [_]usize{ top + x.lo, top + x.hi, bottom + x.lo, bottom + x.hi };
            const weights = [_]u32{
                (256 - x.fraction) * (256 - y.fraction), x.fraction * (256 - y.fraction),
                (256 - x.fraction) * y.fraction,         x.fraction * y.fraction,
            };
            var alpha: u32 = 0;
            var rgb = [_]u32{ 0, 0, 0 };
            for (indices, weights) |index, weight| {
                const p = src.rgba[index * 4 ..][0..4];
                const coverage = weight * p[3];
                alpha += coverage;
                inline for (0..3) |channel| rgb[channel] += coverage * p[channel];
            }
            const pixel = dst.rgba[(row * dst.width + col) * 4 ..][0..4];
            pixel[3] = @intCast((alpha + 32768) / 65536);
            inline for (0..3) |channel| pixel[channel] = if (pixel[3] == 0) 0 else @intCast((rgb[channel] + alpha / 2) / alpha);
        }
    }
}

fn testIo() std.Io {
    return std.testing.io;
}

test "image handle copies input and a retained reference outlives its public handle" {
    const t = std.testing;
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    var input = [_]u8{ 7, 8, 9, 10 };
    var id: u32 = 99;
    try t.expectEqual(Status.invalid_argument, store.create(null, 4, 1, 1, 1000, &id));
    try t.expectEqual(0, id);
    try t.expectEqual(Status.invalid_argument, store.create(&input, 3, 1, 1, 1000, &id));
    try t.expectEqual(Status.invalid_argument, store.create(&input, 4, 1, 1, 16001, &id));
    try t.expectEqual(Status.invalid_argument, store.create(&input, 4, 0xffffffff, 1, 1, &id));
    try t.expectEqual(Status.invalid_argument, store.create(&input, 4, 8192, 8192, 1, &id));
    try t.expectEqual(Status.ok, store.create(&input, 4, 1, 1, 2000, &id));
    @memset(&input, 0);
    var used: u32 = 99;
    try t.expectEqual(Status.buffer_too_small, store.copy(id, 1, 0, null, 0, &used, null));
    try t.expectEqual(4, used);
    try t.expectEqual(Status.buffer_too_small, store.copy(id, 1, 0, &input, 3, &used, null));
    try t.expectEqual(0, input[0]);
    try t.expectEqual(Status.ok, store.copy(id, 1, 0, &input, 4, &used, null));
    try t.expectEqualSlices(u8, &.{ 7, 8, 9, 10 }, &input);
    const pinned = store.pin(id).?;
    try t.expectEqual(Status.ok, store.release(id));
    try t.expectEqual(Status.invalid_handle, store.release(id));
    try t.expectEqual(Status.invalid_handle, store.copy(id, 1, 0, &input, 4, &used, null));
    try t.expectEqual(0, used);
    try t.expectEqualSlices(u8, &input, pinned.rgba);
    try t.expectEqual(4, store.live);
    store.drop(pinned);
    try t.expectEqual(0, store.live);
}

test "image registry enforces aggregate budget, limits handles and never revives stale IDs" {
    const t = std.testing;
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    var ids: [256]u32 = undefined;
    const rgba = [_]u8{ 1, 2, 3, 4 };
    for (&ids) |*id| try t.expectEqual(Status.ok, store.create(&rgba, 4, 1, 1, 1000, id));
    var next: u32 = 99;
    try t.expectEqual(Status.failed, store.create(&rgba, 4, 1, 1, 1000, &next));
    try t.expectEqual(0, next);
    for (ids) |id| try t.expectEqual(Status.ok, store.release(id));
    try t.expect(store.reserve(max_live));
    try t.expectEqual(Status.failed, store.create(&rgba, 4, 1, 1, 1000, &next));
    store.unreserve(max_live);
    store.next = std.math.maxInt(u32);
    try t.expectEqual(Status.ok, store.create(&rgba, 4, 1, 1, 1000, &next));
    try t.expectEqual(Status.ok, store.release(next));
    try t.expectEqual(Status.failed, store.create(&rgba, 4, 1, 1, 1000, &next));
    try t.expectEqual(0, store.live);
}

test "image transforms check ranges, preserve scale and interpolate with alpha" {
    const t = std.testing;
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    const pixels = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   0,
        0,   0, 255, 255, 255, 255, 255, 255,
    };
    var id: u32 = 0;
    try t.expectEqual(Status.ok, store.create(&pixels, pixels.len, 2, 2, 1000, &id));
    defer _ = store.release(id);
    var out: u32 = 0;
    try t.expectEqual(Status.invalid_argument, store.transform(id, 2, 1, 0, 0xffffffff, 1, &out));
    try t.expectEqual(Status.invalid_argument, store.transform(id, 2, 0xffffffff, 0, 1, 1, &out));
    try t.expectEqual(Status.invalid_argument, store.transform(id, 1, 1, 0, 2, 1, &out));
    try t.expectEqual(Status.invalid_argument, store.transform(id, 1, 0, 0, 8192, 8192, &out));
    try t.expectEqual(Status.invalid_argument, store.transform(id, 3, 0, 0, 0, 0, &out));
    try t.expectEqual(Status.ok, store.transform(id, 2, 1, 0, 1, 2, &out));
    var bytes: [8]u8 = undefined;
    var used: u32 = 0;
    try t.expectEqual(Status.ok, store.copy(out, 1, 0, &bytes, bytes.len, &used, null));
    try t.expectEqualSlices(u8, &.{ 0, 255, 0, 0, 255, 255, 255, 255 }, &bytes);
    try t.expectEqual(Status.ok, store.release(out));
    try t.expectEqual(Status.ok, store.transform(id, 1, 0, 0, 1, 2, &out));
    try t.expectEqual(Status.ok, store.copy(out, 1, 0, &bytes, bytes.len, &used, null));
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 128, 128, 128, 255, 255 }, &bytes);
    try t.expectEqual(Status.ok, store.release(out));
    try t.expectEqual(Status.ok, store.transform(id, 3, 0, 0, 1500, 0, &out));
    var info: [3]u32 = undefined;
    try t.expectEqual(Status.ok, store.info(out, &info));
    try t.expectEqualSlices(u32, &.{ 3, 3, 1500 }, &info);
    try t.expectEqual(Status.ok, store.release(out));
}

const Fake = struct {
    const image = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0bIDAT\x78\x9c\x63\x60\x00\x02\x00\x00\x05\x00\x01\x7a\x5e\xab\x3f\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const markers = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
    const pixel = [_]u8{ 255, 0, 0, 128 };

    fn decode(_: [*]const u8, _: u32, edge: u32, ctx: *anyopaque, emit: Emit) callconv(.c) u32 {
        if (edge == 1) return emit(ctx, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, 8, 2, 1);
        if (edge == 2) return emit(ctx, &pixel, 3, 1, 1);
        if (edge == 3) return 0;
        if (edge == 4) _ = emit(ctx, &pixel, 4, 1, 1);
        return emit(ctx, &pixel, 4, 1, 1);
    }

    fn encode(rgba: [*]const u8, w: u32, h: u32, format: u32, quality: u32, ctx: *anyopaque, emit: Emit) callconv(.c) u32 {
        if (format == jpeg) {
            if (quality != 80 or !std.mem.eql(u8, rgba[0..4], &.{ 255, 127, 127, 255 })) return 4;
            return emit(ctx, markers, markers.len, w, h);
        }
        if (quality != 0 or !std.mem.eql(u8, rgba[0..4], &pixel)) return 4;
        return emit(ctx, image, image.len, w, h);
    }

    fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
        if (comptime std.mem.eql(u8, name, "electrobunNativeWriteClipboard")) return write;
        return null;
    }

    fn write(text: ?[*:0]const u8, html: ?[*:0]const u8, data: ?[*]const u8, n: u32, files: ?@import("file_drag.zig").PathList, count: u32) callconv(.c) u32 {
        if (text != null or html != null or files != null or count != 0) return 4;
        return if (std.mem.eql(u8, data.?[0..n], image)) 0 else 4;
    }
};

test "image codecs reject truncation, over-budget metadata and broken thumbnail callbacks" {
    const t = std.testing;
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    var id: u32 = 0;
    try t.expect(validJpeg(Fake.markers));
    for (0..Fake.markers.len) |i| try t.expect(!validJpeg(Fake.markers[0..i]));
    var huge = Fake.markers.*;
    huge[7] = 0xff;
    try t.expect(!validJpeg(&huge));
    try t.expectEqual(Status.invalid_argument, store.decode(Fake.image, max_encoded + 1, 0, 1000, &id, Fake.decode));
    try t.expectEqual(Status.invalid_argument, store.decode(Fake.image, Fake.image.len - 1, 0, 1000, &id, Fake.decode));
    try t.expectEqual(Status.unavailable, store.decode(Fake.image, Fake.image.len, 0, 1000, &id, null));
    for (1..5) |edge| {
        try t.expectEqual(Status.failed, store.decode(Fake.image, Fake.image.len, @intCast(edge), 1000, &id, Fake.decode));
        try t.expectEqual(0, id);
        try t.expectEqual(0, store.live);
    }
}

test "image conversion handles probes, JPEG matte, clipboard publishing and unavailable codecs" {
    const t = std.testing;
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    var id: u32 = 0;
    try t.expectEqual(Status.ok, store.decode(Fake.image, Fake.image.len, 0, 2000, &id, Fake.decode));
    defer _ = store.release(id);
    var used: u32 = 0;
    try t.expectEqual(Status.invalid_argument, store.copy(id, jpeg, 0, null, 0, &used, Fake.encode));
    try t.expectEqual(Status.invalid_argument, store.copy(id, png, 1, null, 0, &used, Fake.encode));
    try t.expectEqual(Status.unavailable, store.copy(id, png, 0, null, 0, &used, null));
    try t.expectEqual(Status.buffer_too_small, store.copy(id, jpeg, 80, null, 0, &used, Fake.encode));
    try t.expectEqual(Fake.markers.len, used);
    var dst: [Fake.image.len]u8 = undefined;
    try t.expectEqual(Status.ok, store.copy(id, png, 0, &dst, dst.len, &used, Fake.encode));
    try t.expectEqualSlices(u8, Fake.image, &dst);
    try t.expectEqual(Status.ok, store.writeClipboard(id, Fake.encode, Fake.lookup));
    try t.expectEqual(4, store.live);
}

test "one image encode delivers one borrowed span and a sink can release its own ID" {
    const t = std.testing;
    const Observer = struct {
        store: *Store,
        id: u32,
        calls: u32 = 0,
        mode: enum { normal, decline, retire } = .normal,
        var encodes: u32 = 0;
        var duplicate = false;

        fn encode(data: [*]const u8, w: u32, h: u32, format: u32, quality: u32, ctx: *anyopaque, emit: Emit) callconv(.c) u32 {
            encodes += 1;
            const status = Fake.encode(data, w, h, format, quality, ctx, emit);
            if (duplicate) _ = Fake.encode(data, w, h, format, quality, ctx, emit);
            return status;
        }
        fn receive(raw: *anyopaque, data: [*]const u8, length: u32) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.mode == .decline) return @backingInt(Status.denied);
            var fields: [3]u32 = undefined;
            if (self.store.info(self.id, &fields) != .ok or fields[0] != 1) return 4;
            if (self.mode == .retire) {
                if (self.store.release(self.id) != .ok or self.store.live == 0) return 4;
            }
            const bytes = data[0..length];
            if (!std.mem.eql(u8, bytes, Fake.image) and !std.mem.eql(u8, bytes, Fake.markers) and
                !std.mem.eql(u8, bytes, &Fake.pixel)) return 4;
            return 0;
        }
    };
    var store: Store = .{ .gpa = t.allocator, .io = testIo };
    for ([_]u32{ png, jpeg, 1 }) |format| {
        const quality: u32 = if (format == jpeg) 80 else 0;
        var id: u32 = 0;
        try t.expectEqual(Status.ok, store.create(&Fake.pixel, 4, 1, 1, 1000, &id));
        var obs: Observer = .{ .store = &store, .id = id };
        try t.expectEqual(Status.invalid_argument, store.copyTo(id, format, quality, null, Observer.receive, Observer.encode));
        try t.expectEqual(Status.invalid_argument, store.copyTo(id, format, quality, &obs, null, Observer.encode));
        try t.expectEqual(Status.invalid_argument, store.copyTo(id, format, 101, &obs, Observer.receive, Observer.encode));
        if (format != 1) try t.expectEqual(Status.unavailable, store.copyTo(id, format, quality, &obs, Observer.receive, null));
        try t.expectEqual(0, obs.calls);
        if (format != 1) {
            Observer.encodes = 0;
            var used: u32 = 0;
            var bytes: [Fake.image.len]u8 = undefined;
            try t.expectEqual(Status.buffer_too_small, store.copy(id, format, quality, null, 0, &used, Observer.encode));
            try t.expectEqual(Status.ok, store.copy(id, format, quality, &bytes, used, &used, Observer.encode));
            try t.expectEqual(2, Observer.encodes);
            Observer.duplicate = true;
            try t.expectEqual(Status.failed, store.copyTo(id, format, quality, &obs, Observer.receive, Observer.encode));
            Observer.duplicate = false;
            try t.expectEqual(1, obs.calls);
        }
        obs.mode = .decline;
        try t.expectEqual(Status.denied, store.copyTo(id, format, quality, &obs, Observer.receive, Observer.encode));
        obs.calls = 0;
        obs.mode = .retire;
        Observer.encodes = 0;
        try t.expectEqual(Status.ok, store.copyTo(id, format, quality, &obs, Observer.receive, Observer.encode));
        try t.expectEqual(@as(u32, @intFromBool(format != 1)), Observer.encodes);
        try t.expectEqual(0, store.live);
        try t.expectEqual(Status.invalid_handle, store.copyTo(id, format, quality, &obs, Observer.receive, Observer.encode));
        try t.expectEqual(1, obs.calls);
    }
}
