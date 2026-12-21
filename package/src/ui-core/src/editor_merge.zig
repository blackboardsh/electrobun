//! Parse complete two-way and diff3 conflict regions without normalizing bytes.
const std = @import("std");
const search = @import("editor_search.zig");
const Region = struct { start: usize, current: usize, base: ?usize = null, separator: usize = 0, incoming: usize = 0, end_line: usize = 0, end: usize = 0, width: usize };

pub fn hasMarkers(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "<<<<<<<") or std.mem.indexOf(u8, text, "\n<<<<<<<") != null;
}

pub fn run(a: std.mem.Allocator, text: []const u8, lo: usize, hi: usize, cmd: search.Command, limit: usize) !search.Result {
    var pos: usize = 0;
    var pending: ?Region = null;
    var first: ?Region = null;
    var chosen: ?Region = null;
    var count: usize = 0;
    var ordinal: usize = 0;
    while (pos < text.len) {
        const start = pos;
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        pos = @min(text.len, end + 1);
        const line = std.mem.trimEnd(u8, text[start..end], "\r");
        if (line.len < 7 or std.mem.indexOfScalar(u8, "<|=>", line[0]) == null) continue;
        var width: usize = 1;
        while (width < line.len and line[width] == line[0]) width += 1;
        if (width < 7 or (width < line.len and line[width] != ' ')) continue;
        if (line[0] == '<') {
            if (pending != null) return error.MalformedConflict;
            pending = .{ .start = start, .current = pos, .width = width };
            continue;
        }
        const region = if (pending) |*r| r else continue;
        if (width != region.width) continue;
        switch (line[0]) {
            '|' => {
                if (region.base != null or region.incoming != 0) return error.MalformedConflict;
                region.base = start;
            },
            '=' => {
                if (line.len != width) continue;
                if (region.incoming != 0) return error.MalformedConflict;
                region.separator = start;
                region.incoming = pos;
            },
            '>' => {
                if (region.incoming == 0) return error.MalformedConflict;
                region.end_line = start;
                region.end = pos;
                count += 1;
                if (first == null) first = region.*;
                if (chosen == null and if (cmd == .conflict) start >= hi and region.start >= hi else lo >= region.start and lo < pos and hi <= pos) {
                    chosen = region.*;
                    ordinal = count;
                }
                pending = null;
            },
            else => unreachable,
        }
    }
    if (pending != null) return error.MalformedConflict;
    if (first == null) return error.NoConflict;
    const r = chosen orelse first.?;
    if (cmd == .conflict or chosen == null) return .{ .anchor = r.end, .caret = r.start, .ordinal = if (ordinal == 0) 1 else ordinal, .count = count };
    const left = if (cmd == .incoming) "" else text[r.current .. r.base orelse r.separator];
    const right = if (cmd == .current) "" else text[r.incoming..r.end_line];
    if (r.start + left.len + right.len + text.len - r.end > limit) return error.EditTooLarge;
    const out = try std.mem.concat(a, u8, &.{ text[0..r.start], left, right, text[r.end..] });
    const caret = r.start + left.len + right.len;
    return .{ .anchor = caret, .caret = caret, .count = count, .replaced = 1, .output = out };
}

test "diff3 keeps exact UTF8 and CRLF, skips base, selects next and wraps" {
    const t = std.testing;
    const text = "p\r\n<<<<<<< HEAD\r\nπ\r\n||||||| original\r\nbase\r\n=======\r\nß\r\n>>>>>>> other\r\n<<<<<<< a\n=======\nb\n>>>>>>> b";
    const one = try run(t.allocator, text, 0, 0, .conflict, 512);
    const two = try run(t.allocator, text, one.caret, one.anchor, .conflict, 512);
    try t.expectEqual(2, two.ordinal);
    try t.expectEqual(one, try run(t.allocator, text, two.caret, two.anchor, .conflict, 512));
    for ([_]search.Command{ .current, .incoming, .both }, [_][]const u8{ "π\r\n", "ß\r\n", "π\r\nß\r\n" }) |cmd, expected| {
        const result = try run(t.allocator, text, one.caret, one.anchor, cmd, 512);
        defer t.allocator.free(result.output.?);
        try t.expectEqualStrings(expected, result.output.?[3..result.caret]);
        try t.expectEqualStrings(text[one.anchor..], result.output.?[result.caret..]);
    }
    try t.expectError(error.MalformedConflict, run(t.allocator, "<<<<<<< HEAD\nfoo\n>>>>>>> b", 0, 0, .both, 512));
}

test "selection outside a hunk only navigates and empty sides stay empty" {
    const t = std.testing;
    const text = "before\n<<<<<<<< left\n========\nright\n>>>>>>>> right\nafter\n";
    const selected = try run(t.allocator, text, 0, 0, .current, 128);
    try t.expect(selected.output == null);
    const result = try run(t.allocator, text, selected.caret, selected.anchor, .current, 128);
    defer t.allocator.free(result.output.?);
    try t.expectEqualStrings("before\nafter\n", result.output.?);
    try t.expectError(error.EditTooLarge, run(t.allocator, text, 8, 8, .incoming, 4));
    try t.expectError(error.MalformedConflict, run(t.allocator, "<<<<<<< start\n<<<<<<< nested\n=======\n>>>>>>> end", 0, 0, .current, 120));
    try t.expectError(error.NoConflict, run(t.allocator, "hello\n=======\n", 0, 0, .current, 100));
}
