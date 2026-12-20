//! Shared code overview geometry for painter and pointer interaction. All
//! coordinates use the same logical pixels as the textarea content origin.
const std = @import("std");
const dom = @import("dom.zig");
const layout = @import("layout.zig");
const geom = @import("geom.zig");
const syntax = @import("code_syntax.zig");
const InlineLayout = @import("inline.zig").InlineLayout;
const Color = geom.Color;
const Rect = geom.Rect;

pub fn reserve(attr: ?[]const u8, available: f32) f32 {
    const v = attr orelse return 0;
    if (available < 192 or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return 0;
    return @min(120, @floor(available / 4));
}

pub const Geometry = struct {
    track: Rect,
    thumb: Rect,
    max_scroll: f32,
    overview_h: f32,

    pub fn scrollForY(g: Geometry, y: f32, grab: f32) f32 {
        const travel = g.overview_h - g.thumb.h;
        if (travel <= 0) return 0;
        return g.max_scroll * std.math.clamp((y - g.track.y - grab) / travel, 0, 1);
    }
};

pub fn geometry(doc: *const dom.Document, id: dom.NodeId, origin: [2]f32) ?Geometry {
    const node = doc.get(id) orelse return null;
    const b = layout.boxOfNode(node) orelse return null;
    if (b.minimap_width == 0) return null;
    const il = b.inline_layout orelse return null;
    const content = b.contentBox();
    if (content.h <= 0) return null;
    const track = Rect{ .x = origin[0] + content.w, .y = origin[1], .w = b.minimap_width, .h = content.h };
    const overview_h = @min(track.h, 2 * @as(f32, @floatFromInt(il.lines.len)));
    const max_scroll = @max(0, il.height - content.h);
    const thumb_h = if (max_scroll == 0) overview_h else @max(@min(14, overview_h * 0.5), overview_h * content.h / il.height);
    const pos = if (max_scroll == 0) 0 else (overview_h - thumb_h) * std.math.clamp(node.scroll_y / max_scroll, 0, 1);
    return .{ .track = track, .thumb = .{ .x = track.x, .y = track.y + pos, .w = track.w, .h = thumb_h }, .max_scroll = max_scroll, .overview_h = overview_h };
}

// One short horizontal mark per token group, never one draw per pixel.
// Sample a bounded number of laid-out lines, with no text scanning or
// extra tokenization. Huge single lines cannot dominate a frame.
const max_rows = 512;
const max_spans = 10;
const Span = struct { left: f32, right: f32, kind: syntax.Kind };
pub fn draw(dl: *@import("paint.zig").DisplayList, g: Geometry, il: *const InlineLayout, source: []const u8, ink: Color, palette: syntax.Palette) !void {
    if (source.len == 0 or il.lines.len == 0 or g.overview_h < 1) return;
    const count: usize = @min(max_rows, il.lines.len, @as(usize, @intFromFloat(@floor(g.overview_h))));
    const step = g.overview_h / @as(f32, @floatFromInt(count));
    const area = g.track;
    const left = area.x + 3;
    const limit = area.right() - 3;
    for (0..count) |row| {
        const line_idx = if (count == 1) 0 else @as(usize, @intCast(@as(u64, row) * (il.lines.len - 1) / (count - 1)));
        const line = il.lines[line_idx];
        const y = area.y + @floor(@as(f32, @floatFromInt(row)) * step);
        const scale = 1 / @max(1, line.h * 0.45);
        var spans: [max_spans]Span = undefined;
        var n: usize = 0;
        var budget: usize = 256;
        for (il.frags[line.frag_start..line.frag_end]) |frag| {
            if (budget == 0) break;
            budget -= 1;
            if (frag.kind != .text) continue;
            for (il.glyphs[frag.glyph_start..frag.glyph_end]) |glyph| {
                if (budget == 0) break;
                budget -= 1;
                if (glyph.src >= source.len or std.ascii.isWhitespace(source[glyph.src])) continue;
                const x = left + @floor((frag.x + glyph.x) * scale);
                if (x >= limit) break;
                const right = @min(limit, @max(x + 1, left + @floor((frag.x + glyph.x + glyph.advance) * scale)));
                const kind = if (glyph.src < il.syntax.len) il.syntax[glyph.src] else syntax.Kind.plain;
                if (n != 0 and (n == max_spans or (x <= spans[n - 1].right and kind == spans[n - 1].kind))) {
                    spans[n - 1].right = @max(spans[n - 1].right, right);
                } else {
                    spans[n] = .{ .left = x, .right = right, .kind = kind };
                    n += 1;
                }
            }
        }
        for (spans[0..n]) |span| {
            var color = palette.color(span.kind, ink);
            color.a = @intCast(@as(u16, color.a) * spanAlpha(span.kind) / 255);
            try dl.push(.{ .rect = .{ .rect = .{ .x = span.left, .y = y, .w = span.right - span.left, .h = @max(1, @floor(step * 0.65)) }, .radii = .{}, .color = color } });
        }
    }
    if (g.max_scroll > 0) try dl.push(.{ .rect = .{ .rect = g.thumb, .radii = .{}, .color = Color.rgba(ink.r, ink.g, ink.b, 30) } });
}

fn spanAlpha(kind: syntax.Kind) u16 {
    return if (kind == .plain) 135 else 188;
}

test "minimap reserves text width, uses the editor palette and limits work for large documents" {
    const t = std.testing;
    const ui = try @import("ui.zig").Ui.create(t.allocator, .{ .fonts = try @import("text/font.zig").MockBackend.create(t.allocator) });
    defer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(
        \\<style>body{margin:0}textarea{width:510px;height:96px;white-space:pre;padding:0;border:0;overflow:auto}</style>
        \\<textarea id="editor" minimap data-code-editor data-language="ts" data-syntax-theme="db1234 00ff00 424242 000000 888888 aabbcc bbaaff eeeeee"></textarea>
    );
    ui.resize(600, 200, 1);
    const id = ui.doc.elementById("editor");
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    for (0..800) |_| try bytes.appendSlice(t.allocator, "const x = 'value';\n");
    try ui.ix.setValue(id, bytes.items);
    _ = try ui.update();
    const box = layout.boxOfNode(ui.doc.node(id)).?;
    try t.expectEqual(@as(f32, 390), box.contentBox().w);
    const map = geometry(ui.doc, id, ui.ix.contentOrigin(id).?).?;
    try t.expectEqual(@as(f32, 120), map.track.w);
    var keywords: usize = 0;
    var spans: usize = 0;
    var body_theme = false;
    var slider = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .glyphs and cmd.glyphs.color.eql(Color.hex(0xdb1234))) body_theme = true;
        if (cmd != .rect) continue;
        const r = cmd.rect.rect;
        if (std.meta.eql(r, map.thumb)) slider = true;
        const c = cmd.rect.color;
        if (c.a != 135 and c.a != 188) continue;
        try t.expect(r.x >= map.track.x and r.y >= map.track.y and r.right() <= map.track.right() and r.bottom() <= map.track.bottom());
        spans += 1;
        if (c.eql(Color.rgba(0xdb, 0x12, 0x34, 188))) keywords += 1;
    }
    try t.expect(body_theme and slider);
    try t.expect(keywords >= 95 and spans <= 96 * max_spans);
    try ui.doc.setAttribute(id, "minimap", "false");
    _ = try ui.update();
    try t.expect(geometry(ui.doc, id, ui.ix.contentOrigin(id).?) == null);
    try t.expectEqual(@as(f32, 510), box.contentBox().w);
    try t.expectEqual(@as(f32, 0), reserve("1", 140));
}
