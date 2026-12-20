//! Visual Markdown uses source offsets. Movement skips syntax, but edits
//! preserve the delimiters of any surviving formatted text.
const std = @import("std");
const md = @import("markdown.zig");
const A = std.mem.Allocator;
const S = []const u8;

pub const Range = struct { anchor: u32, caret: u32 };
pub const Move = enum { left, right, word_left, word_right, home, end, start, finish };
pub const Action = enum { backspace, delete, insert };
pub const Result = struct { text: []u8, caret: u32 };

const View = struct {
    src: S,
    kinds: []const u16,
    pairs: []const md.Pair,

    fn init(a: A, src: S, editing: bool) !View {
        const kinds = try a.alloc(u16, src.len);
        var pairs: std.ArrayList(md.Pair) = .empty;
        _ = if (editing) try md.visualWithPairs(src, kinds, a, &pairs) else try md.visual(src, kinds, a);
        return .{ .src = src, .kinds = kinds, .pairs = pairs.items };
    }

    fn forward(v: View, pos: usize) usize {
        var i = pos;
        while (i < v.src.len and md.hidden(v.kinds[i])) i += 1;
        return i;
    }
    fn backward(v: View, pos: usize) usize {
        var i = pos;
        while (i > 0 and md.hidden(v.kinds[i - 1])) i -= 1;
        return i;
    }
    fn glyphStart(v: View, pos: usize) usize {
        var i = pos;
        if (i < v.src.len and md.replacement(v.kinds[i]) != null) {
            while (i > 0 and v.kinds[i - 1] == v.kinds[i]) i -= 1;
        } else {
            while (i > 0 and i < v.src.len and v.src[i] & 0xc0 == 0x80) i -= 1;
            if (i > 0 and i < v.src.len and v.src[i] == '\n' and v.src[i - 1] == '\r') i -= 1;
        }
        return i;
    }
    fn glyphEnd(v: View, pos: usize) usize {
        if (pos == v.src.len) return pos;
        var i = pos + 1;
        if (md.replacement(v.kinds[pos]) != null) {
            while (i < v.src.len and v.kinds[i] == v.kinds[pos]) i += 1;
        } else {
            while (i < v.src.len and v.src[i] & 0xc0 == 0x80) i += 1;
            if (v.src[pos] == '\r' and i < v.src.len and v.src[i] == '\n') i += 1;
        }
        return i;
    }

    fn lineStart(v: View, pos: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, v.src[0..pos], '\n')) |i| i + 1 else 0;
    }
    fn lineEnd(v: View, pos: usize) usize {
        const i = std.mem.indexOfScalarPos(u8, v.src, pos, '\n') orelse return v.src.len;
        return v.glyphStart(i);
    }

    fn snapped(v: View, pos: usize) usize {
        const i = v.glyphStart(@min(pos, v.src.len));
        if (i < v.src.len and md.hidden(v.kinds[i])) {
            if (i == 0 or v.src[i - 1] == '\n') return v.forward(i);
            if (md.closing(v.kinds[i])) return v.backward(i);
            if (md.hidden(v.kinds[i - 1])) return v.forward(i);
        }
        return i;
    }

    fn step(v: View, pos: usize, right: bool, word: bool) usize {
        var i = pos;
        var in_word = false;
        while (true) {
            const edge = if (right) v.forward(i) else v.backward(i);
            if (if (right) edge == v.src.len else edge == 0) break;
            const start = if (right) edge else v.glyphStart(edge - 1);
            const c = v.src[start];
            const letter = md.replacement(v.kinds[start]) == null and (std.ascii.isAlphanumeric(c) or c == '_' or c >= 128);
            if (in_word and !letter) break;
            i = if (right) v.glyphEnd(edge) else start;
            if (!word) {
                if (c == '\n' or c == '\r') return if (right) v.forward(i) else v.backward(i);
                break;
            }
            in_word = letter;
        }
        return i;
    }
};

pub fn snap(a: A, src: S, offset: u32) !u32 {
    if (offset >= src.len) return @intCast(src.len);
    // A cursor between ordinary characters can only be hidden in the
    // destination of a link. Its parser looks ahead at most 1024 bytes.
    if (offset > 0 and offset < src.len and std.ascii.isAlphanumeric(src[offset - 1]) and std.ascii.isAlphanumeric(src[offset]) and
        std.mem.indexOfScalar(u8, src[offset -| 1024..offset], ']') == null) return offset;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false);
    return @intCast(v.snapped(offset));
}

