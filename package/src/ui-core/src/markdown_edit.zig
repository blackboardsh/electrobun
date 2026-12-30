//! Visual Markdown uses source offsets. Movement skips syntax, but edits
//! preserve the delimiters of any surviving formatted text.
const std = @import("std");
const md = @import("markdown.zig");
const blocks = @import("markdown_blocks.zig");
const A = std.mem.Allocator;
const S = []const u8;

pub const Range = struct { anchor: u32, caret: u32, images: bool = false };
pub const Move = enum { left, right, word_left, word_right, home, end, start, finish };
pub const Action = enum { backspace, delete, insert };
pub const Result = struct { text: []u8, caret: u32 };

/// A collapsed caret outside the outermost formatting. Block separators
/// are materialized only on input, so navigation never edits the document.
pub const Outside = struct {
    after: bool,
    inner: u32,
    block: bool,

    pub fn insert(edge: Outside, a: A, src: S, input: S, nl: S) !Result {
        const separator: S = if (edge.block)
            (if (input[if (edge.after) 0 else input.len - 1] == '\n') "" else nl)
        else if (!edge.after and src[0] == '_' and std.ascii.isAlphanumeric(input[input.len - 1]))
            " " // An underscore following a word cannot open emphasis.
        else
            "";
        if (edge.after) {
            const text = try std.mem.concat(a, u8, &.{ src, separator, input });
            return .{ .text = text, .caret = @intCast(text.len) };
        }
        return .{ .text = try std.mem.concat(a, u8, &.{ input, separator, src }), .caret = @intCast(input.len) };
    }
};

