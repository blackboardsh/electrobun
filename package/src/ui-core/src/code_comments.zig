//! Toggle line comments while retaining UTF-8 byte offsets for all selections.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const Range = struct { anchor: u32, caret: u32 };

fn markerFor(language: []const u8) ?[]const u8 {
    const name = if (mem.lastIndexOfScalar(u8, language, '.')) |dot| language[dot + 1 ..] else language;
    const families = .{
        .{ "//", "typescript ts tsx mts cts assemblyscript javascript js jsx mjs cjs zig zon rust rs c cc cpp c++ cxx h hh hpp cs csharp go golang java swift kt kotlin dart scala jsonc scss less" },
        .{ "#", "python py pyw shell shellscript sh bash zsh fish ruby rb yaml yml toml r perl pl ps1 powershell dockerfile makefile" },
        .{ "--", "sql lua haskell hs" },
    };
    inline for (families) |family| {
        var names = mem.tokenizeScalar(u8, family[1], ' ');
        while (names.next()) |alias| if (std.ascii.eqlIgnoreCase(name, alias)) return family[0];
    }
    return null;
}

fn lastByte(r: Range) usize {
    // A selection ending at column zero excludes that line.
    return if (r.caret > r.anchor) r.caret - 1 else r.caret;
}

fn lineEnd(text: []const u8, pos: usize) usize {
    return mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
}

const Edit = struct {
    at: u32,
    line: u32,
    remove: u8, // zero inserts the marker and a space
};

// Each independent selection has its own indentation and toggle direction.
// Merge overlapping line spans, even for many cursors on one very long line.
fn plan(a: Allocator, text: []const u8, ranges: []const Range, marker: []const u8, edits: *std.ArrayList(Edit)) !void {
    var next: usize = 0;
    while (next < ranges.len) {
        const first = ranges[next];
        const start = if (mem.lastIndexOfScalar(u8, text[0..first.anchor], '\n')) |i| i + 1 else 0;
        var end = lineEnd(text, lastByte(first));
        next += 1;
        while (next < ranges.len and ranges[next].anchor <= end) : (next += 1) {
            const last = lastByte(ranges[next]);
            if (last > end) end = lineEnd(text, last);
        }

        const base = edits.items.len;
        var common: ?[]const u8 = null;
        var remove = true;
        var pos = start;
        var lines = mem.splitScalar(u8, text[start..end], '\n');
        while (lines.next()) |line| {
            const body = mem.trimStart(u8, line, " \t");
            const indent = line[0 .. line.len - body.len];
            defer pos +|= line.len +| 1;
            if (body.len == 0 or mem.eql(u8, body, "\r")) continue;
            common = if (common) |prefix| prefix[0 .. mem.findDiff(u8, prefix, indent) orelse prefix.len] else indent;
            const commented = mem.startsWith(u8, body, marker);
            remove = remove and commented;
            const space = commented and body.len > marker.len and body[marker.len] == ' ';
            try edits.append(a, .{ .line = @intCast(pos), .at = @intCast(pos + indent.len), .remove = @intCast(marker.len + @as(usize, @intFromBool(space))) });
        }
        if (common == null) {
            if (first.anchor == first.caret and end == lineEnd(text, first.anchor)) {
                const at = if (end > start and text[end - 1] == '\r') end - 1 else end;
                try edits.append(a, .{ .line = @intCast(start), .at = @intCast(at), .remove = 0 });
            }
        } else if (!remove) {
            for (edits.items[base..]) |*edit| {
                edit.at = @intCast(edit.line + common.?.len);
                edit.remove = 0;
            }
        }
    }
}

const Mapper = struct {
    edits: []const Edit,
    insert_len: usize,
    src: usize = 0,
    dst: usize = 0,

    fn point(m: *Mapper, at: u32, right: bool) u32 {
        while (m.edits.len != 0) {
            const e = m.edits[0];
            if (e.at > at or (!right and e.at == at)) break;
            m.dst += e.at - m.src;
            if (e.remove == 0) m.dst += m.insert_len;
            m.src = e.at + e.remove;
            m.edits = m.edits[1..];
        }
        return @intCast(m.dst + (at -| m.src));
    }
};

