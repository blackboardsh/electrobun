//! Source-preserving Markdown block operations shared by browser and native.
//! All offsets are UTF-8 bytes, and each operation returns one undoable edit.
const std = @import("std");
const Edit = @import("code_edit.zig").Edit;
const Allocator = std.mem.Allocator;
const S = []const u8;
const Buffer = std.ArrayList(u8);

fn eol(s: S) S {
    return if (std.mem.indexOf(u8, s, "\r\n") != null) "\r\n" else "\n";
}

const Line = struct {
    start: usize,
    end: usize,
    next: usize,
    fn at(s: S, pos: usize) Line {
        const start = if (std.mem.lastIndexOfScalar(u8, s[0..pos], '\n')) |i| i + 1 else 0;
        return from(s, start);
    }
    fn from(s: S, start: usize) Line {
        const lf = std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
        return .{ .start = start, .end = if (lf > start and s[lf - 1] == '\r') lf - 1 else lf, .next = if (lf < s.len) lf + 1 else lf };
    }
    fn value(l: Line, s: S) S {
        return s[l.start..l.end];
    }
    fn prior(l: Line, s: S) ?Line {
        return if (l.start > 0) at(s, l.start - 1) else null;
    }
};

fn result(a: Allocator, out: *Buffer, start: usize, end: usize, anchor: usize, caret: usize) !Edit {
    return .{ .start = @intCast(start), .end = @intCast(end), .replacement = try out.toOwnedSlice(a), .anchor = @intCast(anchor), .caret = @intCast(caret) };
}

fn fenceSize(line: S) usize {
    if (line.len < 3 or (line[0] != '`' and line[0] != '~')) return 0;
    var n: usize = 1;
    while (n < line.len and line[n] == line[0]) n += 1;
    return if (n >= 3) n else 0;
}
const Fence = struct { open: Line, close: ?Line };
fn fenceAt(s: S, pos: usize) ?Fence {
    var start: usize = 0;
    var open: ?Line = null;
    var fence: S = "";
    while (start < s.len) {
        const line = Line.from(s, start);
        const raw = std.mem.trimStart(u8, line.value(s), " \t");
        if (open) |first| {
            if (std.mem.startsWith(u8, raw, fence) and std.mem.trim(u8, raw[fenceSize(raw)..], " \t").len == 0) {
                if (pos < line.next or line.end == s.len) return .{ .open = first, .close = line };
                open = null;
            }
        } else {
            if (start > pos) break;
            const n = fenceSize(raw);
            if (n > 0) {
                open = line;
                fence = raw[0..n];
            }
        }
        start = line.next;
    }
    return if (open) |first| .{ .open = first, .close = null } else null;
}

pub fn codeBlock(a: Allocator, s: S, anchor: u32, caret: u32) !Edit {
    const low = @min(anchor, caret);
    const high = @max(anchor, caret);
    const nl = eol(s);
    var out: Buffer = .empty;
    defer out.deinit(a);
    if (fenceAt(s, low)) |block| {
        const close = block.close orelse return error.UnclosedFence;
        if (high > close.next) return error.CrossesBlock;
        const start = block.open.start;
        const body = block.open.next;
        const end = if (close.start > body) Line.at(s, close.start - 1).end else body;
        try out.appendSlice(a, s[body..end]);
        return result(a, &out, start, close.end, start + (std.math.clamp(@as(usize, anchor), body, end) - body), start + (std.math.clamp(@as(usize, caret), body, end) - body));
    }
    const start = Line.at(s, low).start;
    const end = Line.at(s, if (high > low) high - 1 else high).end;
    var width: usize = 3;
    var lines = std.mem.splitScalar(u8, s[start..end], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (line.len > 0 and line[0] == '`') width = @max(width, fenceSize(line) + 1);
    }
    try out.appendNTimes(a, '`', width);
    try out.appendSlice(a, nl);
    const added = out.items.len;
    try out.appendSlice(a, s[start..end]);
    try out.appendSlice(a, nl);
    try out.appendNTimes(a, '`', width);
    return result(a, &out, start, end, @min(anchor, end) + added, @min(caret, end) + added);
}

fn blankRow(a: Allocator, out: *Buffer, columns: usize, separator: bool) !void {
    try out.append(a, '|');
    for (0..columns) |_| try out.appendSlice(a, if (separator) " --- |" else "  |");
}

pub fn insert(a: Allocator, s: S, anchor: u32, caret: u32, table: bool) !Edit {
    const start = @min(anchor, caret);
    const end = @max(anchor, caret);
    const nl = eol(s);
    var out: Buffer = .empty;
    defer out.deinit(a);
    if (start > 0) {
        if (s[start - 1] != '\n') try out.appendSlice(a, nl);
        if (!std.mem.endsWith(u8, s[0..start], if (nl.len == 2) "\r\n\r\n" else "\n\n")) try out.appendSlice(a, nl);
    }
    var pos = start + out.items.len + 2;
    if (table) {
        for (0..4) |i| {
            if (i > 0) try out.appendSlice(a, nl);
            try blankRow(a, &out, 3, i == 1);
        }
    } else try out.appendSlice(a, "---");
    if (!table or end < s.len) {
        try out.appendSlice(a, nl);
        if (!std.mem.startsWith(u8, s[end..], nl)) try out.appendSlice(a, nl);
    }
    if (!table) pos = start + out.items.len;
    return result(a, &out, start, end, pos, pos);
}

