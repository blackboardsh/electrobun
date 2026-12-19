//! UTF-8 byte ranges for opt-in code textarea operations. One block edit
//! produces one replacement so undo can restore both selection endpoints.
const std = @import("std");

pub const Edit = struct {
    start: u32,
    end: u32,
    replacement: []const u8,
    anchor: u32,
    caret: u32,
};

fn lineStart(s: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |i| i + 1 else 0;
}

pub fn indent(gpa: std.mem.Allocator, text: []const u8, anchor: u32, caret: u32, size: u32, dedent: bool) !?Edit {
    const spaces = "        "[0..size];
    const lo = @min(anchor, caret);
    const hi = @max(anchor, caret);
    const start = lineStart(text, lo);
    if (!dedent and lo == hi) {
        const column = std.unicode.utf8CountCodepoints(text[start..lo]) catch lo - start;
        const width = size - @as(u32, @intCast(column % size));
        return .{ .start = lo, .end = hi, .replacement = try gpa.dupe(u8, spaces[0..width]), .anchor = lo + width, .caret = lo + width };
    }

    // A selection ending at column zero leaves that last line alone.
    const last = lineStart(text, if (hi > lo) hi - 1 else hi);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var pos = start;
    var ends = [2]usize{ anchor, caret };
    while (true) {
        const end = if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |i| i + 1 else text.len;
        var skip: usize = 0;
        if (dedent) {
            if (pos < end and text[pos] == '\t') {
                skip = 1;
            } else {
                while (skip < size and pos + skip < end and text[pos + skip] == ' ') skip += 1;
            }
        } else try out.appendSlice(gpa, spaces);
        for (&ends, [2]usize{ anchor, caret }) |*new, old| {
            if (old >= pos and (old < end or pos == last)) {
                new.* = start + out.items.len + (old - pos -| skip);
            }
        }
        try out.appendSlice(gpa, text[pos + skip .. end]);
        if (pos == last) {
            if (std.mem.eql(u8, text[start..end], out.items)) return null;
            return .{ .start = @intCast(start), .end = @intCast(end), .replacement = try out.toOwnedSlice(gpa), .anchor = @intCast(ends[0]), .caret = @intCast(ends[1]) };
        }
        pos = end;
    }
}
