//! Position visual Markdown blocks after shaping. Each cell uses the original
//! source fragments, including rich text spans and link hit ranges.
const std = @import("std");
const blocks = @import("markdown_blocks.zig");
const text = @import("inline.zig");
const Box = text.MarkdownBox;
const A = std.mem.Allocator;
const Boxes = std.ArrayList(Box);

/// Source items arrive in order. Never scan earlier blocks for each run.
pub fn contains(remaining: *[]const blocks.Block, at: u32) bool {
    while (remaining.len != 0) {
        switch (remaining.*[0]) {
            inline else => |block| if (at < block.end) return at >= block.start,
        }
        remaining.* = remaining.*[1..];
    }
    return false;
}

/// A click in the top inset belongs to the first code line, not the
/// previous paragraph. The lower inset already hits the last code line.
pub fn hitY(boxes: []const Box, y: f32) f32 {
    var lo: usize = 0;
    var hi = boxes.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (boxes[mid].y <= y) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return y;
    const box = boxes[lo - 1];
    if (box.kind == .code and y < box.y + box.padding_y) return box.y + box.padding_y;
    return y;
}

const Point = union(enum) { x: f32, offset: u32 };

/// Padded cells claim their full width even when they have no glyphs.
pub fn cellAt(boxes: []const Box, y: f32, point: Point) ?Box {
    var lo: usize = 0;
    var hi = boxes.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (boxes[mid].y < y) lo = mid + 1 else hi = mid;
    }
    var previous: ?Box = null;
    for (boxes[lo..]) |box| {
        if (box.y != y or box.kind == .code) break;
        switch (point) {
            .x => |x| if (x < box.x + box.w) return box,
            .offset => |at| if (at <= box.end) {
                if (at < box.start) if (previous) |prev| {
                    if (at - prev.end < box.start - at) return prev;
                };
                return box;
            },
        }
        previous = box;
    }
    return previous;
}

fn shift(il: *text.InlineLayout, line: *text.Line, dx: f32, dy: f32) void {
    line.x += dx;
    line.y += dy;
    line.baseline += dy;
    for (il.frags[line.frag_start..line.frag_end]) |*f| {
        f.x += dx;
        f.y += dy;
        f.baseline += dy;
    }
}

fn table(il: *text.InlineLayout, rows: []text.Line, grid: blocks.Grid, boxes: *Boxes, scratch: A, output: A, in: text.Input, dy: *f32) !void {
    const em = in.owner_style.font_size;
    const px = @max(6, @round(em * 0.65));
    const py = @max(3, @round(em * 0.35));
    const widths = try scratch.alloc(f32, grid.columns);
    @memset(widths, em * 3 + 2 * px);
    const first = boxes.items.len;
    // Measure all rows before moving any fragment so columns align even
    // when the widest entry is on the last row.
    for (rows, 0..) |row, r| {
        var fi = row.frag_start;
        for (grid.cells[r * grid.columns ..][0..grid.columns], 0..) |cell, col| {
            const begin = fi;
            var width: f32 = 0;
            while (fi < row.frag_end and il.frags[fi].text_start < cell.end) : (fi += 1) width += il.frags[fi].w;
            widths[col] = @max(widths[col], width + 2 * px);
            try boxes.append(output, .{
                .kind = if (r == 0) .header else .cell,
                .x = 0,
                .y = 0,
                .w = width,
                .h = row.h + 2 * py,
                .start = @intCast(cell.start),
                .end = @intCast(cell.end),
                .frag_start = begin,
                .frag_end = fi,
                .padding_y = py,
            });
        }
    }
    var total: f32 = 0;
    for (widths) |w| total += w;
    const extra = @max(0, (in.avail orelse total) - total) / @as(f32, @floatFromInt(grid.columns));
    const placed = boxes.items[first..];
    for (rows, 0..) |*row, r| {
        const cells = placed[r * grid.columns ..][0..grid.columns];
        row.y += dy.*;
        row.baseline += dy.* + py;
        row.h += 2 * py;
        row.empty_offset = null;
        var x: f32 = 0;
        for (cells, 0..) |*box, col| {
            const w = widths[col] + extra;
            const free = @max(0, w - box.w - 2 * px);
            box.x = x;
            box.y = row.y;
            box.w = w;
            box.text_x = x + px + switch (grid.cells[r * grid.columns + col].alignment) {
                .left => @as(f32, 0),
                .right => free,
                .center => free / 2,
            };
            var pen = box.text_x;
            for (il.frags[box.frag_start..box.frag_end]) |*f| {
                f.x = pen;
                pen += f.w;
                f.y += dy.* + py;
                f.baseline += dy.* + py;
            }
            x += w;
        }
        row.x = 0;
        row.w = x;
        il.width = @max(il.width, x);
        dy.* += 2 * py;
    }
}

pub fn position(il: *text.InlineLayout, list: []const blocks.Block, scratch: A, output: A, in: text.Input) !void {
    // The output arena lives with the editor until the next layout. Reserve
    // once so it never pins superseded copies of a large grid.
    var count: usize = 0;
    for (list) |block| count += switch (block) {
        .table => |grid| grid.cells.len,
        .code => 1,
    };
    var boxes = try Boxes.initCapacity(output, count);
    var i: usize = 0;
    var dy: f32 = 0;
    for (list) |block| {
        const start = switch (block) {
            inline else => |b| b.start,
        };
        const end = switch (block) {
            inline else => |b| b.end,
        };
        while (i < il.lines.len and il.visual_starts[i] < start) : (i += 1) shift(il, &il.lines[i], 0, dy);
        const first = i;
        while (i < il.lines.len and il.visual_starts[i] <= end) i += 1;
        if (i == first) continue;
        const rows = il.lines[first..i];
        switch (block) {
            .table => |grid| {
                if (grid.columns == 0 or rows.len > grid.cells.len / grid.columns) {
                    for (rows) |*row| shift(il, row, 0, dy);
                    continue;
                }
                try table(il, rows, grid, &boxes, scratch, output, in, &dy);
            },
            .code => |code| {
                const pad = @max(6, @round(in.owner_style.font_size * 0.75));
                const top = rows[0].y + dy;
                var width = @max(in.avail orelse 0, 2 * pad);
                dy += pad;
                for (rows, first..) |*row, index| {
                    width = @max(width, row.w + 2 * pad);
                    shift(il, row, pad - row.x, dy);
                    if (row.empty_offset != null) row.empty_offset = @intCast(std.math.clamp(@as(usize, il.visual_starts[index]), code.body, code.end_body));
                }
                const last = rows[rows.len - 1];
                try boxes.append(output, .{ .kind = .code, .padding_y = pad, .x = 0, .y = top, .w = width, .h = last.y + last.h + pad - top });
                il.width = @max(il.width, width);
                dy += pad;
            },
        }
    }
    for (il.lines[i..]) |*row| shift(il, row, 0, dy);
    il.height += dy;
    il.markdown_boxes = boxes.items;
}
