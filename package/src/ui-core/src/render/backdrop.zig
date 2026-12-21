//! A single top-level, pixel-aligned backdrop with an optional solid scrim.
//! It reads the preceding frame contents, never the overlay being painted.
//! Other effects continue through their ordinary grouped compositor.
const std = @import("std");
const geom = @import("../geom.zig");
const Cmd = @import("../paint.zig").Cmd;

pub const Plan = struct {
    start: usize,
    end: usize,
    bounds: [4]u32,
    css_bounds: geom.Rect,
    sigma: f32,
    viewport_clips: usize,
    // The cached prefix includes the fill as well as the filtered backdrop.
    tint: ?geom.Color,
};

pub const max_sigma = 8;
pub const max_radius = 3 * max_sigma;

/// Both sides of the split must be independent, balanced display lists.
/// Never flatten a rounded, clipped, transformed or translucent group.
pub fn plan(cmds: []const Cmd, w: u32, h: u32, scale: f32) ?Plan {
    var depth: usize = 0;
    var result: ?Plan = null;
    var viewport_clips: usize = 0;
    for (cmds, 0..) |*cmd, i| switch (cmd.*) {
        .push_clip => |clip| {
            // Root overflow clips exactly covering the viewport do not
            // affect samples. Their closing instructions can trail the split.
            if (depth == viewport_clips and clip.rect.x <= 0 and clip.rect.y <= 0 and
                clip.rect.right() * scale >= @as(f32, @floatFromInt(w)) and
                clip.rect.bottom() * scale >= @as(f32, @floatFromInt(h)) and
                std.meta.eql(clip.radii, geom.Corners{})) viewport_clips += 1;
            depth += 1;
        },
        .push_transform => depth += 1,
        .pop_clip, .pop_transform, .pop_layer => {
            if (depth == 0) return null;
            if (depth == viewport_clips) {
                if (cmd.* != .pop_clip) return null;
                viewport_clips -= 1;
            }
            depth -= 1;
        },
        .surface => return null,
        .push_layer => |l| {
            if (l.filters.len != 0) return null;
            depth += 1;
            if (l.backdrop.len == 0) continue;
            if (result != null or depth != viewport_clips + 1 or l.opacity != 1 or l.backdrop.len != 1 or
                l.backdrop[0] != .blur or !std.meta.eql(l.radii, geom.Corners{})) return null;
            const sigma = l.backdrop[0].blur * scale;
            if (!(sigma >= 0.5 and sigma <= max_sigma)) return null;
            var last = i + 1;
            var tint: ?geom.Color = null;
            if (last < cmds.len and cmds[last] == .rect) {
                const fill = cmds[last].rect;
                if (!std.meta.eql(fill.rect, l.bounds) or !std.meta.eql(fill.radii, l.radii)) return null;
                tint = fill.color;
                last += 1;
            }
            if (last >= cmds.len or cmds[last] != .pop_layer) return null;
            const rect = l.bounds;
            var box: [4]u32 = undefined;
            for ([_]f32{ rect.x, rect.y, rect.right(), rect.bottom() }, 0..) |edge, j| {
                const px = std.math.clamp(edge * scale, 0, @as(f32, @floatFromInt(if (j % 2 == 0) w else h)));
                if (!std.math.isFinite(px) or @abs(px - @round(px)) > 0.001) return null;
                box[j] = @intFromFloat(@round(px));
            }
            if (box[0] >= box[2] or box[1] >= box[3]) return null;
            result = .{ .start = i, .end = last + 1, .bounds = box, .css_bounds = rect, .sigma = sigma, .tint = tint, .viewport_clips = viewport_clips };
        },
        else => {},
    };
    return if (depth == viewport_clips) result else null;
}

/// The software, WebGPU and native presenters share one normalized kernel.
pub const Kernel = struct {
    count: usize,
    weights: [max_radius + 1]u32,

    pub fn init(sigma: f32) Kernel {
        var count: usize = @intFromFloat(@ceil(sigma * 3));
        var kernel: [max_radius + 1]f32 = undefined;
        var total: f32 = 1;
        for (1..count + 1) |i| {
            const dx = @as(f32, @floatFromInt(i)) / sigma;
            kernel[i] = @exp(-0.5 * dx * dx);
            total += kernel[i] * 2;
        }
        // Round cumulative weights, keeping the kernel symmetric and the sum
        // exactly 256 even on a uniformly colored or transparent backdrop.
        var weights: [max_radius + 1]u32 = undefined;
        var part: f32 = 0;
        var prev: u32 = 0;
        for (1..count + 1) |i| {
            part += kernel[i] * 256 / total;
            const n: u32 = @intFromFloat(part + 0.5);
            weights[i] = n - prev;
            prev = n;
        }
        weights[0] = 256 - 2 * prev;
        while (count > 1 and weights[count] == 0) count -= 1;
        return .{ .count = count, .weights = weights };
    }

    /// Pair neighboring taps at their weighted midpoint so hardware linear
    /// filtering performs two Gaussian samples at once. The presenter reads
    /// [centerWeight, count] followed by [offset, weight] for each pair.
    pub fn emit(k: *const Kernel, alloc: std.mem.Allocator, stream: *std.ArrayList([2]u32)) !void {
        try stream.append(alloc, .{ @bitCast(@as(f32, @floatFromInt(k.weights[0])) / 256), @intCast((k.count + 1) / 2) });
        var i: usize = 1;
        while (i <= k.count) : (i += 2) {
            const a = k.weights[i];
            const b = if (i < k.count) k.weights[i + 1] else 0;
            const sum: f32 = @floatFromInt(a + b);
            const offset = @as(f32, @floatFromInt(i)) + @as(f32, @floatFromInt(b)) / @max(1, sum);
            try stream.append(alloc, .{ @bitCast(offset), @bitCast(sum / 256) });
        }
    }
};

