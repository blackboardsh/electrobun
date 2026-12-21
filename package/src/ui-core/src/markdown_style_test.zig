const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const layout = @import("layout.zig");
const text = @import("inline.zig");
const Color = @import("geom.zig").Color;
const mock = @import("text/font.zig").MockBackend;

const base = "border:0;padding:0;width:320px;height:350px;white-space:pre-wrap;overflow-wrap:anywhere;font-size:14px;line-height:24px;--markdown-layout:blocks;";
const tasks = "--markdown-task-size:16px;--markdown-task-gap:7px;--markdown-task-decoration:none;--markdown-block-gap:1em;accent-color:#e06020;--markdown-quote-width:4px;--markdown-quote-gap:15px;--markdown-quote-color:#8397ab;";
const table = "--markdown-table-layout:fixed;--markdown-table-header-align:center;--markdown-cell-padding-inline:10px;--markdown-cell-padding-block:6px;--markdown-cell-gap:14px;--markdown-table-header-background:#112233;";

fn setup(comptime css: []const u8, src: []const u8) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try mock.create(t.allocator) });
    errdefer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml("<textarea id='n' markdown='visual' style='" ++ base ++ css ++ "'></textarea>");
    ui.resize(540, 480, 1);
    try ui.ix.setValue(ui.doc.elementById("n"), src);
    _ = try ui.update();
    return ui;
}

fn content(ui: *Ui) *const text.InlineLayout {
    return layout.boxOfNode(ui.doc.node(ui.doc.elementById("n"))).?.inline_layout.?;
}

fn close(want: f32, actual: f32) !void {
    try t.expectApproxEqAbs(want, actual, 0.01);
}

test "markdown block metrics map the task hit box and preserve explicit strike" {
    const src = "- [ ] one\n- [x] two ~~gone~~\n\n> regular *em*";
    const ui = try setup(tasks, src);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("n");
    const origin = ix.contentOrigin(id).?;
    const il = content(ui);
    try t.expectEqual(4, il.lines.len);
    try close(38, il.lines[1].y);
    try close(14, il.lines[2].h);
    try close(90, il.lines[3].y);
    try close(23, il.caretAt(id, text.TextOffset.of(6)).?.x);
    try t.expectEqual(.unchecked, il.frags[0].marker);
    const rect = il.markerRect(il.frags[0]);
    try close(16, rect.w);
    var normal = false;
    var struck = false;
    var quote = false;
    var em = false;
    for (il.frags) |f| {
        if (f.text_start == std.mem.find(u8, src, "two").?) normal = !f.style.text_decoration.line_through;
        if (f.text_start == std.mem.find(u8, src, "gone").?) struck = f.style.text_decoration.line_through;
        if (f.text_start == std.mem.find(u8, src, "regular").?) {
            quote = f.style.font_style == .normal and f.style.color.eql(Color.rgb(0x83, 0x97, 0xab));
            try close(19, f.x);
        }
        if (f.text_start == std.mem.find(u8, src, "em").?) em = f.style.font_style == .italic;
    }
    try t.expect(normal and struck and quote and em);
    const x = origin[0] + rect.x;
    const y = origin[1] + rect.y + rect.h / 2;
    ix.pointerDown(x + rect.w + 2, y, 0, .{});
    ix.pointerUp(x + rect.w + 2, y, 0, .{});
    try t.expectEqualStrings(src, ix.value(id));
    _ = try ui.update();
    ix.pointerDown(x + rect.w - 1, y, 0, .{});
    ix.pointerUp(x + rect.w - 1, y, 0, .{});
    try t.expect(std.mem.startsWith(u8, ix.value(id), "- [x] one"));
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings(src, ix.value(id));
}

