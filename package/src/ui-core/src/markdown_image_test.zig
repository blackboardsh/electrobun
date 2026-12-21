const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const events = @import("events.zig");
const atom = @import("markdown_image.zig");
const edit = @import("markdown_edit.zig");
const layout = @import("layout.zig");
const Inline = @import("inline.zig");
const NodeId = @import("dom.zig").NodeId;
const MockBackend = @import("text/font.zig").MockBackend;
const S = []const u8;
const note = "<textarea id='n' markdown='visual' data-markdown-images style='padding:0;border:0;width:320px;height:130px;font-size:14px;line-height:20px;white-space:pre-wrap;overflow-wrap:anywhere'></textarea>";
const token = "![fox](https://example.invalid/fox.png \"Fox\")";
const slot = "slot:note-1";

fn makeUi(html: S) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try MockBackend.create(t.allocator) });
    errdefer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(html);
    ui.resize(500, 380, 1);
    _ = try ui.update();
    return ui;
}

fn canvas(ui: *Ui, id: NodeId) *const Inline.InlineLayout {
    return layout.boxOfNode(ui.doc.node(id)).?.inline_layout.?;
}

fn expectNoImages(ui: *Ui) !void {
    for (ui.dl.cmds.items) |cmd| try t.expect(cmd != .image);
}

fn bind(ui: *Ui, id: NodeId, index: usize, mode: atom.Mode, key: S) !void {
    const item = ui.ix.markdownImages(id, null)[index];
    try t.expect(ui.setMarkdownImage(id, index, item.source.start, item.source.end, mode, key, item.id));
    _ = try ui.update();
}