// Ungrouped rectangular scrims do not need an extra RGBA layer. Blur
// premultiplied pixels in place, keeping just the horizontal rows that the
// vertical pass still needs. Each of the four u16 lanes fits 255*256+128.
inline fn lanes(pixel: u32) u64 {
    return (pixel & 0x00ff00ff) | (@as(u64, pixel & 0xff00ff00) << 24);
}

inline fn pack(sum: u64) u32 {
    const n = sum + 0x0080008000800080;
    return @truncate(((n >> 8) & 0x00ff00ff) | ((n >> 32) & 0xff00ff00));
}

pub fn blur(alloc: std.mem.Allocator, pixels: []u8, stride: usize, info: Plan) !void {
    const x0 = info.bounds[0];
    const y0 = info.bounds[1];
    const width = info.bounds[2] - x0;
    const height = info.bounds[3] - y0;
    const kernel = Kernel.init(info.sigma);
    const count = kernel.count;
    const weights = &kernel.weights;
    const source = std.mem.bytesAsSlice(u32, pixels);
    const row_count = @min(height, 2 * count + 1);
    // Expand each input pixel once, not again for every kernel tap. Edge
    // padding also keeps clamps out of the horizontal inner loop.
    const expanded = try alloc.alloc(u64, width + 2 * count);
    defer alloc.free(expanded);
    const ring = try alloc.alloc(u64, row_count * width);
    defer alloc.free(ring);
    var next: usize = 0;
    var rows: [2 * max_radius + 1][*]const u64 = undefined;
    for (0..height) |y| {
        while (next <= @min(y + count, height - 1)) : (next += 1) {
            const src = source[(next + y0) * stride + x0 ..][0..width];
            const out = ring[(next % row_count) * width ..][0..width];
            if (next > 0 and std.mem.eql(u8, std.mem.sliceAsBytes(src), std.mem.sliceAsBytes(source[(next - 1 + y0) * stride + x0 ..][0..width]))) {
                @memcpy(out, ring[((next - 1) % row_count) * width ..][0..width]);
                continue;
            }
            @memset(expanded[0..count], lanes(src[0]));
            for (src, 0..) |pixel, x| expanded[count + x] = lanes(pixel);
            @memset(expanded[count + width ..], lanes(src[width - 1]));
            for (0..width) |x| {
                const center = count + x;
                var sum = expanded[center] * weights[0];
                for (1..count + 1) |i| sum += (expanded[center - i] + expanded[center + i]) * weights[i];
                out[x] = lanes(pack(sum));
            }
        }
        for (0..2 * count + 1) |i| {
            const index = @min(height - 1, (y + i) -| count);
            rows[i] = ring[(index % row_count) * width ..].ptr;
        }
        const dst = source[(y + y0) * stride + x0 ..][0..width];
        for (0..width) |x| {
            var sum = rows[count][x] * weights[0];
            for (1..count + 1) |i| sum += (rows[count - i][x] + rows[count + i][x]) * weights[i];
            dst[x] = pack(sum);
        }
    }
}

test "backdrop filters in place without darkening edge alpha, reading row gaps or touching neighboring pixels" {
    const expect = std.testing.expectEqual;
    var rgba: [9 * 13][4]u8 = @splat(.{ 3, 4, 5, 9 });
    for (0..7) |y| for (0..8) |x| {
        rgba[(y + 1) * 13 + 2 + x] = .{ 70, 15, 25, 94 };
    };
    var info = Plan{ .bounds = .{ 2, 1, 10, 8 }, .css_bounds = .{}, .start = 0, .end = 2, .sigma = 8, .tint = null, .viewport_clips = 0 };
    const before = rgba;
    try blur(std.testing.allocator, std.mem.asBytes(&rgba), 13, info);
    try std.testing.expectEqualSlices([4]u8, &before, &rgba);
    info.sigma = 2;
    rgba[4 * 13 + 5] = .{ 180, 120, 160, 200 };
    try blur(std.testing.allocator, std.mem.asBytes(&rgba), 13, info);
    try expect(rgba[3 * 13 + 5], rgba[5 * 13 + 5]);
    try expect(rgba[4 * 13 + 4], rgba[4 * 13 + 6]);
    try std.testing.expect(rgba[4 * 13 + 5][0] > 70 and rgba[4 * 13 + 5][3] > 94);
    try expect(before[4 * 13 + 1], rgba[4 * 13 + 1]);
    try expect(before[4 * 13 + 10], rgba[4 * 13 + 10]);
    info.bounds = .{ 5, 4, 6, 5 };
    const center = rgba[4 * 13 + 5];
    try blur(std.testing.allocator, std.mem.asBytes(&rgba), 13, info);
    try expect(center, rgba[4 * 13 + 5]);
}
