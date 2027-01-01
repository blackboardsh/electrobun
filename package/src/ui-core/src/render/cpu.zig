//! Software renderer for display lists. Used for headless rendering, tests
//! (pixel comparisons against the GPU path) and as a no-GPU fallback. Shapes
//! are evaluated per pixel with the same signed-distance formulas as the GPU
//! shaders so both backends agree.
const std = @import("std");
const geom = @import("../geom.zig");
const paint = @import("../paint.zig");
const font = @import("../text/font.zig");
const platform_glyph = @import("../text/platform_glyph.zig");
const style_mod = @import("../style.zig");
const props = @import("../css/properties.zig");
const sdf = @import("sdf.zig");
const images = @import("../images.zig");
const backdrop = @import("backdrop.zig");

const Allocator = std.mem.Allocator;
const Rect = geom.Rect;
const Color = geom.Color;
const Corners = geom.Corners;
const Transform = geom.Transform;

/// Premultiplied RGBA8 image.
pub const Image = struct {
    w: u32,
    h: u32,
    px: []u8,

    // Only temporary render targets have a device-space origin or a row
    // stride different from their width. Public image coordinates stay local.
    x0: u32 = 0,
    y0: u32 = 0,
    stride: u32 = 0,

    inline fn pitch(img: *const Image) usize {
        return if (img.stride == 0) img.w else img.stride;
    }

    inline fn index(img: *const Image, x: i32, y: i32) usize {
        return (@as(usize, @intCast(y)) - img.y0) * img.pitch() + (@as(usize, @intCast(x)) - img.x0);
    }

    fn bounds(img: *const Image) Rect {
        return .{ .x = @floatFromInt(img.x0), .y = @floatFromInt(img.y0), .w = @floatFromInt(img.w), .h = @floatFromInt(img.h) };
    }

    pub fn init(gpa: Allocator, w: u32, h: u32) !Image {
        const img = try initUninitialized(gpa, w, h);
        @memset(img.px, 0);
        return img;
    }

    /// Caller must paint every pixel before exposing this framebuffer.
    pub fn initUninitialized(gpa: Allocator, w: u32, h: u32) !Image {
        const pixels = std.math.mul(usize, w, h) catch return error.OutOfMemory;
        const bytes = std.math.mul(usize, pixels, 4) catch return error.OutOfMemory;
        return .{ .w = w, .h = h, .px = try gpa.alloc(u8, bytes) };
    }
    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.px);
    }
    pub fn get(img: *const Image, x: u32, y: u32) [4]u8 {
        const i = (@as(usize, y) * img.pitch() + x) * 4;
        return img.px[i..][0..4].*;
    }
};

const CachedGlyph = struct {
    w: u32,
    h: u32,
    left: i32,
    top: i32,
    channels: u8,
    px: []u8,
};

const Clip = struct {
    rect: Rect,
    radii: Corners,
    inv: Transform,
    /// device-space bounding box
    bounds: Rect,
    /// Device pixels fully inside this clip and all of its ancestors.
    interior: Rect,
    // Conservative glyph ink bounds for all axis-aligned ancestor clips.
    glyph_bounds: ?Rect = null,
};

const Layer = struct {
    img: Image,
    opacity: f32,
    filters: []const style_mod.Filter,
    area: Ctx.Span = .{},
};

pub const Renderer = struct {
    gpa: Allocator,
    fonts: font.Backend,
    glyphs: std.AutoHashMapUnmanaged(font.RasterKey, CachedGlyph) = .empty,
    glyph_bytes: usize = 0,
    // Long code rows frequently reuse the same glyphs in both the
    // damage and raster passes. Keep a few exact hits without hashing
    // again. The main glyph map owns the pixels, including across rehash.
    recent: [128]?Hit = @splat(null),
    shadow_corners: Ctx.ShadowCorners = .{},
    store: ?*const images.Store = null,

    const Hit = struct { key: font.RasterKey, glyph: CachedGlyph };
    const glyph_budget = 8 * 1024 * 1024;
    const glyph_limit = 8192;

    pub fn init(gpa: Allocator, fonts: font.Backend) Renderer {
        return .{ .gpa = gpa, .fonts = fonts };
    }

    fn clearGlyphs(r: *Renderer) void {
        @memset(&r.recent, null);
        var it = r.glyphs.valueIterator();
        while (it.next()) |g| r.gpa.free(g.px);
        r.glyphs.clearRetainingCapacity();
        r.glyph_bytes = 0;
    }

    pub fn deinit(r: *Renderer) void {
        r.clearGlyphs();
        r.glyphs.deinit(r.gpa);
        r.shadow_corners.mask.deinit(r.gpa);
    }

    pub fn glyphBounds(r: *Renderer, t: Transform, run: anytype) ?Rect {
        // A full repaint is cheaper than rasterizing thousands of offscreen
        // glyphs solely to discover the damage bounds of a changed long line.
        if (run.glyphs.len > 2048) return null;
        const sc = @sqrt(@abs(t.a * t.d - t.b * t.c));
        const ox: f32 = if (run.shadow) |sh| sh.x else 0;
        const oy: f32 = if (run.shadow) |sh| sh.y else 0;
        var result: Rect = .{};
        for (run.glyphs) |gi| {
            const dp = t.apply(.{ .x = gi.x + ox, .y = gi.y + oy });
            const fx = @floor(dp.x);
            const g = r.glyph(gi.font, gi.id, sc, if (t.b == 0 and t.c == 0) dp.x - fx else 0) orelse continue;
            var box = Rect{ .x = fx + @as(f32, @floatFromInt(g.left)), .y = @round(dp.y) - @as(f32, @floatFromInt(g.top)), .w = @floatFromInt(g.w), .h = @floatFromInt(g.h) };
            if (run.italic) {
                const first = @divTrunc(g.top, 5);
                const last = @divTrunc(g.top - @as(i32, @intCast(g.h)), 5);
                box.x += @floatFromInt(last);
                box.w += @floatFromInt(first - last);
            }
            result = result.unite(box);
        }
        return result;
    }

    fn glyph(r: *Renderer, fid: font.FontId, id: u32, scale: f32, subpx: f32) ?CachedGlyph {
        const key = font.RasterKey.init(fid, id, scale, subpx);
        const slot = &r.recent[(key.id *% 4 +% key.sub) % r.recent.len];
        if (slot.*) |hit| {
            if (std.meta.eql(hit.key, key)) return if (hit.glyph.w == 0) null else hit.glyph;
        }
        if (r.glyphs.get(key)) |g| {
            slot.* = .{ .key = key, .glyph = g };
            return if (g.w == 0) null else g;
        }
        if (r.glyphs.count() >= glyph_limit) r.clearGlyphs();
        const bm = r.fonts.rasterize(fid, id, scale, key.offset()) orelse {
            r.glyphs.put(r.gpa, key, .{ .w = 0, .h = 0, .left = 0, .top = 0, .channels = 1, .px = &.{} }) catch {};
            return null;
        };
        const pixels = bm.pixels[0 .. @as(usize, bm.width) * bm.height * bm.channels];
        // Oversize glyphs can be used once, up to the next rasterize call.
        if (pixels.len > glyph_budget) return .{ .w = bm.width, .h = bm.height, .left = bm.left, .top = bm.top, .channels = bm.channels, .px = pixels };
        if (r.glyph_bytes + pixels.len > glyph_budget) r.clearGlyphs();
        const px = r.gpa.dupe(u8, pixels) catch return null;
        const g = CachedGlyph{ .w = bm.width, .h = bm.height, .left = bm.left, .top = bm.top, .channels = bm.channels, .px = px };
        r.glyphs.put(r.gpa, key, g) catch {
            r.gpa.free(px);
            return null;
        };
        r.glyph_bytes += px.len;
        return g;
    }

    /// Render a display list into `target` at `scale` device pixels per CSS px.
    pub fn render(r: *Renderer, dl: *const paint.DisplayList, target: *Image, scale: f32) !void {
        try r.renderAt(dl, target, scale, 0, 0);
    }

    // Paint an unfiltered damage tile directly into the retained target.
    // Keep global pixel coordinates and leave gaps between rows alone.
    pub fn renderDamage(r: *Renderer, dl: *const paint.DisplayList, target: *Image, scale: f32, x: u32, y: u32, w: u32, h: u32) !void {
        try r.renderOver(dl, target, scale, x, y, w, h, null);
    }

    /// Restore just this damage rectangle from an already-composited
    /// background before replaying the independent foreground list.
    pub fn renderOver(r: *Renderer, dl: *const paint.DisplayList, target: *Image, scale: f32, x: u32, y: u32, w: u32, h: u32, base: ?*const Image) !void {
        if (w == 0 or h == 0) return;
        if (w > target.w -| x or h > target.h -| y) return error.InvalidDamage;
        if (base) |img| {
            if (img.w != target.w or img.h != target.h) return error.InvalidDamage;
        }
        const stride = target.pitch();
        const start = (y * stride + x) * 4;
        var tile = Image{
            .w = w,
            .h = h,
            .px = target.px[start..][0 .. ((h - 1) * stride + w) * 4],
            .stride = @intCast(stride),
            .x0 = x,
            .y0 = y,
        };
        try r.renderTile(dl, &tile, scale, x, y, base);
    }

    pub fn renderAt(r: *Renderer, dl: *const paint.DisplayList, target: *Image, scale: f32, x: u32, y: u32) !void {
        try r.renderTile(dl, target, scale, x, y, null);
    }

    fn renderTile(r: *Renderer, dl: *const paint.DisplayList, target: *Image, scale: f32, x: u32, y: u32, base: ?*const Image) !void {
        var ctx = Ctx{ .r = r, .scale = scale };
        defer ctx.deinit();
        // clear to the canvas background
        const bg: u32 = @bitCast(premul(dl.background));
        const pixels = std.mem.bytesAsSlice(u32, target.px);
        if (base) |img| {
            for (0..target.h) |row| {
                const dst = target.px[row * target.pitch() * 4 ..][0 .. target.w * 4];
                const src = img.px[((row + y) * img.pitch() + x) * 4 ..][0 .. target.w * 4];
                @memcpy(dst, src);
            }
        } else if (target.pitch() == target.w) {
            @memset(pixels, bg);
        } else {
            for (0..target.h) |row| @memset(pixels[row * target.pitch() ..][0..target.w], bg);
        }
        // Filter kernels can sample outside the normal compositing bounds.
        // Preserve all intermediate pixels in lists containing those effects.
        var simple: ?backdrop.Plan = null;
        for (dl.cmds.items) |*cmd| {
            if (cmd.* == .push_layer and (cmd.push_layer.filters.len != 0 or cmd.push_layer.backdrop.len != 0)) {
                if (x == 0 and y == 0) simple = backdrop.plan(dl.cmds.items, target.w, target.h, scale);
                ctx.crop_layers = simple != null;
                break;
            }
        }
        // Cropped layers preserve device coordinates. Translating an
        // ordinary damage tile instead changes inverse-transform rounding
        // at fractional scale, producing seams when its origin moves.
        var surface = target.*;
        if (!ctx.crop_layers) {
            surface.x0 = 0;
            surface.y0 = 0;
        }
        const dx = @as(f32, @floatFromInt(surface.x0)) - @as(f32, @floatFromInt(x));
        const dy = @as(f32, @floatFromInt(surface.y0)) - @as(f32, @floatFromInt(y));
        try ctx.layers.append(r.gpa, .{ .img = surface, .opacity = 1, .filters = &.{} });
        try ctx.transforms.append(r.gpa, Transform.scaling(scale, scale).then(Transform.translation(dx, dy)));
        if (simple) |effect| {
            for (dl.cmds.items[0..effect.start]) |cmd| try ctx.exec(cmd);
            try backdrop.blur(r.gpa, target.px, target.pitch(), effect);
            // The group has opacity 1. Paint its fill in place instead of
            // allocating and compositing a separate full-screen layer.
            for (dl.cmds.items[effect.start + 1 .. effect.end - 1]) |cmd| try ctx.exec(cmd);
            for (dl.cmds.items[effect.end..]) |cmd| try ctx.exec(cmd);
        } else {
            for (dl.cmds.items) |cmd| try ctx.exec(cmd);
        }
    }
};

