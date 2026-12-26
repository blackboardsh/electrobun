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
    // Rows, columns, and source offsets are monotonic. Search both axes
    // together so painting a selected row never rescans each earlier cell.
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const box = boxes[mid];
        const before = box.y < y or (box.y == y and box.kind != .code and switch (point) {
            .x => |x| x >= box.x + box.w,
            .offset => |at| at > box.end,
        });
        if (before) lo = mid + 1 else hi = mid;
    }
    const previous: ?Box = if (lo > 0 and boxes[lo - 1].y == y and boxes[lo - 1].kind != .code) boxes[lo - 1] else null;
    if (lo == boxes.len or boxes[lo].y != y or boxes[lo].kind == .code) return previous;
    const box = boxes[lo];
    if (point == .offset and point.offset < box.start) if (previous) |prev| {
        if (point.offset - prev.end < box.start - point.offset) return prev;
    };
    return box;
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

fn finishQuotes(il: *text.InlineLayout, indices: []const u32, bottom: f32) void {
    for (indices) |i| {
        const f = &il.frags[i];
        f.h = bottom - il.lines[f.line].y;
    }
}

/// Map the source's empty separator rows to editable block gaps. A wrapped
/// task gets one trailing paragraph margin, not one margin per visual row.
pub fn spaceBlocks(il: *text.InlineLayout, src: []const u8, kinds: []const u16, list: []const blocks.Block, scratch: A, output: A) !void {
    const metrics = il.markdown_metrics.?;
    var remaining = list;
    var task = false;
    var heading_gap: f32 = 0;
    var quotes: std.ArrayList(u32) = .empty;
    var quote_start: usize = 0;
    var bottom: f32 = 0;
    var dy: f32 = 0;
    for (il.lines, il.visual_starts) |*row, start| {
        const hard = start == 0 or src[start - 1] == '\n';
        if (hard and task) dy += metrics.gap;
        shift(il, row, 0, dy);
        defer bottom = row.y + row.h;
        if (!hard) continue;
        task = false;
        finishQuotes(il, quotes.items[quote_start..], bottom);
        quote_start = quotes.items.len;
        if (start < src.len and src[start] == '\n' and !contains(&remaining, start)) {
            const space = @max(1, if (heading_gap > 0) heading_gap else metrics.gap);
            dy += space - row.h;
            row.baseline += (space - row.h) / 2;
            row.h = space;
            heading_gap = 0;
            continue;
        }
        if (heading_gap > 0) {
            shift(il, row, 0, heading_gap);
            dy += heading_gap;
            heading_gap = 0;
        }
        for (il.frags[row.frag_start..row.frag_end], row.frag_start..) |*f, fi| {
            if (f.marker == .quote) {
                try quotes.append(scratch, @intCast(fi));
            } else if (f.marker != .none) task = true;
            if (f.text_start < kinds.len and @import("markdown.zig").headingLevel(kinds[f.text_start]) != 0) heading_gap = f.style.font_size * metrics.heading_after;
        }
    }
    finishQuotes(il, quotes.items[quote_start..], bottom);
    il.markdown_quotes = try output.dupe(u32, quotes.items);
    il.height += dy;
}

/// The content width is also used by shaping and image measurement. Keep
/// one minimum pixel available even in a very narrow, scrollable grid.
pub fn cellWidth(block: blocks.Block, options: ?*const @import("markdown_style.zig").Metrics, avail: ?f32) ?f32 {
    const m = options orelse return null;
    const width = avail orelse return null;
    if (!m.fixed_columns or block != .table or block.table.columns == 0) return null;
    // Reserve the final border once. Every column owns its left edge.
    return @max(1, (width - 1) / @as(f32, @floatFromInt(block.table.columns)) - 2 * m.cell_x - 1);
}

