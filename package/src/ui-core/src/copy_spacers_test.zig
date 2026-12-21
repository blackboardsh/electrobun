const std = @import("std");
const t = std.testing;
const Ui = @import("ui.zig").Ui;
const NodeId = @import("dom.zig").NodeId;
const MockBackend = @import("text/font.zig").MockBackend;

const display = "\nπ\r\n\n\n雪\n\nend\n\n";
const source = "π\r\n雪\n\nend";
const spec = "0:1,5:7,15:17";

fn makeUi(html: []const u8) !*Ui {
    const ui = try Ui.create(t.allocator, .{ .fonts = try MockBackend.create(t.allocator) });
    errdefer ui.destroy();
    ui.owns_fonts = true;
    try ui.setHtml(html);
    ui.resize(400, 300, 1);
    _ = try ui.update();
    return ui;
}

fn expectCopy(ui: *Ui, id: NodeId, expected: []const u8) !void {
    const bytes = try ui.ix.copySelectionBytes(id, t.allocator);
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(expected, bytes);
}

test "clipboard removes only selected display spacers and preserves UTF-8, CRLF and real blank lines" {
    const ui = try makeUi("<textarea id='src' readonly data-code-editor data-copy-omit='" ++ spec ++ "'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    try ix.setValue(id, display);
    ix.focus(id, false);
    const e = try ix.editState(id);
    for ([_]struct { u32, u32, []const u8 }{
        .{ 0, display.len, source },
        .{ display.len, 0, source },
        .{ 0, 1, "" },
        .{ 0, 6, "π\r\n" },
        .{ 5, 7, "" },
        .{ 6, 10, "雪" },
        .{ 16, 3, "\r\n雪\n\nend" },
        .{ 10, 12, "\n\n" },
        .{ 11, 16, "\nend" },
        .{ 17, 15, "" },
        .{ 3, 3, "" },
    }) |sample| {
        const anchor, const caret, const expected = sample;
        try t.expect(ix.setSelectionRange(id, anchor, caret));
        try expectCopy(ui, id, expected);
        try t.expectEqual(anchor, e.anchor);
        try t.expectEqual(caret, e.caret);
        try t.expectEqualStrings(display, ix.value(id));
    }
    // Moving the last omission one byte later preserves a source final LF.
    try ui.doc.setAttribute(id, "data-copy-omit", "0:1,5:7,16:17");
    try t.expect(ix.setSelectionRange(id, 0, display.len));
    try expectCopy(ui, id, source ++ "\n");
    try ui.doc.removeAttribute(id, "data-copy-omit");
    try expectCopy(ui, id, display);
}

test "clipboard skips empty selections across the same spacer and readonly cut preserves display" {
    const ui = try makeUi("<textarea id='src' readonly data-code-editor data-copy-omit='" ++ spec ++ "'></textarea>");
    defer ui.destroy();
    const id = ui.doc.elementById("src");
    const ix = &ui.ix;
    try ix.setValue(id, display);
    ix.focus(id, false);
    const e = try ix.editState(id);
    try t.expect(ix.setSelectionRange(id, 10, 6));
    try e.secondary.appendSlice(t.allocator, &.{
        .{ .anchor = 0, .caret = 3 },
        .{ .anchor = 5, .caret = 6 },
        .{ .anchor = 12, .caret = 15 },
        .{ .anchor = 15, .caret = 17 },
    });
    try expectCopy(ui, id, "π\n雪\nend");
    const Clipboard = struct {
        bytes: [64]u8 = undefined,
        len: usize = 0,
        fn write(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.len = text.len;
            @memcpy(self.bytes[0..text.len], text);
        }
    };
    var clipboard = Clipboard{};
    ix.host = .{ .ctx = &clipboard, .clipboard_write = Clipboard.write };
    const primary = @import("events.zig").Modifiers{ .ctrl = true, .meta = true };
    ix.keyDown("c", primary);
    try t.expectEqualStrings("π\n雪\nend", clipboard.bytes[0..clipboard.len]);
    ix.keyDown("a", primary);
    ix.keyDown("x", primary);
    try t.expectEqualStrings(source, clipboard.bytes[0..clipboard.len]);
    try t.expectEqualStrings(display, ix.value(id));
    try ix.setValue(id, "\n\n");
    try ui.doc.setAttribute(id, "data-copy-omit", "0:2");
    ix.keyDown("a", primary);
    try expectCopy(ui, id, "");
    ix.keyDown("c", primary);
    try t.expectEqualStrings(source, clipboard.bytes[0..clipboard.len]);
}

test "clipboard ignores stale or malformed spacer maps and unrelated controls" {
    const ui = try makeUi(
        \\<textarea id="src" readonly data-code-editor></textarea>
        \\<textarea id="editable" data-code-editor></textarea>
        \\<textarea id="plain" readonly></textarea>
        \\<input id="password" type="password">
        \\<textarea id="private" data-code-editor readonly data-private></textarea>
    );
    defer ui.destroy();
    for ([_][]const u8{ "src", "editable", "plain", "password", "private" }) |name| {
        const id = ui.doc.elementById(name);
        try ui.ix.setValue(id, display);
        try t.expect(ui.ix.setSelectionRange(id, 0, display.len));
        try ui.doc.setAttribute(id, "data-copy-omit", spec);
        if (id == ui.doc.elementById("src")) {
            for ([_][]const u8{
                "",            "0:1,",      "0:1,5:",           "+0:1",    "0:1,5:6:7", "0:1,5:5", "0:1,6:5", "0:1,0:1",
                "0:1,6:7,5:6", "0:1,15:18", "0:1,5:4294967296", "0:1,4:5", "0:1,5:8",   "0:2",
            }) |invalid| {
                try ui.doc.setAttribute(id, "data-copy-omit", invalid);
                try expectCopy(ui, id, display);
            }
        } else if (id == ui.doc.elementById("private") or id == ui.doc.elementById("password")) {
            try expectCopy(ui, id, "");
        } else try expectCopy(ui, id, display);
    }
}