test "markdown images opt in, ignore escaped and fenced syntax, parse UTF-8 metadata and stay inert" {
    const ui = try makeUi(note ++ "<textarea id='plain' markdown='visual'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const plain = ui.doc.elementById("plain");
    const src =
        \\π ![A \] [B] 🐇](<https://example.invalid/a_(b)> 't\'itle') and [a](https://link.invalid)
        \\\![escaped](https://bad.invalid)
    ;
    const text = src ++ "\n\x60" ++ token ++ "\x60\n~~~\n" ++ token ++ "\n~~~\n" ++
        "![local](file:///private/test) ![slot](" ++ slot ++ ") ![](data:image/png;base64,AA==) ![]() ![broken](partial";
    try ui.images.setPixels(slot, 1, 1, &.{ 255, 0, 0, 255 });
    try ui.ix.setValue(id, text);
    try ui.ix.setValue(plain, token);
    const items = ui.ix.markdownImages(id, null);
    try t.expectEqual(5, items.len);
    try t.expectEqualStrings("A ] [B] 🐇", items[0].source.alt);
    try t.expectEqualStrings("t'itle", items[0].source.title);
    try t.expectEqualStrings("https://example.invalid/a_(b)", items[0].source.url);
    try t.expectEqual("π ".len, items[0].source.start);
    for (items) |item| {
        try t.expect(item.id != 0);
        try t.expectEqualStrings(item.raw, text[item.source.start..item.source.end]);
        try t.expectEqualStrings("", item.slot);
    }
    try t.expectEqual(0, ui.ix.markdownImages(plain, null).len);
    _ = try ui.update();
    try t.expectEqual(0, canvas(ui, plain).markdown_images.len);
    try t.expectEqual(5, canvas(ui, id).markdown_images.len);
    try t.expectEqual(1, canvas(ui, id).markdown_spans.len);
    try t.expect(!canvas(ui, id).markdown_images[0].button.isEmpty());
    for (canvas(ui, id).markdown_images[1..]) |image| try t.expect(image.button.isEmpty());
    try expectNoImages(ui);
    try t.expectEqual(0, ui.images.failed.count());
    try t.expectEqual(1, ui.images.by_url.count());
    try t.expectEqualStrings(text, ui.ix.value(id));
    try t.expect(!atom.external("https://authority@host.invalid/path"));
    try t.expect(!atom.external("https://"));
    try t.expect(!atom.external("http://a b"));
    try t.expect(atom.external("HTTPS://Example.invalid/path?q=1"));
}

test "markdown images use wrapped atoms, retain identical occurrences and reject stale completions" {
    const ui = try makeUi(note);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    try ix.setValue(id, token ++ token);
    _ = try ui.update();
    const state = ix.markdownImages(id, null);
    try t.expectEqual(2, state.len);
    const first = state[0].id;
    const second = state[1].id;
    try t.expect(first != second);
    const il = canvas(ui, id);
    try t.expectEqual(2, il.lines.len);
    try t.expectEqual(token.len, il.visual_starts[1]);
    try t.expectEqual(0, il.glyphs.len);
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len, .loading, "", second));
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len, .loaded, "file:///etc/passwd", first));
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len, .loaded, slot, first));
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len - 1, .loading, "", first));
    try bind(ui, id, 1, .loading, "");
    ix.focus(id, false);
    try t.expect(ix.setSelectionRange(id, token.len, token.len));
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings(token, ix.value(id));
    const remaining = ix.markdownImages(id, null);
    try t.expectEqual(1, remaining.len);
    try t.expectEqual(second, remaining[0].id);
    try t.expectEqual(atom.Mode.loading, remaining[0].mode);
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len, .failed, "", first));
    try t.expect(!ui.setMarkdownImage(id, 1, token.len, 2 * token.len, .failed, "", second));
    try t.expect(ix.markdownCommand(id, "undo"));
    const restored = ix.markdownImages(id, null);
    try t.expectEqual(2, restored.len);
    try t.expect(restored[0].id != first);
    try t.expectEqual(second, restored[1].id);
    const survivor = restored[0].id;
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings(token, ix.value(id));
    try t.expectEqual(survivor, ix.markdownImages(id, null)[0].id);
    try t.expect(!ui.setMarkdownImage(id, 0, 0, token.len, .failed, "", second));
    try t.expect(ix.setSelectionRange(id, 0, 0));
    ix.textInput("雪");
    ix.textInput("猫");
    const moved = ix.markdownImages(id, null);
    try t.expectEqual(survivor, moved[0].id);
    try t.expectEqual("雪猫".len, moved[0].source.start);
    try ui.doc.setAttribute(id, "markdown", "false");
    try t.expectEqual(0, ix.markdownImages(id, null).len);
    try ui.doc.setAttribute(id, "markdown", "visual");
    const toggled = ix.markdownImages(id, null)[0].id;
    try t.expect(toggled != survivor);
    try ui.doc.removeAttribute(id, "data-markdown-images");
    try ui.doc.setAttribute(id, "data-markdown-images", "");
    const fresh = ix.markdownImages(id, null)[0].id;
    try t.expect(fresh != toggled);
    ix.resetEditor(id);
    try t.expect(fresh != ix.markdownImages(id, null)[0].id);
}

