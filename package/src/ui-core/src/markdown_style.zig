//! Opt-in block typography for visual Markdown textareas. CSS custom
//! properties are resolved by the ordinary cascade, including var() aliases.
//! Keep metrics numeric and independent of the style arena. Paint colors
//! may change without reshaping the document.
const std = @import("std");
const Style = @import("style.zig").Style;
const Color = @import("geom.zig").Color;
const S = []const u8;

fn get(st: *const Style, name: S) S {
    const vars = st.customs orelse return "";
    return std.mem.trim(u8, vars.lookup(name, 0, &.{}) orelse "", " \n\r\t");
}

fn number(raw: S, fallback: f32, min: f32, max: f32) f32 {
    if (raw.len == 0 or raw.len > 24) return fallback;
    const value = std.fmt.parseFloat(f32, raw) catch return fallback;
    return if (std.math.isFinite(value) and value >= min and value <= max) value else fallback;
}

pub fn length(st: *const Style, name: S, fallback: f32) f32 {
    const raw = get(st, name);
    if (std.mem.endsWith(u8, raw, "em")) return number(raw[0 .. raw.len - 2], fallback / @max(1, st.font_size), 0, 16) * st.font_size;
    if (std.mem.endsWith(u8, raw, "px")) return number(raw[0 .. raw.len - 2], fallback, 0, 512);
    return if (std.mem.eql(u8, raw, "0")) 0 else fallback;
}

pub fn color(st: *const Style, name: S, fallback: Color) Color {
    const raw = get(st, name);
    if (raw.len == 0 or raw[0] != '#') return fallback;
    return @import("css/values.zig").parseHex(raw[1..]) orelse fallback;
}

pub fn steppedCheck(st: *const Style) bool {
    return std.mem.eql(u8, get(st, "--markdown-task-check-style"), "stepped");
}

pub const Marker = enum(u8) { none, checked, unchecked, quote };

pub const Metrics = struct {
    gap: f32,
    heading_sizes: [7]f32 = .{ 1, 1.75, 1.5, 1.32, 1.18, 1.1, 1 },
    heading_height: f32,
    heading_weight: f32,
    heading_after: f32,
    strong_weight: f32,
    task_size: f32,
    task_gap: f32,
    task_strike: bool,
    quote_width: f32,
    quote_gap: f32,
    cell_x: f32,
    cell_y: f32,
    cell_after: f32,
    header_weight: f32,
    center_headers: bool,
    fixed_columns: bool,

    pub fn advance(m: *const Metrics, mark: Marker) f32 {
        return switch (mark) {
            .quote => m.quote_width + m.quote_gap,
            .checked, .unchecked => m.task_size + m.task_gap,
            .none => 0,
        };
    }
};

pub fn metrics(st: *const Style) ?Metrics {
    if (!std.mem.eql(u8, get(st, "--markdown-layout"), "blocks")) return null;
    const em = st.font_size;
    var result = Metrics{
        .gap = length(st, "--markdown-block-gap", em),
        .heading_height = number(get(st, "--markdown-heading-line-height"), 1.5, 1, 4),
        .heading_weight = number(get(st, "--markdown-heading-weight"), 700, 1, 1000),
        .heading_after = number(get(st, "--markdown-heading-gap"), 0.5, 0, 8),
        .strong_weight = number(get(st, "--markdown-strong-weight"), 700, 1, 1000),
        .task_size = @max(1, length(st, "--markdown-task-size", em)),
        .task_gap = length(st, "--markdown-task-gap", em / 2),
        .task_strike = !std.mem.eql(u8, get(st, "--markdown-task-decoration"), "none"),
        .quote_width = length(st, "--markdown-quote-width", 2),
        .quote_gap = length(st, "--markdown-quote-gap", em / 2),
        .cell_x = length(st, "--markdown-cell-padding-inline", em / 2),
        .cell_y = length(st, "--markdown-cell-padding-block", em / 4),
        .cell_after = length(st, "--markdown-cell-gap", 0),
        .header_weight = number(get(st, "--markdown-table-header-weight"), 700, 1, 1000),
        .center_headers = std.mem.eql(u8, get(st, "--markdown-table-header-align"), "center"),
        .fixed_columns = std.mem.eql(u8, get(st, "--markdown-table-layout"), "fixed"),
    };
    var sizes = std.mem.tokenizeAny(u8, get(st, "--markdown-heading-scales"), " \n\r\t");
    for (result.heading_sizes[1..]) |*size| size.* = number(sizes.next() orelse break, size.*, 0.1, 8);
    return result;
}

/// The previous CSS declaration may already have been replaced. Compare
/// with the numeric snapshot owned by the last visual layout instead.
pub fn needsLayout(node: *const @import("dom.zig").Node, st: *const Style) bool {
    const box = @import("layout.zig").boxOfNode(node) orelse return false;
    const il = box.inline_layout orelse return false;
    if (il.visual_starts.len == 0) return false;
    const prior: ?Metrics = if (il.markdown_metrics) |m| m.* else null;
    return !std.meta.eql(prior, metrics(st));
}

test {
    _ = @import("markdown_style_test.zig");
}