pub const View = struct {
    src: S,
    kinds: []const u16,
    pairs: []const md.Pair,
    structure: []const blocks.Block,

    pub fn init(a: A, src: S, editing: bool, images: bool) !View {
        const kinds = try a.alloc(u16, src.len);
        var pairs: std.ArrayList(md.Pair) = .empty;
        const structure = try blocks.blocks(a, src);
        var occurrences: md.ImageList = .empty;
        _ = if (images)
            try md.visualImages(src, kinds, a, if (editing) &pairs else null, structure, &occurrences)
        else if (editing)
            try md.visualWithPairsAndBlocks(src, kinds, a, &pairs, structure)
        else
            try md.visualBlocks(src, kinds, a, structure);
        return .{ .src = src, .kinds = kinds, .pairs = pairs.items, .structure = structure };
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
        if (i < v.src.len and md.imageBody(v.kinds[i])) {
            while (i > 0 and md.imageBody(v.kinds[i])) i -= 1;
        } else if (i < v.src.len and md.replacement(v.kinds[i]) != null) {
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
        if (md.imageStart(v.kinds[pos]) or md.imageBody(v.kinds[pos])) {
            while (i < v.src.len and md.imageBody(v.kinds[i])) i += 1;
        } else if (md.replacement(v.kinds[pos]) != null) {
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

    fn cellStart(v: View, cell: blocks.Cell) usize {
        var i = cell.start;
        while (i < cell.end and md.opening(v.kinds[i])) i += 1;
        return i;
    }
    fn cellEnd(v: View, cell: blocks.Cell) usize {
        var i = cell.end;
        while (i > cell.start and md.closing(v.kinds[i - 1])) i -= 1;
        return i;
    }

    fn block(v: View, pos: usize) ?blocks.Block {
        for (v.structure) |b| {
            const start, const end = switch (b) {
                inline else => |entry| .{ entry.start, entry.end },
            };
            if (start > pos) break;
            if (end >= pos) return b;
        }
        return null;
    }

    pub fn literal(v: View, lo: usize, hi: usize) bool {
        for (v.kinds[lo..hi]) |kind| {
            if (md.hidden(kind) or md.replacement(kind) != null or md.imageBody(kind) or md.imageStart(kind)) return false;
        }
        return true;
    }

    pub fn snapped(v: View, pos: usize) usize {
        if (v.block(pos)) |b| switch (b) {
            .code => |code| return v.glyphStart(std.math.clamp(pos, code.body, code.end_body)),
            .table => |grid| {
                const cell = grid.cells[cellAt(grid, pos)];
                const first = v.cellStart(cell);
                const last = v.cellEnd(cell);
                if (pos <= first) return first;
                if (pos >= last) return last;
                if (v.src[pos] == '|' and v.src[pos - 1] == '\\' and md.hidden(v.kinds[pos - 1])) return pos - 1;
                if (md.hidden(v.kinds[pos]) and !md.opening(v.kinds[pos]) and !md.closing(v.kinds[pos])) return pos;
                return std.math.clamp(v.inlineSnap(pos), first, last);
            },
        };
        return v.inlineSnap(pos);
    }
    fn inlineSnap(v: View, pos: usize) usize {
        const i = v.glyphStart(@min(pos, v.src.len));
        if (i < v.src.len and md.hidden(v.kinds[i])) {
            if (i == 0 or v.src[i - 1] == '\n') return v.forward(i);
            if (md.closing(v.kinds[i])) return v.backward(i);
            if (md.hidden(v.kinds[i - 1])) return v.forward(i);
        }
        return i;
    }

    pub fn outside(v: View, pos: u32, after: bool) ?Outside {
        const len = v.src.len;
        if (len == 0) return null;
        const raw = if (after) len else 0;
        const structured = v.block(raw) != null;
        const inner = if (after and !structured) v.backward(len) else v.snapped(raw);
        if (pos != raw and pos != inner and v.snapped(pos) != inner) return null;
        const start = if (after) v.lineStart(len) else 0;
        const line = std.mem.trimStart(u8, v.src[start..], " \t");
        const block_style = structured or linePrefix(line);
        if (!block_style and inner == raw) return null;
        return .{ .after = after, .inner = @intCast(inner), .block = block_style };
    }

    fn linePrefix(line: S) bool {
        const commands = @import("markdown_commands.zig");
        inline for (.{ .heading, .ordered, .bullet, .task }) |cmd| {
            if (commands.prefixLen(cmd, line) != 0) return true;
        }
        return std.mem.startsWith(u8, line, ">");
    }

    fn lineEdge(v: View, pos: usize, right: bool) usize {
        if (v.block(pos)) |b| switch (b) {
            .table => |grid| {
                const cell = grid.cells[cellAt(grid, pos)];
                return if (right) v.cellEnd(cell) else v.cellStart(cell);
            },
            .code => |code| return if (right) @min(code.end_body, v.lineEnd(pos)) else @max(code.body, v.lineStart(pos)),
        };
        return if (right) v.backward(v.lineEnd(pos)) else v.forward(v.lineStart(pos));
    }

    fn step(v: View, pos: usize, right: bool, word: bool) usize {
        if (v.block(pos)) |b| {
            const start, const end = switch (b) {
                .table => |grid| blk: {
                    const i = cellAt(grid, pos);
                    const cell = grid.cells[i];
                    const first = v.cellStart(cell);
                    const last = v.cellEnd(cell);
                    if (right and pos >= last) {
                        if (i + 1 < grid.cells.len) return v.cellStart(grid.cells[i + 1]);
                    } else if (!right and pos <= first) {
                        if (i > 0) return v.cellEnd(grid.cells[i - 1]);
                    } else {
                        var next = std.math.clamp(v.inlineStep(pos, right, word), first, last);
                        if (!right and next > first and v.src[next] == '|' and v.src[next - 1] == '\\' and md.hidden(v.kinds[next - 1])) next -= 1;
                        return next;
                    }
                    break :blk .{ grid.start, grid.end };
                },
                .code => |code| blk: {
                    if (if (right) pos < code.end_body else pos > code.body) return std.math.clamp(v.inlineStep(pos, right, word), code.body, code.end_body);
                    break :blk .{ code.start, code.end };
                },
            };
            if (right) return if (end < v.src.len) v.snapped(v.glyphEnd(end)) else pos;
            return if (start > 0) v.snapped(v.glyphStart(start - 1)) else pos;
        }
        return v.inlineStep(pos, right, word);
    }

    fn inlineStep(v: View, pos: usize, right: bool, word: bool) usize {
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
            if (c == '\n' or c == '\r') {
                if (v.block(i) != null) return v.snapped(i);
                if (!word) return if (right) v.forward(i) else v.backward(i);
            }
            if (!word) break;
            in_word = letter;
        }
        return i;
    }
};

fn cellAt(grid: blocks.Grid, pos: usize) usize {
    var low: usize = 0;
    var high = grid.cells.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (grid.cells[mid].end < pos) low = mid + 1 else high = mid;
    }
    if (low == grid.cells.len) return low - 1;
    if (low > 0 and pos < grid.cells[low].start and pos - grid.cells[low - 1].end < grid.cells[low].start - pos) return low - 1;
    return low;
}

pub fn tab(a: A, src: S, offset: u32, backwards: bool) !?u32 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false, false);
    const b = v.block(offset) orelse return null;
    if (b != .table) return null;
    const cells = b.table.cells;
    const i = cellAt(b.table, offset);
    if (if (backwards) i == 0 else i + 1 == cells.len) return null;
    return @intCast(v.cellStart(cells[if (backwards) i - 1 else i + 1]));
}

pub fn snap(a: A, src: S, offset: u32) !u32 {
    return snapWithImages(a, src, offset, false);
}

