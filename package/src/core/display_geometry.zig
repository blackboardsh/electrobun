//! Display snapshots use global, top-left logical coordinates. Backing pixels
//! are local to one display: multiplying an absolute desktop position by a
//! monitor's scale would give the wrong origin on mixed-DPI desktops.
const std = @import("std");

pub const Rect = extern struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    pub fn valid(r: Rect) bool {
        return r.width > 0 and r.height > 0 and
            std.math.isFinite(r.x) and std.math.isFinite(r.y) and
            std.math.isFinite(r.x + r.width) and std.math.isFinite(r.y + r.height) and
            std.math.isFinite(r.width * r.height);
    }
};

/// Six doubles from one display snapshot, exactly representable by native
/// SDKs and Float64Array. A result is an index into that snapshot, not an OS ID.
pub const Display = extern struct {
    bounds: Rect,
    scaleFactor: f64,
    isPrimary: f64,

    pub fn valid(d: Display) bool {
        return d.bounds.valid() and d.scaleFactor > 0 and std.math.isFinite(d.scaleFactor) and
            (d.isPrimary == 0 or d.isPrimary == 1);
    }
};

comptime {
    if (@sizeOf(Rect) != 4 * @sizeOf(f64) or @sizeOf(Display) != 6 * @sizeOf(f64))
        @compileError("display geometry must use tightly packed doubles");
}

/// Map global logical bounds into this display's backing pixels. Preserve
/// fractions and overhangs. Split across displays before rasterizing if needed.
pub fn logicalToPhysical(display: Display, logical: Rect) ?Rect {
    if (!display.valid() or !logical.valid()) return null;
    const scale = display.scaleFactor;
    const pixels: Rect = .{
        .x = (logical.x - display.bounds.x) * scale,
        .y = (logical.y - display.bounds.y) * scale,
        .width = logical.width * scale,
        .height = logical.height * scale,
    };
    return if (pixels.valid()) pixels else null;
}

/// Inverse of logicalToPhysical, using the same display snapshot.
pub fn physicalToLogical(display: Display, pixels: Rect) ?Rect {
    if (!display.valid() or !pixels.valid()) return null;
    const scale = display.scaleFactor;
    const logical: Rect = .{
        .x = display.bounds.x + pixels.x / scale,
        .y = display.bounds.y + pixels.y / scale,
        .width = pixels.width / scale,
        .height = pixels.height / scale,
    };
    return if (logical.valid()) logical else null;
}

/// Index with the most overlap in logical units, otherwise the shortest
/// rectangle-to-rectangle distance. Exact ties favor primary, then input order.
/// Work areas are for placement, not deciding which monitor a window is on.
pub fn bestDisplay(displays: []const Display, logical: Rect) ?usize {
    if (!logical.valid()) return null;
    var best: ?usize = null;
    var best_area: f64 = 0;
    var best_distance = std.math.inf(f64);
    for (displays, 0..) |display, i| {
        if (!display.valid()) continue;
        const b = display.bounds;
        // Negative overlaps give the separation on each axis.
        const dx = @min(logical.x + logical.width, b.x + b.width) - @max(logical.x, b.x);
        const dy = @min(logical.y + logical.height, b.y + b.height) - @max(logical.y, b.y);
        const area = @max(dx, 0) * @max(dy, 0);
        if (area < best_area) continue;
        const distance = if (area > 0) 0 else std.math.hypot(@max(-dx, 0), @max(-dy, 0));
        if (best) |index| {
            if (area == best_area and distance > best_distance) continue;
            if (area == best_area and distance == best_distance and
                (display.isPrimary <= displays[index].isPrimary)) continue;
        }
        best = i;
        best_area = area;
        best_distance = distance;
    }
    return best;
}

const testing = std.testing;

fn rect(x: f64, y: f64, width: f64, height: f64) Rect {
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn monitor(bounds: Rect, scale: f64, primary: bool) Display {
    return .{ .bounds = bounds, .scaleFactor = scale, .isPrimary = if (primary) 1 else 0 };
}

test "display JSON decodes into logical bounds and local fractional backing pixels" {
    const json =
        \\[{"id":0,"bounds":{"x":-1280,"y":-360,"width":1280,"height":1024},
        \\  "workArea":{"x":-1280,"y":-340,"width":1280,"height":1004},
        \\  "scaleFactor":1.25,"isPrimary":false}]
    ;
    const Snapshot = struct { id: i64, bounds: Rect, workArea: Rect, scaleFactor: f64, isPrimary: bool };
    const parsed = try std.json.parseFromSlice([]Snapshot, testing.allocator, json, .{});
    defer parsed.deinit();
    const item = parsed.value[0];
    const display = monitor(item.bounds, item.scaleFactor, item.isPrimary);
    const logical = rect(-1277, -359, 101, 300);
    const pixels = logicalToPhysical(display, logical).?;
    try testing.expectEqual(rect(3.75, 1.25, 126.25, 375), pixels);
    try testing.expectEqual(logical, physicalToLogical(display, pixels).?);
    try testing.expectEqual(rect(0, 0, 1600, 1280), logicalToPhysical(display, display.bounds).?);
}

test "crossing a mixed-scale seam preserves overhangs and uses logical overlap" {
    const displays = [_]Display{
        monitor(rect(0, 0, 1440, 900), 2, true),
        monitor(rect(1440, 0, 1920, 1080), 1, false),
    };
    const crossing = rect(1400, 100, 100, 60);
    try testing.expectEqual(1, bestDisplay(&displays, crossing).?);
    try testing.expectEqual(rect(-40, 100, 100, 60), logicalToPhysical(displays[1], crossing).?);
    try testing.expectEqual(rect(2800, 200, 200, 120), logicalToPhysical(displays[0], crossing).?);
    try testing.expectEqual(0, bestDisplay(&displays, rect(1390, 100, 100, 60)).?);
}

test "offscreen windows use edge distance including diagonal gaps" {
    const displays = [_]Display{
        monitor(rect(-50, -50, 44, 42), 1, true),
        monitor(rect(109, -2000, 4000, 3000), 1.5, false),
    };
    // Corner separation (6,8) is farther than the 9-unit horizontal gap.
    try testing.expectEqual(1, bestDisplay(&displays, rect(0, 0, 100, 40)).?);
    try testing.expectEqual(0, bestDisplay(&displays, rect(-6, -8, 20, 20)).?);
}

test "ties prefer primary then stable order" {
    const bounds = rect(-100, -100, 100, 100);
    var displays = [_]Display{ monitor(bounds, 1, false), monitor(bounds, 2, true) };
    try testing.expectEqual(1, bestDisplay(&displays, rect(-80, -100, 10, 10)).?);
    displays[1].isPrimary = 0;
    try testing.expectEqual(0, bestDisplay(&displays, bounds).?);
}

test "invalid or missing displays, invalid dimensions and overflow fail safely" {
    const valid = monitor(rect(0, 0, 1440, 900), 2, true);
    try testing.expect(bestDisplay(&.{}, valid.bounds) == null);
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64) }) |bad| {
        const invalid = monitor(valid.bounds, bad, true);
        try testing.expectEqual(1, bestDisplay(&.{ invalid, valid }, valid.bounds).?);
        try testing.expect(logicalToPhysical(invalid, valid.bounds) == null);
        try testing.expect(physicalToLogical(invalid, valid.bounds) == null);
        try testing.expect(bestDisplay(&.{valid}, rect(0, 0, bad, 10)) == null);
    }
    try testing.expect(logicalToPhysical(valid, rect(std.math.floatMax(f64), 0, 10, 10)) == null);
}
