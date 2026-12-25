//! Markdown formatting produces a single UTF-8 byte-range replacement, so
//! the field owns history, IME state and the original document's line endings.
const std = @import("std");
const Edit = @import("code_edit.zig").Edit;
const Allocator = std.mem.Allocator;
const S = []const u8;

const blocks = @import("markdown_blocks.zig");
pub const Command = enum { heading2, codeblock, rule, table, addrow, addcolumn, deleterow, deletecolumn, deletetable, bold, italic, strike, code, link, heading, quote, bullet, ordered, task, undo, redo };

fn inlineEdit(a: Allocator, text: S, anchor: u32, caret: u32, left: S, right: S, link: bool) !Edit {
    const lo = @min(anchor, caret);
    const hi = @max(anchor, caret);
    const selected = text[lo..hi];
    // Toggle the markers around a selection or included in it. A single
    // asterisk must never strip half of bold markup.
    const outside = std.mem.endsWith(u8, text[0..lo], left) and std.mem.startsWith(u8, text[hi..], right) and
        !(left.len == 1 and left[0] == '*' and std.mem.endsWith(u8, text[0..lo], "**") and !std.mem.endsWith(u8, text[0..lo], "***"));
    const inside = selected.len >= left.len + right.len and std.mem.startsWith(u8, selected, left) and std.mem.endsWith(u8, selected, right) and
        !(left.len == 1 and left[0] == '*' and std.mem.startsWith(u8, selected, "**") and !std.mem.startsWith(u8, selected, "***"));
    const start: u32 = if (outside) lo - @as(u32, @intCast(left.len)) else lo;
    const end: u32 = if (outside) hi + @as(u32, @intCast(right.len)) else hi;
    const unwrapped = outside or inside;
    const content = if (outside) selected else if (inside) selected[left.len .. selected.len - right.len] else selected;
    const replacement = if (unwrapped) try a.dupe(u8, content) else try std.mem.concat(a, u8, &.{ left, content, right });
    var begin: u32 = if (unwrapped) start else start + @as(u32, @intCast(left.len));
    var finish = begin + @as(u32, @intCast(content.len));
    if (link and !unwrapped and selected.len != 0) {
        begin = finish + 2;
        finish = start + @as(u32, @intCast(replacement.len)) - 1;
    }
    return .{ .start = start, .end = end, .replacement = replacement, .anchor = if (anchor > caret) finish else begin, .caret = if (anchor > caret) begin else finish };
}

pub fn prefixLen(cmd: Command, s: S) usize {
    return switch (cmd) {
        .quote => if (std.mem.startsWith(u8, s, "> ")) 2 else 0,
        .heading2 => if (std.mem.startsWith(u8, s, "## ")) 3 else 0,
        .heading => blk: {
            var i: usize = 0;
            while (i < s.len and s[i] == '#') i += 1;
            break :blk if (i > 0 and i <= 6 and i < s.len and s[i] == ' ') i + 1 else 0;
        },
        .ordered => blk: {
            var i: usize = 0;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            break :blk if (i > 0 and i <= 9 and i + 1 < s.len and (s[i] == '.' or s[i] == ')') and s[i + 1] == ' ') i + 2 else 0;
        },
        .bullet, .task => blk: {
            if (s.len < 2 or s[1] != ' ' or std.mem.indexOfScalar(u8, "-+*", s[0]) == null) break :blk 0;
            const task = s.len >= 6 and s[2] == '[' and std.mem.indexOfScalar(u8, " xX", s[3]) != null and s[4] == ']' and s[5] == ' ';
            break :blk if (task) (if (cmd == .task) @as(usize, 6) else 0) else if (cmd == .bullet) @as(usize, 2) else 0;
        },
        else => unreachable,
    };
}