pub fn move(a: A, src: S, range: Range, direction: Move, shift: bool) !Range {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false);
    const anchor = v.snapped(range.anchor);
    const caret = v.snapped(range.caret);
    const collapse = !shift and anchor != caret;
    const next = switch (direction) {
        .left, .word_left => if (collapse) @min(anchor, caret) else v.step(caret, false, direction == .word_left),
        .right, .word_right => if (collapse) @max(anchor, caret) else v.step(caret, true, direction == .word_right),
        .home => v.forward(v.lineStart(caret)),
        .end => v.backward(v.lineEnd(caret)),
        .start => v.forward(0),
        .finish => v.backward(src.len),
    };
    return .{ .anchor = @intCast(if (shift) anchor else next), .caret = @intCast(next) };
}

pub fn visible(a: A, src: S, range: Range) ![]u8 {
    if (range.anchor == range.caret) return a.alloc(u8, 0);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i = v.glyphStart(@min(src.len, range.anchor, range.caret));
    const end = @min(src.len, @max(range.anchor, range.caret));
    while (i < end) {
        const after = v.glyphEnd(i);
        if (!md.hidden(v.kinds[i])) try out.appendSlice(a, md.replacement(v.kinds[i]) orelse src[i..after]);
        i = after;
    }
    return out.toOwnedSlice(a);
}

fn splice(a: A, src: S, start: usize, end: usize, insert: S) !Result {
    return .{ .text = try std.mem.concat(a, u8, &.{ src[0..start], insert, src[end..] }), .caret = @intCast(start + insert.len) };
}

// Deleting a word at an emphasis edge can strand whitespace directly
// against a delimiter. Move that delimiter over the spaces instead of
// dropping the spaces or exposing the raw Markdown. Links and code spans
// allow boundary spaces and retain them verbatim.
fn repairSpaces(v: View, removed: []const bool, out: []u8, insertion: usize, caret: usize) usize {
    var fixed = caret;
    for (v.pairs) |p| {
        if (p.end_body <= insertion or removed[p.start] or !std.mem.containsAtLeastScalar(bool, removed[p.body..p.end_body], true, 1)) continue;
        if (v.src[p.start] == '[' or v.src[p.start] == '`') continue;
        const width = p.body - p.start;
        if (p.body <= insertion) {
            const close = caret + std.mem.countScalar(bool, removed[insertion..p.end_body], false);
            var edge = close;
            while (edge > 0 and std.ascii.isWhitespace(out[edge - 1])) edge -= 1;
            if (edge < close) {
                std.mem.rotate(u8, out[edge .. close + width], close - edge);
                if (fixed > edge and fixed <= close) fixed += width;
            }
        }
        if (p.end_body >= insertion) {
            const body = if (p.body > insertion)
                caret + std.mem.countScalar(bool, removed[insertion..p.body], false)
            else
                caret - std.mem.countScalar(bool, removed[p.body..insertion], false);
            var edge = body;
            while (edge < out.len and std.ascii.isWhitespace(out[edge])) edge += 1;
            if (edge > body) {
                std.mem.rotate(u8, out[body - width .. edge], width);
                if (fixed >= body and fixed < edge) fixed -= width;
            }
        }
    }
    return fixed;
}

// A space typed after the final glyph belongs outside its formatting.
// Line breaks inside a single-line link or emphasis split the pair so
// neither line exposes its delimiters or its destination.
fn typeAt(a: A, src: S, offset: u32, insert: S) !Result {
    const pos = try snap(a, src, offset);
    const newline = std.mem.indexOfScalar(u8, insert, '\n') != null;
    if (!newline and !std.ascii.isWhitespace(insert[0]) and !std.ascii.isWhitespace(insert[insert.len - 1]))
        return splice(a, src, pos, pos, insert);
    if (!newline and pos > 0 and pos < src.len and
        std.mem.indexOfAny(u8, src[pos - 1 .. pos + 1], "*_~`[]") == null)
        return splice(a, src, pos, pos, insert);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const v = try View.init(tmp, src, true);
    var at_pos: usize = pos;
    for (v.pairs) |p| {
        if (p.body == at_pos and (newline or std.ascii.isWhitespace(insert[0]))) at_pos = p.start;
        if (p.end_body == at_pos and (newline or std.ascii.isWhitespace(insert[insert.len - 1]))) at_pos = p.end;
    }
    if (!newline) return splice(a, src, at_pos, at_pos, insert);

    var middle: std.ArrayList(u8) = .empty;
    for (v.pairs) |p| {
        if (p.body < at_pos and p.end_body > at_pos)
            try middle.appendSlice(tmp, src[p.end_body..p.end]);
    }
    try middle.appendSlice(tmp, insert);
    const caret = at_pos + middle.items.len;
    var i = v.pairs.len;
    while (i != 0) {
        i -= 1;
        const p = v.pairs[i];
        if (p.body < at_pos and p.end_body > at_pos)
            try middle.appendSlice(tmp, src[p.start..p.body]);
    }
    const result = try splice(a, src, at_pos, at_pos, middle.items);
    return .{ .text = result.text, .caret = @intCast(caret) };
}

