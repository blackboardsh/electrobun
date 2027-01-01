const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const MockBackend = @import("text/font.zig").MockBackend;
const search = @import("editor_search.zig");
const primary: @import("events.zig").Modifiers = if (@import("builtin").os.tag.isDarwin()) .{ .meta = true } else .{ .ctrl = true };

fn makeUi(html: []const u8) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try MockBackend.create(t.allocator) });
    errdefer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(html);
    ui.resize(400, 300, 1);
    _ = try ui.update();
    return ui;
}

test "editor read-only markdown link cursor follows glyph hits without changing focus or selection" {
    const ui = try makeUi("<textarea id='doc' readonly data-markdown-links markdown='visual' style='display:block;width:260px;height:90px;cursor:text;white-space:pre-wrap'>[docs](https://a.test) plain\n- [ ] task</textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("doc");
    const at = ix.contentOrigin(id).?;
    const il = @import("layout.zig").boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const link = il.caretAt(id, .of(2)).?;
    const x = at[0] + link.x + 1;
    const y = at[1] + link.y + link.h / 2;
    const query = ui.doc.elementById("find");
    ix.focus(query, false);
    try t.expect(ix.setSelectionRange(id, 1, 5));
    ix.pointerMove(x, y, .{});
    try t.expectEqual(.pointer, ix.cursor);
    ix.pointerMove(x + 160, y, .{});
    try t.expectEqual(.text, ix.cursor);
    try t.expectEqual(query, ui.doc.focused);
    try t.expectEqual([2]u32{ 1, 5 }, (try ix.editState(id)).selection());
    try ui.doc.setAttribute(id, "aria-disabled", "true");
    _ = try ui.update();
    ix.pointerMove(x, y, .{});
    try t.expectEqual(.text, ix.cursor);
}

test "editor reveal centers the first selected line once in either direction, including after layout" {
    const ui = try makeUi("<textarea data-code-editor readonly id='code' style='display:block;width:300px;height:100px;padding:0;border:0;font-size:14px;line-height:20px'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const query = ui.doc.elementById("find");
    const lines = "abc\nabc\nabc\nabc\nabc\nabc\nabc\nabc\nabc\nabc\n";
    const source = lines ++ "🐇\n" ++ lines ++ lines;
    try ix.setValue(id, source);
    const e = try ix.editState(id);
    try t.expect(ix.revealEditorRange(id, 40, 97));
    try t.expectEqual(id, ui.doc.focused);
    _ = try ui.update();
    try t.expectApproxEqAbs(@as(f32, 160), ui.doc.node(id).scroll_y, 0.01);
    try t.expect(ix.scrollTo(id, 0, 30));
    _ = try ui.update();
    try t.expectEqual(@as(f32, 30), ui.doc.node(id).scroll_y);
    try t.expect(ix.revealEditorRange(id, 97, 40));
    try t.expectEqual(@as(u32, 97), e.anchor);
    try t.expectEqual(@as(u32, 40), e.caret);
    try t.expectApproxEqAbs(@as(f32, 160), ui.doc.node(id).scroll_y, 0.01);
    ix.focus(query, true);
    try t.expect(!ix.revealEditorRange(id, 41, 44));
    try t.expect(!ix.revealEditorRange(id, source.len + 1, 44));
    try t.expect(!ix.revealEditorRange(query, 0, 0));
    try t.expectEqual(query, ui.doc.focused);
    try t.expectEqual([2]u32{ 40, 97 }, e.selection());
    try t.expect(ix.revealEditorRange(id, 0, 0));
    try t.expectEqual(@as(f32, 0), ui.doc.node(id).scroll_y);
    try ui.doc.setAttribute(id, "disabled", "");
    try t.expect(!ix.revealEditorRange(id, 40, 40));
}

test "editor commands leave disabled, private and ordinary fields untouched" {
    const ui = try makeUi("<textarea data-code-editor aria-disabled='TRUE' id='blocked'></textarea><textarea data-code-editor data-private id='private'></textarea><textarea id='plain'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const query = ui.doc.elementById("find");
    ix.focus(query, false);
    var status: [80]u8 = undefined;
    for ([_][]const u8{ "blocked", "private", "plain" }) |name| {
        const id = ui.doc.elementById(name);
        try ix.setValue(id, "cat");
        try t.expect(!ix.revealEditorRange(id, 0, 3));
        try t.expectError(error.NoEditor, ix.editorCommand(id, .all, "cat", "dog", false, 100, &status));
        try t.expectEqualStrings("cat", ix.value(id));
        try t.expectEqual(query, ui.doc.focused);
    }
}

test "editor incremental search includes current, preserves query focus and clears the temporary selection" {
    const ui = try makeUi("<textarea data-code-editor id='code'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const query = ui.doc.elementById("find");
    try ix.setValue(id, "cat CAT cat2 cater_cat cat_ 猫cat");
    try ix.setValue(query, "cat");
    try t.expect(ix.setSelectionRange(id, 2, 0));
    ix.focus(query, false);
    const e = try ix.editState(id);
    const opts = search.Options{ .whole_word = true, .keep_focus = true };
    var status: [80]u8 = undefined;
    try t.expectEqualStrings("1 of 2", try ix.editorCommandWithOptions(id, .preview, "cat", "", .{ .whole_word = true }, 100, &status));
    try t.expectEqual([2]u32{ 0, 3 }, e.selection());
    try t.expect(e.search_preview);
    try t.expectEqualStrings("2 of 2", try ix.editorCommandWithOptions(id, .previous, "cat", "", opts, 100, &status));
    try t.expectEqual([2]u32{ 4, 7 }, e.selection());
    try t.expectEqualStrings("1 of 2", try ix.editorCommandWithOptions(id, .next, "cat", "", opts, 100, &status));
    try t.expectEqualStrings("No matches", try ix.editorCommandWithOptions(id, .preview, "cats", "", opts, 100, &status));
    try t.expect(!e.search_preview and e.anchor == e.caret);
    try t.expectEqualStrings("1 of 1", try ix.editorCommandWithOptions(id, .preview, "CAT", "", .{ .whole_word = true, .exact = true }, 100, &status));
    try t.expectEqualStrings("", try ix.editorCommand(id, .preview, "", "", false, 100, &status));
    try t.expectEqual([2]u32{ 4, 4 }, e.selection());
    try t.expect(!e.search_preview);
    try t.expectEqual(query, ui.doc.focused);
    try t.expectEqualStrings("cat", ix.value(query));
    try t.expectEqual(@as(usize, 0), e.undo.items.len);
}

test "editor whole-word select all preserves document order, makes one edit and restores all selections on undo" {
    const ui = try makeUi("<textarea data-code-editor id='code'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const source = "cat Cat cat0 CAT _cat";
    try ix.setValue(id, source);
    try t.expect(ix.setSelectionRange(id, 4, 7));
    ix.focus(ui.doc.elementById("find"), false);
    var status: [80]u8 = undefined;
    const opts = search.Options{ .whole_word = true };
    try t.expectEqualStrings("2 of 3", try ix.editorCommandWithOptions(id, .select_all, "cat", "", opts, 100, &status));
    const e = try ix.editState(id);
    try t.expectEqual(id, ui.doc.focused);
    try t.expectEqual([2]u32{ 4, 7 }, e.selection());
    try t.expectEqual(@as(usize, 2), e.secondary.items.len);
    const copied = try ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(copied);
    try t.expectEqualStrings("cat\nCat\nCAT", copied);
    ix.textInput("🐇");
    try t.expectEqualStrings("🐇 🐇 cat0 🐇 _cat", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(source, ix.value(id));
    try t.expectEqual(@as(usize, 2), e.secondary.items.len);
    try t.expectEqual([2]u32{ 4, 7 }, e.selection());
    try t.expectEqualStrings("Replaced 3", try ix.editorCommandWithOptions(id, .all, "cat", "x", opts, 100, &status));
    try t.expectEqualStrings("x x cat0 x _cat", ix.value(id));
}

test "editor whole-word search allows a valid overlap after a rejected hit and bounds captured ranges" {
    const opts = search.Options{ .whole_word = true };
    const r = try search.runWithOptions(t.allocator, "xa-a-a", 0, 0, .preview, "a-a", "", opts, 100, null);
    try t.expectEqual(@as(usize, 3), r.anchor);
    try t.expectEqual(@as(usize, 1), r.count);
    var matches = search.Matches{ .limit = 1 };
    defer matches.ranges.deinit(t.allocator);
    try t.expectError(error.EditTooLarge, search.runWithOptions(t.allocator, "a a", 0, 0, .select_all, "a", "", opts, 100, &matches));
}

test "editor maxlength counts UTF-16 units and preserves the selection when no scalar fits" {
    const ui = try makeUi("<input id='q' maxlength='4'><input id='zero' maxlength='0'><textarea id='plain' maxlength='invalid'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("q");
    ix.focus(id, false);
    ix.pasteText("é🐇雪X");
    try t.expectEqualStrings("é🐇雪", ix.value(id));
    const e = try ix.editState(id);
    try t.expect(ix.setSelectionRange(id, 2, 0));
    const before = e.undo.items.len;
    ix.textInput("🐇");
    try t.expectEqualStrings("é🐇雪", ix.value(id));
    try t.expectEqual(before, e.undo.items.len);
    try t.expectEqual([2]u32{ 0, 2 }, e.selection());
    ix.textInput("昼夜");
    try t.expectEqualStrings("昼🐇雪", ix.value(id));
    ix.focus(ui.doc.elementById("zero"), false);
    ix.textInput("a");
    try t.expectEqualStrings("", ix.value(ui.doc.focused));
    ix.focus(ui.doc.elementById("plain"), false);
    ix.pasteText("雪\n🐇");
    try t.expectEqualStrings("雪\n🐇", ix.value(ui.doc.focused));
}

test "editor maxlength clips composition drafts and commits to valid UTF-8 boundaries" {
    const ui = try makeUi("<input id='q' maxlength='3'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("q");
    ix.focus(id, false);
    const e = try ix.editState(id);
    ix.setComposition("🐇雪A", 1);
    try t.expectEqualStrings("🐇雪", ix.value(id));
    try t.expectEqual([2]u32{ 0, 7 }, e.composing.?);
    try t.expectEqual(@as(u32, 0), e.caret);
    ix.setComposition("é", 99);
    try t.expectEqual([2]u32{ 0, 2 }, e.composing.?);
    try t.expectEqual(@as(u32, 2), e.caret);
    ix.textInput("é🐇X");
    try t.expectEqualStrings("é🐇", ix.value(id));
    try t.expectEqual(@as(u32, 6), e.caret);
    try t.expect(e.composing == null);
    ix.setComposition("A", 1);
    try t.expect(e.composing == null);
    try t.expectEqualStrings("é🐇", ix.value(id));
}

test "editor maxlength keeps multi-edits and replacements atomic and retains independent host byte limits" {
    const ui = try makeUi("<textarea data-code-editor id='code' maxlength='4'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    try ix.setValue(id, "é é");
    var status: [80]u8 = undefined;
    _ = try ix.editorCommand(id, .select_all, "é", "", false, 100, &status);
    const e = try ix.editState(id);
    ix.textInput("🐇");
    try t.expectEqualStrings("é é", ix.value(id));
    try t.expectError(error.EditTooLarge, ix.editorCommand(id, .all, "é", "🐇", false, 100, &status));
    try t.expectEqual(@as(usize, 0), e.undo.items.len);
    try ui.doc.setAttribute(id, "maxlength", "5");
    ix.textInput("🐇");
    try t.expectEqualStrings("🐇 🐇", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectError(error.EditTooLarge, ix.applyEditorCompletion(id, "é é", "🐇 🐇", 9, 8));
    try ix.applyEditorCompletion(id, "é é", "🐇 🐇", 9, 9);
    try t.expectError(error.EditTooLarge, ix.setEditorSuggestion(id, "🐇 🐇", 9, "a"));
    try t.expectError(error.EditTooLarge, ix.applyEditorFormat(id, "🐇 🐇", "🐇  🐇", 100));
    try ui.doc.setAttribute(id, "maxlength", "2");
    try ix.applyEditorFormat(id, "🐇 🐇", "🐇🐇", 100);
    try t.expectEqualStrings("🐇🐇", ix.value(id));
}

test "editor regex decorations never become editable ranges, clear independently, and close preserves all selections" {
    const ui = try makeUi("<textarea data-code-editor id='code'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const query = ui.doc.elementById("find");
    const source = "x12 x3 x456";
    try ix.setValue(id, source);
    ix.focus(query, false);
    const e = try ix.editState(id);
    const opts = search.Options{ .regex = true };
    var status: [80]u8 = undefined;
    const pattern = "x(\\d+)";
    try t.expectEqualStrings("1 of 3", try ix.editorCommandWithOptions(id, .preview, pattern, "", opts, 100, &status));
    try t.expectEqual(@as(usize, 3), e.search_hits.items.len);
    try t.expectEqual(@as(usize, 0), e.secondary.items.len);
    const copied = try ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(copied);
    try t.expectEqualStrings("x12", copied);
    _ = try ix.editorCommand(id, .clear, "", "", false, 100, &status);
    try t.expect(!e.search_preview and e.search_hits.items.len == 0);
    try t.expectEqual([2]u32{ 0, 3 }, e.selection());
    try t.expectEqual(query, ui.doc.focused);
    _ = try ix.editorCommandWithOptions(id, .preview, pattern, "", opts, 100, &status);
    try t.expectError(error.InvalidRegex, ix.editorCommandWithOptions(id, .preview, "[", "", opts, 100, &status));
    try t.expect(!e.search_preview and e.search_hits.items.len == 0 and e.anchor == e.caret);
    try t.expectEqual(query, ui.doc.focused);
    _ = try ix.editorCommandWithOptions(id, .select_all, pattern, "", opts, 100, &status);
    _ = try ix.editorCommand(id, .clear, "", "", false, 100, &status);
    try t.expectEqual(@as(usize, 2), e.secondary.items.len);
    ix.textInput("z");
    try t.expectEqualStrings("z z z", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(source, ix.value(id));
    _ = try ix.editorCommandWithOptions(id, .preview, pattern, "", opts, 100, &status);
    try t.expectEqualStrings("Replaced 3", try ix.editorCommandWithOptions(id, .all, pattern, "($1)", opts, 100, &status));
    try t.expectEqualStrings("(12) (3) (456)", ix.value(id));
    try t.expect(!e.search_preview and e.search_hits.items.len == 0);
    _ = try ix.editorCommand(id, .preview, "1", "", false, 100, &status);
    ix.resetEditor(id);
    try t.expect(!e.search_preview and e.search_hits.items.len == 0);
}

test "editor search bounds decorations without truncating match count or navigation" {
    var matches = search.Matches{ .limit = 2, .decorations = true };
    defer matches.ranges.deinit(t.allocator);
    const r = try search.runWithOptions(t.allocator, "a a a a", 4, 5, .next, "a", "", .{}, 100, &matches);
    try t.expect(r.count == 4 and r.ordinal == 4 and r.anchor == 6 and r.caret == 7);
    try t.expectEqual(@as(usize, 2), matches.ranges.items.len);
}

test "editor gutter wraps visual rows without splitting UTF-8 source lines or indentation" {
    const base = "display:block;height:200px;padding:0 0 0 56px;border:0;font-size:12px;line-height:18px;white-space:pre-wrap;overflow-wrap:anywhere;";
    const ui = try makeUi("<textarea id='src' data-code-editor data-initial-caret='start' data-line-numbers data-line-number-gap='20' wrap='soft' style='" ++ base ++ "width:150px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("src");
    const first = "    βeta delta alpha beta gamma delta   \r\n";
    const source = first ++ "\r\n   \r\nfinal\n";
    try ix.setValue(id, source);
    _ = try ui.update();
    const il = @import("layout.zig").boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const blank = std.mem.indexOfScalar(u32, il.code_lines, 1).?;
    try t.expect(blank >= 2);
    try t.expectEqual(il.lines.len, il.code_lines.len);
    try t.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, il.code_lines[blank..]);
    const origin = ix.contentOrigin(id).?;
    const x = origin[0] - 26;
    const y = origin[1] + 9;
    const e = try ix.editState(id);
    ix.pointerDown(x, y + 18, 0, .{});
    ix.pointerUp(x, y + 18, 0, .{});
    try t.expectEqualStrings(first, e.text.items[e.anchor..e.caret]);
    const row = y + il.lines[blank].y;
    ix.pointerDown(x, row, 0, .{});
    ix.pointerUp(x, row, 0, .{});
    try t.expectEqualStrings("\r\n", e.text.items[e.anchor..e.caret]);
    ix.pointerDown(x, row + 18, 0, .{});
    ix.pointerUp(x, row + 18, 0, .{});
    try t.expectEqualStrings("   \r\n", e.text.items[e.anchor..e.caret]);
    ix.pointerDown(x, row + 18, 0, .{});
    ix.pointerUp(x, y + 18, 0, .{});
    try t.expectEqualStrings(first ++ "\r\n   \r\n", e.text.items[e.caret..e.anchor]);
    try ui.doc.setAttribute(id, "style", base ++ "width:392px");
    _ = try ui.update();
    const resized = @import("layout.zig").boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    try t.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, resized.code_lines);
    try t.expectEqualStrings(first ++ "\r\n   \r\n", e.text.items[e.caret..e.anchor]);
    try t.expectEqualStrings(source, ix.value(id));
}

test "editor gutter selects whole UTF-8 rows with blank lines, CRLF, reversed drag, shift and readonly" {
    const ui = try makeUi("<textarea id='src' data-code-editor data-initial-caret='start' data-line-numbers data-line-number-gap='20' readonly style='display:block;width:300px;height:100px;padding:0 0 0 56px;border:0;font-size:12px;line-height:18px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("src");
    const source = "α🐇\r\n\r\n  two\r\n\tthree\r\nfour";
    try ix.setValue(id, source);
    const e = try ix.editState(id);
    try t.expectEqual(0, e.caret);
    _ = try ui.update();
    const origin = ix.contentOrigin(id).?;
    const x = origin[0] - 26;
    const y = origin[1] + 9;
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings("α🐇\r\n", e.text.items[e.anchor..e.caret]);
    ix.pointerDown(x, y + 18, 0, .{});
    ix.pointerUp(x, y + 18, 0, .{});
    try t.expectEqualStrings("\r\n", e.text.items[e.anchor..e.caret]);
    ix.pointerDown(x, y + 54, 0, .{});
    ix.pointerMove(x + 81, y + 36, .{});
    try t.expectEqualStrings("  two\r\n\tthree\r\n", e.text.items[e.caret..e.anchor]);
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings(source[0 .. source.len - 4], e.text.items[e.caret..e.anchor]);
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    ix.pointerDown(x, y + 72, 0, .{ .shift = true });
    ix.pointerUp(x, y + 72, 0, .{ .shift = true });
    try t.expectEqualStrings(source, e.text.items[e.anchor..e.caret]);
    ix.textInput("blocked");
    ix.pasteText("blocked");
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings(source, ix.value(id));
    ix.pointerDown(origin[0] + 6, y, 0, .{});
    ix.pointerUp(origin[0] + 6, y, 0, .{});
    try t.expectEqual(e.anchor, e.caret);
}

test "editor gutter ignores horizontal scroll and keeps selections through minimap toggles and resize" {
    const ui = try makeUi("<textarea id='src' data-code-editor data-line-numbers minimap style='display:block;width:360px;height:90px;padding:0 0 0 58px;border:0;font-size:12px;line-height:18px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("src");
    const line = "01234567890123456789012345678901234567890123456789012345678901234567890123456789\n";
    const five = line ++ line ++ line ++ line ++ line;
    const source = five ++ five ++ "target\n" ++ five ++ five ++ five;
    try ix.setValue(id, source);
    _ = try ui.update();
    const e = try ix.editState(id);
    try t.expect(ix.scrollTo(id, 60, 177));
    _ = try ui.update();
    const origin = ix.contentOrigin(id).?;
    const x = origin[0] - 12;
    const y = origin[1] + 9;
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqualStrings("target\n", e.text.items[e.anchor..e.caret]);
    try ui.doc.setAttribute(id, "minimap", "false");
    ui.resize(335, 180, 1.5);
    _ = try ui.update();
    try t.expectEqualStrings("target\n", e.text.items[e.anchor..e.caret]);
    ix.textInput("changed\n");
    try t.expectEqualStrings(five ++ five ++ "changed\n" ++ five ++ five ++ five, ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(source, ix.value(id));
}

test "editor page keys track viewport height, column, readonly selection and boundaries" {
    const ui = try makeUi("<textarea readonly id='src' data-code-editor data-initial-caret='start' style='display:block;width:260px;height:180px;line-height:18px;font-size:12px;padding:0;border:0'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("src");
    const long = "one two\n";
    const row = long ++ long ++ long ++ long;
    try ix.setValue(id, row ++ row ++ "x\n" ++ row ++ row ++ row ++ row);
    _ = try ui.update();
    ix.focus(id, true);
    const e = try ix.editState(id);
    for (0..4) |_| ix.keyDown("ArrowRight", .{});
    ix.keyDown("PageDown", .{});
    try t.expectEqual(8 * long.len + 1, e.caret);
    try t.expect(ui.doc.node(id).scroll_y > 0);
    ix.keyDown("PageDown", .{ .shift = true });
    try t.expectEqual(8 * long.len + 1, e.anchor);
    try t.expectEqual(15 * long.len + 2 + 4, e.caret);
    ix.keyDown("PageUp", .{ .shift = true });
    try t.expectEqual(e.anchor, e.caret);
    ix.keyDown("PageUp", .{});
    try t.expectEqual(4, e.caret);
    try t.expectEqual(@as(f32, 0), ui.doc.node(id).scroll_y);
    ix.keyDown("PageUp", .{});
    try t.expectEqual(0, e.caret);
    for (0..6) |_| ix.keyDown("PageDown", .{});
    try t.expectEqual(e.text.items.len, e.caret);
    try t.expectEqual(0, e.undo.items.len);
}

test "editor CRLF motion, pointer hit testing, selection and deletion keep the line ending atomic" {
    const ui = try makeUi("<textarea id='code' data-code-editor wrap='off' style='display:block;width:350px;height:120px;white-space:pre;padding:0;border:0;font-size:14px;line-height:20px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const head = "  a🐇";
    const body = "\tβ\r\n\r\nend";
    const src = head ++ "\r\n" ++ body;
    try ix.setValue(id, src);
    ix.resetEditor(id);
    ix.focus(id, true);
    _ = try ui.update();
    const e = try ix.editState(id);
    ix.keyDown("End", .{});
    try t.expectEqual(head.len, e.caret);
    try t.expectEqual(5, (try e.editorPosition(t.allocator)).column);
    ix.keyDown("ArrowRight", .{ .shift = true });
    try t.expectEqualStrings("\r\n", e.text.items[e.anchor..e.caret]);
    ix.keyDown("ArrowRight", .{});
    try t.expectEqual(head.len + 2, e.caret);
    ix.keyDown("ArrowLeft", .{});
    try t.expectEqual(head.len, e.caret);
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings(head ++ body, ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings(head ++ body, ix.value(id));
    try t.expectEqual(head.len, e.caret);
    ix.keyDown("z", primary);
    _ = try ui.update();
    const origin = ix.contentOrigin(id).?;
    const x = origin[0] + 300;
    const y = origin[1] + 10;
    ix.pointerDown(x, y, 0, .{});
    ix.pointerUp(x, y, 0, .{});
    try t.expectEqual(head.len, e.caret);
    ix.keyDown("Enter", .{});
    try t.expectEqualStrings(head ++ "\r\n  \r\n" ++ body, ix.value(id));
    try t.expectEqual(head.len + 4, e.caret);
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    ix.keyDown("Home", .{});
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("ArrowRight", .{});
    try t.expectEqual(head.len, e.caret);
}

test "editor CRLF is retained on paste and composition without affecting other fields or splitting maxlength" {
    const ui = try makeUi("<textarea id='cr' data-code-editor></textarea><textarea id='lf' data-code-editor></textarea><textarea id='text'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("cr");
    try ix.setValue(id, "a\r\nb");
    ix.resetEditor(id);
    ix.focus(id, true);
    ix.pasteText("雪\nsun\r\nmoon");
    try t.expectEqualStrings("雪\r\nsun\r\nmoona\r\nb", ix.value(id));
    ix.keyDown("z", primary);
    ix.committedText("x\ny");
    try t.expectEqualStrings("x\r\nya\r\nb", ix.value(id));
    ix.keyDown("z", primary);
    try ui.doc.setAttribute(id, "maxlength", "6");
    ix.pasteText("x\ny");
    try t.expectEqualStrings("xa\r\nb", ix.value(id));
    ix.keyDown("Enter", .{});
    try t.expectEqualStrings("xa\r\nb", ix.value(id));
    for ([_][]const u8{ "lf", "text" }) |name| {
        const other = ui.doc.elementById(name);
        try ix.setValue(other, "a\nb");
        ix.focus(other, true);
        try t.expect(ix.setSelectionRange(other, 0, 0));
        ix.pasteText("x\r\ny");
        try t.expectEqualStrings("x\nya\nb", ix.value(other));
    }
}

test "editor retained CRLF survives multi-caret newline, deletion, distributed paste and undo" {
    const ui = try makeUi("<textarea id='code' data-code-editor></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const src = "x\r\nx\r\nend";
    try ix.setValue(id, src);
    ix.resetEditor(id);
    ix.focus(id, true);
    ix.keyDown("d", primary);
    ix.keyDown("d", primary);
    ix.keyDown("ArrowRight", .{});
    const e = try ix.editState(id);
    try t.expectEqual(1, e.secondary.items.len);
    ix.keyDown("Enter", .{});
    try t.expectEqualStrings("x\r\n\r\nx\r\n\r\nend", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    ix.keyDown("Delete", .{});
    try t.expectEqualStrings("xxend", ix.value(id));
    ix.keyDown("z", primary);
    ix.pasteText("α\nβ");
    try t.expectEqualStrings("xα\r\nxβ\r\nend", ix.value(id));
    ix.keyDown("z", primary);
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("Backspace", .{});
    try t.expectEqualStrings("xxend", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    try t.expectEqual(1, e.secondary.items.len);
}

test "editor keyboard word selection, deletion, line boundaries and undo follow the host platform" {
    const ui = try makeUi("<textarea id='code' data-code-editor></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const src = "alpha beta\r\nsecond";
    try ix.setValue(id, src);
    ix.resetEditor(id);
    ix.focus(id, true);
    const e = try ix.editState(id);
    const word: @import("events.zig").Modifiers = if (primary.meta) .{ .alt = true } else .{ .ctrl = true };
    if (primary.meta) ix.keyDown("ArrowRight", primary) else ix.keyDown("End", .{});
    try t.expectEqual(10, e.caret);
    var extend = word;
    extend.shift = true;
    ix.keyDown("ArrowLeft", extend);
    try t.expectEqualStrings("beta", e.text.items[e.caret..e.anchor]);
    ix.keyDown("ArrowRight", .{});
    ix.keyDown("Backspace", word);
    try t.expectEqualStrings("alpha \r\nsecond", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(src, ix.value(id));
    if (primary.meta) {
        ix.keyDown("Backspace", primary);
        try t.expectEqualStrings("\r\nsecond", ix.value(id));
        ix.keyDown("z", primary);
        try t.expectEqualStrings(src, ix.value(id));
    }
}

test "editor vertical motion resolves dirty rows after undo without waiting for a paint" {
    const ui = try makeUi("<textarea id='code' data-code-editor wrap='off' style='display:block;width:300px;height:180px;white-space:pre;padding:0;border:0;font-size:12px;line-height:18px'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    const row = "one two\r\n";
    const four = row ++ row ++ row ++ row;
    const src = four ++ four ++ four ++ four ++ four;
    try ix.setValue(id, src);
    ix.resetEditor(id);
    ix.focus(id, true);
    _ = try ui.update();
    const e = try ix.editState(id);
    try t.expect(ix.setSelectionRange(id, 0, 3));
    ix.keyDown("Delete", .{});
    _ = try ui.update();
    ix.keyDown("z", primary);
    ix.keyDown("Home", .{});
    try t.expect(ui.doc.node(id).flags.text_dirty);
    ix.keyDown("PageDown", .{});
    try t.expectEqual(row.len * 8, e.caret);
    try t.expect(!ui.doc.node(id).flags.text_dirty);
    try t.expect(ui.doc.needs_paint);
    try t.expect(try ui.update());

    // Inserting a row and navigating or adding a second caret in the
    // same frame must use the new line starts in both directions.
    try t.expect(ix.setSelectionRange(id, 0, 0));
    ix.pasteText("αβ\r\n");
    ix.keyDown("ArrowDown", .{});
    try t.expectEqual("αβ\r\n".len + row.len, e.caret);
    try t.expect(ix.setSelectionRange(id, 0, 0));
    ix.pasteText("a\r\n");
    ix.keyDown("ArrowDown", .{ .alt = true, .ctrl = !primary.meta, .meta = primary.meta });
    try t.expectEqual(1, e.secondary.items.len);
    try t.expectEqual("a\r\nαβ\r\n".len, e.caret);
}

test "line clipboard shortcut preserves editor boundaries and writes CRLF once per line" {
    const Clipboard = struct {
        text: [80]u8 = undefined,
        length: usize = 0,
        count: usize = 0,
        fn write(ctx: ?*anyopaque, value: []const u8) void {
            const cb: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(cb.text[0..value.len], value);
            cb.length = value.len;
            cb.count += 1;
        }
    };
    var cb = Clipboard{};
    const ui = try makeUi("<textarea id='code' data-code-editor></textarea><textarea id='plain'></textarea><textarea id='readonly' data-code-editor readonly></textarea><textarea id='secret' data-code-editor data-private></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    ix.host = .{ .ctx = &cb, .clipboard_write = Clipboard.write };
    const id = ui.doc.elementById("code");
    const source = "start\r\n猫\r\nend";
    try ix.setValue(id, source);
    ix.focus(id, false);
    try t.expect(ix.setSelectionRange(id, 7, 7));
    ix.keyDown("c", primary);
    try t.expectEqualStrings("猫\r\n", cb.text[0..cb.length]);
    const e = try ix.editState(id);
    try e.secondary.append(t.allocator, .{ .anchor = 10, .caret = 10 });
    ix.keyDown("x", primary);
    try t.expectEqualStrings("猫\r\n", cb.text[0..cb.length]);
    try t.expectEqualStrings("start\r\nend", ix.value(id));
    ix.keyDown("z", primary);
    try t.expectEqualStrings(source, ix.value(id));
    try t.expectEqual(@as(usize, 1), e.secondary.items.len);
    ix.keyDown("l", primary);
    try t.expectEqual([2]u32{ 7, 12 }, e.selection());
    try t.expectEqual(@as(usize, 0), e.secondary.items.len);
    var shifted = primary;
    shifted.shift = true;
    ix.keyDown("K", shifted);
    try t.expectEqualStrings("start\r\nend", ix.value(id));
    for ([_][]const u8{ "plain", "readonly", "secret" }) |name| {
        const field = ui.doc.elementById(name);
        try ix.setValue(field, source);
        ix.focus(field, false);
        try t.expect(ix.setSelectionRange(field, 7, 7));
        ix.keyDown("c", primary);
        ix.keyDown("x", primary);
        try t.expectEqualStrings(source, ix.value(field));
    }
    try t.expectEqual(@as(usize, 2), cb.count);
}

test "editor selection scope survives navigation and atomic replace but never expands after unrelated edits" {
    const ui = try makeUi("<textarea data-code-editor id='code'></textarea>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("code");
    var status: [80]u8 = undefined;
    const opts = search.Options{ .selection_only = true, .preserve_case = true };
    try ix.setValue(id, "cat Cat CAT\r\ncat");
    try t.expect(ix.setSelectionRange(id, 13, 4));
    _ = try ix.editorCommand(id, .scope, "", "", false, 100, &status);
    try t.expectEqualStrings("1 of 2", try ix.editorCommandWithOptions(id, .preview, "cat", "", opts, 100, &status));
    try t.expectEqualStrings("2 of 2", try ix.editorCommandWithOptions(id, .next, "cat", "", opts, 100, &status));
    _ = try ix.editorCommandWithOptions(id, .replace, "cat", "bunny", opts, 100, &status);
    try t.expectEqualStrings("cat Cat BUNNY\r\ncat", ix.value(id));
    try t.expectEqualStrings("1 of 1", try ix.editorCommandWithOptions(id, .preview, "bunny", "", opts, 100, &status));
    _ = try ix.editorCommandWithOptions(id, .all, "cat", "fox", opts, 100, &status);
    try t.expectEqualStrings("cat Fox BUNNY\r\ncat", ix.value(id));
    try ix.setValue(id, "cat cat cat");
    try t.expectError(error.EmptySelection, ix.editorCommandWithOptions(id, .all, "cat", "oops", opts, 100, &status));
    try t.expectEqualStrings("cat cat cat", ix.value(id));
}

test "markdown find searches visible text across inline styles and centers matches without stealing focus" {
    const ui = try makeUi("<textarea id='doc' data-markdown-find markdown='visual' style='display:block;width:260px;height:54px;white-space:pre-wrap'></textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("doc");
    const query = ui.doc.elementById("find");
    const src = "# **猫** [dog](https://hidden.test)\na\nb\nc\nd\ne\nf\ng\nh\n猫 dog";
    try ix.setValue(id, src);
    try t.expect(ix.setSelectionRange(id, 0, 0));
    ix.focus(query, false);
    _ = try ui.update();
    const e = try ix.editState(id);
    var status: [80]u8 = undefined;
    const opts = search.Options{ .keep_focus = true };
    try t.expectEqualStrings("1 of 2", try ix.editorCommandWithOptions(id, .preview, "猫 dog", "", opts, 100, &status));
    try t.expectEqualStrings("猫** [dog", src[e.anchor..e.caret]);
    try t.expect(e.search_preview and e.search_hits.items.len == 2);
    try t.expectEqualStrings("2 of 2", try ix.editorCommandWithOptions(id, .next, "猫 dog", "", opts, 100, &status));
    try t.expectEqualStrings("猫 dog", src[e.anchor..e.caret]);
    _ = try ui.update();
    try t.expect(ui.doc.node(id).scroll_y > 0);
    try t.expectEqualStrings("1 of 2", try ix.editorCommandWithOptions(id, .previous, "猫 dog", "", opts, 100, &status));
    try t.expectEqualStrings("No matches", try ix.editorCommandWithOptions(id, .preview, "hidden", "", opts, 100, &status));
    try t.expectEqual(query, ui.doc.focused);
    try t.expectEqualStrings(src, ix.value(id));
}

test "markdown find exposes source markup in raw mode but never enables code operations" {
    const ui = try makeUi("<textarea id='doc' data-markdown-find>[dog](https://hidden.test)</textarea><input id='find'>");
    defer ui.destroy();
    const ix = &ui.ix;
    const id = ui.doc.elementById("doc");
    ix.focus(ui.doc.elementById("find"), false);
    var status: [80]u8 = undefined;
    try t.expectEqualStrings("1 of 1", try ix.editorCommand(id, .preview, "hidden", "", false, 100, &status));
    const e = try ix.editState(id);
    try t.expectEqualStrings("hidden", ix.value(id)[e.anchor..e.caret]);
    _ = try ix.editorCommand(id, .clear, "", "", false, 100, &status);
    try t.expect(!e.search_preview and e.search_hits.items.len == 0);
    for ([_]search.Command{ .scope, .go, .select_all, .replace, .all, .conflict, .current, .incoming, .both }) |cmd| {
        try t.expectError(error.NoEditor, ix.editorCommand(id, cmd, "dog", "cat", false, 100, &status));
    }
    try t.expect(!ix.revealEditorRange(id, 0, 1));
    try t.expectEqualStrings("[dog](https://hidden.test)", ix.value(id));
}

test "text marks paint on matching glyphs and only opt-in pointer moves receive the label" {
    const Color = @import("geom.zig").Color;
    const patch = @import("patch.zig");
    const ui = try makeUi("<textarea id='field' style='padding:0;border:0;width:220px;height:100px;white-space:pre-wrap'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("field");
    const value = "éA\nBC";
    try ui.ix.setValue(id, value);
    try ui.doc.setAttribute(id, "data-text-marks", "0:2:aa6600:Accent\n2:5:137af4:Multiline:AB\n5:5:88bbcc:Empty");
    _ = try ui.update();
    const origin = ui.ix.contentOrigin(id).?;
    const il = @import("layout.zig").boxOfNode(ui.doc.node(id)).?.inline_layout.?;
    const b = il.caretAt(id, .of(4)).?;
    var event = @import("events.zig").Event{ .type = .pointermove, .target = id, .x = origin[0] + b.x + 1, .y = origin[1] + b.y + b.h / 2 };
    try t.expectEqualStrings(value, patch.inputForEvent(ui, &event).?.value);
    try ui.doc.setAttribute(id, "data-text-mark-hover", "");
    ui.ix.focus(id, false);
    try t.expect(ui.ix.setSelectionRange(id, 2, 5));
    _ = try ui.update();
    try t.expectEqualStrings("Multiline:AB", patch.inputForEvent(ui, &event).?.value);
    try t.expectEqualStrings("Accent", ui.ix.textMarkAt(id, origin[0] + 1, origin[1] + 5).?);
    try t.expect(ui.ix.textMarkAt(id, origin[0] + 190, origin[1] + 5) == null);
    var fills: u32 = 0;
    var underlines: u32 = 0;
    var markers: u32 = 0;
    var selected: bool = false;
    for (ui.dl.cmds.items) |cmd| {
        if (cmd != .rect) continue;
        const c = cmd.rect.color;
        if (c.eql(Color.hex(0x137af4).withAlpha(0.23))) fills += 1;
        if (c.eql(Color.hex(0x137af4))) underlines += 1;
        if (c.eql(Color.hex(0x88bbcc))) markers += 1;
        if (c.eql(Color.rgba(0, 117, 255, 70))) selected = true;
    }
    try t.expect(fills >= 2 and underlines == fills and selected and markers == 1);
    event.type = .input;
    try t.expectEqualStrings(value, patch.inputForEvent(ui, &event).?.value);
    event.type = .pointermove;
    try ui.doc.setAttribute(id, "data-private", "");
    _ = try ui.update();
    try t.expectEqualStrings("", patch.inputForEvent(ui, &event).?.value);
    try t.expect(ui.ix.textMarkAt(id, event.x, event.y) == null);
    try ui.doc.removeAttribute(id, "data-private");
    try ui.doc.removeAttribute(id, "data-text-marks");
    _ = try ui.update();
    try t.expectEqualStrings("", patch.inputForEvent(ui, &event).?.value);
}