// Keep original cell spelling, escaped pipes and alignment markers intact.
const Cells = struct {
    raw: S,
    pos: usize,
    end: usize,
    const Cell = struct { start: usize, end: usize };
    fn init(raw: S) ?Cells {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (std.mem.indexOfScalar(u8, trimmed, '|') == null) return null;
        const left = std.mem.trimStart(u8, raw, " \t");
        const start = raw.len - left.len;
        const from = if (trimmed[0] == '|') start + 1 else start;
        var end = start + trimmed.len;
        if (trimmed[trimmed.len - 1] == '|') {
            var at = end - 1;
            while (at > from and raw[at - 1] == '\\') at -= 1;
            if ((end - 1 - at) % 2 == 0) end -= 1;
        }
        if (end < from) return null;
        if (from == start and end == start + trimmed.len) {
            // A literal escaped pipe in prose does not make a one-cell row.
            var check = Cells{ .raw = raw, .pos = from, .end = end };
            if (check.next().?.end == end) return null;
        }
        return .{ .raw = raw, .pos = from, .end = end };
    }
    fn next(self: *Cells) ?Cell {
        const start = self.pos;
        if (start > self.end) return null;
        var i = start;
        while (i < self.end) : (i += 1) {
            if (self.raw[i] == '|') break;
            if (self.raw[i] == '\\' and i + 1 < self.end) i += 1;
        }
        self.pos = i + 1;
        return .{ .start = start, .end = i };
    }
    fn width(self: Cells, separator: bool) usize {
        var it = self;
        var count: usize = 0;
        while (it.next()) |c| {
            if (separator) {
                const v = std.mem.trim(u8, self.raw[c.start..c.end], " \t");
                const bars = std.mem.trim(u8, v, ":");
                if (bars.len == 0 or std.mem.trim(u8, bars, "-").len != 0 or std.mem.indexOf(u8, v, "::") != null) return 0;
            }
            count += 1;
        }
        return count;
    }
};

const Table = struct {
    header: Line,
    divider: Line,
    last: Line,
    cols: usize,
    row: usize,
    col: usize,
};

fn tableAt(s: S, caret: usize) ?Table {
    if (caret > s.len) return null;
    const current = Line.at(s, caret);
    var cells = Cells.init(current.value(s)) orelse return null;
    var column: usize = 0;
    var cols: usize = 0;
    while (cells.next()) |cell| {
        if (caret >= current.start + cell.start) column = cols;
        cols += 1;
    }
    var divider = if (current.next < s.len) Line.from(s, current.next) else current;
    while (true) {
        if (Cells.init(divider.value(s))) |d| {
            if (d.width(true) == cols) {
                const head = divider.prior(s) orelse return null;
                const header = Cells.init(head.value(s)) orelse return null;
                if (header.width(false) != cols or fenceAt(s, head.start) != null) return null;
                var last = divider;
                while (last.next < s.len) {
                    const line = Line.from(s, last.next);
                    const body = Cells.init(line.value(s)) orelse break;
                    if (body.width(false) != cols) break;
                    last = line;
                }
                if (current.start > last.start) return null;
                return .{ .header = head, .divider = divider, .last = last, .cols = cols, .row = if (current.start == divider.start) head.start else current.start, .col = column };
            }
        } else if (divider.start <= current.start) break;
        divider = divider.prior(s) orelse break;
    }
    return null;
}

pub fn inTable(s: S, caret: u32) bool {
    return tableAt(s, caret) != null;
}

