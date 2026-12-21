//! Encode non-text keys for a PTY. Printable text arrives separately via
//! beforeinput so keyboard layouts, composed text and paste use UTF-8.
const std = @import("std");
const Event = @import("events.zig").Event;
const eq = std.mem.eql;

pub fn key(e: *const Event, scratch: *[16]u8) ?[]const u8 {
    return modeKey(e, scratch, false);
}

pub fn modeKey(e: *const Event, scratch: *[16]u8, application_cursor: bool) ?[]const u8 {
    if (e.mods.meta) return null;
    const k = e.key;
    if (e.mods.ctrl and k.len == 1) {
        const c = std.ascii.toUpper(k[0]);
        scratch[@intFromBool(e.mods.alt)] = switch (c) {
            '2' => 0,
            ' ', '@'...'_' => c & 31,
            '?' => 127,
            else => return null,
        };
        if (!e.mods.alt) return scratch[0..1];
        scratch[0] = 0x1b;
        return scratch[0..2];
    }
    if (eq(u8, k, "Enter")) return if (e.mods.alt) "\x1b\r" else "\r";
    if (eq(u8, k, "Tab")) return if (e.mods.shift) "\x1b[Z" else if (e.mods.alt) "\x1b\t" else "\t";
    if (eq(u8, k, "Backspace")) return if (e.mods.alt) "\x1b\x7f" else "\x7f";
    if (eq(u8, k, "Escape")) return if (e.mods.alt) "\x1b\x1b" else "\x1b";
    const modifier: u8 = 1 + @as(u8, @intFromBool(e.mods.shift)) + 2 * @as(u8, @intFromBool(e.mods.alt)) + 4 * @as(u8, @intFromBool(e.mods.ctrl));
    const names = [_][]const u8{ "ArrowUp", "ArrowDown", "ArrowRight", "ArrowLeft", "Home", "End", "F1", "F2", "F3", "F4" };
    for (names, "ABCDHFPQRS", 0..) |name, code, i| if (eq(u8, k, name)) {
        if (modifier == 1) return std.fmt.bufPrint(scratch, "\x1b{c}{c}", .{ @as(u8, if (i >= 6 or application_cursor) 'O' else '['), code }) catch unreachable;
        return std.fmt.bufPrint(scratch, "\x1b[1;{d}{c}", .{ modifier, code }) catch unreachable;
    };
    const numbered = [_][]const u8{ "Insert", "Delete", "PageUp", "PageDown", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12" };
    for (numbered, [_]u8{ 2, 3, 5, 6, 15, 17, 18, 19, 20, 21, 23, 24 }) |name, code| if (eq(u8, k, name)) {
        if (modifier == 1) return std.fmt.bufPrint(scratch, "\x1b[{d}~", .{code}) catch unreachable;
        return std.fmt.bufPrint(scratch, "\x1b[{d};{d}~", .{ code, modifier }) catch unreachable;
    };
    return null;
}

test "PTY keys preserve text input and platform shortcuts" {
    var buf: [16]u8 = undefined;
    var e: Event = .{ .type = .keydown, .target = 0, .key = "c" };
    try std.testing.expect(key(&e, &buf) == null);
    e.mods.meta = true;
    try std.testing.expect(key(&e, &buf) == null);
    e.mods = .{ .ctrl = true };
    try std.testing.expectEqualStrings("\x03", key(&e, &buf).?);
    e.key = "ArrowRight";
    try std.testing.expectEqualStrings("\x1b[1;5C", key(&e, &buf).?);
    e.mods = .{};
    try std.testing.expectEqualStrings("\x1bOC", modeKey(&e, &buf, true).?);
    e.key = "Delete";
    try std.testing.expectEqualStrings("\x1b[3~", key(&e, &buf).?);
    e.key = "F1";
    try std.testing.expectEqualStrings("\x1bOP", key(&e, &buf).?);
}

/// Encode UTF-8 clipboard text for a PTY. Embedded escape controls must
/// not terminate a bracketed paste early. The caller owns the result.
pub fn paste(a: std.mem.Allocator, text: []const u8, bracketed: bool) ![]u8 {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, text.len + if (bracketed) @as(usize, 12) else 0);
    if (bracketed) out.appendSliceAssumeCapacity("\x1b[200~");
    var cr = false;
    while (it.nextCodepointSlice()) |bytes| {
        const skip = cr and bytes[0] == '\n';
        cr = bytes[0] == '\r';
        if (skip or bytes[0] == 0 or bytes[0] == 0x1b or eq(u8, bytes, "\u{9b}")) continue;
        if (cr or bytes[0] == '\n') out.appendAssumeCapacity(if (bracketed) '\n' else '\r') else out.appendSliceAssumeCapacity(bytes);
    }
    if (bracketed) out.appendSliceAssumeCapacity("\x1b[201~");
    return out.toOwnedSlice(a);
}

