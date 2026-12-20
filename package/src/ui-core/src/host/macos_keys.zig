//! macOS virtual key codes shared by AppKit and Electrobun GPU UI views.
//! Named keys bypass text insertion. Printable keys still go through the IME.
const std = @import("std");

pub fn namedKey(code: u32) ?[]const u8 {
    return switch (code) {
        36, 76 => "Enter",
        48 => "Tab",
        51 => "Backspace",
        53 => "Escape",
        117 => "Delete",
        115 => "Home",
        119 => "End",
        116 => "PageUp",
        121 => "PageDown",
        123 => "ArrowLeft",
        124 => "ArrowRight",
        125 => "ArrowDown",
        126 => "ArrowUp",
        122 => "F1",
        120 => "F2",
        99 => "F3",
        118 => "F4",
        96 => "F5",
        97 => "F6",
        98 => "F7",
        100 => "F8",
        101 => "F9",
        109 => "F10",
        103 => "F11",
        111 => "F12",
        105 => "F13",
        107 => "F14",
        113 => "F15",
        106 => "F16",
        64 => "F17",
        79 => "F18",
        80 => "F19",
        90 => "F20",
        else => null,
    };
}

test "Mac hardware keys produce DOM key names for both GPU hosts" {
    const codes = [_]u32{ 0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A };
    for (codes, 1..) |code, i| {
        var name: [3]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name, "F{d}", .{i}), namedKey(code).?);
    }
    try std.testing.expectEqualStrings("ArrowDown", namedKey(125).?);
    try std.testing.expectEqualStrings("Enter", namedKey(76).?);
    try std.testing.expect(namedKey(0) == null);
    try std.testing.expect(namedKey(49) == null);
}