fn premul(c: Color) [4]u8 {
    const a: u32 = c.a;
    return .{ @intCast((@as(u32, c.r) * a + 127) / 255), @intCast((@as(u32, c.g) * a + 127) / 255), @intCast((@as(u32, c.b) * a + 127) / 255), c.a };
}

const Ctx = struct {
    r: *Renderer,
    scale: f32,
    crop_layers: bool = true,
    layers: std.ArrayList(Layer) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    transforms: std.ArrayList(Transform) = .empty,

    fn deinit(c: *Ctx) void {
        // layer 0 is the caller's target
        if (c.layers.items.len > 0) for (c.layers.items[1..]) |*l| l.img.deinit(c.r.gpa);
        c.layers.deinit(c.r.gpa);
        c.clips.deinit(c.r.gpa);
        c.transforms.deinit(c.r.gpa);
    }

    fn top(c: *Ctx) *Image {
        return &c.layers.items[c.layers.items.len - 1].img;
    }
    fn xf(c: *Ctx) Transform {
        return c.transforms.items[c.transforms.items.len - 1];
    }

    fn exec(c: *Ctx, cmd: paint.Cmd) !void {
        switch (cmd) {
            .rect => |rc| c.fillShape(rc.rect, rc.radii, rc.color),
            .border => |b| c.drawBorder(b.rect, b.radii, b.sides),
            .shadow => |s| c.drawShadow(s),
            .gradient => |g| c.drawGradient(g.rect, g.radii, g.clip, g.gradient),
            .glyphs => |g| if (g.italic) c.drawGlyphs(g.glyphs, g.color, g.shadow, true) else c.drawGlyphs(g.glyphs, g.color, g.shadow, false),
            .image => |im| c.drawImage(im.rect, im.radii, im.image, im.src, im.opacity, im.pixelated),
            .surface => {},
            .push_clip => |pc| {
                const t = c.xf();
                const bounds = t.boundsOf(pc.rect);
                const interior = c.clipInterior(covered(t, pc.rect, pc.radii));
                const inv = t.invert();
                var glyph_bounds = if (c.clips.items.len > 0) c.clips.getLast().glyph_bounds else null;
                if (inv != null and t.b == 0 and t.c == 0 and @abs(t.a) == @abs(t.d)) {
                    // The distance test can reach one device pixel past an
                    // edge. Leave fractional and rounded edges to clipCoverage.
                    const outer = bounds.outset(1);
                    glyph_bounds = if (glyph_bounds) |g| g.intersect(outer) else outer;
                }
                try c.clips.append(c.r.gpa, .{
                    .rect = pc.rect,
                    .radii = pc.radii,
                    .inv = inv orelse Transform.identity,
                    .bounds = bounds,
                    .interior = interior,
                    .glyph_bounds = glyph_bounds,
                });
            },
            .pop_clip => _ = c.clips.pop(),
            .push_transform => |t| {
                // element transforms are in CSS px; device = css * scale
                const cur = c.xf();
                try c.transforms.append(c.r.gpa, t.then(cur));
            },
            .pop_transform => _ = c.transforms.pop(),
            .push_layer => |l| {
                if (l.backdrop.len > 0) c.applyBackdrop(l.bounds, l.radii, l.backdrop);
                const base = c.top();
                // Allocate only the pixels the compositor will read. Keep
                // device coordinates intact through transforms and nested clips.
                const bounds = if (l.filters.len != 0) base.bounds() else c.xf().boundsOf(l.bounds).outset(2);
                const area = Span.covering(base.bounds(), bounds);
                var img = if (c.crop_layers)
                    try Image.init(c.r.gpa, @intCast(area.x1 - area.x0), @intCast(area.y1 - area.y0))
                else
                    try Image.init(c.r.gpa, base.w, base.h);
                errdefer img.deinit(c.r.gpa);
                if (c.crop_layers) {
                    img.x0 = @intCast(area.x0);
                    img.y0 = @intCast(area.y0);
                }
                try c.layers.append(c.r.gpa, .{ .img = img, .opacity = l.opacity, .filters = l.filters, .area = area });
            },
            .pop_layer => {
                var layer = c.layers.pop().?;
                defer layer.img.deinit(c.r.gpa);
                c.applyFilters(&layer);
                c.composite(&layer);
            },
        }
    }

    // ------------------------------------------------------------------
    // Pixel loop
    // ------------------------------------------------------------------

    fn insideClips(c: *Ctx, b: Rect) bool {
        const cl = c.clips.getLastOrNull() orelse return true;
        return cl.interior.contains(.{ .x = b.x, .y = b.y }) and
            cl.interior.contains(.{ .x = b.right(), .y = b.bottom() });
    }

    fn deviceBounds(c: *Ctx, r: Rect, pad: f32) ?[4]i32 {
        var b = c.xf().boundsOf(r.outset(pad));
        const target = c.top().bounds();
        if (b.x >= target.right() or b.y >= target.bottom() or b.right() <= target.x or b.bottom() <= target.y) return null;
        if (!c.insideClips(b)) {
            for (c.clips.items) |cl| b = b.intersect(cl.bounds);
        }
        const span = Span.covering(target, b);
        if (span.x0 == span.x1) return null;
        return .{ span.x0, span.y0, span.x1, span.y1 };
    }

    fn clipCoverage(c: *Ctx, dx: f32, dy: f32) f32 {
        // Each interior already includes its ancestors. Only the suffix
        // beyond the last fully covering clip needs a distance calculation.
        var start = c.clips.items.len;
        while (start > 0 and !c.clips.items[start - 1].interior.contains(.{ .x = dx, .y = dy })) start -= 1;
        var cov: f32 = 1;
        for (c.clips.items[start..]) |cl| {
            const p = cl.inv.apply(.{ .x = dx, .y = dy });
            const s = scaleOf(cl.inv);
            const d = sdf.roundedRect(p.x, p.y, cl.rect, cl.radii) / s;
            cov *= std.math.clamp(0.5 - d, 0, 1);
            if (cov <= 0) return 0;
        }
        return cov;
    }

    inline fn blend(img: *Image, x: i32, y: i32, src: [4]f32, cov: f32) void {
        if (cov <= 0) return;
        const i = img.index(x, y) * 4;
        const d = img.px[i..][0..4];
        const sa = src[3] * cov;
        const inv = 1 - sa;
        inline for (0..4) |k| {
            const sv = src[k] * cov * 255;
            const dv = @as(f32, @floatFromInt(d[k]));
            d[k] = @intFromFloat(std.math.clamp(sv + dv * inv + 0.5, 0, 255));
        }
    }

    // Integer-aligned boxes have full coverage. Thin marks in code
    // overviews can reuse the packed blend even inside rounded panels.
    fn aligned(t: Transform, bounds: Rect, corners: Corners) bool {
        if (!corners.isZero() or t.b != 0 or t.c != 0 or @abs(t.a) != @abs(t.d)) return false;
        inline for (.{ bounds.x, bounds.y, bounds.right(), bounds.bottom() }) |v| if (@floor(v) != v) return false;
        return true;
    }
    fn solidBox(c: *Ctx, rect: Rect, radii: Corners, color: Color) bool {
        const t = c.xf();
        if (color.a != 255 and (rect.isEmpty() or !std.meta.eql(t, Transform.identity))) return false;
        var bounds = t.boundsOf(rect);
        if (!aligned(t, bounds, radii)) return false;
        if (!c.insideClips(bounds)) {
            if (color.a != 255) return false;
            for (c.clips.items) |cl| {
                if (!aligned(cl.inv, cl.bounds, cl.radii)) return false;
                bounds = bounds.intersect(cl.bounds);
            }
        }
        const img = c.top();
        const span = Span.covering(img.bounds(), bounds);
        var y = span.y0;
        while (y < span.y1) : (y += 1) span.fill(img, y, color);
        return true;
    }

    // Rounded corners cut into the box only where BOTH axes are near
    // an edge. Reserve the radius on the longer axis alone, keeping an
    // antialiasing margin on all sides. Even a pill has a straight core.
    fn straightCore(rect: Rect, radius: f32, margin: f32) Rect {
        const x = if (rect.w >= rect.h) radius + margin else margin;
        const y = if (rect.w >= rect.h) margin else radius + margin;
        return rect.inset(.{ .left = x, .right = x, .top = y, .bottom = y });
    }

    fn covered(t: Transform, rect: Rect, radii: Corners) Rect {
        // Check before boundsOf normalizes a negative extent (e.g. an
        // inset shadow whose spread consumes the entire opening).
        if (rect.isEmpty() or t.b != 0 or t.c != 0 or t.a == 0 or @abs(t.a) != @abs(t.d)) return .{};
        const radius = @max(radii.tl, radii.tr, radii.bl, radii.br) * @abs(t.a);
        return straightCore(t.boundsOf(rect), radius, 1);
    }

    fn clipInterior(c: *Ctx, bounds: Rect) Rect {
        if (c.clips.items.len == 0) return bounds;
        return bounds.intersect(c.clips.getLast().interior);
    }

    // A pair of packed premultiplied source channels with a rounding
    // bias. All intermediates stay within their two 16-bit lanes.
    const PackedOver = struct {
        const mask = 0x00ff00ff;
        lo: u32,
        hi: u32,
        inverse: u32,

        fn init(src: u32, a: u32) PackedOver {
            return .{
                .lo = (src & mask) * a + 0x00800080,
                .hi = ((src >> 8) & mask) * a + 0x00800080,
                .inverse = 255 - a,
            };
        }

        inline fn over(source: PackedOver, dest: u32) u32 {
            const l = source.lo + (dest & mask) * source.inverse;
            const h = source.hi + ((dest >> 8) & mask) * source.inverse;
            return (((l + ((l >> 8) & mask)) >> 8) & mask) | ((h + ((h >> 8) & mask)) & (mask << 8));
        }
    };

    const Span = struct {
        x0: i32 = 0,
        x1: i32 = 0,
        y0: i32 = 0,
        y1: i32 = 0,

        fn covering(target: Rect, b: Rect) Span {
            const x0 = @max(target.x, @floor(b.x));
            const x1 = @min(target.right(), @ceil(b.right()));
            const y0 = @max(target.y, @floor(b.y));
            const y1 = @min(target.bottom(), @ceil(b.bottom()));
            if (x1 <= x0 or y1 <= y0) return .{};
            return .{ .x0 = @intFromFloat(x0), .x1 = @intFromFloat(x1), .y0 = @intFromFloat(y0), .y1 = @intFromFloat(y1) };
        }

        fn inside(r: Rect, b: [4]i32) Span {
            const x0 = @max(@as(f32, @floatFromInt(b[0])), @ceil(r.x));
            const x1 = @min(@as(f32, @floatFromInt(b[2])), @floor(r.right()));
            const y0 = @max(@as(f32, @floatFromInt(b[1])), @ceil(r.y));
            const y1 = @min(@as(f32, @floatFromInt(b[3])), @floor(r.bottom()));
            if (x1 <= x0 or y1 <= y0) return .{};
            return .{ .x0 = @intFromFloat(x0), .x1 = @intFromFloat(x1), .y0 = @intFromFloat(y0), .y1 = @intFromFloat(y1) };
        }

        fn fill(span: Span, img: *Image, y: i32, col: Color) void {
            const first = img.index(span.x0, y);
            const pixels = std.mem.bytesAsSlice(u32, img.px)[first..][0..@intCast(span.x1 - span.x0)];
            const src: u32 = @bitCast([4]u8{ col.r, col.g, col.b, 255 });
            if (col.a == 255) {
                @memset(pixels, src);
                return;
            }
            const source = PackedOver.init(src, col.a);
            for (pixels) |*d| d.* = source.over(d.*);
        }
    };

    fn fillShape(c: *Ctx, r: Rect, radii: Corners, col: Color) void {
        if (c.solidBox(r, radii, col)) return;
        const color = premulF(col);
        const b = c.deviceBounds(r, 1) orelse return;
        const t = c.xf();
        const inv = t.invert() orelse return;
        const s = scaleOf(inv);
        const img = c.top();
        const span = Span.inside(c.clipInterior(covered(t, r, radii)), b);
        const has_clips = c.clips.items.len > 0;
        var y = b[1];
        while (y < b[3]) : (y += 1) {
            var x = b[0];
            while (x < b[2]) : (x += 1) {
                if (x == span.x0 and y >= span.y0 and y < span.y1) {
                    span.fill(img, y, col);
                    x = span.x1 - 1;
                    continue;
                }
                const dx = @as(f32, @floatFromInt(x)) + 0.5;
                const dy = @as(f32, @floatFromInt(y)) + 0.5;
                const lp = inv.apply(.{ .x = dx, .y = dy });
                const d = sdf.roundedRect(lp.x, lp.y, r, radii) / s;
                var cov = std.math.clamp(0.5 - d, 0, 1);
                if (cov <= 0) continue;
                if (has_clips) cov *= c.clipCoverage(dx, dy);
                blend(img, x, y, color, cov);
            }
        }
    }

    fn drawBorder(c: *Ctx, r: Rect, radii: Corners, sides: [4]paint.BorderSide) void {
        const b = c.deviceBounds(r, 1) orelse return;
        const t = c.xf();
        const inv = t.invert() orelse return;
        const s = scaleOf(inv);
        const img = c.top();
        const widths = geom.Edges{ .top = sides[0].width, .right = sides[1].width, .bottom = sides[2].width, .left = sides[3].width };
        const inner = r.inset(widths);
        const inner_r = sdf.innerRadii(radii, widths);
        const colors = [4][4]f32{ premulF(sides[0].color), premulF(sides[1].color), premulF(sides[2].color), premulF(sides[3].color) };
        // No coverage strictly inside the inner border. Skip that span
        // on each scanline for axis-aligned frames.
        const core = straightCore(inner, @max(inner_r.tl, inner_r.tr, inner_r.bl, inner_r.br), s);
        const skip = t.boundsOf(core);
        const fast = t.b == 0 and t.c == 0 and !core.isEmpty();
        const uniform = sides[0].color.eql(sides[1].color) and sides[1].color.eql(sides[2].color) and sides[2].color.eql(sides[3].color);
        var y = b[1];
        while (y < b[3]) : (y += 1) {
            var x = b[0];
            while (x < b[2]) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5;
                const dy = @as(f32, @floatFromInt(y)) + 0.5;
                if (fast and dy > skip.y and dy < skip.bottom() and dx > skip.x and dx < skip.right()) {
                    x = @max(x, @as(i32, @intFromFloat(@min(skip.right(), @as(f32, @floatFromInt(b[2]))))) - 1);
                    continue;
                }
                const lp = inv.apply(.{ .x = dx, .y = dy });
                const d_out = sdf.roundedRect(lp.x, lp.y, r, radii) / s;
                const d_in = sdf.roundedRect(lp.x, lp.y, inner, inner_r) / s;
                var cov = @max(0, std.math.clamp(0.5 - d_out, 0, 1) - std.math.clamp(0.5 - d_in, 0, 1));
                if (cov <= 0) continue;
                const styled = sides[0].style == .dashed or sides[0].style == .dotted or sides[1].style == .dashed or sides[1].style == .dotted or sides[2].style == .dashed or sides[2].style == .dotted or sides[3].style == .dashed or sides[3].style == .dotted;
                const side = if (uniform and !styled) 0 else sdf.borderSide(lp.x, lp.y, r, widths);
                const st = sides[side].style;
                if (st == .dashed or st == .dotted) {
                    cov *= sdf.dashMask(lp.x, lp.y, r, side, sides[side].width, st == .dotted);
                    if (cov <= 0) continue;
                }
                if (c.clips.items.len > 0) cov *= c.clipCoverage(dx, dy);
                blend(img, x, y, colors[side], cov);
            }
        }
    }

    const ShadowRaster = struct {
        box: Rect,
        radii: Corners,
        shape: Rect,
        shape_r: Corners,
        sigma: f32,
        inset: bool,
        inv: Transform,
        sc: f32,

        fn coverage(r: *const ShadowRaster, dx: f32, dy: f32) f32 {
            const lp = r.inv.apply(.{ .x = dx, .y = dy });
            const d = sdf.roundedRect(lp.x, lp.y, r.box, r.radii) / r.sc;
            if (if (r.inset) d >= 0.5 else d <= -0.5) return 0;
            const a = sdf.shadowAlpha(lp.x, lp.y, r.shape, r.shape_r, r.sigma);
            if (r.inset) return std.math.clamp(0.5 - d, 0, 1) * (1 - a);
            return a * std.math.clamp(0.5 + d, 0, 1);
        }

        /// Along a straight edge every pixel has the same coverage. Reuse
        /// the exact source-over result when the destination also matches.
        fn edge(r: *const ShadowRaster, img: *Image, color: [4]f32, x: i32, y: i32, count: i32, comptime vertical: bool) void {
            const cov = r.coverage(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
            if (cov <= 0.001) return;
            const pixels = std.mem.bytesAsSlice(u32, img.px);
            const step: usize = if (vertical) img.pitch() else 1;
            var i = img.index(x, y);
            const before = pixels[i];
            blend(img, x, y, color, cov);
            const after = pixels[i];
            var offset: i32 = 1;
            while (offset < count) : (offset += 1) {
                i += step;
                if (pixels[i] == before) {
                    pixels[i] = after;
                } else if (vertical) {
                    blend(img, x, y + offset, color, cov);
                } else {
                    blend(img, x + offset, y, color, cov);
                }
            }
        }
    };

    // One geometry-only coverage mask. Keep at most 512 KiB, independent
    // of panel area. Clip edges, colors and underlying pixels stay live.
    const ShadowCorners = struct {
        const Key = struct { raster: ShadowRaster, core: Span, outer: Span };
        key: ?Key = null,
        mask: std.ArrayList(f32) = .empty,

        fn paintCorners(cache: *ShadowCorners, gpa: Allocator, img: *Image, color: [4]f32, key: Key) bool {
            const core = key.core;
            const outer = key.outer;
            const w: u64 = @intCast((outer.x1 - outer.x0) - (core.x1 - core.x0));
            const h: u64 = @intCast((outer.y1 - outer.y0) - (core.y1 - core.y0));
            if (key.raster.sigma < 4 or w * h < 1024 or w * h > 128 * 1024) return false;
            const reuse = cache.key != null and std.meta.eql(cache.key.?, key);
            if (!reuse) {
                cache.mask.ensureTotalCapacityPrecise(gpa, @intCast(w * h)) catch return false;
                cache.mask.items.len = @intCast(w * h);
                cache.key = key;
            }
            var i: usize = 0;
            var y = outer.y0;
            while (y < outer.y1) : (y += 1) {
                if (y == core.y0) {
                    y = core.y1 - 1;
                    continue;
                }
                var x = outer.x0;
                while (x < outer.x1) : (x += 1) {
                    if (x == core.x0) {
                        x = core.x1 - 1;
                        continue;
                    }
                    if (!reuse) cache.mask.items[i] = key.raster.coverage(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                    const cov = cache.mask.items[i];
                    if (cov > 0.001) blend(img, x, y, color, cov);
                    i += 1;
                }
            }
            return true;
        }
    };

    fn drawShadow(c: *Ctx, s: anytype) void {
        if (s.color.a == 0) return;
        const sigma = s.blur / 2;
        const shape = s.box.translate(s.offset_x, s.offset_y).outset(if (s.inset) -s.spread else s.spread);
        const shape_r = if (s.inset) s.radii.shrink(s.spread) else growRadii(s.radii, s.spread);
        const extent = if (s.inset) s.box else shape.outset(sigma * 3 + 1);
        const b = c.deviceBounds(extent, 1) orelse return;
        const inv = c.xf().invert() orelse return;
        const sc = scaleOf(inv);
        const img = c.top();
        const color = premulF(s.color);
        // Outside shadows are clipped out inside the box. Inset shadows
        // have less than the 0.001 coverage cutoff four sigmas into the
        // shape, or at least half a local pixel inside a hard shadow.
        const t = c.xf();
        const inset_depth = if (s.inset) @max(0.5, 4 * sigma) else 0;
        const skip = if (s.inset)
            covered(t, shape, shape_r).inset(.all(inset_depth * @abs(t.a)))
        else
            covered(t, s.box, s.radii);
        const span = Span.inside(skip, b);
        const raster = ShadowRaster{ .box = s.box, .radii = s.radii, .shape = shape, .shape_r = shape_r, .sigma = sigma, .inset = s.inset, .inv = inv, .sc = sc };
        var outer: Span = .{};
        var core: Span = .{};
        var corners_done = false;
        const radius = s.radii.tl;
        if (!shape.isEmpty() and t.b == 0 and t.c == 0 and @abs(t.a) == @abs(t.d) and
            radius == s.radii.tr and radius == s.radii.bl and radius == s.radii.br)
        {
            // Leave enough space around each corner that both the original
            // and translated shapes have the same nearest straight edge at
            // every visible sample. Never extend a run across a partial clip.
            const margin = (radius + @abs(s.offset_x) + @abs(s.offset_y) + 2 * @abs(s.spread) + inset_depth) * @abs(t.a) + 2;
            outer = Span.inside(c.clipInterior(t.boundsOf(extent.outset(1))), b);
            core = Span.inside(t.boundsOf(s.box).inset(.all(margin)), .{ outer.x0, outer.y0, outer.x1, outer.y1 });
            if (core.x0 < core.x1) {
                corners_done = c.r.shadow_corners.paintCorners(c.r.gpa, img, color, .{ .raster = raster, .core = core, .outer = outer });
                var x = outer.x0;
                while (x < outer.x1) : (x += 1) {
                    if (x == core.x0) {
                        x = core.x1 - 1;
                        continue;
                    }
                    raster.edge(img, color, x, core.y0, core.y1 - core.y0, true);
                }
            } else outer = .{};
        }
        var y = b[1];
        while (y < b[3]) : (y += 1) {
            const row = if (y >= core.y0 and y < core.y1) outer else if (y >= outer.y0 and y < outer.y1) blk: {
                raster.edge(img, color, core.x0, y, core.x1 - core.x0, false);
                break :blk if (corners_done) outer else core;
            } else if (y >= span.y0 and y < span.y1) span else Span{};
            var x = b[0];
            while (x < b[2]) : (x += 1) {
                if (x == row.x0 and row.x1 > row.x0) {
                    x = row.x1 - 1;
                    continue;
                }
                const dx = @as(f32, @floatFromInt(x)) + 0.5;
                const dy = @as(f32, @floatFromInt(y)) + 0.5;
                var cov = raster.coverage(dx, dy);
                if (cov <= 0.001) continue;
                if (c.clips.items.len > 0) cov *= c.clipCoverage(dx, dy);
                blend(img, x, y, color, cov);
            }
        }
    }

    inline fn gradientIndex(sampler: *const sdf.GradientSampler, x: f32, y: f32) usize {
        return @intFromFloat(std.math.clamp(sampler.at(x, y) * 255 + 0.5, 0, 255));
    }

    // CSS horizontal angles often have a tiny nonzero cosine. A linear
    // non-repeating sampler is monotone along each column of the axis-aligned
    // interior. Check the exact end bins so rounding across a stop still
    // produces the same pixel as per-sample evaluation.
    fn gradientColumns(img: *Image, span: Span, inv: Transform, sampler: *const sdf.GradientSampler, lut: *const [256][4]f32) void {
        const pixels = std.mem.bytesAsSlice(u32, img.px);
        var x = span.x0;
        while (x < span.x1) : (x += 1) {
            const dx = @as(f32, @floatFromInt(x)) + 0.5;
            const first = inv.apply(.{ .x = dx, .y = @as(f32, @floatFromInt(span.y0)) + 0.5 });
            const last = inv.apply(.{ .x = dx, .y = @as(f32, @floatFromInt(span.y1 - 1)) + 0.5 });
            const idx = gradientIndex(sampler, first.x, first.y);
            var y = span.y0;
            if (idx != gradientIndex(sampler, last.x, last.y)) {
                while (y < span.y1) : (y += 1) {
                    const point = inv.apply(.{ .x = dx, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                    blend(img, x, y, lut[gradientIndex(sampler, point.x, point.y)], 1);
                }
                continue;
            }
            // Reuse the exact premultiplied blend across runs of identical backgrounds.
            var background: u32 = undefined;
            var output: u32 = undefined;
            while (y < span.y1) : (y += 1) {
                const pixel = &pixels[img.index(x, y)];
                if (y == span.y0 or pixel.* != background) {
                    background = pixel.*;
                    blend(img, x, y, lut[idx], 1);
                    output = pixel.*;
                } else pixel.* = output;
            }
        }
    }

    fn drawGradient(c: *Ctx, r: Rect, radii: Corners, clip: Rect, g: style_mod.Gradient) void {
        const b = c.deviceBounds(clip, 1) orelse return;
        const inv = c.xf().invert() orelse return;
        const s = scaleOf(inv);
        const img = c.top();
        var lut: [256][4]f32 = undefined;
        sdf.gradientLut(g, r, &lut);
        const sampler = sdf.GradientSampler.init(g, r);
        const span = Span.inside(c.clipInterior(covered(c.xf(), clip, radii)), b);
        const columns = sampler.kind == .linear and sampler.repeat == null and @abs(sampler.geometry.dy) < 0.001 and span.y1 - span.y0 > 1;
        if (columns) gradientColumns(img, span, inv, &sampler, &lut);
        var y = b[1];
        while (y < b[3]) : (y += 1) {
            var x = b[0];
            while (x < b[2]) : (x += 1) {
                if (x == span.x0 and y >= span.y0 and y < span.y1) {
                    if (columns) {
                        x = span.x1 - 1;
                        continue;
                    }
                    // A non-repeating linear sampler is monotone along an
                    // axis-aligned scanline. Equal end bins imply the entire
                    // interior span uses the same (possibly translucent) ink.
                    const y_center = @as(f32, @floatFromInt(y)) + 0.5;
                    if (sampler.kind == .linear and sampler.repeat == null) {
                        const first = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = y_center });
                        const last = inv.apply(.{ .x = @as(f32, @floatFromInt(span.x1 - 1)) + 0.5, .y = y_center });
                        const idx = gradientIndex(&sampler, first.x, first.y);
                        if (idx == gradientIndex(&sampler, last.x, last.y)) {
                            const color = lut[idx];
                            if (color[3] == 1) {
                                var pixel: [4]u8 = undefined;
                                inline for (0..4) |k| pixel[k] = @intFromFloat(color[k] * 255 + 0.5);
                                const begin = img.index(x, y);
                                @memset(std.mem.bytesAsSlice(u32, img.px)[begin..][0..@intCast(span.x1 - x)], @as(u32, @bitCast(pixel)));
                            } else {
                                while (x < span.x1) : (x += 1) blend(img, x, y, color, 1);
                            }
                            x = span.x1 - 1;
                            continue;
                        }
                    }
                    while (x < span.x1) : (x += 1) {
                        const point = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = y_center });
                        blend(img, x, y, lut[gradientIndex(&sampler, point.x, point.y)], 1);
                    }
                    x -= 1;
                    continue;
                }
                const dx = @as(f32, @floatFromInt(x)) + 0.5;
                const dy = @as(f32, @floatFromInt(y)) + 0.5;
                const lp = inv.apply(.{ .x = dx, .y = dy });
                const d = @max(sdf.roundedRect(lp.x, lp.y, clip, radii), sdf.roundedRect(lp.x, lp.y, clip, .{})) / s;
                var cov = std.math.clamp(0.5 - d, 0, 1);
                if (cov <= 0) continue;
                if (c.clips.items.len > 0) cov *= c.clipCoverage(dx, dy);
                const idx = gradientIndex(&sampler, lp.x, lp.y);
                blend(img, x, y, lut[idx], cov);
            }
        }
    }

    fn drawGlyphs(c: *Ctx, glyphs: []const paint.GlyphInstance, color: Color, shadow: ?style_mod.Shadow, comptime italic: bool) void {
        const t = c.xf();
        const sc = @sqrt(@abs(t.a * t.d - t.b * t.c));
        const ink = if (shadow) |sh| sh.color else color;
        const col = premulF(ink);
        const src_ink: u32 = @bitCast([4]u8{ ink.r, ink.g, ink.b, ink.a });
        const ox: f32 = if (shadow) |sh| sh.x else 0;
        const oy: f32 = if (shadow) |sh| sh.y else 0;
        const img = c.top();
        const axis_aligned = t.b == 0 and t.c == 0;
        const pixels = std.mem.bytesAsSlice(u32, img.px);
        const active = c.clips.getLastOrNull();
        const bounds = if (active) |cl| cl.glyph_bounds orelse img.bounds() else img.bounds();
        const clip = Span.covering(img.bounds(), bounds);
        if (clip.x0 == clip.x1) return;
        for (glyphs) |gi| {
            const dp = t.apply(.{ .x = gi.x + ox, .y = gi.y + oy });
            if (platform_glyph.outside(gi.id, dp.x, dp.y, img.bounds(), italic)) continue;
            const fx = @floor(dp.x);
            const sub = dp.x - fx;
            const g = c.r.glyph(gi.font, gi.id, sc, if (axis_aligned) sub else 0) orelse continue;
            const gx0: i32 = @as(i32, @intFromFloat(fx)) + g.left;
            const gy0: i32 = @as(i32, @intFromFloat(@round(dp.y))) - g.top;
            const width: i32 = @intCast(g.w);
            const height: i32 = @intCast(g.h);
            if (!italic and (gx0 >= clip.x1 or gx0 +| width <= clip.x0)) continue;
            const covered_glyph = active == null or (!italic and
                active.?.interior.contains(.{ .x = @floatFromInt(gx0), .y = @floatFromInt(gy0) }) and
                active.?.interior.contains(.{ .x = @floatFromInt(gx0 +| width), .y = @floatFromInt(gy0 +| height) }));
            const fast = covered_glyph and ink.a == 255 and g.channels == 1;
            const end_y = @min(height, clip.y1 -| gy0);
            var yy: u32 = @intCast(@max(0, clip.y0 -| gy0));
            while (yy < end_y) : (yy += 1) {
                const py = gy0 + @as(i32, @intCast(yy));
                const shift = if (italic) @divTrunc(g.top - @as(i32, @intCast(yy)), 5) else 0;
                const left = gx0 + shift;
                const end_x = @min(width, clip.x1 -| left);
                var xx: u32 = @intCast(@max(0, clip.x0 -| left));
                if (fast) {
                    // An opaque glyph's grayscale mask is the exact source
                    // alpha. Use the same packed blend as opaque panel fills.
                    while (xx < end_x) : (xx += 1) {
                        const mask = g.px[yy * g.w + xx];
                        if (mask == 0) continue;
                        const dest = &pixels[img.index(left + @as(i32, @intCast(xx)), py)];
                        dest.* = if (mask == 255) src_ink else PackedOver.init(src_ink, mask).over(dest.*);
                    }
                    continue;
                }
                while (xx < end_x) : (xx += 1) {
                    const px = left + @as(i32, @intCast(xx));
                    const index = yy * g.w + xx;
                    if (g.channels == 1 and g.px[index] == 0) continue;
                    var cov: f32 = 1;
                    if (!covered_glyph) {
                        cov = c.clipCoverage(@as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5);
                        if (cov <= 0) continue;
                    }
                    if (g.channels == 1) {
                        const a = @as(f32, @floatFromInt(g.px[index])) / 255;
                        blend(img, px, py, col, a * cov);
                    } else {
                        // BGRA premultiplied color glyph
                        const i = index * 4;
                        const src = [4]f32{
                            @as(f32, @floatFromInt(g.px[i + 2])) / 255,
                            @as(f32, @floatFromInt(g.px[i + 1])) / 255,
                            @as(f32, @floatFromInt(g.px[i + 0])) / 255,
                            @as(f32, @floatFromInt(g.px[i + 3])) / 255,
                        };
                        if (src[3] <= 0) continue;
                        const alpha_mul = @as(f32, @floatFromInt(color.a)) / 255;
                        blend(img, px, py, .{ src[0] * alpha_mul, src[1] * alpha_mul, src[2] * alpha_mul, src[3] * alpha_mul }, cov);
                    }
                }
            }
        }
    }

    fn drawImage(c: *Ctx, dst: Rect, radii: Corners, id: u32, src: Rect, opacity: f32, pixelated: bool) void {
        const store = c.r.store orelse return;
        const si = store.get(id) orelse return;
        const tex_v = Image{ .w = si.w, .h = si.h, .px = si.px };
        const tex = &tex_v;
        const b = c.deviceBounds(dst, 1) orelse return;
        const inv = c.xf().invert() orelse return;
        const s = scaleOf(inv);
        const img = c.top();
        // A device pixel wholly inside the rounded destination and every
        // ancestor clip has unit coverage. Only edge pixels need SDF work.
        const span = Span.inside(c.clipInterior(covered(c.xf(), dst, radii)), b);
        var y = b[1];
        while (y < b[3]) : (y += 1) {
            var x = b[0];
            while (x < b[2]) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5;
                const dy = @as(f32, @floatFromInt(y)) + 0.5;
                const lp = inv.apply(.{ .x = dx, .y = dy });
                var cov: f32 = 1;
                if (x < span.x0 or x >= span.x1 or y < span.y0 or y >= span.y1) {
                    const d = sdf.roundedRect(lp.x, lp.y, dst, radii) / s;
                    cov = std.math.clamp(0.5 - d, 0, 1);
                    if (cov <= 0) continue;
                    if (c.clips.items.len > 0) cov *= c.clipCoverage(dx, dy);
                }
                const u = src.x + (lp.x - dst.x) / dst.w * src.w;
                const v = src.y + (lp.y - dst.y) / dst.h * src.h;
                const texel = if (pixelated) sampleNearest(tex, u, v) else sampleBilinear(tex, u, v);
                if (texel[3] == 0) continue;
                blend(img, x, y, .{ texel[0] * opacity, texel[1] * opacity, texel[2] * opacity, texel[3] * opacity }, cov);
            }
        }
    }

    fn composite(c: *Ctx, layer: *Layer) void {
        const dst = c.top();
        const area = layer.area;
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            var x = area.x0;
            while (x < area.x1) : (x += 1) {
                const i = layer.img.index(x, y) * 4;
                const s = layer.img.px[i..][0..4];
                if (s[3] == 0) continue;
                const src = [4]f32{ @as(f32, @floatFromInt(s[0])) / 255, @as(f32, @floatFromInt(s[1])) / 255, @as(f32, @floatFromInt(s[2])) / 255, @as(f32, @floatFromInt(s[3])) / 255 };
                blend(dst, x, y, src, layer.opacity);
            }
        }
    }

    fn applyFilters(c: *Ctx, layer: *Layer) void {
        for (layer.filters) |f| switch (f) {
            .blur => |radius| boxBlur(c.r.gpa, &layer.img, radius * c.scale),
            .opacity => |o| layer.opacity *= o,
            .drop_shadow => {},
            else => colorFilter(&layer.img, f),
        };
    }

    fn applyBackdrop(c: *Ctx, bounds: Rect, radii: Corners, filters: []const style_mod.Filter) void {
        const dst = c.top();
        const b = c.xf().boundsOf(bounds);
        const x0: u32 = @intFromFloat(std.math.clamp(@floor(b.x), 0, @as(f32, @floatFromInt(dst.w))));
        const y0: u32 = @intFromFloat(std.math.clamp(@floor(b.y), 0, @as(f32, @floatFromInt(dst.h))));
        const x1: u32 = @intFromFloat(std.math.clamp(@ceil(b.x + b.w), 0, @as(f32, @floatFromInt(dst.w))));
        const y1: u32 = @intFromFloat(std.math.clamp(@ceil(b.y + b.h), 0, @as(f32, @floatFromInt(dst.h))));
        if (x1 <= x0 or y1 <= y0) return;
        var region = Image.init(c.r.gpa, x1 - x0, y1 - y0) catch return;
        defer region.deinit(c.r.gpa);
        for (y0..y1) |y| {
            const srow = dst.px[(y * dst.pitch() + x0) * 4 ..][0 .. (x1 - x0) * 4];
            @memcpy(region.px[(y - y0) * region.w * 4 ..][0 .. region.w * 4], srow);
        }
        for (filters) |f| switch (f) {
            .blur => |radius| boxBlur(c.r.gpa, &region, radius * c.scale),
            .opacity, .drop_shadow => {},
            else => colorFilter(&region, f),
        };
        const inv = c.xf().invert() orelse return;
        const s = scaleOf(inv);
        for (y0..y1) |y| for (x0..x1) |x| {
            const lp = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
            const cov = std.math.clamp(0.5 - sdf.roundedRect(lp.x, lp.y, bounds, radii) / s, 0, 1);
            if (cov <= 0) continue;
            const di = (y * dst.pitch() + x) * 4;
            const si = ((y - y0) * region.w + (x - x0)) * 4;
            for (0..4) |k| {
                const a = @as(f32, @floatFromInt(dst.px[di + k]));
                const bv = @as(f32, @floatFromInt(region.px[si + k]));
                dst.px[di + k] = @intFromFloat(a + (bv - a) * cov + 0.5);
            }
        };
    }
};