/// Ranges are normalized and sorted, and may touch but not overlap. On error
/// or a null result they are unchanged. The caller owns the returned buffer.
pub fn transform(a: Allocator, text: []const u8, ranges: []Range, language: []const u8) !?[]u8 {
    const marker = markerFor(language) orelse return null;
    if (ranges.len == 0) return null;
    if (text.len > std.math.maxInt(u32)) return error.TextTooLong;
    var previous: u32 = 0;
    for (ranges) |r| {
        if (r.anchor < previous or r.anchor > r.caret or r.caret > text.len) return error.InvalidRange;
        previous = r.caret;
    }
    var edits: std.ArrayList(Edit) = .empty;
    defer edits.deinit(a);
    try plan(a, text, ranges, marker, &edits);
    if (edits.items.len == 0) return null;
    var len = text.len;
    for (edits.items) |e| {
        len -= e.remove;
        if (e.remove == 0) len = std.math.add(usize, len, marker.len + 1) catch return error.TextTooLong;
    }
    if (len > std.math.maxInt(u32)) return error.TextTooLong;
    const result = try a.alloc(u8, len);
    var src: usize = 0;
    var dst: usize = 0;
    for (edits.items) |e| {
        const unchanged = text[src..e.at];
        @memcpy(result[dst..][0..unchanged.len], unchanged);
        dst += unchanged.len;
        if (e.remove == 0) {
            @memcpy(result[dst..][0..marker.len], marker);
            result[dst + marker.len] = ' ';
            dst += marker.len + 1;
        }
        src = e.at + e.remove;
    }
    @memcpy(result[dst..], text[src..]);

    var mapper: Mapper = .{ .edits = edits.items, .insert_len = marker.len + 1 };
    for (ranges) |*r| {
        const end_at_start = r.caret > r.anchor and text[r.caret - 1] == '\n';
        r.anchor = mapper.point(r.anchor, true);
        r.caret = mapper.point(r.caret, !end_at_start);
    }
    return result;
}

const t = std.testing;

fn sel(a: u32, c: u32) Range {
    return .{ .anchor = a, .caret = c };
}

test "common indentation, CRLF, UTF-8 and blank lines toggle reversibly" {
    const text = "\t  α\r\n  \r\n\t  \tβ\r\nnext";
    const to = text.len - 4;
    var ranges = [_]Range{sel(0, to)};
    const out = (try transform(t.allocator, text, &ranges, "path/app.TSX")).?;
    defer t.allocator.free(out);
    try t.expectEqualStrings("\t  // α\r\n  \r\n\t  // \tβ\r\nnext", out);
    try t.expectEqual(sel(0, to + 6), ranges[0]);
    const back = (try transform(t.allocator, out, &ranges, "typescript")).?;
    defer t.allocator.free(back);
    try t.expectEqualStrings(text, back);
    try t.expectEqual(sel(0, to), ranges[0]);
}

test "separate selections independently add and remove, including touching column zero" {
    var ranges = [_]Range{ sel(0, 2), sel(2, 2), sel(6, 6), sel(14, 14) };
    const out = (try transform(t.allocator, "a\nb\n// c\nend\n//d", &ranges, "zig")).?;
    defer t.allocator.free(out);
    try t.expectEqualStrings("// a\n// b\nc\nend\nd", out);
    try t.expectEqualSlices(Range, &.{ sel(3, 5), sel(8, 8), sel(10, 10), sel(16, 16) }, &ranges);
}

test "multiple cursors and selections sharing lines have one edit per line" {
    var ranges = [_]Range{ sel(0, 0), sel(1, 3), sel(3, 6), sel(7, 7) };
    const out = (try transform(t.allocator, "abc\nxyz", &ranges, "assemblyscript")).?;
    defer t.allocator.free(out);
    try t.expectEqualStrings("// abc\n// xyz", out);
    try t.expectEqualSlices(Range, &.{ sel(3, 3), sel(4, 6), sel(6, 12), sel(13, 13) }, &ranges);
}

test "mixed lines and whitespace prefixes preserve previously commented code" {
    const text = "  // a\n \tb";
    var ranges = [_]Range{sel(0, text.len)};
    const out = (try transform(t.allocator, text, &ranges, "RS")).?;
    defer t.allocator.free(out);
    try t.expectEqualStrings(" //  // a\n // \tb", out);
    const back = (try transform(t.allocator, out, &ranges, "Rust")).?;
    defer t.allocator.free(back);
    try t.expectEqualStrings(text, back);
}

test "empty carets, whitespace selections, unsupported language and allocation failure" {
    var ranges = [_]Range{ sel(2, 2), sel(4, 4) };
    const out = (try transform(t.allocator, "  \r\n", &ranges, "python")).?;
    defer t.allocator.free(out);
    try t.expectEqualStrings("  # \r\n# ", out);
    try t.expectEqualSlices(Range, &.{ sel(4, 4), sel(8, 8) }, &ranges);
    ranges[0] = sel(0, 3);
    try t.expect(try transform(t.allocator, " \t\n", ranges[0..1], "js") == null);
    try t.expect(try transform(t.allocator, "abc", ranges[0..1], "txt") == null);
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    try t.expectError(error.OutOfMemory, transform(failing.allocator(), "abc", ranges[0..1], "javascript"));
    try t.expectEqual(sel(0, 3), ranges[0]);
}
