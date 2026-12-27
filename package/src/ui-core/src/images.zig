//! Image store shared by layout (natural sizes), painting and both
//! renderers. Decoding and SVG rasterization use the platform (ImageIO /
//! CoreGraphics on macOS) so they add no code size.
const std = @import("std");
const builtin = @import("builtin");
const dom = @import("dom.zig");
const geom = @import("geom.zig");
const svg = @import("svg.zig");

const Allocator = std.mem.Allocator;
const platform = if (builtin.os.tag == .macos) @import("platform/image_mac.zig") else struct {
    pub fn decode(gpa: Allocator, data: []const u8) ?Decoded {
        _ = gpa;
        _ = data;
        return null;
    }
    pub fn rasterizeSvg(gpa: Allocator, pic: *const svg.Picture, w: u32, h: u32) ?[]u8 {
        _ = gpa;
        _ = pic;
        _ = w;
        _ = h;
        return null;
    }
};

pub const Decoded = @import("image/common.zig").Decoded;

const image_portable = @import("platform/image_portable.zig");
pub const webp = @import("image/webp.zig");

/// Decode encoded image bytes: ImageIO on macOS (unless
/// ELECTROBUN_UI_PORTABLE_IMAGES=1), the pure-Zig decoders elsewhere.
/// WebP always uses the operating system or system libwebp.
pub fn decodeBytes(gpa: Allocator, data: []const u8) ?Decoded {
    if (webp.isWebP(data)) return (webp.inspect(data) catch return null).decode(gpa) catch null;
    if (builtin.os.tag == .macos and !usePortableDecoders()) return platform.decode(gpa, data);
    return image_portable.decode(gpa, data);
}

fn usePortableDecoders() bool {
    const v = std.c.getenv("ELECTROBUN_UI_PORTABLE_IMAGES") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "1");
}

/// Rasterize an SVG picture to premultiplied RGBA8: the pure-Zig rasterizer
/// everywhere, CoreGraphics on macOS unless ELECTROBUN_UI_PORTABLE_SVG=1
/// (a runtime switch so source-level consumers need no build options).
pub fn rasterizeSvg(gpa: Allocator, pic: *const svg.Picture, w: u32, h: u32) ?[]u8 {
    if (builtin.os.tag == .macos and !usePortableSvg()) return @import("platform/image_mac.zig").rasterizeSvg(gpa, pic, w, h);
    return @import("platform/svg_portable.zig").rasterizeSvg(gpa, pic, w, h);
}

fn usePortableSvg() bool {
    const v = std.c.getenv("ELECTROBUN_UI_PORTABLE_SVG") orelse return false;
    return v[0] == '1';
}

pub const Image = struct {
    w: u32,
    h: u32,
    /// premultiplied RGBA
    px: []u8,
    /// bumps when pixels change (renderers re-upload)
    version: u32 = 1,
    /// natural size in CSS px (SVG renders at device scale)
    css_w: f32,
    css_h: f32,
    last_used: u64 = 0,
    /// Half-resolution image, created only for minified draws.
    half: u32 = 0,
};