fn growRadii(r: Corners, d: f32) Corners {
    return .{ .tl = if (r.tl > 0) r.tl + d else 0, .tr = if (r.tr > 0) r.tr + d else 0, .br = if (r.br > 0) r.br + d else 0, .bl = if (r.bl > 0) r.bl + d else 0 };
}

fn scaleOf(inv: Transform) f32 {
    // device px per local unit is 1/sqrt(det(inv))
    const det = @abs(inv.a * inv.d - inv.b * inv.c);
    return if (det > 0) @sqrt(det) else 1;
}

fn premulF(c: Color) [4]f32 {
    const a = @as(f32, @floatFromInt(c.a)) / 255;
    return .{ @as(f32, @floatFromInt(c.r)) / 255 * a, @as(f32, @floatFromInt(c.g)) / 255 * a, @as(f32, @floatFromInt(c.b)) / 255 * a, a };
}

fn sampleNearest(img: *const Image, u: f32, v: f32) [4]f32 {
    const x: u32 = @intFromFloat(std.math.clamp(u, 0, @as(f32, @floatFromInt(img.w - 1))));
    const y: u32 = @intFromFloat(std.math.clamp(v, 0, @as(f32, @floatFromInt(img.h - 1))));
    const pixel = img.get(x, y);
    var out: [4]f32 = undefined;
    inline for (0..4) |k| out[k] = @as(f32, @floatFromInt(pixel[k])) / 255;
    return out;
}