test "markdown images fit intrinsic size and caps, paint registered pixels under selection, reflow and release" {
    const ui = try makeUi(note);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    const prefix = "π ";
    const original = prefix ++ token ++ " tail\nok";
    try ix.setValue(id, original);
    ix.focus(id, false);
    const e = try ix.editState(id);
    const start = prefix.len;
    const end = start + token.len;
    try t.expect(ix.setSelectionRange(id, end, start));
    var small_pixels: [50 * 40 * 4]u8 = undefined;
    @memset(&small_pixels, 255);
    try ui.images.setPixels(slot, 50, 40, &small_pixels);
    try bind(ui, id, 0, .loaded, slot);
    try t.expectEqualStrings(original, ix.value(id));
    try t.expectEqual(end, e.anchor);
    try t.expectEqual(start, e.caret);
    try t.expectEqual(0, e.undo.items.len);
    const small = ix.markdownImageBounds(id, 0).?;
    try t.expectEqual(50, small.atom.w);
    try t.expectEqual(40, small.atom.h);
    try t.expect(small.button.isEmpty());
    try t.expect(ix.markdownImageAt(id, small.atom.x + 1, small.atom.y + 1) == null);
    var seen = false;
    var selected = false;
    for (ui.dl.cmds.items) |cmd| {
        switch (cmd) {
            .image => |img| {
                try t.expect(img.rect.eql(small.atom));
                try t.expectEqual(ui.images.by_url.get(slot).?, img.image);
                try t.expectEqual(4, img.radii.tl);
                seen = true;
            },
            .rect => |rect| if (seen and rect.rect.eql(small.atom)) {
                selected = true;
            },
            else => {},
        }
    }
    try t.expect(seen and selected);

    const il = canvas(ui, id);
    const f = il.frags[il.markdown_images[0].fragment.?];
    try t.expect(f.isImage());
    const start_caret = il.caretAt(id, .of(start)).?;
    const middle_caret = il.caretAt(id, .of(start + 5)).?;
    const end_caret = il.caretAt(id, .of(end)).?;
    try t.expectEqual(f.x, start_caret.x);
    try t.expectEqual(f.x, middle_caret.x);
    try t.expectEqual(f.x + f.w, end_caret.x);
    try t.expect(start_caret.h < small.atom.h);
    try t.expectEqual(start, il.offsetAt(id, f.x + 2, f.y + 2).?.int());
    try t.expectEqual(end, il.offsetAt(id, f.x + f.w - 2, f.y + 2).?.int());
    ix.keyDown("ArrowRight", .{});
    try t.expectEqual(end, e.caret);
    ix.keyDown("ArrowLeft", .{});
    try t.expectEqual(start, e.caret);
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqual(start, e.anchor);
    try t.expectEqual(end, e.caret);

    // Replacing pixels under the same key invalidates geometry, not text.
    const pixels = try t.allocator.alloc(u8, 640 * 160 * 4);
    defer t.allocator.free(pixels);
    @memset(pixels, 255);
    try ui.images.setPixels(slot, 640, 160, pixels);
    _ = try ui.update();
    const wide = ix.markdownImageBounds(id, 0).?.atom;
    try t.expectEqual(320, wide.w);
    try t.expectEqual(80, wide.h);
    try t.expect(wide.y > small.atom.y);
    try t.expectEqual(4, canvas(ui, id).lines.len);
    try ui.images.setPixels(slot, 40, 1200, pixels[0 .. 40 * 1200 * 4]);
    _ = try ui.update();
    const tall = ix.markdownImageBounds(id, 0).?.atom;
    try t.expectEqual(20, tall.w);
    try t.expectEqual(600, tall.h);
    try t.expect(canvas(ui, id).caretAt(id, .of(start)).?.h <= 24);
    ui.images.removePixels(slot);
    _ = try ui.update();
    try expectNoImages(ui);
    const removed = ix.markdownImageBounds(id, 0).?;
    try t.expect(!removed.button.isEmpty());
    try t.expectEqual(0, ix.markdownImageAt(id, removed.button.x + 1, removed.button.y + 1).?);
    try ui.images.setPixels(slot, 1, 1, &.{ 0, 255, 0, 255 });
    _ = try ui.update();
    try expectNoImages(ui);
    try t.expectEqualStrings(original, ix.value(id));
}

