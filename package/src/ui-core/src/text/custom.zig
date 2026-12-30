//! Per-UI native text renderer. Mirror text_renderer.h. The application
//! owns the table, its context and returned arrays until mount disposal.
const std = @import("std");
const font = @import("font.zig");
const Family = extern struct { data: [*]const u8, len: usize };
const Metrics = extern struct {
    ascent: f32,
    descent: f32,
    line_gap: f32,
    x_height: f32,
    cap_height: f32,
    underline_pos: f32,
    underline_thickness: f32,
};
const Glyph = extern struct {
    id: u32,
    font: u32,
    advance: f32,
    x_offset: f32,
    y_offset: f32,
    cluster: u32,
};
const Bitmap = extern struct {
    width: u32,
    height: u32,
    left: i32,
    top: i32,
    channels: u32,
    pixels: ?[*]const u8,
};
pub const Renderer = extern struct {
    version: u32,
    context: ?*anyopaque,
    resolve: ?*const fn (?*anyopaque, [*]const Family, usize, f32, f32, u32) callconv(.c) u32,
    metrics: ?*const fn (?*anyopaque, u32, *Metrics) callconv(.c) void,
    shape: ?*const fn (?*anyopaque, u32, [*]const u8, usize, *?[*]const Glyph) callconv(.c) usize,
    rasterize: ?*const fn (?*anyopaque, u32, u32, f32, f32, *Bitmap) callconv(.c) void,

    pub fn backend(r: *Renderer) ?font.Backend {
        if (r.version != 1 or r.resolve == null or r.metrics == null or r.shape == null or r.rasterize == null) return null;
        return .{ .ptr = r, .vtable = &vtable };
    }
};

const vtable: font.Backend.VTable = .{
    .resolve = resolve,
    .metrics = metrics,
    .shape = shape,
    .rasterize = rasterize,
    .isColor = isColor,
    .registerFont = registerFont,
    .deinit = deinit,
};

fn renderer(p: *anyopaque) *Renderer {
    return @ptrCast(@alignCast(p));
}

fn resolve(p: *anyopaque, spec: font.FontSpec) u32 {
    const r = renderer(p);
    // Avoid heap traffic on the layout path.
    var families: [32]Family = undefined;
    const n = @min(families.len, spec.families.len);
    for (spec.families[0..n], 0..) |name, i| families[i] = .{ .data = name.ptr, .len = name.len };
    return r.resolve.?(r.context, &families, n, spec.size, spec.weight, @intFromBool(spec.italic));
}

fn metrics(p: *anyopaque, fid: u32) font.Metrics {
    const r = renderer(p);
    var m = std.mem.zeroes(Metrics);
    r.metrics.?(r.context, fid, &m);
    return .{ .ascent = m.ascent, .descent = m.descent, .line_gap = m.line_gap, .x_height = m.x_height, .cap_height = m.cap_height, .underline_pos = m.underline_pos, .underline_thickness = m.underline_thickness };
}

fn shape(p: *anyopaque, fid: u32, text: []const u8, out: *std.ArrayList(font.Glyph), gpa: std.mem.Allocator) !void {
    const r = renderer(p);
    var glyphs: ?[*]const Glyph = null;
    const n = r.shape.?(r.context, fid, text.ptr, text.len, &glyphs);
    const data = glyphs orelse return;
    try out.ensureUnusedCapacity(gpa, n);
    for (data[0..n]) |g| {
        if (g.cluster >= text.len) continue;
        out.appendAssumeCapacity(.{ .id = g.id, .font = g.font, .advance = g.advance, .cluster = g.cluster, .x_offset = g.x_offset, .y_offset = g.y_offset });
    }
}

fn rasterize(p: *anyopaque, fid: u32, glyph: u32, scale: f32, subpixel: f32) ?font.GlyphBitmap {
    const r = renderer(p);
    var b = std.mem.zeroes(Bitmap);
    r.rasterize.?(r.context, fid, glyph, scale, subpixel, &b);
    const pixels = b.pixels orelse return null;
    // All presenters guarantee a 1024px atlas with a one-pixel border.
    if ((b.channels != 1 and b.channels != 4) or b.width == 0 or b.height == 0 or b.width > 1022 or b.height > 1022) return null;
    return .{ .width = b.width, .height = b.height, .left = b.left, .top = b.top, .channels = @intCast(b.channels), .pixels = @constCast(pixels[0 .. b.width * b.height * b.channels]) };
}