fn sampleBilinear(img: *const Image, u: f32, v: f32) [4]f32 {
    const fx = std.math.clamp(u - 0.5, 0, @as(f32, @floatFromInt(img.w - 1)));
    const fy = std.math.clamp(v - 0.5, 0, @as(f32, @floatFromInt(img.h - 1)));
    const x0: u32 = @intFromFloat(@floor(fx));
    const y0: u32 = @intFromFloat(@floor(fy));
    const x1 = @min(x0 + 1, img.w - 1);
    const y1 = @min(y0 + 1, img.h - 1);
    const tx = fx - @as(f32, @floatFromInt(x0));
    const ty = fy - @as(f32, @floatFromInt(y0));
    var out: [4]f32 = undefined;
    const p00 = img.get(x0, y0);
    const p10 = img.get(x1, y0);
    const p01 = img.get(x0, y1);
    const p11 = img.get(x1, y1);
    // The pixel store is premultiplied. Sparse artwork commonly has
    // transparent runs that need neither interpolation nor blending.
    if ((p00[3] | p01[3] | p10[3] | p11[3]) == 0) return .{ 0, 0, 0, 0 };
    for (0..4) |k| {
        const top = @as(f32, @floatFromInt(p00[k])) * (1 - tx) + @as(f32, @floatFromInt(p10[k])) * tx;
        const bot = @as(f32, @floatFromInt(p01[k])) * (1 - tx) + @as(f32, @floatFromInt(p11[k])) * tx;
        out[k] = (top * (1 - ty) + bot * ty) / 255;
    }
    return out;
}