test "markdown table header defaults respect explicit alignment, padding and links" {
    const src = "| Title | [Details](https://example.invalid/) | OK |\n| --- | :--- | ---: |\n| α | | b |";
    const ui = try setup(table, src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const origin = ui.ix.contentOrigin(id).?;
    const il = content(ui);
    const cells = il.markdown_boxes;
    try t.expectEqual(6, cells.len);
    for (cells) |box| {
        // A collapsed grid shares internal borders. Only the last cell
        // contains the right edge in its hit area.
        const outer: f32 = if (box.last_col) 1 else 0;
        try close(319.0 / 3.0, box.w - outer);
        try close(if (box.last_row) 52 else 51, box.h);
        const caret = il.caretAt(id, text.TextOffset.of(box.start)).?;
        try close(24, caret.h);
        try close(box.text_x, caret.x);
        try close(box.y + 6.5, caret.y);
        const first = if (box.frag_start < box.frag_end) il.frags[box.frag_start].text_start else box.start;
        try t.expectEqual(first, il.offsetAt(id, box.x + 1, box.y + 1).?.int());
    }
    try t.expect(cells[0].text_x > 12);
    try close(cells[1].x + 11, cells[1].text_x);
    try t.expect(cells[2].text_x > cells[2].x + 65);
    const x = origin[0] + cells[1].text_x + 1;
    try t.expectEqualStrings("https://example.invalid/", ui.ix.markdownLinkAt(id, x, origin[1] + 10).?);
    try t.expect(ui.ix.markdownLinkAt(id, x, origin[1] + 44) == null);
    try t.expect(ui.ix.markdownLinkAt(id, x, origin[1] + 2) == null);
    try t.expectEqualStrings(src, ui.ix.value(id));
}

test "markdown metric overrides reflow soft wraps and preserve the source selection" {
    const src = "- [x] one two three four five six seven eight nine ten eleven twelve thirteen fourteen";
    const ui = try setup(tasks, src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    try t.expect(ui.ix.setSelectionRange(id, 6, 13));
    try t.expect(content(ui).lines.len > 1);
    for (content(ui).lines[1..]) |row| try close(23, row.x);
    try ui.doc.setAttribute(id, "style", base ++ tasks ++ "--markdown-task-gap:20px;");
    _ = try ui.update();
    const il = content(ui);
    try close(36, il.caretAt(id, text.TextOffset.of(6)).?.x);
    for (il.lines[1..]) |row| try close(36, row.x);
    const state = try ui.ix.editState(id);
    try t.expectEqual(6, state.anchor);
    try t.expectEqual(13, state.caret);
    try t.expectEqualStrings(src, ui.ix.value(id));
}

test "markdown fixed columns wrap words, long links and vertical caret independently" {
    const src = "| Header | Other |\n| --- | --- |\n| [first second third fourth fifth sixth](https://example.invalid/) | OK |\n| longunbrokenwordmorethanonecell | next |";
    const ui = try setup(table, src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    const il = content(ui);
    const cells = il.markdown_boxes;
    try t.expectEqual(6, cells.len);
    for (cells) |cell| try close(if (cell.last_col) 160.5 else 159.5, cell.w);
    try t.expect(cells[2].h > 51);
    try close(cells[2].h, cells[3].h);
    try t.expect(cells[4].h > 52);
    try close(320, il.width);
    const origin = ix.contentOrigin(id).?;
    const a = il.caretAt(id, text.TextOffset.of(@intCast(std.mem.find(u8, src, "first").?))).?;
    const b = il.caretAt(id, text.TextOffset.of(@intCast(std.mem.find(u8, src, "sixth").?))).?;
    try t.expect(b.y > a.y);
    try close(a.h, b.h);
    const end = il.offsetAt(id, b.x + 1, b.y + 3).?.int();
    try t.expectEqual(std.mem.find(u8, src, "sixth").?, end);
    try t.expectEqualStrings("https://example.invalid/", ix.markdownLinkAt(id, origin[0] + b.x + 1, origin[1] + b.y + 2).?);
    try t.expectEqual(cells[3].start, il.offsetAt(id, 161, b.y + 3).?.int());
    ix.focus(id, false);
    const start: u32 = @intCast(std.mem.find(u8, src, "first").?);
    try t.expect(ix.setSelectionRange(id, start, start));
    ix.keyDown("ArrowDown", .{});
    const e = try ix.editState(id);
    try t.expect(e.caret > start and e.caret < cells[2].end);
    ix.keyDown("ArrowUp", .{ .shift = true });
    try t.expectEqual(start, e.caret);
    try t.expect(e.anchor > start and e.anchor < cells[2].end);
    try t.expectEqualStrings(src, ix.value(id));
}

test "markdown block paints use live theme colors without moving the selection" {
    const css = tasks ++ "--markdown-task-check-style:stepped;--markdown-task-check-size:8px;--markdown-task-check-color:#ffffff;--markdown-task-shadow-offset:1px;--markdown-task-shadow-color:var(--shadow);";
    const src = "- [x] done\n\n> fine";
    const ui = try setup(css ++ "--shadow:#314151;", src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    const first = content(ui);
    const marker = first.markerRect(first.frags[0]);
    const origin = ix.contentOrigin(id).?;
    var steps: usize = 0;
    var fill = false;
    var shadow = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        const r = cmd.rect;
        if (r.color.eql(Color.rgb(0xe0, 0x60, 0x20))) {
            try close(marker.w, r.rect.w);
            try close(marker.h, r.rect.h);
            fill = true;
        }
        if (r.color.eql(Color.rgb(0x31, 0x41, 0x51))) {
            try close(@round(marker.x + origin[0]) + 1, r.rect.x);
            try close(@round(marker.y + origin[1]) + 1, r.rect.y);
            shadow = true;
        }
        if (r.color.eql(Color.white) and r.rect.w == 2 and r.rect.h == 1) steps += 1;
    }
    try t.expect(fill and shadow);
    try t.expectEqual(7, steps);
    try t.expect(ix.setSelectionRange(id, 7, 9));
    try ui.doc.setAttribute(id, "style", base ++ css ++ "--shadow:#546574;accent-color:#48e368;--markdown-quote-color:#123567;");
    _ = try ui.update();
    var recolored = false;
    var recolored_shadow = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        if (cmd.rect.color.eql(Color.rgb(0x48, 0xe3, 0x68))) recolored = true;
        if (cmd.rect.color.eql(Color.rgb(0x54, 0x65, 0x74))) recolored_shadow = true;
    }
    try t.expect(recolored and recolored_shadow);
    try t.expect(content(ui).frags[content(ui).frags.len - 1].style.color.eql(Color.rgb(0x12, 0x35, 0x67)));
    const state = try ix.editState(id);
    try t.expectEqual(7, state.anchor);
    try t.expectEqual(9, state.caret);
    try t.expectEqualStrings(src, ix.value(id));
}

test "markdown nested quote borders remain visible when the source marker scrolls out" {
    const words = "quoted words ";
    var src: [3 + 120 * words.len]u8 = undefined;
    @memcpy(src[0..3], ">> ");
    for (0..120) |i| @memcpy(src[3 + i * words.len ..][0..words.len], words);
    const ui = try setup(tasks ++ "--markdown-quote-border-color:#566879;", &src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const il = content(ui);
    try t.expectEqual(2, il.markdown_quotes.len);
    for (il.markdown_quotes) |i| try close(il.height, il.markerRect(il.frags[i]).h);
    for (il.lines[1..]) |row| try close(38, row.x);
    try t.expect(ui.ix.scrollTo(id, 0, 240));
    _ = try ui.update();
    var rules: usize = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .rect and cmd.rect.color.eql(Color.rgb(0x56, 0x68, 0x79))) {
            const r = cmd.rect.rect;
            try close(4, r.w);
            try t.expect(r.y < 0 and r.bottom() > 350);
            rules += 1;
        }
    }
    try t.expectEqual(2, rules);
}

test "markdown task edges use identical device pixels for selection and clicks" {
    const src = "- [x] picked";
    const ui = try setup(tasks ++ "padding-left:.52px;--markdown-task-size:13px;", src);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    ix.focus(id, false);
    ui.resize(540, 480, 1.25);
    try t.expect(ix.setSelectionRange(id, 2, 5));
    _ = try ui.update();
    const origin = ix.contentOrigin(id).?;
    const il = content(ui);
    const rect = il.markerScreenRect(il.frags[0], origin[0], origin[1], 1.25);
    try close(16, rect.w * 1.25);
    var matching: usize = 0;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd == .rect and cmd.rect.rect.eql(rect)) matching += 1;
    }
    try t.expectEqual(2, matching); // check fill and selection
    const y = rect.y + rect.h / 2;
    ix.pointerDown(rect.right() + 0.01, y, 0, .{});
    ix.pointerUp(rect.right() + 0.01, y, 0, .{});
    try t.expectEqualStrings(src, ix.value(id));
    _ = try ui.update();
    ix.pointerDown(rect.right() - 0.01, y, 0, .{});
    ix.pointerUp(rect.right() - 0.01, y, 0, .{});
    try t.expectEqualStrings("- [ ] picked", ix.value(id));
}