fn isColor(_: *anyopaque, _: u32) bool {
    return false;
}
fn registerFont(_: *anyopaque, _: []const u8, _: []const u8, _: f32, _: bool) bool {
    return false;
}
fn deinit(_: *anyopaque) void {}

test "custom text renderer retains metrics, clipped CPU ink and cached GPU atlas across scrolling" {
    const t = std.testing;
    const capi = @import("../capi.zig");
    const Plugin = struct {
        calls: usize = 0,
        glyph: Glyph = .{ .id = 5, .font = 3, .advance = 24, .x_offset = 0, .y_offset = 0, .cluster = 0 },
        pixels: [24 * 12]u8 = @splat(255),

        fn self(ctx: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn select(_: ?*anyopaque, _: [*]const Family, _: usize, _: f32, _: f32, _: u32) callconv(.c) u32 {
            return 3;
        }
        fn measure(_: ?*anyopaque, _: u32, m: *Metrics) callconv(.c) void {
            m.ascent = 12;
            m.descent = 4;
        }
        fn run(ctx: ?*anyopaque, _: u32, _: [*]const u8, len: usize, out: *?[*]const Glyph) callconv(.c) usize {
            out.* = @ptrCast(&self(ctx).glyph);
            return @intFromBool(len > 0);
        }
        fn draw(ctx: ?*anyopaque, fid: u32, id: u32, _: f32, _: f32, b: *Bitmap) callconv(.c) void {
            if (fid != 3 or id != 5) return;
            self(ctx).calls += 1;
            b.* = .{ .width = 24, .height = 12, .left = 0, .top = 12, .channels = 1, .pixels = &self(ctx).pixels };
        }
        var uploads: usize = 0;
        fn upload(_: u32, _: u32, _: u32, _: u32, _: u32, _: [*]const u8) callconv(.c) void {
            uploads += 1;
        }
    };
    var plugin = Plugin{};
    var table = Renderer{ .version = 2, .context = &plugin, .resolve = Plugin.select, .metrics = Plugin.measure, .shape = Plugin.run, .rasterize = Plugin.draw };
    try t.expectEqual(0, capi.ebui_create_with_text_renderer(&table));
    table.version = 1;
    const id = capi.ebui_create_with_text_renderer(&table);
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    var run: std.ArrayList(font.Glyph) = .empty;
    defer run.deinit(t.allocator);
    try ui.fonts.shape(3, "A", &run, t.allocator);
    try t.expectEqual(24, run.items[0].advance);
    try t.expectEqual(12, ui.fonts.metrics(3).ascent);
    try ui.setHtml("<body style='margin:0;line-height:16px;color:black'><div id='s' style='width:16px;height:16px;overflow:auto'><div style='height:60px'>A</div></div><div style='position:absolute;left:6px;top:0;width:4px;height:12px;background:white'></div></body>");
    ui.setTransparent(true);
    ui.resize(60, 32, 1);
    _ = try ui.update();
    var surface = @import("../render/damage.zig").Surface.init(t.allocator);
    defer surface.reset();
    const image = try surface.draw(ui, 60, 32, 1);
    try t.expectEqual(255, image.px[(6 * 60 + 3) * 4 + 3]);
    // A later white box covers part of the black glyph, and the ancestor clips the rest.
    try t.expectEqual(255, image.px[(6 * 60 + 8) * 4]);
    try t.expectEqual(0, image.px[(6 * 60 + 18) * 4 + 3]);
    var gpu = @import("../render/gpu.zig").Renderer.initBrowser(t.allocator, ui.fonts);
    defer gpu.deinitSinglePass();
    gpu.atlas_upload = Plugin.upload;
    gpu.configureNativeFrame(&ui.images, 60, 32);
    _ = try gpu.browserFrame(&ui.dl, 60, 32, 1);
    try t.expect(Plugin.uploads > 0);
    const calls = plugin.calls;
    _ = try gpu.browserFrame(&ui.dl, 60, 32, 1);
    try t.expectEqual(calls, plugin.calls);
    try t.expect(ui.ix.scrollBy(ui.doc.elementById("s"), 0, 32));
    _ = try ui.update();
    const moved = try surface.draw(ui, 60, 32, 1);
    try t.expectEqual(0, moved.px[(6 * 60 + 3) * 4 + 3]);
}