/// Three box-blur passes approximate a gaussian with the given sigma.
pub fn boxBlur(gpa: Allocator, img: *Image, sigma: f32) void {
    if (sigma < 0.5) return;
    const tmp = gpa.alloc(u8, img.px.len) catch return;
    defer gpa.free(tmp);
    // box sizes for 3 passes (Ivan Kutskir)
    const n: f32 = 3;
    const w_ideal = @sqrt(12 * sigma * sigma / n + 1);
    var wl: i32 = @intFromFloat(@floor(w_ideal));
    if (@rem(wl, 2) == 0) wl -= 1;
    const wu = wl + 2;
    const m_ideal = (12 * sigma * sigma - n * @as(f32, @floatFromInt(wl * wl)) - 4 * n * @as(f32, @floatFromInt(wl)) - 3 * n) / (-4 * @as(f32, @floatFromInt(wl)) - 4);
    const m: i32 = @intFromFloat(@round(m_ideal));
    var pass: i32 = 0;
    while (pass < 3) : (pass += 1) {
        const size = if (pass < m) wl else wu;
        const radius: usize = @intCast(@divTrunc(size - 1, 2));
        blurPass(img.px, tmp, img.w, img.h, radius, true);
        blurPass(tmp, img.px, img.w, img.h, radius, false);
    }
}

