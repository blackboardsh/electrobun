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
        scratch[0] = switch (c) {
            ' ', '@'...'_' => c & 31,
            '?' => 127,
            else => return null,
        };
        return scratch[0..1];
    }
    if (eq(u8, k, "Enter")) return "\r";
    if (eq(u8, k, "Tab")) return if (e.mods.shift) "\x1b[Z" else "\t";
    if (eq(u8, k, "Backspace")) return if (e.mods.alt) "\x1b\x7f" else "\x7f";
    if (eq(u8, k, "Escape")) return "\x1b";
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
