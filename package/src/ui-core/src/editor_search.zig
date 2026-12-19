//! Shared literal search for native and browser code editors. Offsets in the
//! editing engine are UTF-8 byte offsets. Line and column numbers start at 1.
const std = @import("std");
pub const Command = enum(u8) { next, previous, replace, all, go, conflict, current, incoming, both };
pub const Result = struct {
    anchor: usize,
    caret: usize,
    count: usize = 0,
    ordinal: usize = 0,
    replaced: usize = 0,
    output: ?[]u8 = null,

    pub fn label(self: Result, buf: []u8) []const u8 {
        if (self.replaced != 0) return std.fmt.bufPrint(buf, "Replaced {d}", .{self.replaced}) catch "";
        if (self.ordinal != 0) return std.fmt.bufPrint(buf, "{d} of {d}", .{ self.ordinal, self.count }) catch "";
        return "No matches";
    }
};
fn fold(c: u8, exact: bool) u8 {
    return if (exact) c else std.ascii.toLower(c);
}
fn go(text: []const u8, query: []const u8) !Result {
    var parts = std.mem.splitScalar(u8, query, ':');
    var line = std.fmt.parseInt(usize, parts.next().?, 10) catch return error.InvalidLocation;
    var column = if (parts.next()) |c| std.fmt.parseInt(usize, c, 10) catch return error.InvalidLocation else @as(usize, 1);
    if (line == 0 or column == 0 or parts.next() != null) return error.InvalidLocation;
    var p: usize = 0;
    while (line > 1) : (line -= 1) p = (std.mem.indexOfScalarPos(u8, text, p, '\n') orelse return error.InvalidLocation) + 1;
    while (column > 1 and p < text.len and text[p] != '\n' and text[p] != '\r') : (column -= 1) p += try std.unicode.utf8ByteSequenceLength(text[p]);
    return .{ .anchor = p, .caret = p };
}

pub fn run(a: std.mem.Allocator, text: []const u8, lo: usize, hi: usize, cmd: Command, query: []const u8, replacement: []const u8, exact: bool, limit: usize) !Result {
    if (cmd == .conflict or cmd == .current or cmd == .incoming or cmd == .both) return @import("editor_merge.zig").run(a, text, lo, hi, cmd, limit);
    if (query.len == 0) return error.EmptyQuery;
    if (cmd == .go) return go(text, query);
    if (!std.unicode.utf8ValidateSlice(query) or !std.unicode.utf8ValidateSlice(replacement)) return error.InvalidUtf8;
    var result: Result = .{ .anchor = lo, .caret = hi };
    if (query.len > text.len) return result;
    // Prefix table avoids repeatedly comparing a long common prefix in
    // generated sources. Reset after each hit for non-overlapping edits.
    const prefix = try a.alloc(usize, query.len);
    defer a.free(prefix);
    prefix[0] = 0;
    var j: usize = 0;
    for (1..query.len) |i| {
        const c = fold(query[i], exact);
        while (j != 0 and c != fold(query[j], exact)) j = prefix[j - 1];
        if (c == fold(query[j], exact)) j += 1;
        prefix[i] = j;
    }
    j = 0;
    var first: usize = 0;
    var last: usize = 0;
    var copied: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (text, 0..) |raw, i| {
        const c = fold(raw, exact);
        while (j != 0 and c != fold(query[j], exact)) j = prefix[j - 1];
        if (c == fold(query[j], exact)) j += 1;
        if (j != query.len) continue;
        j = 0;
        const start = i + 1 - query.len;
        if (result.count == 0) first = start;
        last = start;
        result.count += 1;
        if (cmd == .all or (cmd == .replace and lo == start and hi == i + 1)) {
            if (out.items.len + start - copied + replacement.len > limit) return error.EditTooLarge;
            try out.appendSlice(a, text[copied..start]);
            try out.appendSlice(a, replacement);
            copied = i + 1;
            result.replaced += 1;
            if (result.replaced == 1) result.caret = out.items.len;
        } else if ((cmd == .previous and i + 1 <= lo) or (cmd != .previous and start >= hi and result.ordinal == 0)) {
            result.ordinal = result.count;
            result.anchor = start;
        }
    }
    if (result.replaced > 0) {
        if (out.items.len + text.len - copied > limit) return error.EditTooLarge;
        try out.appendSlice(a, text[copied..]);
        result.output = try out.toOwnedSlice(a);
        result.anchor = result.caret;
    } else if (result.count != 0) {
        if (result.ordinal == 0) {
            result.ordinal = if (cmd == .previous) result.count else 1;
            result.anchor = if (cmd == .previous) last else first;
        }
        result.caret = result.anchor + query.len;
    }
    return result;
}

test "editor search wraps, respects case and navigates by Unicode column" {
    const a = std.testing.allocator;
    const text = "Aba aba\n🐇hi";
    const n = try run(a, text, 4, 7, .next, "aba", "", false, 100);
    try std.testing.expect(n.count == 2 and n.anchor == 0 and n.ordinal == 1);
    const p = try run(a, text, 0, 0, .previous, "aba", "", true, 100);
    try std.testing.expect(p.count == 1 and p.anchor == 4);
    const g = try run(a, text, 0, 0, .go, "2:2", "", false, 100);
    try std.testing.expectEqualStrings("hi", text[g.caret..]);
    try std.testing.expectError(error.InvalidLocation, run(a, text, 0, 0, .go, "3", "", false, 100));
}
test "editor search replacements are bounded, non-overlapping and literal" {
    const a = std.testing.allocator;
    const r = try run(a, "aaaaa", 0, 0, .all, "aa", "🐇", false, 20);
    defer a.free(r.output.?);
    try std.testing.expectEqualStrings("🐇🐇a", r.output.?);
    try std.testing.expectEqual(2, r.replaced);
    try std.testing.expectError(error.EditTooLarge, run(a, "aaaaa", 0, 0, .all, "aa", "🐇", false, 8));
    const one = try run(a, "foo foo", 4, 7, .replace, "foo", "", false, 100);
    defer a.free(one.output.?);
    try std.testing.expectEqualStrings("foo ", one.output.?);
    try std.testing.expectEqual(4, one.caret);
}