pub fn snapWithImages(a: A, src: S, offset: u32, images: bool) !u32 {
    if (src.len == 0) return 0;
    // A cursor between ordinary characters can be hidden in a link
    // destination or in the info string of an opening code fence.
    if (offset > 0 and offset < src.len and (!images or std.mem.indexOf(u8, src[offset -| 4098..offset], "![") == null) and std.ascii.isAlphanumeric(src[offset - 1]) and std.ascii.isAlphanumeric(src[offset]) and
        std.mem.indexOfScalar(u8, src[offset -| 1024..offset], ']') == null and
        (offset <= 1024 or std.mem.indexOfScalar(u8, src[offset -| 1024..offset], '\n') != null) and
        std.mem.indexOfAny(u8, src[offset -| 1024..offset], "`~") == null) return offset;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false, images);
    return @intCast(v.snapped(offset));
}

pub fn move(a: A, src: S, range: Range, direction: Move, shift: bool) !Range {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false, range.images);
    return moveIn(v, range, direction, shift);
}
pub fn moveIn(v: View, range: Range, direction: Move, shift: bool) Range {
    const src = v.src;
    const anchor = v.snapped(range.anchor);
    const caret = v.snapped(range.caret);
    const collapse = !shift and anchor != caret;
    const next = switch (direction) {
        .left, .word_left => if (collapse) @min(anchor, caret) else v.step(caret, false, direction == .word_left),
        .right, .word_right => if (collapse) @max(anchor, caret) else v.step(caret, true, direction == .word_right),
        .home => v.lineEdge(caret, false),
        .end => v.lineEdge(caret, true),
        .start => v.snapped(0),
        .finish => if (v.block(src.len) != null) v.snapped(src.len) else v.backward(src.len),
    };
    return .{ .anchor = @intCast(if (shift) anchor else next), .caret = @intCast(next), .images = range.images };
}

pub fn visible(a: A, src: S, range: Range) ![]u8 {
    if (range.anchor == range.caret) return a.alloc(u8, 0);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false, range.images);
    return visibleIn(a, scratch.allocator(), v, range, null);
}
pub fn copyRanges(a: A, src: S, ranges: anytype, images: bool) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const v = try View.init(scratch.allocator(), src, false, images);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (ranges) |r| {
        if (r.anchor == r.caret) continue;
        const slice = try visibleIn(a, scratch.allocator(), v, .{ .anchor = r.anchor, .caret = r.caret, .images = images }, null);
        defer a.free(slice);
        if (slice.len == 0) continue;
        if (text.items.len > 0) try text.append(a, '\n');
        try text.appendSlice(a, slice);
    }
    return text.toOwnedSlice(a);
}
/// Find searches the same text as visual copy. Keep one span per contiguous
/// source run, so an unformatted document needs just one mapping entry.
/// The caller owns the scratch arena for both the text and spans.
pub const SearchText = struct {
    const Span = struct { start: u32, end: u32, source: u32, after: u32 };
    text: S = "",
    spans: std.ArrayList(Span) = .empty,

    pub fn init(tmp: A, src: S, images: bool) !SearchText {
        var result: SearchText = .{};
        const v = try View.init(tmp, src, false, images);
        result.text = try visibleIn(tmp, tmp, v, .{ .anchor = 0, .caret = @intCast(src.len), .images = images }, &result);
        return result;
    }

    fn add(self: *SearchText, tmp: A, start: usize, end: usize, source: usize, after: usize) !void {
        if (start == end) return;
        if (self.spans.items.len > 0 and end - start == after - source) {
            const prev = &self.spans.items[self.spans.items.len - 1];
            if (prev.after == source and prev.end - prev.start == prev.after - prev.source) {
                prev.end = @intCast(end);
                prev.after = @intCast(after);
                return;
            }
        }
        try self.spans.append(tmp, .{ .start = @intCast(start), .end = @intCast(end), .source = @intCast(source), .after = @intCast(after) });
    }

    pub fn toVisible(self: SearchText, offset: usize) usize {
        for (self.spans.items) |span| {
            if (offset <= span.source) return span.start;
            if (offset < span.after) return if (span.end - span.start == span.after - span.source) span.start + (offset - span.source) else span.start;
        }
        return self.text.len;
    }

    /// At a hidden delimiter, starts belong to the following run and
    /// exclusive ends to the preceding one. Never select a link's URL.
    pub fn toSource(self: SearchText, offset: usize, is_end: bool) u32 {
        const spans = self.spans.items;
        var lo: usize = 0;
        var hi = spans.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (spans[mid].end < offset or (!is_end and spans[mid].end == offset)) lo = mid + 1 else hi = mid;
        }
        if (lo == spans.len) return if (lo == 0) 0 else spans[lo - 1].after;
        const span = spans[lo];
        if (offset == span.end) return span.after;
        return span.source + @as(u32, @intCast(offset - span.start));
    }
};

