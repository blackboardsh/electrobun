//! Whole-line edits for code textareas. Byte offsets in each selected block
//! move together. The caller keeps selection direction and the undo snapshot.
const std = @import("std");

pub const Range = struct { anchor: u32, caret: u32 };

const Block = struct {
    start: usize,
    end: usize, // end of content, excluding a trailing CRLF or LF
    next: usize, // first byte after the delimiter

    fn at(text: []const u8, start: usize, last: usize) Block {
        const lf = std.mem.indexOfScalarPos(u8, text, last, '\n') orelse
            return .{ .start = start, .end = text.len, .next = text.len };
        const cr = lf > start and text[lf - 1] == '\r';
        return .{ .start = start, .end = lf - @as(usize, @intFromBool(cr)), .next = lf + 1 };
    }

    fn startOfLine(text: []const u8, pos: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, text[0..pos], '\n')) |lf| lf + 1 else 0;
    }

    fn lastByte(r: Range) usize {
        // A selection ending at column zero excludes the following line.
        return if (r.caret == r.anchor) r.caret else r.caret - 1;
    }

    // Coalesce same-line and adjacent selections before swapping. Scan each
    // line's end only once, even with many cursors on one very long line.
    fn take(text: []const u8, ranges: []const Range, index: *usize, duplicate: bool) Block {
        const first = ranges[index.*];
        var block = at(text, startOfLine(text, first.anchor), lastByte(first));
        index.* += 1;
        while (index.* < ranges.len) : (index.* += 1) {
            const r = ranges[index.*];
            // The next range may start midway through the adjacent line.
            if (r.anchor > block.next and std.mem.indexOfScalar(u8, text[block.next..r.anchor], '\n') != null) break;
            const last = lastByte(r);
            if (last < block.next or block.next == block.end) continue;
            // The caret after a final delimiter can insert another empty line,
            // but isn't a physical row that can be swapped with its neighbour.
            if (!duplicate and block.next == text.len) break;
            block = at(text, block.start, last);
        }
        return block;
    }

    fn separator(b: Block, text: []const u8) []const u8 {
        if (b.end != b.next) return text[b.end..b.next];
        // Duplicating the last unterminated line needs a separator between
        // the copies. Use the closest previous EOL, or LF for a one-line file.
        if (std.mem.lastIndexOfScalar(u8, text, '\n')) |lf| {
            if (lf > 0 and text[lf - 1] == '\r') return "\r\n";
        }
        return "\n";
    }

    fn movable(b: Block, text: []const u8, down: bool) bool {
        return if (down) b.next < text.len else b.start > 0 and b.start < text.len;
    }

    fn map(b: Block, pos: u32, start: usize, eol: usize) u32 {
        const offset = if (pos <= b.end) pos - b.start else b.end - b.start + (if (pos == b.next) eol else @min(pos - b.end, eol));
        return @intCast(start + offset);
    }
};

/// Ranges must be sorted, normalized and non-overlapping. On null or error
/// they are unchanged. The caller owns the returned replacement document.
pub fn transform(a: std.mem.Allocator, text: []const u8, ranges: []Range, down: bool, duplicate: bool) !?[]u8 {
    if (ranges.len == 0) return null;
    var length = text.len;
    var index: usize = 0;
    var changed = false;
    while (index < ranges.len) {
        const b = Block.take(text, ranges, &index, duplicate);
        if (duplicate) {
            length = try std.math.add(usize, length, b.end - b.start);
            length = try std.math.add(usize, length, b.separator(text).len);
            changed = true;
        } else if (b.movable(text, down)) {
            changed = true;
            break;
        }
    }
    if (!changed) return null;
    if (length > std.math.maxInt(u32)) return error.Overflow;

    // From here on nothing can fail, so it's safe to remap ranges in place.
    const result = try a.alloc(u8, length);
    var out: std.ArrayList(u8) = .initBuffer(result);
    var consumed: usize = 0;
    index = 0;
    while (index < ranges.len) {
        const begin = index;
        const b = Block.take(text, ranges, &index, duplicate);
        const body = text[b.start..b.end];
        var start: usize = undefined;
        var eol: usize = undefined;
        if (duplicate) {
            const sep = b.separator(text);
            out.appendSliceAssumeCapacity(text[consumed..b.start]);
            start = out.items.len + (if (down) body.len + sep.len else 0);
            eol = if (down) b.next - b.end else sep.len;
            out.appendSliceAssumeCapacity(body);
            out.appendSliceAssumeCapacity(sep);
            out.appendSliceAssumeCapacity(text[b.start..b.next]);
            consumed = b.next;
        } else if (!b.movable(text, down)) {
            continue;
        } else if (down) {
            // Swap content, leaving the two outer line terminators in place.
            const next = Block.at(text, b.next, b.next);
            out.appendSliceAssumeCapacity(text[consumed..b.start]);
            out.appendSliceAssumeCapacity(text[next.start..next.end]);
            out.appendSliceAssumeCapacity(text[b.end..b.next]);
            start = out.items.len;
            eol = next.next - next.end;
            out.appendSliceAssumeCapacity(body);
            consumed = next.end;
        } else {
            const prev = Block.at(text, Block.startOfLine(text, b.start - 1), b.start - 1);
            out.appendSliceAssumeCapacity(text[consumed..prev.start]);
            start = out.items.len;
            eol = prev.next - prev.end;
            out.appendSliceAssumeCapacity(body);
            out.appendSliceAssumeCapacity(text[prev.end..prev.next]);
            out.appendSliceAssumeCapacity(text[prev.start..prev.end]);
            consumed = b.end;
        }
        for (ranges[begin..index]) |*r| {
            r.anchor = b.map(r.anchor, start, eol);
            r.caret = b.map(r.caret, start, eol);
        }
    }
    out.appendSliceAssumeCapacity(text[consumed..]);
    std.debug.assert(out.items.len == result.len);
    return result;
}