pub const Store = struct {
    gpa: Allocator,
    images: std.ArrayList(?Image) = .empty,
    by_url: std.StringHashMapUnmanaged(u32) = .empty,
    failed: std.StringHashMapUnmanaged(void) = .empty,
    by_svg: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// directory relative URLs resolve against
    base_dir: []const u8 = "",
    io: ?std.Io = null,
    frame: u64 = 0,
    owner: ?*dom.Document = null,
    /// Non-DOM consumers may cache a registered slot's intrinsic dimensions.
    slot_listener: ?struct { ctx: *anyopaque, change: *const fn (*anyopaque, []const u8, bool) void } = null,
    generation: u32 = 1,
    mip_bytes: usize = 0,
    // Keep optional prefiltering bounded even for large static galleries.
    const mip_budget = 16 * 1024 * 1024;

    pub fn init(gpa: Allocator) Store {
        var s = Store{ .gpa = gpa };
        s.images.append(gpa, null) catch {};
        return s;
    }

    pub fn deinit(s: *Store) void {
        for (s.images.items) |maybe| if (maybe) |img| s.gpa.free(img.px);
        s.images.deinit(s.gpa);
        var it = s.by_url.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.by_url.deinit(s.gpa);
        var fit = s.failed.keyIterator();
        while (fit.next()) |k| s.gpa.free(k.*);
        s.failed.deinit(s.gpa);
        s.by_svg.deinit(s.gpa);
        if (s.base_dir.len > 0) s.gpa.free(s.base_dir);
    }

    pub fn setBaseDir(s: *Store, dir: []const u8) !void {
        if (s.base_dir.len > 0) s.gpa.free(s.base_dir);
        s.base_dir = try s.gpa.dupe(u8, dir);
    }

    pub fn get(s: *const Store, id: u32) ?*const Image {
        if (id == 0 or id >= s.images.items.len) return null;
        if (s.images.items[id]) |*img| return img;
        return null;
    }

    fn add(s: *Store, img: Image) !u32 {
        try s.images.append(s.gpa, img);
        return @intCast(s.images.items.len - 1);
    }

    fn addReusable(s: *Store, img: Image) !u32 {
        if (s.images.items.len == 0) try s.images.append(s.gpa, null);
        for (s.images.items[1..], 1..) |entry, i| {
            if (entry == null) {
                s.images.items[i] = img;
                return @intCast(i);
            }
        }
        return s.add(img);
    }

    /// A lazily allocated box-filtered mip level shared by CPU and GPU.
    /// Clamp odd trailing rows/columns to the edge. The caller divides the
    /// source rectangle by two, including any fractional crop at that edge.
    pub fn halfImage(s: *Store, id: u32) ?u32 {
        const base = s.get(id) orelse return null;
        if (base.half != 0) return base.half;
        if (base.w < 2 or base.h < 2) return null;
        const w = (base.w + 1) / 2;
        const h = (base.h + 1) / 2;
        const bytes = @as(usize, w) * h * 4;
        if (bytes > mip_budget - s.mip_bytes) return null;
        const px = s.gpa.alloc(u8, bytes) catch return null;
        const stride = @as(usize, base.w) * 4;
        for (0..h) |y| {
            const top = base.px[y * 2 * stride ..];
            const bottom = if (y * 2 + 1 < base.h) top[stride..] else top;
            for (0..w) |x| {
                const left = x * 8;
                const right = @min(left + 4, stride - 4);
                inline for (0..4) |i| {
                    const sum = @as(u16, top[left + i]) + top[right + i] + bottom[left + i] + bottom[right + i];
                    px[(y * w + x) * 4 + i] = @intCast((sum + 2) / 4);
                }
            }
        }
        s.generation +%= 1;
        const level = s.addReusable(.{
            .w = w,
            .h = h,
            .px = px,
            .version = s.generation,
            .css_w = base.css_w,
            .css_h = base.css_h,
        }) catch {
            s.gpa.free(px);
            return null;
        };
        // Appending a level may have relocated the array.
        s.images.items[id].?.half = level;
        s.mip_bytes += bytes;
        return level;
    }

    fn releaseLevels(s: *Store, img: Image) void {
        var id = img.half;
        while (id != 0) {
            const level = s.images.items[id].?;
            s.mip_bytes -= level.px.len;
            s.gpa.free(level.px);
            s.images.items[id] = null;
            id = level.half;
        }
    }

    /// Register raw premultiplied RGBA pixels (e.g. from the app).
    pub fn addPixels(s: *Store, w: u32, h: u32, px: []const u8) !u32 {
        const copy = try s.gpa.dupe(u8, px[0 .. @as(usize, w) * h * 4]);
        return s.add(.{ .w = w, .h = h, .px = copy, .css_w = @floatFromInt(w), .css_h = @floatFromInt(h) });
    }

    fn changed(s: *Store, url: []const u8) void {
        if (s.slot_listener) |listener| {
            if (std.mem.startsWith(u8, url, "slot:")) listener.change(listener.ctx, url, !s.by_url.contains(url));
        }
        const doc = s.owner orelse return;
        doc.needs_paint = true;
        for (doc.nodes.items) |maybe| {
            const node = maybe orelse continue;
            const id = node.id;
            if (node.kind != .element or !std.mem.eql(u8, doc.tagName(id), "img")) continue;
            const src = doc.getAttribute(id, "src") orelse continue;
            if (std.mem.eql(u8, src, url)) doc.markLayoutDirty(id);
        }
    }

    /// Bind a reusable <img src> key to a copy of premultiplied RGBA8 pixels.
    /// Replacing pixels preserves the ID and invalidates cached textures.
    pub fn setPixels(s: *Store, url: []const u8, w: u32, h: u32, px: []const u8) !void {
        if (url.len == 0 or w == 0 or h == 0 or px.len % 4 != 0 or @as(u64, w) * h != px.len / 4) return error.InvalidImage;
        const data = try s.gpa.dupe(u8, px);
        errdefer s.gpa.free(data);
        s.generation +%= 1;
        const img = Image{ .w = w, .h = h, .px = data, .css_w = @floatFromInt(w), .css_h = @floatFromInt(h), .version = s.generation };
        if (s.by_url.get(url)) |id| {
            const old = s.images.items[id].?;
            s.releaseLevels(old);
            s.gpa.free(old.px);
            s.images.items[id] = img;
            if (old.w == w and old.h == h) {
                if (s.owner) |doc| doc.needs_paint = true;
                return;
            }
        } else {
            const key = try s.gpa.dupe(u8, url);
            errdefer s.gpa.free(key);
            try s.by_url.ensureUnusedCapacity(s.gpa, 1);
            const id = try s.addReusable(img);
            s.by_url.putAssumeCapacity(key, id);
        }
        if (s.failed.fetchRemove(url)) |entry| s.gpa.free(entry.key);
        s.changed(url);
    }

    pub fn removePixels(s: *Store, url: []const u8) void {
        const entry = s.by_url.fetchRemove(url) orelse return;
        defer s.gpa.free(entry.key);
        const img = s.images.items[entry.value].?;
        s.releaseLevels(img);
        s.gpa.free(img.px);
        s.images.items[entry.value] = null;
        s.generation +%= 1; // Invalidate retained frames referencing the removed slot.
        s.changed(entry.key);
    }

    /// Look up or load an image by URL (data:, file paths). Null if it
    /// cannot be loaded.
    pub fn load(s: *Store, url: []const u8) ?u32 {
        if (s.by_url.get(url)) |id| return id;
        // Missing dynamic slots never resolve against a native base directory.
        if (std.mem.startsWith(u8, url, "slot:") or s.failed.contains(url)) return null;
        const decoded = s.loadUrl(url) orelse {
            const k = s.gpa.dupe(u8, url) catch return null;
            s.failed.put(s.gpa, k, {}) catch s.gpa.free(k);
            return null;
        };
        const id = s.add(.{ .w = decoded.w, .h = decoded.h, .px = decoded.px, .css_w = @floatFromInt(decoded.w), .css_h = @floatFromInt(decoded.h) }) catch return null;
        const k = s.gpa.dupe(u8, url) catch return id;
        s.by_url.put(s.gpa, k, id) catch s.gpa.free(k);
        return id;
    }

    fn loadUrl(s: *Store, url: []const u8) ?Decoded {
        if (std.mem.startsWith(u8, url, "data:")) {
            const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
            const meta = url[5..comma];
            const payload = url[comma + 1 ..];
            if (std.mem.indexOf(u8, meta, ";base64") != null) {
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(payload) catch return null;
                const buf = s.gpa.alloc(u8, n) catch return null;
                defer s.gpa.free(buf);
                dec.decode(buf, payload) catch return null;
                return decodeBytes(s.gpa, buf);
            }
            return decodeBytes(s.gpa, payload);
        }
        const io = s.io orelse return null;
        var path_buf: std.ArrayList(u8) = .empty;
        defer path_buf.deinit(s.gpa);
        var path = url;
        if (std.mem.startsWith(u8, path, "file://")) path = path[7..];
        if (!std.fs.path.isAbsolute(path) and s.base_dir.len > 0) {
            path_buf.appendSlice(s.gpa, s.base_dir) catch return null;
            path_buf.append(s.gpa, '/') catch return null;
            path_buf.appendSlice(s.gpa, path) catch return null;
            path = path_buf.items;
        }
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, s.gpa, .limited(64 << 20)) catch return null;
        defer s.gpa.free(data);
        return decodeBytes(s.gpa, data);
    }

    /// Rasterize an inline <svg> at device size; cached by content+size+color.
    pub fn svgImage(s: *Store, doc: *const dom.Document, node: dom.NodeId, w: f32, h: f32, scale: f32, color: geom.Color) ?u32 {
        const pw: u32 = @intFromFloat(@max(1, @round(w * scale)));
        const ph: u32 = @intFromFloat(@max(1, @round(h * scale)));
        if (pw > 4096 or ph > 4096) return null;
        var hasher = std.hash.Wyhash.init(0);
        hashSubtree(doc, node, &hasher);
        hasher.update(std.mem.asBytes(&pw));
        hasher.update(std.mem.asBytes(&ph));
        hasher.update(std.mem.asBytes(&color));
        const key = hasher.final();
        if (s.by_svg.get(key)) |id| return id;
        const pic = svg.fromDom(s.gpa, doc, node, color) catch return null;
        defer {
            pic.deinit();
            s.gpa.destroy(pic);
        }
        const px = rasterizeSvg(s.gpa, pic, pw, ph) orelse return null;
        const id = s.add(.{ .w = pw, .h = ph, .px = px, .css_w = w, .css_h = h }) catch return null;
        s.by_svg.put(s.gpa, key, id) catch {};
        return id;
    }
};

