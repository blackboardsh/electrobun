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

// Leave one miniature pixel for each visible monospace column, an
// eight-pixel inset for markers and two pixels of editor caret clearance.
// available already excludes the gutter and the vertical scrollbar.
pub fn reserveEditor(attr: ?[]const u8, available: f32, font_size: f32) f32 {
    const v = attr orelse return 0;
    if (available < 48 or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return 0;
    return @min(120, 8 + @floor((available - 2) / (1 + font_size * 0.602)));
}

pub const Geometry = struct {
    track: Rect,
    thumb: Rect,
    max_scroll: f32,
    overview_h: f32,
    line_h: f32 = 0,
    first: usize = 0,
    column: f32 = 0,

    pub fn centerAt(g: Geometry, y: f32) f32 {
        if (g.line_h == 0) return g.scrollForY(y, g.thumb.h / 2);
        const row = @as(f32, @floatFromInt(g.first)) + @floor((y - g.track.y - g.thumb.h / 2) / 2);
        return std.math.clamp(row * g.line_h, 0, g.max_scroll);
    }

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
    if (b.editor_overview and il.lines.len > 0) {
        const line_h = @max(1, il.lines[0].h);
        const max = @max(0, b.scroll_h - b.paddingBox().h);
        const thumb = @min(track.h, @ceil(content.h / line_h) * 2);
        const extent = @min(track.h, thumb + 2 * max / line_h);
        const offset = if (max == 0) 0 else (extent - thumb) * std.math.clamp(node.scroll_y / max, 0, 1);
        const start = @floor(@max(0, node.scroll_y / line_h - offset / 2));
        return .{
            .track = track,
            .thumb = .{ .x = track.x, .y = track.y + offset, .w = track.w, .h = thumb },
            .overview_h = extent,
            .max_scroll = max,
            .line_h = line_h,
            .first = @min(il.lines.len - 1, @as(usize, @intFromFloat(start))),
            .column = @max(1, @import("style.zig").of(doc, id).font_size * 0.602),
        };
    }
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
const editor_max_spans = 22;
const Span = struct { left: f32, right: f32, kind: syntax.Kind };
pub fn draw(dl: *@import("paint.zig").DisplayList, g: Geometry, il: *const InlineLayout, source: []const u8, ink: Color, palette: syntax.Palette, show_thumb: bool) !void {
    if (source.len == 0 or il.lines.len == 0 or g.overview_h < 1) return;
    const proportional = g.line_h > 0;
    const count: usize = if (proportional)
        @min(1024, il.lines.len - g.first, @as(usize, @intFromFloat(@floor(g.track.h / 2))))
    else
        @min(max_rows, il.lines.len, @as(usize, @intFromFloat(@floor(g.overview_h))));
    if (count == 0) return;
    const step = if (proportional) 2 else g.overview_h / @as(f32, @floatFromInt(count));
    const area = g.track;
    const left = if (proportional) @floor(area.x + 8) else area.x + 3;
    const limit = if (proportional) area.right() else area.right() - 3;
    for (0..count) |row| {
        const line_idx = if (proportional) row + g.first else if (count == 1) 0 else @as(usize, @intCast(@as(u64, row) * (il.lines.len - 1) / (count - 1)));
        const line = il.lines[line_idx];
        const y = area.y + @floor(@as(f32, @floatFromInt(row)) * step);
        const scale = if (proportional) 1 / g.column else 1 / @max(1, line.h * 0.45);
        var spans: [editor_max_spans]Span = undefined;
        const span_limit: usize = if (proportional) editor_max_spans else max_spans;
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
                if (n != 0 and (n == span_limit or (x <= spans[n - 1].right and kind == spans[n - 1].kind))) {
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
            if (proportional) {
                try dl.push(.{ .rect = .{ .rect = .{ .x = span.left, .y = y, .w = span.right - span.left, .h = 1 }, .radii = .{}, .color = color.withAlpha(0.47) } });
                color = color.withAlpha(0.84);
            }
            try dl.push(.{ .rect = .{ .rect = .{ .x = span.left, .y = if (proportional) y + 1 else y, .w = span.right - span.left, .h = @max(1, @floor(step * 0.65)) }, .radii = .{}, .color = color } });
        }
    }
    if (g.max_scroll > 0 and (!proportional or show_thumb)) try dl.push(.{ .rect = .{ .rect = g.thumb, .radii = .{}, .color = Color.rgba(ink.r, ink.g, ink.b, 30) } });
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