fn blurPass(src: []const u8, dst: []u8, w: u32, h: u32, r: usize, horizontal: bool) void {
    const len: usize = if (horizontal) w else h;
    const lines: usize = if (horizontal) h else w;
    const div: f32 = @floatFromInt(2 * r + 1);
    for (0..lines) |line| {
        var acc = [4]f32{ 0, 0, 0, 0 };
        const idx = struct {
            fn f(hz: bool, ww: u32, ln: usize, i: usize) usize {
                return if (hz) (ln * ww + i) * 4 else (i * ww + ln) * 4;
            }
        }.f;
        // initial window (clamped edges = transparent)
        var i: usize = 0;
        while (i <= r and i < len) : (i += 1) {
            const p = idx(horizontal, w, line, i);
            for (0..4) |k| acc[k] += @floatFromInt(src[p + k]);
        }
        for (0..len) |x| {
            const p = idx(horizontal, w, line, x);
            for (0..4) |k| dst[p + k] = @intFromFloat(std.math.clamp(acc[k] / div + 0.5, 0, 255));
            const add = x + r + 1;
            if (add < len) {
                const pa = idx(horizontal, w, line, add);
                for (0..4) |k| acc[k] += @floatFromInt(src[pa + k]);
            }
            if (x >= r) {
                const pr = idx(horizontal, w, line, x - r);
                for (0..4) |k| acc[k] -= @floatFromInt(src[pr + k]);
            }
        }
    }
}

fn colorFilter(img: *Image, f: style_mod.Filter) void {
    var i: usize = 0;
    while (i < img.px.len) : (i += 4) {
        const a = @as(f32, @floatFromInt(img.px[i + 3])) / 255;
        if (a == 0) continue;
        var c = [3]f32{ @as(f32, @floatFromInt(img.px[i])) / 255 / a, @as(f32, @floatFromInt(img.px[i + 1])) / 255 / a, @as(f32, @floatFromInt(img.px[i + 2])) / 255 / a };
        c = sdf.applyColorFilter(f, c);
        for (0..3) |k| img.px[i + k] = @intFromFloat(std.math.clamp(c[k] * a * 255 + 0.5, 0, 255));
    }
}

// ---------------------------------------------------------------------------
// PNG encoding (for screenshots and tests)
// ---------------------------------------------------------------------------

pub fn encodePng(gpa: Allocator, img: *const Image) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.w, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.h, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, &out, "IHDR", &ihdr);
    // raw scanlines: filter byte 0 + un-premultiplied RGBA
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (0..img.h) |y| {
        try raw.append(gpa, 0);
        for (0..img.w) |x| {
            const p = img.get(@intCast(x), @intCast(y));
            if (p[3] == 0) {
                try raw.appendSlice(gpa, &.{ 0, 0, 0, 0 });
            } else {
                const a: u32 = p[3];
                try raw.appendSlice(gpa, &.{
                    @intCast(@min(255, (@as(u32, p[0]) * 255 + a / 2) / a)),
                    @intCast(@min(255, (@as(u32, p[1]) * 255 + a / 2) / a)),
                    @intCast(@min(255, (@as(u32, p[2]) * 255 + a / 2) / a)),
                    p[3],
                });
            }
        }
    }
    // zlib with stored deflate blocks
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.items.len or off == 0) {
        const n = @min(65535, raw.items.len - off);
        const last = off + n >= raw.items.len;
        try z.append(gpa, if (last) 1 else 0);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u16, len[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, len[2..4], ~@as(u16, @intCast(n)), .little);
        try z.appendSlice(gpa, &len);
        try z.appendSlice(gpa, raw.items[off .. off + n]);
        off += n;
        if (last) break;
    }
    const adler = std.hash.Adler32.permute(1, raw.items);
    var ad: [4]u8 = undefined;
    std.mem.writeInt(u32, &ad, adler, .big);
    try z.appendSlice(gpa, &ad);
    try chunk(gpa, &out, "IDAT", z.items);
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

test "packed full-coverage fills match source-over for every alpha and destination byte" {
    const span = Ctx.Span{ .x1 = 256, .y1 = 1 };
    var original: [256][4]u8 = undefined;
    for (&original, 0..) |*p, i| p.* = .{ @intCast(i), @intCast(255 - i), @truncate(i * 37), @truncate(i * 131) };
    for (0..256) |a| {
        const col = Color.rgba(@truncate(a * 17), 255, 0, @intCast(a));
        var actual = original;
        var expected = original;
        var fast = Image{ .w = 256, .h = 1, .px = std.mem.asBytes(&actual) };
        var scalar = Image{ .w = 256, .h = 1, .px = std.mem.asBytes(&expected) };
        span.fill(&fast, 0, col);
        for (0..256) |x| Ctx.blend(&scalar, @intCast(x), 0, premulF(col), 1);
        try std.testing.expectEqualSlices(u8, scalar.px, fast.px);
    }
}

test "fractional panel and repeated clip edges retain their antialiasing on a damage tile" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const panel = Rect{ .x = 13.5, .y = 9.25, .w = 64.5, .h = 48 };
    const radii = Corners{ .tl = 4, .tr = 6, .bl = 2 };
    const clip = Rect{ .x = 14.5, .y = 9, .w = 61.75, .h = 45.5 };
    const color = Color.rgba(73, 22, 122, 242);
    for (0..2) |_| try dl.push(.{ .push_clip = .{ .rect = clip, .radii = .all(3) } });
    try dl.push(.{ .rect = .{ .rect = panel, .radii = radii, .color = color } });
    for (0..2) |_| try dl.push(.pop_clip);
    var result = try Image.init(gpa, 80, 60);
    defer result.deinit(gpa);
    var expected = try Image.init(gpa, 80, 60);
    defer expected.deinit(gpa);
    try renderer.renderAt(&dl, &result, 1, 10, 8);
    @memset(expected.px, 255);
    for (0..result.h) |y| for (0..result.w) |x| {
        const dx = @as(f32, @floatFromInt(x + 10)) + 0.5;
        const dy = @as(f32, @floatFromInt(y + 8)) + 0.5;
        const coverage = std.math.clamp(0.5 - sdf.roundedRect(dx, dy, panel, radii), 0, 1);
        const mask = std.math.clamp(0.5 - sdf.roundedRect(dx, dy, clip, .all(3)), 0, 1);
        Ctx.blend(&expected, @intCast(x), @intCast(y), premulF(color), coverage * (mask * mask));
    };
    try std.testing.expectEqualSlices(u8, expected.px, result.px);
}

test "hard and blurred shadow interiors agree with the signed-distance cutoff" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var result = try Image.init(gpa, 100, 80);
    defer result.deinit(gpa);
    const box = Rect{ .x = 15.25, .y = 12.5, .w = 64.5, .h = 48 };
    const radii = Corners.all(4);
    const shape = box.translate(2, 3);
    for ([_]bool{ true, false }) |inset| for ([_]f32{ 0, 4 }) |blur| {
        dl.reset();
        try dl.push(.{ .shadow = .{ .box = box, .radii = radii, .offset_x = 2, .offset_y = 3, .blur = blur, .spread = 0, .color = .black, .inset = inset } });
        try renderer.render(&dl, &result, 1);
        for (0..result.h) |y| for (0..result.w) |x| {
            const dx = @as(f32, @floatFromInt(x)) + 0.5;
            const dy = @as(f32, @floatFromInt(y)) + 0.5;
            const d = sdf.roundedRect(dx, dy, box, radii);
            const shadow = sdf.shadowAlpha(dx, dy, shape, radii, blur / 2);
            const cov = if (inset) (1 - shadow) * std.math.clamp(0.5 - d, 0, 1) else shadow * std.math.clamp(0.5 + d, 0, 1);
            const white: u8 = @intFromFloat((1 - cov) * 255 + 0.5);
            try std.testing.expectEqual(white, result.get(@intCast(x), @intCast(y))[0]);
        };
    };
    dl.reset();
    try dl.push(.{ .shadow = .{ .box = box, .radii = radii, .offset_x = 0, .offset_y = 0, .blur = 0, .spread = 40, .color = .black, .inset = true } });
    try renderer.render(&dl, &result, 1);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, result.get(48, 38));
}

test "shadow edge runs and cached corners match pixel coverage on a clipped fractional tile" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var actual = try Image.init(gpa, 186, 144);
    defer actual.deinit(gpa);
    var ref = try Image.init(gpa, actual.w, actual.h);
    defer ref.deinit(gpa);

    const scale = 1.25;
    const inv = Transform.scaling(scale, scale).then(Transform.translation(-6, -7)).invert().?;
    const sc = scaleOf(inv);
    const clip = Rect{ .x = 4.25, .y = 2.5, .w = 147, .h = 115 };
    const box = Rect{ .x = 16.25, .y = 14.375, .w = 122, .h = 80 };
    const radii = Corners.all(4.5);
    const spread = 1.75;
    const shape = box.translate(-2.5, 3.25).outset(spread);
    // Repaint the same shape over different colors, then change only the
    // blur. Cached coverage must never include source or destination colors.
    for ([_]f32{ 18, 18, 26, 26 }, 0..) |blur, frame| {
        dl.reset();
        dl.background = if (frame % 2 == 0) .white else Color.rgba(19, 50, 81, 128);
        const color = if (frame % 2 == 0) Color.rgba(21, 89, 107, 123) else Color.rgba(4, 13, 89, 204);
        try dl.push(.{ .rect = .{ .rect = .{ .x = 70, .y = 0, .w = 19, .h = 130 }, .radii = .{}, .color = .black } });
        try dl.push(.{ .rect = .{ .rect = .{ .x = 0, .y = 46, .w = 175, .h = 15 }, .radii = .{}, .color = .black } });
        try renderer.renderAt(&dl, &ref, scale, 6, 7);
        try dl.push(.{ .push_clip = .{ .rect = clip, .radii = .all(6.5) } });
        try dl.push(.{ .shadow = .{ .box = box, .radii = radii, .offset_x = -2.5, .offset_y = 3.25, .blur = blur, .spread = spread, .color = color, .inset = false } });
        try dl.push(.pop_clip);
        try renderer.renderAt(&dl, &actual, scale, 6, 7);
        try std.testing.expect(renderer.shadow_corners.mask.items.len > 0);
        for (0..actual.h) |y| for (0..actual.w) |x| {
            const p = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
            const d = sdf.roundedRect(p.x, p.y, box, radii) / sc;
            const alpha = sdf.shadowAlpha(p.x, p.y, shape, growRadii(radii, spread), blur / 2);
            const cov = alpha * std.math.clamp(0.5 + d, 0, 1);
            if (cov <= 0.001) continue;
            const mask = std.math.clamp(0.5 - sdf.roundedRect(p.x, p.y, clip, .all(6.5)) / sc, 0, 1);
            Ctx.blend(&ref, @intCast(x), @intCast(y), premulF(color), cov * mask);
        };
        try std.testing.expectEqualSlices(u8, ref.px, actual.px);
    }
}