fn blockEdit(a: Allocator, text: S, anchor: u32, caret: u32, cmd: Command) !Edit {
    const lo = @min(anchor, caret);
    const hi = @max(anchor, caret);
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..lo], '\n')) |i| i + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, text, if (hi > lo) hi - 1 else hi, '\n') orelse text.len;
    const block = text[start..end];
    var lines = std.mem.splitScalar(u8, block, '\n');
    var remove = true;
    while (lines.next()) |line| {
        if (prefixLen(cmd, std.mem.trimStart(u8, line, " \t")) == 0) {
            remove = false;
            break;
        }
    }
    lines.reset();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var number: usize = 1;
    var pos = start;
    var ends = [2]usize{ anchor, caret };
    while (lines.next()) |line| {
        const rest = std.mem.trimStart(u8, line, " \t");
        const indent = line.len - rest.len;
        const old = prefixLen(cmd, rest);
        var skip = old;
        if (cmd == .heading2 and old == 0) skip = prefixLen(.heading, rest);
        if (!remove and old == 0 and (cmd == .ordered or cmd == .task or cmd == .bullet)) {
            skip = @max(prefixLen(.ordered, rest), prefixLen(.bullet, rest), prefixLen(.task, rest));
        }
        try out.appendSlice(a, line[0..indent]);
        const before = out.items.len;
        if (!remove) {
            if (old != 0) try out.appendSlice(a, rest[0..old]) else switch (cmd) {
                .ordered => try out.print(a, "{d}. ", .{number}),
                .task => try out.appendSlice(a, "- [ ] "),
                .bullet => try out.appendSlice(a, "- "),
                .quote => try out.appendSlice(a, "> "),
                .heading => try out.appendSlice(a, "# "),
                .heading2 => try out.appendSlice(a, "## "),
                else => unreachable,
            }
        }
        for (&ends, [2]usize{ anchor, caret }) |*offset, original| {
            if (original >= pos and original <= pos + line.len) {
                const column = original - pos;
                offset.* = if (column < indent) start + before - indent + column else start + out.items.len + (column - indent -| skip);
            }
        }
        try out.appendSlice(a, rest[skip..]);
        pos += line.len + 1;
        if (pos <= end) try out.append(a, '\n');
        number += 1;
    }
    for (&ends, [2]usize{ anchor, caret }) |*offset, original| {
        if (original > end) offset.* = start + out.items.len + (original - end);
    }
    return .{ .start = @intCast(start), .end = @intCast(end), .replacement = try out.toOwnedSlice(a), .anchor = @intCast(ends[0]), .caret = @intCast(ends[1]) };
}

pub fn format(a: Allocator, text: S, anchor: u32, caret: u32, cmd: Command) !Edit {
    for ([2]u32{ anchor, caret }) |off| if (off > text.len or (off < text.len and text[off] & 0xc0 == 0x80)) return error.InvalidCaret;
    return switch (cmd) {
        .bold => inlineEdit(a, text, anchor, caret, "**", "**", false),
        .italic => inlineEdit(a, text, anchor, caret, "*", "*", false),
        .strike => inlineEdit(a, text, anchor, caret, "~~", "~~", false),
        .code => inlineEdit(a, text, anchor, caret, "`", "`", false),
        .link => inlineEdit(a, text, anchor, caret, "[", "](https://)", true),
        .codeblock => blocks.codeBlock(a, text, anchor, caret),
        .rule, .table => blocks.insert(a, text, anchor, caret, cmd == .table),
        .addrow, .addcolumn, .deleterow, .deletecolumn, .deletetable => blocks.modify(a, text, caret, std.meta.stringToEnum(blocks.Action, @tagName(cmd)).?),
        .undo, .redo => unreachable,
        else => blockEdit(a, text, anchor, caret, cmd),
    };
}

test "markdown command block selection boundaries and CRLF" {
    const t = std.testing;
    const text = "one\r\ntwo\r\nthree";
    const edit = try format(t.allocator, text, 10, 0, .ordered);
    defer t.allocator.free(edit.replacement);
    try t.expectEqualStrings("1. one\r\n2. two\r", edit.replacement);
    try t.expectEqual(@as(u32, 16), edit.anchor);
    try t.expectEqual(@as(u32, 3), edit.caret);
    const mixed = try format(t.allocator, "- [x] done\n  - todo", 0, 19, .task);
    defer t.allocator.free(mixed.replacement);
    try t.expectEqualStrings("- [x] done\n  - [ ] todo", mixed.replacement);
}

test "markdown command toggles inline and block styles" {
    const t = std.testing;
    const cases = [_]struct { Command, S }{
        .{ .bold, "**ab**" }, .{ .italic, "*ab*" }, .{ .strike, "~~ab~~" }, .{ .code, "`ab`" }, .{ .quote, "> ab" }, .{ .heading, "# ab" }, .{ .ordered, "1. ab" }, .{ .bullet, "- ab" }, .{ .task, "- [ ] ab" },
    };
    for (cases) |case| {
        const first = try format(t.allocator, "ab", 0, 2, case[0]);
        defer t.allocator.free(first.replacement);
        try t.expectEqualStrings(case[1], first.replacement);
        const second = try format(t.allocator, first.replacement, first.anchor, first.caret, case[0]);
        defer t.allocator.free(second.replacement);
        try t.expectEqualStrings("ab", second.replacement);
    }
    const link = try format(t.allocator, "label", 0, 5, .link);
    defer t.allocator.free(link.replacement);
    try t.expectEqualStrings("[label](https://)", link.replacement);
    try t.expectEqualStrings("https://", link.replacement[link.anchor..link.caret]);
    const empty = try format(t.allocator, "", 0, 0, .bold);
    defer t.allocator.free(empty.replacement);
    try t.expectEqualStrings("****", empty.replacement);
    try t.expectEqual(@as(u32, 2), empty.caret);
    try t.expectError(error.InvalidCaret, format(t.allocator, "é", 0, 1, .bold));
}