fn visibleIn(a: A, tmp: A, v: View, range: Range, map: ?*SearchText) ![]u8 {
    const src = v.src;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var i = v.glyphStart(@min(src.len, range.anchor, range.caret));
    const end = @min(src.len, @max(range.anchor, range.caret));
    const start = i;
    var boundaries: std.ArrayList(usize) = .empty;
    for (v.structure) |b| if (b == .table) {
        for (b.table.cells, 0..) |cell, j| {
            if (j % b.table.columns != 0 and cell.start > start and cell.start <= end)
                try boundaries.append(tmp, cell.start);
        }
    };
    var next: usize = 0;
    while (i < end) {
        if (next < boundaries.items.len and boundaries.items[next] == i) {
            try out.append(a, '\t');
            if (map) |m| try m.add(tmp, out.items.len - 1, out.items.len, i, i);
            next += 1;
        }
        const before = out.items.len;
        const after = v.glyphEnd(i);
        if (after == i + 2 and src[i] == '\r' and md.hidden(v.kinds[i]) and !md.hidden(v.kinds[i + 1])) try out.append(a, '\n');
        if (!md.hidden(v.kinds[i])) try out.appendSlice(a, md.replacement(v.kinds[i]) orelse src[i..after]);
        if (map) |m| try m.add(tmp, before, out.items.len, i, after);
        i = after;
    }
    if (next < boundaries.items.len and boundaries.items[next] == end) {
        try out.append(a, '\t');
        if (map) |m| try m.add(tmp, out.items.len - 1, out.items.len, end, end);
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
fn typeAt(a: A, v: View, offset: u32, insert: S) !Result {
    const src = v.src;
    const pos = v.snapped(offset);
    const newline = std.mem.indexOfScalar(u8, insert, '\n') != null;
    if (!newline and !std.ascii.isWhitespace(insert[0]) and !std.ascii.isWhitespace(insert[insert.len - 1]))
        return splice(a, src, pos, pos, insert);
    if (!newline and pos > 0 and pos < src.len and
        std.mem.indexOfAny(u8, src[pos - 1 .. pos + 1], "*_~`[]") == null)
        return splice(a, src, pos, pos, insert);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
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

fn cellInput(a: A, insert: S) !S {
    if (std.mem.indexOfAny(u8, insert, "|\r\n") == null) return insert;
    var buf: std.ArrayList(u8) = .empty;
    for (insert, 0..) |c, i| {
        if (c == '\n' and i > 0 and insert[i - 1] == '\r') continue;
        if (c == '|') {
            var first = i;
            while (first > 0 and insert[first - 1] == '\\') first -= 1;
            if ((i - first) % 2 == 0) try buf.append(a, '\\');
        }
        try buf.append(a, if (c == '\n' or c == '\r') ' ' else c);
    }
    return buf.items;
}

// A new line of matching fence characters inside code is literal input.
// Widen the existing pair if necessary, keeping any language and indentation.
fn codeEdit(a: A, tmp: A, src: S, code: blocks.Code, left: usize, right: usize, insert: S) !Result {
    const body = try std.mem.concat(tmp, u8, &.{ src[code.body..left], insert, src[right..code.end_body] });
    const open = std.mem.trimStart(u8, src[code.start..code.body], " \t");
    // Keep compact fences compact while typing. Expand both boundaries
    // together when a single line can no longer represent the literal body.
    const compact = std.mem.indexOfScalar(u8, open, '\n') == null;
    if (compact and body.len != 0 and std.mem.indexOfScalar(u8, body, '\n') == null and
        std.mem.trim(u8, body, " \t").len == body.len)
    {
        return try splice(a, src, left, right, insert);
    }
    const marker = open[0];
    var width: usize = 0;
    while (width < open.len and open[width] == marker) width += 1;
    var needed = width;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len >= needed and std.mem.allEqual(u8, line, marker)) needed = line.len + 1;
    }
    const extra = try tmp.alloc(u8, needed - width);
    @memset(extra, marker);
    const ending = src[code.end_body..code.end];
    const nl: S = if (std.mem.startsWith(u8, ending, "\n") or std.mem.startsWith(u8, ending, "\r\n")) "" else if (std.mem.endsWith(u8, open, "\r\n")) "\r\n" else "\n";
    const start = code.body - open.len;
    const close = code.end - std.mem.trimStart(u8, ending, " \t\r\n").len;
    if (compact) {
        const eol: S = if (std.mem.indexOf(u8, src, "\r\n") != null) "\r\n" else "\n";
        const header = std.mem.trimEnd(u8, open, " \t");
        const out = try std.mem.concat(a, u8, &.{ src[0..start], extra, header, eol, body, eol, extra, src[close..] });
        return .{ .text = out, .caret = @intCast(start + extra.len + header.len + eol.len + (left - code.body) + insert.len) };
    }
    const out = try std.mem.concat(a, u8, &.{ src[0..start], extra, open, body, nl, src[code.end_body..close], extra, src[close..] });
    return .{ .text = out, .caret = @intCast(left + insert.len + extra.len) };
}

// Keep table separators and code fences, including their boundary line
// breaks, when a selection starts or finishes in another cell or paragraph.
fn protectStructure(v: View, removed: []bool) void {
    for (v.structure) |block| {
        const start, const end = switch (block) {
            inline else => |b| .{ b.start, b.end },
        };
        if (start > 0) @memset(removed[v.glyphStart(start - 1)..start], false);
        if (end < v.src.len) @memset(removed[end..v.glyphEnd(end)], false);
        switch (block) {
            .code => |code| {
                @memset(removed[code.start..code.body], false);
                @memset(removed[code.end_body..code.end], false);
            },
            .table => |grid| {
                var previous = grid.start;
                for (grid.cells) |cell| {
                    @memset(removed[previous..cell.start], false);
                    previous = cell.end;
                    var i = cell.start;
                    while (i + 1 < cell.end) : (i += 1) {
                        if (v.src[i] == '\\' and v.src[i + 1] == '|' and md.hidden(v.kinds[i]) and !md.closing(v.kinds[i])) removed[i] = removed[i + 1];
                    }
                }
                @memset(removed[previous..grid.end], false);
            },
        }
    }
}

// A table row can omit its edge pipes. Once the first or last cell
// becomes empty, its separator would be read as an edge pipe and one
// column would disappear. Supply just the missing pipe in that case.
fn keepColumns(a: A, tmp: A, v: View, removed: []const bool, insertion: usize, insert: S, result: Result) !Result {
    var extras: std.ArrayList(usize) = .empty;
    var prev: usize = 0;
    var kept: usize = 0;
    for (v.structure) |b| {
        if (b != .table) continue;
        const grid = b.table;
        for (grid.cells, 0..) |cell, index| {
            const col = index % grid.columns;
            if (col != 0 and col + 1 != grid.columns) continue;
            if (cell.start == cell.end or (insert.len != 0 and insertion >= cell.start and insertion <= cell.end)) continue;
            var empty = true;
            for (v.src[cell.start..cell.end], removed[cell.start..cell.end]) |c, del| {
                if (!del and c != ' ' and c != '\t') {
                    empty = false;
                    break;
                }
            }
            if (!empty) continue;
            const edge = if (col == 0) v.src[v.lineStart(cell.start)..cell.start] else v.src[cell.end..v.lineEnd(cell.end)];
            if (std.mem.indexOfScalar(u8, edge, '|') != null) continue;
            kept += std.mem.countScalar(bool, removed[prev..cell.start], false);
            prev = cell.start;
            try extras.append(tmp, kept + if (insertion < cell.start) insert.len else 0);
        }
    }
    if (extras.items.len == 0) return result;
    const out = try a.alloc(u8, result.text.len + extras.items.len);
    var caret = result.caret;
    prev = 0;
    for (extras.items, 0..) |pos, i| {
        @memcpy(out[prev + i .. pos + i], result.text[prev..pos]);
        out[pos + i] = '|';
        if (pos <= result.caret) caret += 1;
        prev = pos;
    }
    @memcpy(out[prev + extras.items.len ..], result.text[prev..]);
    a.free(result.text);
    return .{ .text = out, .caret = caret };
}

/// Replace visible glyphs without slicing source delimiters. A selection
/// crossing a pair keeps its opening or closing markup beside surviving text.
pub fn edit(a: A, src: S, range: Range, action: Action, input: S) !?Result {
    if (range.anchor > src.len or range.caret > src.len or !std.unicode.utf8ValidateSlice(input)) return null;
    // Select All includes the raw boundaries. Selecting the same displayed
    // words from inside their delimiters should instead inherit the style.
    if (range.anchor != range.caret and @min(range.anchor, range.caret) == 0 and @max(range.anchor, range.caret) == src.len)
        return try splice(a, src, 0, src.len, input);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const v = try View.init(tmp, src, true, range.images);
    return editIn(a, tmp, v, range, action, input);
}

fn editIn(a: A, tmp: A, v: View, range: Range, action: Action, input: S) !?Result {
    const src = v.src;
    var insert = input;
    var left: usize = @min(range.anchor, range.caret);
    var right: usize = @max(range.anchor, range.caret);
    // Raw selections can enter from source mode, IME or a host command.
    // Round outwards so a partial replacement cannot strand a destination.
    if (range.images and left != right) {
        if (md.imageBody(v.kinds[left])) left = v.glyphStart(left);
        if (right < src.len and md.imageBody(v.kinds[right])) right = v.glyphEnd(right);
    }
    if (v.block(left)) |b| {
        left = v.snapped(left);
        right = if (right == @min(range.anchor, range.caret)) left else v.snapped(right);
        switch (b) {
            .table => |grid| {
                const i = cellAt(grid, left);
                if (left == right and action == .insert and (std.mem.eql(u8, insert, "\n") or std.mem.eql(u8, insert, "\r\n"))) {
                    const next = if (i + grid.columns < grid.cells.len) v.cellStart(grid.cells[i + grid.columns]) else if (grid.end < src.len) v.snapped(v.glyphEnd(grid.end)) else return null;
                    return .{ .text = try a.dupe(u8, src), .caret = @intCast(next) };
                }
                insert = try cellInput(tmp, input);
                // A space just typed after the last word is classified as
                // padding until the next keystroke. Keep the raw caret there
                // so typing another word does not merge the two words.
                const tail = grid.cells[i].end;
                if (range.anchor == range.caret and range.caret > tail and
                    std.mem.trim(u8, src[tail..range.caret], " \t").len == 0)
                {
                    if (action == .insert and insert.len > 0) return try splice(a, src, range.caret, range.caret, insert);
                    if (action == .backspace) return try splice(a, src, range.caret - 1, range.caret, "");
                }
                if (left == right and ((action == .backspace and left <= v.cellStart(grid.cells[i])) or (action == .delete and left >= v.cellEnd(grid.cells[i])))) return null;
            },
            .code => |code| {
                if (right <= code.end_body) {
                    if (left == right) switch (action) {
                        .backspace => if (left == code.body) return null else {
                            left = v.glyphStart(left - 1);
                        },
                        .delete => if (right == code.end_body) return null else {
                            right = v.glyphEnd(right);
                        },
                        .insert => if (insert.len == 0) return null,
                    };
                    return try codeEdit(a, tmp, src, code, left, right, insert);
                }
            },
        }
    }
    if (left == right and action == .insert) {
        if (insert.len == 0) return null;
        return try typeAt(a, v, @intCast(left), insert);
    }
    if (left != right and std.mem.indexOfScalar(u8, insert, '\n') != null) {
        const deleted = (try editIn(a, tmp, v, range, .insert, "")) orelse return null;
        defer a.free(deleted.text);
        return try editIn(a, tmp, try View.init(tmp, deleted.text, true, range.images), .{ .anchor = deleted.caret, .caret = deleted.caret, .images = range.images }, .insert, insert);
    }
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
    if (left >= right) return null;
    var lo = v.forward(v.glyphStart(left));
    var hi = v.backward(v.glyphEnd(right - 1));
    if (lo >= hi) return null;
    const insertion = if (v.block(left) != null) left else lo;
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
    protectStructure(v, removed);
    const count = std.mem.countScalar(bool, removed, true);
    if (count == 0 and insert.len == 0) return null;
    const out = try a.alloc(u8, src.len - count + insert.len);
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
    errdefer a.free(out);
    return try keepColumns(a, tmp, v, removed, insertion, insert, .{ .text = out, .caret = @intCast(caret) });
}

/// Apply all visual selections against the same projection. Most typing,
/// deletions and replace-all edits are plain text splices. Resolve edits
/// crossing hidden markup through the structural editor, and splice only
/// the part it changed. Never mutate a live selection on failure.
pub fn editMany(a: A, src: S, ranges: anytype, action: Action, extend: ?Move, input: S, split: bool, images: bool, limit: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const v = try View.init(arena.allocator(), src, true, images);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var pieces = std.mem.splitScalar(u8, input, '\n');
    var pos: usize = 0;
    for (ranges) |*r| {
        var piece = if (split) std.mem.trimEnd(u8, pieces.next().?, "\r") else input;
        var range = Range{ .anchor = r.anchor, .caret = r.caret, .images = images };
        if (range.caret > src.len) return error.InvalidSelection;
        if (extend) |dir| if (range.anchor == range.caret) {
            range = moveIn(v, range, dir, true);
        };
        var lo = @min(range.anchor, range.caret);
        var hi = @max(range.anchor, range.caret);
        const op: Action = if (extend != null) .insert else action;
        if (lo == hi) {
            const point: u32 = @intCast(v.snapped(lo));
            lo = point;
            hi = point;
            if (op == .backspace and lo > 0) lo = @intCast(v.glyphStart(lo - 1));
            if (op == .delete and hi < src.len) hi = @intCast(v.glyphEnd(hi));
        }
        const d = v.block(lo);
        const code = d != null and d.? == .code;
        var plain = v.literal(lo, hi) and std.mem.indexOfAny(u8, src[lo..hi], "\r\n") == null;
        if (code) {
            const b = d.?.code;
            plain = plain and lo >= b.body and hi <= b.end_body and b.body < b.end_body and
                std.mem.indexOfAny(u8, piece, "`~\r\n") == null;
            if (piece.len == 0 and plain)
                plain = std.mem.indexOfAny(u8, src[v.lineStart(lo)..v.lineEnd(hi)], "`~") == null;
        } else {
            plain = plain and d == null and std.mem.indexOfAny(u8, piece, "\r\n") == null;
            // Deleting the final glyph of a style pair or heading also
            // removes its delimiters. Boundary spaces may need rebasing.
            if (piece.len == 0 or std.ascii.isWhitespace(piece[0]) or std.ascii.isWhitespace(piece[piece.len - 1])) {
                if ((lo > 0 and md.hidden(v.kinds[lo - 1])) or (hi < src.len and md.hidden(v.kinds[hi]))) plain = false;
            }
        }
        var allocation: ?[]u8 = null;
        defer if (allocation) |bytes| a.free(bytes);
        var cursor: usize = 0;
        if (!plain) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            if (try editIn(a, scratch.allocator(), v, range, op, piece)) |result| {
                allocation = result.text;
                const min = @min(lo, result.caret);
                lo = @intCast(std.mem.findDiff(u8, src[0..min], result.text[0..min]) orelse min);
                var right = result.text.len;
                var original = src.len;
                while (original > hi and right > result.caret and src[original - 1] == result.text[right - 1]) {
                    original -= 1;
                    right -= 1;
                }
                hi = @intCast(original);
                piece = result.text[lo..right];
                cursor = right - result.caret;
            } else {
                lo = @intCast(v.snapped(r.caret));
                hi = lo;
                piece = "";
            }
        }
        if (lo < pos and (piece.len > 0 or cursor > 0)) return error.OverlappingEdits;
        if (lo > pos) try out.appendSlice(a, src[pos..lo]);
        if (out.items.len + piece.len > limit) return error.TooLarge;
        try out.appendSlice(a, piece);
        pos = @max(pos, hi);
        const caret: u32 = @intCast(out.items.len - cursor);
        r.* = .{ .caret = caret, .anchor = caret };
    }
    if (out.items.len + src.len - pos > limit) return error.TooLarge;
    try out.appendSlice(a, src[pos..]);
    return out.toOwnedSlice(a);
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

test "visual edit table navigation, empty slots and clipboard" {
    const src = "| **A** |  | C |\n| :-- | --: | :-: |\n| a\\|b | [Q](url) |  |";
    const first = rangeOf(src, "A");
    const second: u32 = @intCast(std.mem.indexOf(u8, src, "|  |").? + 2);
    const third = rangeOf(src, "C");
    const last: u32 = src.len - 2;
    try t.expectEqual(at(first.anchor), try move(t.allocator, src, at(0), .start, false));
    try t.expectEqual(at(second), try move(t.allocator, src, at(first.caret), .right, false));
    try t.expectEqual(at(second), try move(t.allocator, src, at(third.anchor), .left, false));
    try t.expectEqual(at(last), try move(t.allocator, src, at(0), .finish, false));
    try t.expectEqual(second, (try tab(t.allocator, src, first.anchor, false)).?);
    try t.expectEqual(first.anchor, (try tab(t.allocator, src, second, true)).?);
    try t.expectEqual(null, try tab(t.allocator, src, last, false));
    try t.expectEqual(null, try edit(t.allocator, src, at(second), .backspace, ""));
    try t.expectEqual(null, try edit(t.allocator, src, at(first.caret), .delete, ""));
    const text = try visible(t.allocator, src, rangeOf(src, src));
    defer t.allocator.free(text);
    try t.expectEqualStrings("A\t\tC\na|b\tQ\t", text);
    try expectEdit(src, at(second), .insert, "X", "| **A** | X | C |\n| :-- | --: | :-: |\n| a\\|b | [Q](url) |  |");
    try expectEdit(src, rangeOf(src, "Q"), .insert, "X", "| **A** |  | C |\n| :-- | --: | :-: |\n| a\\|b | [X](url) |  |");
    const newline = (try edit(t.allocator, src, at(second), .insert, "\n")).?;
    defer t.allocator.free(newline.text);
    try t.expectEqual(rangeOf(src, "Q").anchor, newline.caret);
}

test "visual edit cross-cell selection keeps rows, escaped pipes are indivisible" {
    const src = "| A | B |\n|---|---|\n| c\\|d | ef |";
    const pipe = rangeOf(src, "\\|");
    try t.expectEqual(at(pipe.caret), try move(t.allocator, src, at(pipe.anchor), .right, false));
    try t.expectEqual(at(pipe.anchor), try move(t.allocator, src, at(pipe.caret), .left, false));
    try expectEdit(src, at(pipe.caret), .backspace, "", "| A | B |\n|---|---|\n| cd | ef |");
    try expectEdit(src, rangeOf(src, "B |\n|---|---|\n| c\\|d | e"), .insert, "Z", "| A | Z |\n|---|---|\n|  | f |");
    try expectEdit(src, at(rangeOf(src, "B").anchor), .insert, "|", "| A | \\|B |\n|---|---|\n| c\\|d | ef |");
    try expectEdit(src, rangeOf(src, src), .insert, "replaced", "replaced");
}

test "visual edit fences preserve language, terminal break, syntax and literal pasted fences" {
    const src = "~~~zig\r\n**a**\r\nb\r\n~~~";
    const start = rangeOf(src, "**a**").anchor;
    const end = rangeOf(src, "b").caret;
    try t.expectEqual(at(start), try move(t.allocator, src, at(0), .start, false));
    try t.expectEqual(at(end), try move(t.allocator, src, at(0), .finish, false));
    try t.expectEqual(null, try edit(t.allocator, src, at(start), .backspace, ""));
    try t.expectEqual(null, try edit(t.allocator, src, at(end), .delete, ""));
    try expectEdit(src, rangeOf(src, "b"), .insert, "~~~", "~~~~zig\r\n**a**\r\n~~~\r\n~~~~");
    try expectEdit(src, rangeOf(src, "**a**\r\nb"), .insert, "", "~~~zig\r\n\r\n~~~");
    try expectEdit("~~~\n~~~", at(4), .insert, "text", "~~~\ntext\n~~~");
    const text = try visible(t.allocator, src, rangeOf(src, src));
    defer t.allocator.free(text);
    try t.expectEqualStrings("**a**\r\nb", text);
}

test "visual edit keeps columns when deleting an unpadded edge cell" {
    const src = "A|B\n---|---\nx|y";
    try expectEdit(src, rangeOf(src, "x"), .insert, "", "A|B\n---|---\n||y");
    try expectEdit(src, rangeOf(src, "y"), .insert, "", "A|B\n---|---\nx||");
    try expectEdit(src, rangeOf(src, "x|y"), .insert, "", "A|B\n---|---\n|||");
}

test "visual edit arbitrary table selections preserve the grid and hidden links" {
    const src = "| [xy](url) | **b** |\n|---|---|\n|  | c\\|d |";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..src.len + 1) |start| {
        for (start..src.len + 1) |end| {
            if (start == 0 and end == src.len) continue;
            for ([_]S{ "", "X" }) |insert| {
                _ = arena.reset(.retain_capacity);
                const r = (try edit(a, src, .{ .anchor = @intCast(end), .caret = @intCast(start) }, .insert, insert)) orelse continue;
                try t.expect(r.caret <= r.text.len);
                const found = try blocks.blocks(a, r.text);
                const display = try visible(a, r.text, .{ .anchor = 0, .caret = @intCast(r.text.len) });
                if (found.len != 1 or found[0] != .table or found[0].table.cells.len != 4 or std.mem.indexOf(u8, display, "url") != null) {
                    std.debug.print("{d}-{d}: {s} => {s}\n", .{ start, end, r.text, display });
                    return error.DamagedGrid;
                }
            }
        }
    }
}

test "visual edit consecutive words retain typed spaces at cell edges" {
    const src = "| A | B |\n|---|---|";
    const put = (try edit(t.allocator, src, at(3), .insert, " ")).?;
    defer t.allocator.free(put.text);
    try expectEdit(put.text, at(put.caret), .insert, "word", "| A word | B |\n|---|---|");
    try expectEdit(put.text, at(put.caret), .backspace, "", src);
}

test "visual edit preserves compact code and expands both fences for multiline input" {
    const src = "```javascript console.log('hi') ```";
    try expectEdit(src, rangeOf(src, "hi"), .insert, "hello", "```javascript console.log('hello') ```");
    try expectEdit(src, rangeOf(src, "console.log('hi')"), .insert, "", "```javascript\n\n```");
    const split = (try edit(t.allocator, src, at(rangeOf(src, "console").caret), .insert, "\n")).?;
    defer t.allocator.free(split.text);
    try t.expectEqualStrings("```javascript\nconsole\n.log('hi')\n```", split.text);
    try t.expectEqual(rangeOf(split.text, ".log").anchor, split.caret);
}