test "nested opacity groups only allocate their composited pixels and respect damage strides" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const outer = Rect{ .x = 53.25, .y = 31.75, .w = 37.5, .h = 24.25 };
    const inner = Rect{ .x = 68, .y = 36, .w = 30, .h = 21 };
    const ink = Color.rgba(11, 58, 102, 136);
    try dl.push(.{ .push_transform = Transform.translation(0.5, 2.25) });
    try dl.push(.{ .push_layer = .{ .opacity = 0.6, .bounds = outer } });
    try dl.push(.{ .rect = .{ .rect = outer.outset(4), .color = .black, .radii = .all(2) } });
    try dl.push(.{ .push_layer = .{ .opacity = 0.7, .bounds = inner } });
    try dl.push(.{ .shadow = .{ .box = inner, .radii = .all(2), .offset_x = -3, .offset_y = -1, .blur = 5, .spread = 2, .color = .white, .inset = false } });
    try dl.push(.{ .rect = .{ .rect = inner, .color = ink, .radii = .{} } });
    try dl.push(.{ .glyphs = .{ .glyphs = &.{.{ .font = 0, .id = 'a', .x = 64, .y = 43 }}, .size = 16, .italic = true, .color = .white } });
    try dl.push(.pop_layer);
    try dl.push(.pop_layer);
    try dl.push(.pop_transform);
    try dl.push(.{ .push_layer = .{ .opacity = 0.5, .bounds = outer.translate(-300, -300) } });
    try dl.push(.{ .rect = .{ .rect = inner, .color = .black, .radii = .{} } });
    try dl.push(.pop_layer);

    // Even the smaller damage tile would require 72 KiB at full size.
    var scratch: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var cropped = Renderer.init(fixed.allocator(), fonts);
    defer cropped.deinit();
    var target = try Image.init(gpa, 256, 192);
    defer target.deinit(gpa);
    @memset(target.px, 91);
    try cropped.renderDamage(&dl, &target, 1.25, 11, 8, 192, 96);

    // A neutral filter forces full intermediate images for the reference.
    try dl.push(.{ .push_layer = .{ .opacity = 1, .bounds = inner, .filters = &.{.{ .opacity = 1 }} } });
    try dl.push(.pop_layer);
    var reference = Renderer.init(gpa, fonts);
    defer reference.deinit();
    var tile = try Image.init(gpa, 192, 96);
    defer tile.deinit(gpa);
    try reference.renderAt(&dl, &tile, 1.25, 11, 8);
    try std.testing.expect(tile.get(80, 51)[0] != 255);
    for (0..target.h) |y| for (0..target.w) |x| {
        const expected = if (x >= 11 and y >= 8 and x < 203 and y < 104)
            tile.get(@intCast(x - 11), @intCast(y - 8))
        else
            [4]u8{ 91, 91, 91, 91 };
        try std.testing.expectEqual(expected, target.get(@intCast(x), @intCast(y)));
    };
}

test "recent glyph lookup handles collisions, raster bins and cache clears" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    const small = fonts.resolve(.{ .families = &.{}, .size = 12 });
    const large = fonts.resolve(.{ .families = &.{}, .size = 24 });

    // Space and @ share a slot. Missing and visible glyphs must remain
    // distinct, even after the map has filled that slot several times.
    for (0..3) |_| {
        for (0..3) |_| try std.testing.expect(renderer.glyph(small, ' ', 1, 0) == null);
        for (0..3) |_| try std.testing.expectEqual(5, renderer.glyph(small, '@', 1, 0).?.w);
        try std.testing.expectEqual(10, renderer.glyph(large, '@', 1, 0).?.w);
        try std.testing.expectEqual(14, renderer.glyph(small, '@', 3, 0).?.w);
        try std.testing.expectEqual(5, renderer.glyph(small, '@', 1, 0.5).?.w);
    }
    try std.testing.expectEqual(5, renderer.glyphs.count());

    // A descriptor in the fast lookup may never outlive its bitmap.
    renderer.clearGlyphs();
    try std.testing.expect(renderer.glyph(small, '@', 1, 0.5) != null);
    try std.testing.expectEqual(1, renderer.glyphs.count());
    try std.testing.expect(renderer.glyph_bytes > 0);
}

test "glyph cache limits both raster bytes and missing glyph entries" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    const fid = fonts.resolve(.{ .families = &.{}, .size = 768 });
    for (0..100) |n| {
        const g = renderer.glyph(fid, @intCast(n + 256), 1, 0) orelse return error.MissingGlyph;
        try std.testing.expect(g.px.len > 100000);
        try std.testing.expect(renderer.glyph_bytes <= Renderer.glyph_budget);
    }
    try std.testing.expect(renderer.glyphs.count() < 100);
    for (0..Renderer.glyph_limit + 50) |n| {
        const scale = 1 + @as(f32, @floatFromInt(n)) / 50;
        try std.testing.expect(renderer.glyph(fid, ' ', scale, 0) == null);
    }
    try std.testing.expect(renderer.glyphs.count() < Renderer.glyph_limit);
    try std.testing.expectEqual(0, renderer.glyph_bytes);
}

test "fractional scaling keeps edge coverage identical when a damage tile moves" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    dl.background = .white;
    // At 1.5x the left edge lands on the center of column 37. Rebuilding
    // the inverse transform relative to a tile could round it to 127 or 128.
    try dl.push(.{ .rect = .{ .rect = .{ .x = 25, .y = 7, .w = 12, .h = 10 }, .radii = .{}, .color = .black } });
    var reference = try Image.init(gpa, 80, 44);
    defer reference.deinit(gpa);
    var actual = try Image.init(gpa, reference.w, reference.h);
    defer actual.deinit(gpa);
    for ([_]f32{ 1.25, 1.5 }) |scale| {
        try renderer.render(&dl, &reference, scale);
        for ([_]u32{ 11, 13, 22 }) |x| {
            @memset(actual.px, 255);
            try renderer.renderDamage(&dl, &actual, scale, x, 5, 48, 25);
            try std.testing.expectEqualSlices(u8, reference.px, actual.px);
        }
    }
}

test "nested clip bounds restrict wide editor lines without losing antialiased or italic glyphs" {
    const a = std.testing.allocator;
    const fonts = try font.MockBackend.create(a);
    defer fonts.deinit();
    var renderer = Renderer.init(a, fonts);
    defer renderer.deinit();
    var actual = try Image.init(a, 110, 84);
    defer actual.deinit(a);
    var expected = try Image.init(a, actual.w, actual.h);
    defer expected.deinit(a);

    const mask = try a.alloc(u8, 12 * 14);
    for (mask, 0..) |*v, i| v.* = @truncate(i * 73);
    try renderer.glyphs.put(a, .{ .font = 0, .id = 'a', .sub = 0, .scale = 125 }, .{
        .w = 12,
        .h = 14,
        .left = -2,
        .top = 12,
        .channels = 1,
        .px = mask,
    });
    var context = Ctx{ .r = &renderer, .scale = 1.25 };
    defer context.deinit();
    // The target is a damage rectangle inside a larger retained framebuffer.
    var tile = actual;
    tile.w = 80;
    tile.h = 58;
    tile.x0 = 13;
    tile.y0 = 8;
    tile.stride = actual.w;
    tile.px = actual.px[(tile.y0 * tile.stride + tile.x0) * 4 ..];
    try context.layers.append(a, .{ .img = tile, .opacity = 1, .filters = &.{} });
    try context.transforms.append(a, Transform.scaling(1.25, 1.25));
    // A real code viewport can have many parent panel clips. The outer
    // edge and the repeated partial clips must all contribute to coverage.
    for (0..16) |_| try context.exec(.{ .push_clip = .{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 70 }, .radii = .all(2) } });
    try context.exec(.{ .push_clip = .{ .rect = .{ .x = 17.4, .y = 6.5, .w = 36.3, .h = 46 }, .radii = .all(4) } });
    for (0..2) |_| try context.exec(.{ .push_clip = .{ .rect = .{ .x = 11, .y = 9.5, .w = 42, .h = 47 }, .radii = .all(6) } });
    const span = Ctx.Span.covering(tile.bounds(), context.clips.getLast().glyph_bounds.?);
    try std.testing.expectEqual(@as(i32, 20), span.x0);
    try std.testing.expectEqual(@as(i32, 68), span.x1);
    var glyphs: [128]paint.GlyphInstance = undefined;
    for (&glyphs, 0..) |*g, i| g.* = .{ .id = 'a', .font = 0, .x = @floatFromInt(@as(i32, @intCast(i)) * 12 - 720), .y = 20 };
    inline for (.{ false, true }) |italic| {
        if (italic) {
            // Nonuniform clips retain the general coverage test.
            try context.exec(.{ .push_transform = Transform.scaling(1, 0.8) });
            try context.exec(.{ .push_clip = .{ .rect = .{ .x = 0, .y = 0, .w = 80, .h = 61.3 }, .radii = .{} } });
            try context.exec(.pop_transform);
        }
        @memset(actual.px, 145);
        @memset(expected.px, 145);
        const ink = Color.rgba(42, 160, 202, if (italic) 201 else 255);
        for ([_]i32{ 25, 45, 65 }) |baseline| {
            for (&glyphs) |*g| g.y = @floatFromInt(@divExact(baseline * 4, 5));
            context.drawGlyphs(&glyphs, ink, null, italic);
            // Independent reference: evaluate every pixel in the damage
            // tile against every clip, including samples outside the text.
            for (tile.y0..tile.y0 + tile.h) |y| for (tile.x0..tile.x0 + tile.w) |x| {
                const yy = @as(i32, @intCast(y)) - (baseline - 12);
                if (yy < 0 or yy >= 14) continue;
                const shift = if (italic) @divTrunc(12 - yy, 5) else 0;
                const xx = @mod(@as(i32, @intCast(x)) + 2 - shift, 15);
                if (xx >= 12) continue;
                var cov: f32 = 1;
                for (context.clips.items) |cl| {
                    const p = cl.inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                    cov *= std.math.clamp(0.5 - sdf.roundedRect(p.x, p.y, cl.rect, cl.radii) / scaleOf(cl.inv), 0, 1);
                }
                Ctx.blend(&expected, @intCast(x), @intCast(y), premulF(ink), cov * (@as(f32, @floatFromInt(mask[@intCast(yy * 12 + xx)])) / 255));
            };
        }
        try std.testing.expectEqualSlices(u8, expected.px, actual.px);
    }
}