test "markdown images keep button events separate from selection, focus, links, scroll and clicks" {
    const ui = try makeUi(note ++ "<button id='other'>other</button>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("n");
    const other = ui.doc.elementById("other");
    const text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n" ++ token ++ "\n10\n11\n12";
    try ix.setValue(id, text);
    ix.focus(other, false);
    try t.expect(ix.setSelectionRange(id, 6, 3));
    _ = try ui.update();
    const counts = struct {
        down: usize = 0,
        up: usize = 0,
        click: usize = 0,
        fn record(ctx: ?*anyopaque, event: *const events.Event) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event.type) {
                .pointerdown => c.down += 1,
                .pointerup => c.up += 1,
                .click, .dblclick => c.click += 1,
                else => {},
            }
        }
    };
    var seen = counts{};
    ix.sink = counts.record;
    ix.sink_ctx = &seen;
    const hidden = ix.markdownImageBounds(id, 0).?;
    const x = hidden.button.x + 3;
    try t.expect(ix.markdownImageAt(id, x, hidden.button.y + 3) == null);
    try t.expect(ix.scrollTo(id, 0, 150));
    _ = try ui.update();
    const visible = ix.markdownImageBounds(id, 0).?;
    const y = visible.button.y + 4;
    try t.expectEqual(hidden.button.y - ui.doc.node(id).scroll_y, visible.button.y);
    try t.expectEqual(0, ix.markdownImageAt(id, x, y).?);
    try t.expect(ix.markdownImageAt(id, visible.atom.x + 1, y) == null);
    try t.expect(ix.markdownLinkAt(id, x, y) == null);
    ix.pointerMove(x, y, .{});
    try t.expectEqual(.pointer, ix.cursor);
    ix.pointerDown(x, y, 0, .{});
    ix.pointerMove(x + 5, y + 4, .{});
    ix.pointerUp(x + 5, y + 4, 0, .{});
    try t.expectEqual(1, seen.down);
    try t.expectEqual(1, seen.up);
    try t.expectEqual(0, seen.click);
    try t.expectEqual(other, ui.doc.focused);
    const e = try ix.editState(id);
    try t.expectEqual(6, e.anchor);
    try t.expectEqual(3, e.caret);
    try bind(ui, id, 0, .loading, "");
    const button = ix.markdownImageBounds(id, 0).?.button;
    try t.expect(ix.markdownImageAt(id, button.x + 1, button.y + 1) == null);
    ix.pointerDown(button.x + 1, button.y + 1, 0, .{});
    ix.pointerUp(button.x + 1, button.y + 1, 0, .{});
    try t.expectEqual(other, ui.doc.focused);
    try t.expectEqual(6, e.anchor);
    try t.expectEqual(3, e.caret);
    try bind(ui, id, 0, .failed, "");
    const retry = ix.markdownImageBounds(id, 0).?.button;
    try t.expectEqual(0, ix.markdownImageAt(id, retry.x + 1, retry.y + 1).?);
    try ui.doc.setAttribute(id, "disabled", "");
    try t.expect(ix.markdownImageAt(id, retry.x + 1, retry.y + 1) == null);
    try ui.doc.removeAttribute(id, "disabled");
    try bind(ui, id, 0, .blocked, "");
    try t.expect(ix.markdownImageBounds(id, 0).?.button.isEmpty());
    const fallback = ix.markdownImageBounds(id, 0).?.atom;
    for (0..2) |_| {
        ix.pointerDown(fallback.x + 1, fallback.y + 1, 0, .{});
        ix.pointerUp(fallback.x + 1, fallback.y + 1, 0, .{});
    }
    try t.expectEqualStrings(token, ix.value(id)[e.anchor..e.caret]);
    try t.expectEqualStrings(text, ix.value(id));
}

