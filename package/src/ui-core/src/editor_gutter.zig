//! Source line numbers on code fields. Hit testing and painting use the
//! same row layout, including empty lines and partial rows after scrolling.
const std = @import("std");
const geom = @import("geom.zig");
const dom = @import("dom.zig");
const style = @import("style.zig");
const InlineLayout = @import("inline.zig").InlineLayout;

pub fn enabled(doc: *const dom.Document, id: dom.NodeId, st: *const style.Style) bool {
    return doc.node(id).tag == doc.atoms.textarea and (st.white_space == .pre or st.white_space == .pre_wrap) and
        doc.getAttribute(id, "data-line-numbers") != null and doc.getAttribute(id, "data-code-editor") != null;
}

pub fn gap(doc: *const dom.Document, id: dom.NodeId) f32 {
    const raw = doc.getAttribute(id, "data-line-number-gap") orelse return 8;
    return @floatFromInt(std.fmt.parseInt(u8, raw, 10) catch 8);
}

/// Resolve the editor's CSS color aliases after theme changes. An absent
/// or invalid override leaves the ordinary text control palette intact.
pub fn color(st: *const style.Style, id: dom.NodeId, name: []const u8) ?geom.Color {
    const vars = st.customs orelse return null;
    const raw = vars.lookup(name, id, &.{}) orelse return null;
    const value = std.mem.trim(u8, raw, " \n\t\r");
    if (value.len == 0 or value[0] != '#') return null;
    return @import("css/values.zig").parseHex(value[1..]);
}

pub fn start(il: *const InlineLayout, index: usize) ?u32 {
    if (index >= il.lines.len) return null;
    const row = il.lines[index];
    if (row.empty_offset) |off| return off;
    if (row.frag_start == row.frag_end) return null;
    return il.frags[row.frag_start].text_start;
}

pub fn sourceLine(il: *const InlineLayout, index: usize) usize {
    return if (il.code_lines.len == 0) index else il.code_lines[index];
}

pub fn startsLine(il: *const InlineLayout, index: usize) bool {
    return il.code_lines.len == 0 or index == 0 or il.code_lines[index - 1] != il.code_lines[index];
}

// A single minified source line can occupy thousands of wrapped rows.
fn firstRow(il: *const InlineLayout, line: usize) usize {
    if (il.code_lines.len == 0) return line;
    var lo: usize = 0;
    var hi = il.code_lines.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (il.code_lines[mid] < line) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn lineAtOffset(il: *const InlineLayout, offset: u32) usize {
    var lo: usize = 0;
    var hi = il.lines.len;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        const pos = start(il, mid) orelse break;
        if (pos <= offset) lo = mid else hi = mid;
    }
    return lo;
}

pub const Range = struct { lo: u32, hi: u32 };

pub fn lineAtY(il: *const InlineLayout, y: f32, len: u32) ?Range {
    var lo: usize = 0;
    var hi = il.lines.len;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (il.lines[mid].y <= y) lo = mid else hi = mid;
    }
    const source = sourceLine(il, lo);
    const first = start(il, firstRow(il, source)) orelse return null;
    const last = start(il, firstRow(il, source + 1)) orelse len;
    if (first > last or last > len) return null;
    return .{ .lo = first, .hi = last };
}