fn span(lo: u32, hi: u32) Range {
    return .{ .anchor = lo, .caret = hi };
}

fn check(text: []const u8, initial: []const Range, down: bool, duplicate: bool, expected: ?[]const u8, after: []const Range) !void {
    const t = std.testing;
    const ranges = try t.allocator.dupe(Range, initial);
    defer t.allocator.free(ranges);
    const result = try transform(t.allocator, text, ranges, down, duplicate);
    defer if (result) |bytes| t.allocator.free(bytes);
    if (expected) |bytes| try t.expectEqualStrings(bytes, result orelse return error.MissingEdit) else try t.expect(result == null);
    try t.expectEqualSlices(Range, after, ranges);
}

test "move UTF-8 lines with and without final delimiters, excluding column zero" {
    try check("α\nβ\nlast", &.{span(3, 6)}, true, false, "α\nlast\nβ", &.{span(8, 10)});
    try check("α\nβ\nlast\n", &.{span(3, 6)}, true, false, "α\nlast\nβ\n", &.{span(8, 11)});
    try check("0\r\n😀\r\nα", &.{span(9, 11)}, false, false, "0\r\nα\r\n😀", &.{span(3, 5)});
    try check("0\r\n😀\r\nα", &.{span(3, 9)}, false, false, "😀\r\n0\r\nα", &.{span(0, 6)});
    try check("aa\r\nb\nc", &.{span(4, 6)}, false, false, "b\r\naa\nc", &.{span(0, 3)});
}

test "merge adjacent lines and process separated groups independently in either direction" {
    const input = "a\nbb\nccc\nd\nee\nf";
    const ranges = [_]Range{ span(2, 3), span(5, 8), span(11, 13) };
    try check(input, &ranges, false, false, "bb\nccc\na\nee\nd\nf", &.{ span(0, 1), span(3, 6), span(9, 11) });
    try check(input, &ranges, true, false, "a\nd\nbb\nccc\nf\nee", &.{ span(4, 5), span(7, 10), span(13, 15) });
    try check("a\nb\nc", &.{ span(0, 0), span(4, 4) }, true, false, "b\na\nc", &.{ span(2, 2), span(4, 4) });
    try check("a\nb\nc", &.{ span(0, 0), span(4, 4) }, false, false, "a\nc\nb", &.{ span(0, 0), span(2, 2) });
    try check("a\nb\nc\nd", &.{span(2, 6)}, false, false, "b\nc\na\nd", &.{span(0, 4)});
}

test "duplicate each selected block once and keep selections in the requested copy" {
    const ranges = [_]Range{ span(0, 0), span(1, 2), span(3, 4), span(7, 8) };
    try check("ab\nc\nd\ne", &ranges, false, true, "ab\nc\nab\nc\nd\ne\ne", &.{ span(0, 0), span(1, 2), span(3, 4), span(12, 13) });
    try check("ab\nc\nd\ne", &ranges, true, true, "ab\nc\nab\nc\nd\ne\ne", &.{ span(5, 5), span(6, 7), span(8, 9), span(14, 15) });
    try check("a\r\nb", &.{span(0, 3)}, true, true, "a\r\na\r\nb", &.{span(3, 6)});
    try check("a\r\nb", &.{span(4, 4)}, true, true, "a\r\nb\r\nb", &.{span(7, 7)});
    try check("😀", &.{span(0, 4)}, true, true, "😀\n😀", &.{span(5, 9)});
}

test "empty final lines, edge no-ops and duplicate at EOF" {
    try check("", &.{span(0, 0)}, false, false, null, &.{span(0, 0)});
    try check("", &.{span(0, 0)}, true, true, "\n", &.{span(1, 1)});
    try check("a\nb\n", &.{span(2, 2)}, true, false, null, &.{span(2, 2)});
    try check("a\nb\n", &.{span(4, 4)}, false, false, null, &.{span(4, 4)});
    try check("a\nb\n", &.{span(0, 4)}, true, false, null, &.{span(0, 4)});
    try check("x\r\n", &.{span(3, 3)}, true, true, "x\r\n\r\n", &.{span(5, 5)});
    try check("a\n\n", &.{span(2, 2)}, false, false, "\na\n", &.{span(0, 0)});
    try check("x\nx", &.{span(0, 0)}, true, false, "x\nx", &.{span(2, 2)});
    try check("a\nb", &.{}, true, true, null, &.{});
}

test "adjacent cursors in the middle and at the end of lines stay together" {
    const ranges = [_]Range{ span(1, 1), span(5, 5) };
    try check("ab\ncd", &ranges, true, false, null, &ranges);
    try check("ab\ncd", &ranges, false, false, null, &ranges);
    try check("ab\ncd\ne", &ranges, true, false, "e\nab\ncd", &.{ span(3, 3), span(7, 7) });
    try check("ab\ncd", &ranges, true, true, "ab\ncd\nab\ncd", &.{ span(7, 7), span(11, 11) });
}

test "allocation failure leaves selections untouched" {
    var ranges = [_]Range{ span(0, 0), span(4, 4) };
    const original = ranges;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, transform(failing.allocator(), "a\nb\nc", &ranges, true, true));
    try std.testing.expectEqualSlices(Range, &original, &ranges);
}