pub const Action = enum { addrow, addcolumn, deleterow, deletecolumn, deletetable };
pub fn modify(a: Allocator, s: S, caret: u32, action: Action) !Edit {
    const table = tableAt(s, caret) orelse return error.NoTable;
    const start = table.header.start;
    const end = table.last.end;
    const nl = eol(s);
    var out: Buffer = .empty;
    defer out.deinit(a);
    if (action == .deletetable or (action == .deletecolumn and table.cols == 1) or (action == .deleterow and table.last.start == table.divider.start))
        return result(a, &out, start, table.last.next, start, start);
    if (action == .addrow) {
        const line = if (table.row == start) table.divider else Line.from(s, table.row);
        try out.appendSlice(a, nl);
        const pos = line.end + nl.len + 2 + table.col * 3;
        try blankRow(a, &out, table.cols, false);
        return result(a, &out, line.end, line.end, pos, pos);
    }
    if (action == .deleterow) {
        if (table.row == start) {
            // Promote the first body row to header, retaining alignments.
            const first = Line.from(s, table.divider.next);
            try out.appendSlice(a, first.value(s));
            try out.appendSlice(a, nl);
            try out.appendSlice(a, table.divider.value(s));
            return result(a, &out, start, first.end, start, start);
        }
        const line = Line.from(s, table.row);
        if (line.start == table.last.start) {
            const previous = line.prior(s).?;
            const pos = if (previous.start == table.divider.start) start else previous.start;
            return result(a, &out, previous.end, line.end, pos, pos);
        }
        return result(a, &out, line.start, line.next, line.start, line.start);
    }
    var pos = start;
    var line = table.header;
    while (true) {
        const raw = line.value(s);
        var cells = Cells.init(raw) orelse return error.NoTable;
        const margin = cells.pos;
        try out.appendSlice(a, raw[0..margin]);
        // A single remaining column requires outer pipes.
        const single = action == .deletecolumn and table.cols == 2;
        if (single and (margin == 0 or raw[margin - 1] != '|')) try out.append(a, '|');
        var count: usize = 0;
        var index: usize = 0;
        const focus = if (action == .addcolumn) table.col + 1 else @min(table.col, table.cols - 2);
        while (cells.next()) |cell| {
            defer index += 1;
            if (index == table.col and action == .deletecolumn) continue;
            if (count > 0) try out.append(a, '|');
            if (line.start == table.row and count == focus) pos = start + out.items.len;
            try out.appendSlice(a, raw[cell.start..cell.end]);
            count += 1;
            if (index == table.col and action == .addcolumn) {
                try out.append(a, '|');
                if (line.start == table.row) pos = start + out.items.len + 1;
                try out.appendSlice(a, if (line.start == table.divider.start) " --- " else "  ");
                count += 1;
            }
        }
        // Without a closing pipe an appended blank cell would be read as
        // trailing whitespace rather than as a new column.
        const close = single or (action == .addcolumn and table.col == table.cols - 1);
        if (close and (cells.end == raw.len or raw[cells.end] != '|')) try out.append(a, '|');
        try out.appendSlice(a, raw[cells.end..]);
        if (line.start == table.last.start) break;
        try out.appendSlice(a, s[line.end..line.next]);
        line = Line.from(s, line.next);
    }
    return result(a, &out, start, end, pos, pos);
}

test "markdown block fences honor reversed selection, CRLF and language tags" {
    const t = std.testing;
    const s = "a\r\nβ\r\nc";
    const code = try codeBlock(t.allocator, s, 5, 3);
    defer t.allocator.free(code.replacement);
    try t.expectEqualStrings("```\r\nβ\r\n```", code.replacement);
    try t.expectEqual(3, code.start);
    try t.expectEqual(5, code.end);
    try t.expectEqual(10, code.anchor);
    try t.expectEqual(8, code.caret);
    const raw = "a\r\n```ts\r\nβ\r\n```\r\nc";
    const unwrapped = try codeBlock(t.allocator, raw, 12, 10);
    defer t.allocator.free(unwrapped.replacement);
    try t.expectEqualStrings("β", unwrapped.replacement);
    try t.expectEqual(5, unwrapped.anchor);
    try t.expectEqual(3, unwrapped.caret);
    const nested = try codeBlock(t.allocator, "abc\n```\nxyz", 0, 11);
    defer t.allocator.free(nested.replacement);
    try t.expectEqualStrings("````\nabc\n```\nxyz\n````", nested.replacement);
    try t.expectError(error.UnclosedFence, codeBlock(t.allocator, "```\nabc", 5, 5));
}

test "markdown block table edits preserve alignment, escaped pipes and CRLF" {
    const t = std.testing;
    const s = "A | B\r\n:---|---:\r\nx\\|y|β";
    const edit = try modify(t.allocator, s, @intCast(s.len - 2), .deletecolumn);
    defer t.allocator.free(edit.replacement);
    try t.expectEqualStrings("|A |\r\n|:---|\r\n|x\\|y|", edit.replacement);
    try t.expect(inTable(edit.replacement, edit.caret));
    const last = try modify(t.allocator, edit.replacement, edit.caret, .deletecolumn);
    defer t.allocator.free(last.replacement);
    try t.expectEqualStrings("", last.replacement);
    const promoted = try modify(t.allocator, s, 0, .deleterow);
    defer t.allocator.free(promoted.replacement);
    try t.expectEqualStrings("x\\|y|β\r\n:---|---:", promoted.replacement);
    const added = try modify(t.allocator, s, 1, .addcolumn);
    defer t.allocator.free(added.replacement);
    try t.expectEqualStrings("A |  | B\r\n:---| --- |---:\r\nx\\|y|  |β", added.replacement);
    const removed = try modify(t.allocator, added.replacement, added.caret, .deletecolumn);
    defer t.allocator.free(removed.replacement);
    try t.expectEqualStrings(s, removed.replacement);
    const trailing = try modify(t.allocator, s, @intCast(s.len), .addcolumn);
    defer t.allocator.free(trailing.replacement);
    try t.expectEqual(3, tableAt(trailing.replacement, trailing.caret).?.cols);
    try t.expect(!inTable("a\\|b\n|---|", 0));
    try t.expect(!inTable("~~~\na|b\n---|---\n~~~", 4));
    try t.expect(!inTable("a | b\n---|---|---", 1));
    try t.expectError(error.NoTable, modify(t.allocator, "abc\n---\ndef", 2, .addrow));
}
