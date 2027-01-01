//! Annotations on plain editable text. The same range decoder feeds paint
//! and hover, so a malformed suffix cannot leave a partially active tooltip.
const std = @import("std");
const Color = @import("geom.zig").Color;
const parseHex = @import("css/values.zig").parseHex;

pub const Range = struct { anchor: u32, caret: u32, color: Color };
const Result = struct { count: usize = 0, tip: ?[]const u8 = null };
const max_marks = 1024;
const max_bytes = 65536;

fn offset(raw: []const u8, text: []const u8) ?u32 {
    if (raw.len == 0 or raw.len > 10) return null;
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u32, raw, 10) catch return null;
    if (n > text.len or (n < text.len and text[n] & 0xc0 == 0x80)) return null;
    return n;
}

fn decode(raw: []const u8, text: []const u8, out: ?[]Range, hit: ?u32) ?Result {
    if (raw.len > max_bytes or text.len == 0) return null;
    var result = Result{};
    var end: u32 = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        if (result.count >= max_marks) return null;
        var fields = std.mem.splitScalar(u8, line, ':');
        const a = offset(fields.next() orelse return null, text) orelse return null;
        const b = offset(fields.next() orelse return null, text) orelse return null;
        if (a < end or b < a) return null;
        const rgb = fields.next() orelse return null;
        if (rgb.len != 6) return null;
        const color = parseHex(rgb) orelse return null;
        const tip = fields.rest();
        if (tip.len > 1024 or std.mem.indexOfAny(u8, tip, "\r\x00") != null or !std.unicode.utf8ValidateSlice(tip)) return null;
        if (hit) |at| {
            if (at >= a and at < b and tip.len != 0) result.tip = tip;
        }
        if (out) |ranges| ranges[result.count] = .{ .anchor = a, .caret = b, .color = color };
        result.count += 1;
        end = b;
    }
    return result;
}

pub fn rangesFor(allocator: std.mem.Allocator, raw: []const u8, text: []const u8) ![]const Range {
    if (raw.len == 0 or raw.len > max_bytes) return &.{};
    const count = 1 + std.mem.countScalar(u8, raw, '\n');
    if (count > max_marks + 1) return &.{};
    const ranges = try allocator.alloc(Range, count);
    const result = decode(raw, text, ranges, null) orelse return &.{};
    return ranges[0..result.count];
}

pub fn tooltip(raw: []const u8, text: []const u8, at: u32) ?[]const u8 {
    return (decode(raw, text, null, at) orelse return null).tip;
}

test "text marks validate sorted UTF-8 boundaries and preserve colons in tooltip text" {
    const t = std.testing;
    const sample = "éABC";
    const valid = "0:2:123456:first:é\n2:4:aBcDeF:second\n";
    try t.expectEqualStrings("first:é", tooltip(valid, sample, 0).?);
    try t.expectEqualStrings("second", tooltip(valid, sample, 2).?);
    try t.expect(tooltip(valid, sample, 4) == null);
    for ([_][]const u8{ "0:1:123456:é", "0:9:123456:x", "2:0:aaaaaa:x", "0:2:xxxxxx:x", "0:2:123456:x\n0:3:fffaaa:overlap", "0:2:123456:x\n2:3:123456:\r", "0:2:123456:x\n2:3:123456:\xff" }) |invalid| {
        try t.expect(tooltip(invalid, sample, 0) == null);
    }
}