test "terminal mode, modified keys and paste match the browser terminal" {
    const t = std.testing;
    var buf: [16]u8 = undefined;
    var e: Event = .{ .type = .keydown, .target = 0, .key = "2", .mods = .{ .ctrl = true } };
    try t.expectEqualStrings("\x00", key(&e, &buf).?);
    e.mods.alt = true;
    e.key = "c";
    try t.expectEqualStrings("\x1b\x03", key(&e, &buf).?);
    e.mods = .{ .alt = true };
    e.key = "Enter";
    try t.expectEqualStrings("\x1b\r", key(&e, &buf).?);
    e.key = "Tab";
    try t.expectEqualStrings("\x1b\t", key(&e, &buf).?);
    e.mods = .{ .shift = true, .ctrl = true };
    e.key = "Home";
    try t.expectEqualStrings("\x1b[1;6H", modeKey(&e, &buf, true).?);
    e.key = "PageUp";
    try t.expectEqualStrings("\x1b[5;6~", key(&e, &buf).?);
    const raw = "é猫\r\n🐇\rß\n\x00\x1b[201~\u{9b}201~";
    const plain = try paste(t.allocator, raw, false);
    defer t.allocator.free(plain);
    try t.expectEqualStrings("é猫\r🐇\rß\r[201~201~", plain);
    const framed = try paste(t.allocator, raw, true);
    defer t.allocator.free(framed);
    try t.expectEqualStrings("\x1b[200~é猫\n🐇\nß\n[201~201~\x1b[201~", framed);
    try t.expectError(error.InvalidUtf8, paste(t.allocator, "\xff", false));
}

test "terminal panes keep read-only selection, focus, colors and independent scrollback" {
    const t = std.testing;
    const Ui = @import("ui.zig").Ui;
    const font = @import("text/font.zig");
    const Color = @import("geom.zig").Color;
    const ui = try Ui.create(t.allocator, .{ .fonts = try font.MockBackend.create(t.allocator) });
    ui.owns_fonts = true;
    defer ui.destroy();
    try ui.setHtml(
        \\<style>body{margin:0}textarea{position:absolute;top:8px;width:180px;height:72px;line-height:18px;padding:0;border:0;white-space:pre;overflow:hidden}</style>
        \\<textarea id="left" style="left:8px" readonly wrap="off" data-follow-tail data-gpu-terminal="true"></textarea>
        \\<textarea id="right" style="right:8px" readonly wrap="off" data-follow-tail data-gpu-terminal="true"></textarea>
    );
    ui.resize(400, 96, 1);
    _ = try ui.update();
    const left = ui.doc.elementById("left");
    const right = ui.doc.elementById("right");
    const text = "αβ\nprompt";
    try ui.ix.setViewport(left, text, &.{});
    try ui.ix.setViewport(right, "other", &.{});
    _ = try ui.update();
    ui.ix.pointerDown(11, 14, 0, .{});
    ui.ix.pointerUp(11, 14, 0, .{});
    try t.expectEqual(left, ui.doc.focused);
    try t.expect(ui.ix.setSelectionRange(left, 4, 0));
    for ([_]u32{ 0xc8323f, 0xef6f7c }, 0..) |red, i| {
        const color = Color.hex(red);
        try ui.ix.setViewport(left, text ++ "\nnew", &.{.{ .start = text.len + 1, .end = text.len + 4, .background = color }});
        ui.resize(400 + @as(f32, @floatFromInt(i * 80)), 96, 1);
        _ = try ui.update();
        var painted = false;
        for (ui.dl.cmds.items) |cmd| {
            if (cmd == .rect and cmd.rect.color.eql(color) and cmd.rect.rect.w > 0) painted = true;
        }
        try t.expect(painted);
        const copied = try ui.ix.copySelectionBytes(left, t.allocator);
        defer t.allocator.free(copied);
        try t.expectEqualStrings("αβ", copied);
        try t.expectEqualStrings("other", ui.ix.value(right));
        try t.expectEqual(left, ui.doc.focused);
        ui.ix.pasteText("not terminal output");
        try t.expectEqualStrings(text ++ "\nnew", ui.ix.value(left));
    }
    ui.ix.pointerDown(301, 14, 0, .{});
    ui.ix.pointerUp(301, 14, 0, .{});
    try t.expectEqual(right, ui.doc.focused);
    try t.expectError(error.InvalidRange, ui.ix.setViewport(left, "α", &.{.{ .start = 0, .end = 1 }}));
    try t.expectEqualStrings(text ++ "\nnew", ui.ix.value(left));
}