/// Replace visible glyphs without slicing source delimiters. A selection
/// crossing a pair keeps its opening or closing markup beside surviving text.
pub fn edit(a: A, src: S, range: Range, action: Action, insert: S) !?Result {
    if (range.anchor > src.len or range.caret > src.len or !std.unicode.utf8ValidateSlice(insert)) return null;
    // Select All includes the raw boundaries. Selecting the same displayed
    // words from inside their delimiters should instead inherit the style.
    if (range.anchor != range.caret and @min(range.anchor, range.caret) == 0 and @max(range.anchor, range.caret) == src.len)
        return try splice(a, src, 0, src.len, insert);
    if (range.anchor == range.caret and action == .insert) {
        if (insert.len == 0) return null;
        return try typeAt(a, src, range.caret, insert);
    }
    if (range.anchor != range.caret and std.mem.indexOfScalar(u8, insert, '\n') != null) {
        const deleted = (try edit(a, src, range, .insert, "")) orelse return null;
        defer a.free(deleted.text);
        return try typeAt(a, deleted.text, deleted.caret, insert);
    }
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const v = try View.init(tmp, src, true);
    var left: usize = @min(range.anchor, range.caret);
    var right: usize = @max(range.anchor, range.caret);
    if (left == right) {
        const pos = v.snapped(left);
        const begin = v.lineStart(pos);
        if (action == .backspace and begin < pos and src[begin] == '#' and md.hidden(v.kinds[begin]) and v.forward(begin) == pos) {
            const after = std.mem.indexOfScalarPos(u8, src, begin, ' ').?;
            return try splice(a, src, begin, after + 1, "");
        }
        const back = action == .backspace;
        const other = v.step(pos, !back, false);
        left = @min(pos, other);
        right = @max(pos, other);
    }
    if (left == right) return null;
    var lo = v.forward(v.glyphStart(left));
    var hi = v.backward(v.glyphEnd(right - 1));
    if (lo >= hi) return null;
    const insertion = lo;
    // Each pair is supplied inner-first. Removing the last glyph removes
    // both wrappers. Replacing the first selected glyph inherits its styles.
    const removed = try tmp.alloc(bool, src.len);
    @memset(removed, false);
    @memset(removed[lo..hi], true);
    for (v.pairs) |p| {
        if (p.end_body <= lo or p.body >= hi) continue;
        const retain = insert.len != 0 and insertion >= p.body and insertion < p.end_body;
        if (!retain and lo <= p.body and hi >= p.end_body) {
            lo = @min(lo, p.start);
            hi = @max(hi, p.end);
            @memset(removed[p.start..p.end], true);
        } else {
            @memset(removed[p.start..p.body], false);
            @memset(removed[p.end_body..p.end], false);
        }
    }
    // A checkbox owns its hidden list prefix. An emptied heading must not
    // turn into a literal run of hashes. Joining two lines also consumes a
    // heading prefix that could no longer occur at the start of its line.
    if (md.replacement(v.kinds[lo]) != null) {
        const start = v.backward(lo);
        if (start < lo and !md.closing(v.kinds[start])) @memset(removed[start..lo], true);
    }
    const begin = v.lineStart(lo);
    if (begin < lo and src[begin] == '#' and md.hidden(v.kinds[begin]) and
        v.forward(begin) == insertion and insert.len == 0 and (hi == src.len or src[hi] == '\n'))
    {
        @memset(removed[begin..lo], true);
    }
    if (hi > 0 and hi < src.len and src[hi - 1] == '\n' and src[hi] == '#' and md.hidden(v.kinds[hi])) {
        const after = std.mem.indexOfScalarPos(u8, src, hi, ' ').?;
        @memset(removed[hi .. after + 1], true);
    }
    const out = try a.alloc(u8, src.len - std.mem.countScalar(bool, removed, true) + insert.len);
    var n: usize = 0;
    var caret: usize = 0;
    for (src, 0..) |c, i| {
        if (i == insertion) {
            @memcpy(out[n..][0..insert.len], insert);
            n += insert.len;
            caret = n;
        }
        if (!removed[i]) {
            out[n] = c;
            n += 1;
        }
    }
    if (insert.len == 0) caret = repairSpaces(v, removed, out, insertion, caret);
    return .{ .text = out, .caret = @intCast(caret) };
}