test "markdown images in narrow tables remain one row and have exact scrolled hit boxes" {
    const ui = try makeUi("<textarea id='n' markdown='visual' data-markdown-images style='padding:0;border:0;width:105px;height:200px;white-space:pre-wrap;font-size:15px;overflow-wrap:anywhere'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("n");
    const src = "| A | B |\n|---|---|\n| text | " ++ token ++ " |\nEnd";
    try ix.setValue(id, src);
    _ = try ui.update();
    const il = canvas(ui, id);
    try t.expectEqual(3, il.lines.len);
    try t.expectEqual(4, il.markdown_boxes.len);
    const cell = il.markdown_boxes[3];
    const box = il.markdown_images[0];
    const f = il.frags[box.fragment.?];
    try t.expect(f.x >= cell.x and f.x + f.w <= cell.x + cell.w);
    try t.expect(f.y >= cell.y and f.y + f.h <= cell.y + cell.h);
    try t.expectEqual(cell.start, il.offsetAt(id, f.x + 2, f.y + 2).?.int());
    try t.expectEqual(cell.end, il.offsetAt(id, f.x + f.w - 2, f.y + 2).?.int());
    try t.expect(ix.scrollTo(id, 80, 0));
    _ = try ui.update();
    const r = ix.markdownImageBounds(id, 0).?.button;
    try t.expectEqual(0, ix.markdownImageAt(id, r.x + r.w / 2, r.y + r.h / 2).?);
}

test "markdown images replace atomically through IME, partial ranges and UTF-8 edits" {
    const ui = try makeUi(note);
    defer ui.destroy();
    const id = ui.doc.elementById("n");
    const ix = &ui.ix;
    const src = "A" ++ token ++ "Z";
    try ix.setValue(id, src);
    ix.focus(id, false);
    _ = try ui.update();
    try t.expect(ix.setSelectionRange(id, 1, 1));
    const initial = ix.markdownImages(id, null)[0].id;
    ix.setComposition("n", 1);
    ix.setComposition("ni", 2);
    ix.textInput("你");
    try t.expectEqualStrings("A你" ++ token ++ "Z", ix.value(id));
    const after = ix.markdownImages(id, null)[0];
    try t.expectEqual(initial, after.id);
    try t.expectEqual("A你".len, after.source.start);
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings(src, ix.value(id));
    try t.expectEqual(initial, ix.markdownImages(id, null)[0].id);
    try t.expect(ix.setSelectionRange(id, 1 + token.len, 1));
    ix.setComposition("a", 1);
    ix.textInput("あ");
    try t.expectEqualStrings("AあZ", ix.value(id));
    try t.expectEqual(0, ix.markdownImages(id, null).len);
    try t.expect(ix.markdownCommand(id, "undo"));
    try t.expectEqualStrings(src, ix.value(id));
    try t.expect(ix.markdownImages(id, null)[0].id != initial);
    for (2..1 + token.len) |i| {
        const caret: u32 = @intCast(i);
        try t.expectEqual(1, try edit.snapWithImages(t.allocator, src, caret, true));
        const replacement = (try edit.edit(t.allocator, src, .{ .anchor = caret, .caret = caret + 1, .images = true }, .insert, "x")).?;
        defer t.allocator.free(replacement.text);
        try t.expectEqualStrings("AxZ", replacement.text);
    }
    const clip = try edit.visible(t.allocator, src, .{ .anchor = 1, .caret = src.len - 1, .images = true });
    defer t.allocator.free(clip);
    try t.expectEqualStrings(token, clip);
}

test "markdown images copy as inert Markdown and replacing identical source revokes consent" {
    const ui = try makeUi(note);
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("n");
    const prefix = "**Head** [label](https://hidden.invalid) ";
    const text = prefix ++ token;
    try ix.setValue(id, text);
    ix.focus(id, false);
    _ = try ui.update();
    const original = ix.markdownImages(id, null)[0].id;
    try bind(ui, id, 0, .loading, "");
    try t.expect(ix.setSelectionRange(id, text.len, 0));
    const copied = try ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(copied);
    try t.expectEqualStrings("Head label " ++ token, copied);
    try ix.setValue(id, text);
    try t.expectEqual(original, ix.markdownImages(id, null)[0].id);
    try t.expect(ix.setSelectionRange(id, text.len, prefix.len));
    ix.pasteText(token);
    try t.expectEqualStrings(text, ix.value(id));
    const pasted = ix.markdownImages(id, null)[0];
    try t.expect(pasted.id != original);
    try t.expectEqual(atom.Mode.initial, pasted.mode);
    try t.expect(!ui.setMarkdownImage(id, 0, prefix.len, text.len, .failed, "", original));
    try ui.doc.setAttribute(id, "markdown", "false");
    try t.expect(ix.setSelectionRange(id, 0, text.len));
    const raw = try ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(raw);
    try t.expectEqualStrings(text, raw);
}