fn hashSubtree(doc: *const dom.Document, id: dom.NodeId, h: *std.hash.Wyhash) void {
    const n = doc.node(id);
    h.update(std.mem.asBytes(&n.tag));
    // An ancestor's theme can change a shape's paint without changing a
    // single SVG attribute. Hash the same resolved colors used to draw it.
    if (svg.computedPaint(n)) |paint| {
        const colors = [2]geom.Color{ paint.fill orelse .transparent, paint.stroke orelse .transparent };
        h.update(std.mem.asBytes(&colors));
    }
    for (n.attrs.items) |a| {
        h.update(std.mem.asBytes(&a.name));
        h.update(a.value);
    }
    var c = n.first_child;
    while (c != dom.null_id) : (c = doc.node(c).next) hashSubtree(doc, c, h);
}

test "replace and evict pixel slots without leaking keys or reusing texture versions" {
    const t = std.testing;
    var store = Store.init(t.allocator);
    defer store.deinit();
    try t.expect(store.load("preview") == null);
    try store.setPixels("preview", 1, 1, &.{ 255, 0, 0, 255 });
    const id = store.load("preview").?;
    const version = store.get(id).?.version;
    try t.expectError(error.InvalidImage, store.setPixels("preview", 0, 1, &.{}));
    try t.expectError(error.InvalidImage, store.setPixels("preview", 0xffffffff, 0xffffffff, &.{ 1, 2, 3, 4 }));
    try t.expectEqual(version, store.get(id).?.version);
    try store.setPixels("preview", 2, 1, &.{ 0, 0, 0, 255, 1, 2, 3, 4 });
    try t.expectEqual(id, store.load("preview").?);
    const second = store.get(id).?;
    try t.expect(second.version != version and second.w == 2 and second.px[7] == 4);
    const old = second.version;
    store.removePixels("preview");
    try t.expect(store.get(id) == null);
    try store.setPixels("next", 1, 1, &.{ 0, 0, 0, 0 });
    try t.expectEqual(id, store.load("next").?);
    try t.expect(store.get(id).?.version != old);
    store.removePixels("next");
    store.removePixels("next");
}