const t = std.testing;
fn rangeOf(s: S, part: S) Range {
    const i = std.mem.indexOf(u8, s, part).?;
    return .{ .anchor = @intCast(i), .caret = @intCast(i + part.len) };
}
fn at(i: usize) Range {
    return .{ .anchor = @intCast(i), .caret = @intCast(i) };
}
fn expectEdit(src: S, r: Range, action: Action, insert: S, expected: S) !void {
    const result = (try edit(t.allocator, src, r, action, insert)) orelse return error.NoChange;
    defer t.allocator.free(result.text);
    try t.expectEqualStrings(expected, result.text);
    try t.expectEqualStrings(insert, result.text[result.caret - insert.len .. result.caret]);
}

test "visual edit motion and clipboard skip linked markup" {
    const src = "## [abc](https://a.test) z";
    const label = rangeOf(src, "abc");
    const home = try move(t.allocator, src, at(src.len), .home, false);
    try t.expectEqual(label.anchor, home.caret);
    const after = try move(t.allocator, src, home, .word_right, true);
    try t.expectEqual(label, after);
    try t.expectEqual(at(label.anchor), try move(t.allocator, src, after, .left, false));
    try t.expectEqual(at(src.len - 1), try move(t.allocator, src, at(label.caret), .right, false));
    const text = try visible(t.allocator, src, rangeOf(src, src));
    defer t.allocator.free(text);
    try t.expectEqualStrings("abc z", text);
    try expectEdit(src, rangeOf(src, src), .insert, "", "");
    try expectEdit(src, label, .insert, "new", "## [new](https://a.test) z");
    try expectEdit(src, at(src.len - 2), .backspace, "", "## [ab](https://a.test) z");
}

test "visual edit handles nested pairs, crossed boundaries and tasks" {
    const src = "**[abc](url)** and _xyz_";
    try expectEdit(src, rangeOf(src, "bc](url)** and _xy"), .insert, "K", "**[aK](url)**_z_");
    try expectEdit(src, rangeOf(src, "abc"), .insert, "", " and _xyz_");
    try expectEdit("**[x](url)**", at(0), .delete, "", "");
    try expectEdit("- [x] Done", at(5), .backspace, "", " Done");
    try expectEdit("## abc", at(3), .backspace, "", "abc");
    try expectEdit("a\n## abc", at(1), .delete, "", "aabc");
    try expectEdit("x **🐇**", at(8), .backspace, "", "x ");
}

test "visual edit preserves emphasis when deleting a boundary word" {
    const src = "**one two**";
    try expectEdit(src, rangeOf(src, "two"), .insert, "", "**one** ");
    try expectEdit(src, rangeOf(src, "one"), .insert, "", " **two**");
    const cross = "**foo bar** and _baz word_";
    try expectEdit(cross, rangeOf(cross, "bar** and _baz"), .insert, "", "**foo**  _word_");
}

test "visual edit never exposes a hidden URL across selection boundaries" {
    const src = "## **[å b](https://a.test)** and _c d_";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..src.len + 1) |start| {
        for (start..src.len + 1) |end| {
            for ([_]S{ "", "é" }) |insert| {
                _ = arena.reset(.retain_capacity);
                const r = (try edit(a, src, .{ .anchor = @intCast(end), .caret = @intCast(start) }, .insert, insert)) orelse continue;
                try t.expect(std.unicode.utf8ValidateSlice(r.text));
                try t.expect(r.caret <= r.text.len);
                const display = try visible(a, r.text, .{ .anchor = 0, .caret = @intCast(r.text.len) });
                if (std.mem.indexOf(u8, display, "https") != null) {
                    std.debug.print("{d}-{d}: {s} => {s}\n", .{ start, end, r.text, display });
                    return error.VisibleURL;
                }
            }
        }
    }
}

test "visual edit puts whitespace outside emphasis and splits paired syntax on Enter" {
    try expectEdit("**foo**", at(5), .insert, " ", "**foo** ");
    try expectEdit("[foo](bar)", at(4), .insert, " ", "[foo](bar) ");
    try expectEdit("**[ab](url)**", at(4), .insert, "\n", "**[a](url)**\n**[b](url)**");
    try expectEdit("[abc](url)", rangeOf("[abc](url)", "b"), .insert, "\n", "[a](url)\n[c](url)");
}

test "visual edit raw Select All replaces the entire document in either direction" {
    const src = "**My text**";
    try expectEdit(src, rangeOf(src, src), .insert, "Other", "Other");
    try expectEdit(src, .{ .anchor = src.len, .caret = 0 }, .insert, "Other", "Other");
    try expectEdit(src, rangeOf(src, "My text"), .insert, "Other", "**Other**");
    const link = "[My text](https://example.org)";
    try expectEdit(link, rangeOf(link, link), .insert, "Other", "Other");
    try expectEdit(link, rangeOf(link, "My text"), .insert, "Other", "[Other](https://example.org)");
}