fn table(il: *text.InlineLayout, rows: []text.Line, grid: blocks.Grid, boxes: *Boxes, scratch: A, output: A, in: text.Input, dy: *f32) !void {
    const em = in.owner_style.font_size;
    const m = il.markdown_metrics;
    const px = if (m) |opt| opt.cell_x + 1 else @max(6, @round(em * 0.65));
    const py = if (m) |opt| opt.cell_y + 0.5 else @max(3, @round(em * 0.35));
    const after = if (m) |opt| opt.cell_after else 0;
    const fixed = cellWidth(.{ .table = grid }, m, in.avail);
    const shared: f32 = if (fixed != null) 1 else 0;
    const widths = try scratch.alloc(f32, grid.columns);
    @memset(widths, if (fixed) |width| width + 2 * px - shared else em * 3 + 2 * px);
    const first = boxes.items.len;
    // Automatic columns need the widest entry across the whole grid.
    for (rows, 0..) |row, r| {
        var fi = row.frag_start;
        for (grid.cells[r * grid.columns ..][0..grid.columns], 0..) |cell, col| {
            const begin = fi;
            var width: f32 = 0;
            while (fi < row.frag_end and il.frags[fi].text_start < cell.end) : (fi += 1) width += il.frags[fi].w;
            if (fixed == null) widths[col] = @max(widths[col], width + 2 * px);
            try boxes.append(output, .{
                .kind = if (r == 0) .header else .cell,
                .last_col = col + 1 == grid.columns,
                .last_row = r + 1 == rows.len,
                .x = 0,
                .y = 0,
                .w = 0,
                .h = 0,
                .start = @intCast(cell.start),
                .end = @intCast(cell.end),
                .frag_start = begin,
                .frag_end = fi,
                .padding_y = py,
                .text_height = row.h,
            });
        }
    }
    var total: f32 = shared;
    for (widths) |w| total += w;
    const extra = @max(0, (in.avail orelse total) - total) / @as(f32, @floatFromInt(grid.columns));
    const placed = boxes.items[first..];
    for (rows, 0..) |*row, r| {
        const cells = placed[r * grid.columns ..][0..grid.columns];
        row.y += dy.*;
        row.baseline += dy.* + py;
        row.empty_offset = null;
        var x: f32 = 0;
        var growth: f32 = 0;
        for (cells, 0..) |*box, col| {
            box.x = x;
            box.y = row.y;
            const column = widths[col] + extra;
            box.w = column + if (box.last_col) shared else 0;
            const cell = grid.cells[r * grid.columns + col];
            const center = r == 0 and m != null and m.?.center_headers and !cell.explicit_alignment;
            // One logical source row can have different wrapping in each
            // column. Preserve row-major source ranges for editing and Tab.
            var begin = box.frag_start;
            var offset: f32 = 0;
            while (true) {
                var end = begin;
                var width: f32 = 0;
                while (end < box.frag_end) : (end += 1) {
                    const w = il.frags[end].w;
                    if (fixed != null and end != begin and width + w > fixed.? + 0.01) break;
                    width += w;
                }
                const free = @max(0, column + shared - width - 2 * px);
                var pen = x + px + if (center) free / 2 else switch (cell.alignment) {
                    .left => @as(f32, 0),
                    .right => free,
                    .center => free / 2,
                };
                if (begin == box.frag_start) box.text_x = pen;
                for (il.frags[begin..end]) |*f| {
                    f.x = pen;
                    pen += f.w;
                    f.y += dy.* + py + offset;
                    f.baseline += dy.* + py + offset;
                }
                if (end == box.frag_end) break;
                begin = end;
                offset += box.text_height;
            }
            box.last_text_y = box.y + py + offset;
            growth = @max(growth, offset);
            x += box.w;
        }
        // Adjacent borders are shared, with a final outer edge after the grid.
        const trailing: f32 = if (m != null and r + 1 == rows.len) 1 else 0;
        const added = 2 * py + after + growth + trailing;
        row.h += added;
        for (cells) |*box| box.h = row.h;
        row.x = 0;
        row.w = x;
        il.width = @max(il.width, x);
        dy.* += added;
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
                try boxes.append(output, .{ .kind = .code, .start = @intCast(code.start), .end = @intCast(code.end), .padding_y = pad, .x = 0, .y = top, .w = width, .h = last.y + last.h + pad - top });
                il.width = @max(il.width, width);
                dy += pad;
            },
        }
    }
    for (il.lines[i..]) |*row| shift(il, row, 0, dy);
    il.height += dy;
    if (il.markdown_metrics != null and il.markdown_metrics.?.fixed_columns) {
        // Intrinsic shaping saw the original unwrapped table lines.
        il.width = 0;
        for (il.lines) |row| il.width = @max(il.width, row.w);
        for (boxes.items) |box| il.width = @max(il.width, box.x + box.w);
    }
    il.markdown_boxes = boxes.items;
}