test "minified levels clamp odd edges, stay bounded and retire with the source" {
    const t = std.testing;
    var store = Store.init(t.allocator);
    defer store.deinit();
    const pixels = [_]u8{
        80, 0, 0, 80, 0, 0, 0, 0, 0, 0,  0,  0,
        0,  0, 0, 0,  0, 0, 0, 0, 0, 0,  0,  0,
        0,  0, 0, 0,  0, 0, 0, 0, 0, 40, 60, 100,
    };
    var version: u32 = 0;
    for (0..12) |i| {
        try store.setPixels("slot:a", 3, 3, &pixels);
        try t.expectEqual(0, store.mip_bytes);
        const base = store.load("slot:a").?;
        store.mip_bytes = Store.mip_budget;
        try t.expectEqual(null, store.halfImage(base));
        store.mip_bytes = 0;
        const id = store.halfImage(base).?;
        const last = store.halfImage(id).?;
        try t.expectEqual(20, store.mip_bytes);
        try t.expectEqual(4, store.images.items.len);
        try t.expectEqual(id, store.halfImage(base).?);
        try t.expectEqual(last, store.halfImage(id).?);
        const image = store.get(id).?;
        try t.expect(image.version != version);
        version = image.version;
        try t.expectEqualSlices(u8, &.{ 20, 0, 0, 20 }, image.px[0..4]);
        try t.expectEqualSlices(u8, &.{ 0, 40, 60, 100 }, image.px[12..16]);
        try t.expectEqualSlices(u8, &.{ 5, 10, 15, 30 }, store.get(last).?.px);
        if (i % 2 == 1) {
            store.removePixels("slot:a");
            try t.expectEqual(0, store.mip_bytes);
            try t.expectEqual(null, store.get(id));
            try t.expectEqual(null, store.get(last));
        }
    }
}