test "linear gradient scanline bins match per-pixel coverage across clips and damage" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var result = try Image.init(gpa, 80, 60);
    defer result.deinit(gpa);
    var expected = try Image.init(gpa, 80, 60);
    defer expected.deinit(gpa);
    const clip = Rect{ .x = 13.5, .y = 9.25, .w = 64.5, .h = 48 };
    const radii = Corners{ .tl = 5, .tr = 2 };
    const mask = Rect{ .x = 14.5, .y = 12, .w = 61.75, .h = 45.5 };
    const stops = [_]style_mod.GradientStop{
        .{ .color = Color.hex(0x001245), .pos = .{ .pct = 0.44 } },
        .{ .color = Color.rgba(90, 20, 133, 32), .pos = null },
    };
    for ([_]f32{ std.math.pi, 0.2, 0, std.math.pi / 2.0, -std.math.pi / 2.0, std.math.pi / 2.0 - 0.0009 }) |angle| {
        const gradient = style_mod.Gradient{ .kind = .linear, .angle = angle, .to_corner = null, .circle = false, .cx = .{}, .cy = .{}, .repeating = false, .stops = &stops };
        dl.reset();
        try dl.push(.{ .rect = .{ .rect = .{ .x = 10, .y = 25, .w = 80, .h = 12 }, .radii = .{}, .color = .black } });
        try dl.push(.{ .push_clip = .{ .rect = mask, .radii = .all(3) } });
        try dl.push(.{ .gradient = .{ .clip = clip, .rect = clip, .radii = radii, .gradient = gradient } });
        try dl.push(.pop_clip);
        try renderer.renderAt(&dl, &result, 1, 10, 8);
        var lut: [256][4]f32 = undefined;
        sdf.gradientLut(gradient, clip, &lut);
        const sampler = sdf.GradientSampler.init(gradient, clip);
        @memset(expected.px, 255);
        for (0..result.h) |y| for (0..result.w) |x| {
            const dx = @as(f32, @floatFromInt(x + 10)) + 0.5;
            const dy = @as(f32, @floatFromInt(y + 8)) + 0.5;
            if (dy >= 25 and dy < 37) @memset(expected.px[(x + y * 80) * 4 ..][0..3], 0);
            const d = @max(sdf.roundedRect(dx, dy, clip, radii), sdf.roundedRect(dx, dy, clip, .{}));
            const coverage = std.math.clamp(0.5 - d, 0, 1) * std.math.clamp(0.5 - sdf.roundedRect(dx, dy, mask, .all(3)), 0, 1);
            Ctx.blend(&expected, @intCast(x), @intCast(y), lut[Ctx.gradientIndex(&sampler, dx, dy)], coverage);
        };
        try std.testing.expectEqualSlices(u8, expected.px, result.px);
    }
}

test "small translucent marks respect nested clips and the damage tile stride" {
    const a = std.testing.allocator;
    const fonts = try font.MockBackend.create(a);
    defer fonts.deinit();
    var renderer = Renderer.init(a, fonts);
    defer renderer.deinit();
    var actual = try Image.init(a, 120, 64);
    defer actual.deinit(a);
    var expected = try Image.init(a, actual.w, actual.h);
    defer expected.deinit(a);
    @memset(actual.px, 127);
    @memset(expected.px, 127);

    var ctx = Ctx{ .r = &renderer, .scale = 1 };
    defer ctx.deinit();
    var tile = actual;
    tile.w = 50;
    tile.h = 24;
    tile.x0 = 18;
    tile.y0 = 12;
    tile.stride = actual.w;
    tile.px = actual.px[(tile.y0 * tile.stride + tile.x0) * 4 ..];
    try ctx.layers.append(a, .{ .img = tile, .opacity = 1, .filters = &.{} });
    try ctx.transforms.append(a, Transform.identity);
    for (0..40) |_| try ctx.exec(.{ .push_clip = .{ .rect = .{ .w = 100, .h = 50 }, .radii = .all(4) } });
    const ink = Color.rgba(210, 36, 108, 135);
    for (0..32) |row| {
        const y: i32 = @intCast(8 + row);
        const r = Rect{ .x = 10, .y = @floatFromInt(y), .w = 73, .h = 1 };
        try std.testing.expect(ctx.solidBox(r, .{}, ink));
        if (y >= 12 and y < 36) for (18..68) |x| Ctx.blend(&expected, @intCast(x), y, premulF(ink), 1);
    }
    try std.testing.expectEqualSlices(u8, expected.px, actual.px);
    try std.testing.expect(!ctx.solidBox(.{ .x = 25.5, .y = 14, .w = 18, .h = 1 }, .{}, ink));
    try std.testing.expect(!ctx.solidBox(.{ .x = 25, .y = 14, .w = 18, .h = 4 }, .all(2), ink));
    try ctx.exec(.{ .push_clip = .{ .rect = .{ .x = 28.25, .y = 12, .w = 18, .h = 24 }, .radii = .all(2) } });
    try std.testing.expect(!ctx.solidBox(.{ .x = 25, .y = 14, .w = 18, .h = 1 }, .{}, ink));
}

test "rounded rows and columns keep their straight spans without losing clip or border coverage" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var result = try Image.init(gpa, 120, 120);
    defer result.deinit(gpa);
    var expected = try Image.init(gpa, result.w, result.h);
    defer expected.deinit(gpa);

    const ink = Color.rgba(10, 29, 71, 151);
    const edge = paint.BorderSide{ .width = 1.25, .style = .solid, .color = Color.rgba(183, 112, 91, 239) };
    const widths = geom.Edges.all(edge.width);
    for ([_]bool{ true, false }) |wide| {
        const r = Rect{ .x = 2.25, .y = 3.5, .w = if (wide) 84 else 16, .h = if (wide) 16 else 84 };
        const inner = r.inset(widths);
        for ([_]Corners{ .all(8), .{ .tl = 2, .bl = 8, .br = 3 } }) |radii| {
            const core = Ctx.covered(.identity, r, radii);
            try std.testing.expectEqual(@as(f32, 66 * 14), core.w * core.h);
            dl.reset();
            try dl.push(.{ .push_clip = .{ .rect = r, .radii = radii } });
            try dl.push(.{ .rect = .{ .rect = r, .radii = radii, .color = ink } });
            try dl.push(.{ .border = .{ .rect = r, .radii = radii, .sides = @splat(edge) } });
            try dl.push(.pop_clip);
            for ([_]f32{ 1, 1.25 }) |scale| {
                try renderer.render(&dl, &result, scale);
                @memset(expected.px, 255);
                const inv = Transform.scaling(scale, scale).invert().?;
                const s = scaleOf(inv);
                for (0..result.h) |y| for (0..result.w) |x| {
                    const p = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
                    const outer = std.math.clamp(0.5 - sdf.roundedRect(p.x, p.y, r, radii) / s, 0, 1);
                    const hole = std.math.clamp(0.5 - sdf.roundedRect(p.x, p.y, inner, sdf.innerRadii(radii, widths)) / s, 0, 1);
                    Ctx.blend(&expected, @intCast(x), @intCast(y), premulF(ink), outer * outer);
                    Ctx.blend(&expected, @intCast(x), @intCast(y), premulF(edge.color), @max(0, outer - hole) * outer);
                };
                try std.testing.expectEqualSlices(u8, expected.px, result.px);
            }
        }
    }
}

test "sparse image sampling retains fractional coverage under rounded clips and damage" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.init(gpa, fonts);
    defer renderer.deinit();
    var store = images.Store.init(gpa);
    defer store.deinit();
    renderer.store = &store;
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const pixels = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 100, 72, 31, 175, 0, 0, 0, 0, 0, 0, 0, 0, 80, 41, 23, 93 };
    const id = try store.addPixels(3, 2, &pixels);
    const tex = Image{ .px = store.get(id).?.px, .w = 3, .h = 2 };
    const panel = Rect{ .x = 13.5, .y = 9.25, .w = 64.5, .h = 48 };
    const radii = Corners{ .tl = 4, .tr = 6, .bl = 2 };
    const clip = Rect{ .x = 14.5, .y = 9, .w = 61.75, .h = 45.5 };
    var result = try Image.init(gpa, 80, 60);
    defer result.deinit(gpa);
    var expected = try Image.init(gpa, 80, 60);
    defer expected.deinit(gpa);
    for ([_]bool{ false, true }) |pixelated| {
        dl.reset();
        for (0..2) |_| try dl.push(.{ .push_clip = .{ .rect = clip, .radii = .all(3) } });
        try dl.push(.{ .image = .{ .rect = panel, .radii = radii, .image = id, .src = .{ .w = 3, .h = 2 }, .pixelated = pixelated } });
        for (0..2) |_| try dl.push(.pop_clip);
        try renderer.renderAt(&dl, &result, 1, 10, 8);
        @memset(expected.px, 255);
        for (0..result.h) |y| for (0..result.w) |x| {
            const dx = @as(f32, @floatFromInt(x + 10)) + 0.5;
            const dy = @as(f32, @floatFromInt(y + 8)) + 0.5;
            const coverage = std.math.clamp(0.5 - sdf.roundedRect(dx, dy, panel, radii), 0, 1);
            const mask = std.math.clamp(0.5 - sdf.roundedRect(dx, dy, clip, .all(3)), 0, 1);
            const u = (dx - panel.x) / panel.w * 3;
            const v = (dy - panel.y) / panel.h * 2;
            const texel = if (pixelated) sampleNearest(&tex, u, v) else sampleBilinear(&tex, u, v);
            Ctx.blend(&expected, @intCast(x), @intCast(y), texel, coverage * (mask * mask));
        };
        try std.testing.expectEqualSlices(u8, expected.px, result.px);
    }
}
