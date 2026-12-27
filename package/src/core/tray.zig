//! Optional tray operations. The existing host serializes these mutations.
//! Native wrappers consume setter input synchronously. A popup can run a
//! nested event loop, so callers cannot keep registry pointers across it.
const std = @import("std");
const geometry = @import("display_geometry.zig");
const Status = @import("api.zig").Status;
const Rect = geometry.Rect;
const Ptr = ?*anyopaque;
pub const Handler = *const fn (u32, [*:0]const u8) callconv(.c) void;
pub const TextSetter = *const fn (Ptr, [*:0]const u8) callconv(.c) u32;
pub const ClickSetter = *const fn (Ptr, ?Handler) callconv(.c) u32;
pub const TriggerSetter = *const fn (Ptr, u32) callconv(.c) u32;
pub const Popup = *const fn (Ptr, u32, f64, f64) callconv(.c) u32;
pub const Bounds = *const fn (Ptr, *Rect) callconv(.c) u32;

pub fn status(code: u32) Status {
    return std.enums.fromInt(Status, code) orelse .failed;
}

pub const Options = struct {
    tooltip: ?[:0]u8 = null,
    click: ?Handler = null,
    trigger: u32 = 0,
    live_menu: bool = false,

    pub fn restore(self: Options, ptr: Ptr, menu: ?[:0]u8, comptime lookup: anytype) Status {
        if (self.tooltip) |tooltip| {
            const set = lookup(TextSetter, "electrobunSetTrayTooltip") orelse return .unavailable;
            const result = status(set(ptr, tooltip.ptr));
            if (result != .ok) return result;
        }
        if (self.trigger != 0) {
            const set = lookup(TriggerSetter, "electrobunSetTrayMenuTrigger") orelse return .unavailable;
            const result = status(set(ptr, self.trigger));
            if (result != .ok) return result;
        }
        if (self.click) |handler| {
            const set = lookup(ClickSetter, "electrobunSetTrayClickHandler") orelse return .unavailable;
            const result = status(set(ptr, handler));
            if (result != .ok) return result;
        }
        if (self.live_menu) {
            const set = lookup(TextSetter, "electrobunUpdateTrayMenu") orelse return .unavailable;
            return status(set(ptr, menu.?.ptr));
        }
        return .ok;
    }
};

// Allocate before changing the native object. Failed updates leave the current
// value intact so a hide/show cannot resurrect a rejected tooltip or menu.
pub fn replace(a: std.mem.Allocator, target: *?[:0]u8, ptr: Ptr, set: TextSetter, bytes: []const u8) Status {
    const next = a.dupeSentinel(u8, bytes, 0) catch return .failed;
    if (ptr != null) {
        const result = status(set(ptr, next.ptr));
        if (result != .ok) {
            a.free(next);
            return result;
        }
    }
    if (target.*) |old| a.free(old);
    target.* = next;
    return .ok;
}

pub fn readBounds(get: Bounds, ptr: Ptr, out: *Rect) Status {
    var rect = std.mem.zeroes(Rect);
    const result = status(get(ptr, &rect));
    if (result != .ok) return result;
    if (!rect.valid()) return .unavailable;
    out.* = rect;
    return .ok;
}

const Monitor = struct {
    bounds: Rect,
    workArea: Rect,
    scaleFactor: f64,
    isPrimary: bool,
};

/// Pick by total bounds, then place against the inward edge of the system
/// bar. A taskbar can be vertical. Prefer the occupied work-area inset when
/// the icon is near a corner, and prefer horizontal bars for exact ties.
pub fn anchor(a: std.mem.Allocator, json: []const u8, icon: Rect, width: f64, height: f64, gap: f64, out: *Rect) Status {
    if (json.len > 1 << 20) return .failed;
    const parsed = std.json.parseFromSlice([]Monitor, a, json, .{ .ignore_unknown_fields = true }) catch return .failed;
    defer parsed.deinit();
    const monitors = parsed.value;
    if (monitors.len == 0) return .unavailable;
    const displays = a.alloc(geometry.Display, monitors.len) catch return .failed;
    defer a.free(displays);
    for (monitors, displays) |m, *d| {
        d.* = .{ .bounds = m.bounds, .scaleFactor = m.scaleFactor, .isPrimary = @floatFromInt(@intFromBool(m.isPrimary)) };
    }
    const index = geometry.bestDisplay(displays, icon) orelse return .unavailable;
    const work = monitors[index].workArea;
    if (!work.valid()) return .unavailable;
    const w = @min(work.width, width);
    const h = @min(work.height, height);
    const cx = icon.x + icon.width / 2;
    const cy = icon.y + icon.height / 2;
    const left = cx - work.x;
    const right = work.x + work.width - cx;
    const top = cy - work.y;
    const bottom = work.y + work.height - cy;
    var x = cx - w / 2;
    var y = cy - h / 2;
    if (@min(left, right) < @min(top, bottom)) {
        x = if (left < right) icon.x + icon.width + gap else icon.x - w - gap;
    } else {
        y = if (top < bottom) icon.y + icon.height + gap else icon.y - h - gap;
    }
    out.* = .{
        .x = std.math.clamp(x, work.x, work.x + (work.width - w)),
        .y = std.math.clamp(y, work.y, work.y + (work.height - h)),
        .width = w,
        .height = h,
    };
    return .ok;
}

test "display-aware popup anchors above and below panels and clamps to negative work areas" {
    const json =
        \\[{"bounds":{"x":0,"y":0,"width":1000,"height":800},"workArea":{"x":0,"y":30,"width":1000,"height":770},"scaleFactor":2,"isPrimary":true,"id":1},
        \\{"bounds":{"x":-800,"y":-100,"width":800,"height":600},"workArea":{"x":-800,"y":-100,"width":800,"height":560},"scaleFactor":1,"isPrimary":false}]
    ;
    const t = std.testing;
    var out: Rect = undefined;
    const first = Rect{ .x = 980, .y = 5, .width = 20, .height = 20 };
    try t.expectEqual(.ok, anchor(t.allocator, json, first, 320, 180, 10, &out));
    try t.expectEqual(Rect{ .x = 680, .y = 35, .width = 320, .height = 180 }, out);
    const second = Rect{ .x = -700, .y = 475, .width = 20, .height = 20 };
    try t.expectEqual(.ok, anchor(t.allocator, json, second, 120, 60, 20, &out));
    try t.expectEqual(Rect{ .x = -750, .y = 395, .width = 120, .height = 60 }, out);
    try t.expectEqual(.ok, anchor(t.allocator, json, second, 1600, 1600, 0, &out));
    try t.expectEqual(Rect{ .x = -800, .y = -100, .width = 800, .height = 560 }, out);
    const saved = out;
    try t.expectEqual(.failed, anchor(t.allocator, "[{}]", second, 1, 1, 0, &out));
    try t.expectEqual(.unavailable, anchor(t.allocator, "[]", second, 1, 1, 0, &out));
    try t.expectEqual(saved, out);
}

test "tray replacement is transactional, and hidden options replay onto a fresh native object" {
    const Native = struct {
        var rejected = false;
        var calls: u32 = 0;
        fn text(ptr: Ptr, bytes: [*:0]const u8) callconv(.c) u32 {
            if (ptr == null) return 6;
            if (rejected) return 8;
            if (std.mem.eql(u8, std.mem.span(bytes), "hint")) calls |= 1 else if (std.mem.eql(u8, std.mem.span(bytes), "[]")) calls |= 2 else return 5;
            return 0;
        }
        fn trigger(_: Ptr, value: u32) callconv(.c) u32 {
            if (value == 4) calls |= 4;
            return 0;
        }
        fn handler(_: u32, _: [*:0]const u8) callconv(.c) void {}
        fn click(_: Ptr, f: ?Handler) callconv(.c) u32 {
            if (f == &handler) calls |= 8;
            return 0;
        }
        fn lookup(comptime T: type, comptime name: [:0]const u8) ?T {
            if (comptime std.mem.eql(u8, name, "electrobunSetTrayClickHandler")) return click;
            if (comptime std.mem.eql(u8, name, "electrobunSetTrayMenuTrigger")) return trigger;
            if (comptime std.mem.eql(u8, name, "electrobunUpdateTrayMenu") or std.mem.eql(u8, name, "electrobunSetTrayTooltip")) return text;
            return null;
        }
    };
    const t = std.testing;
    var options = Options{ .trigger = 4, .click = Native.handler, .live_menu = true };
    var menu: ?[:0]u8 = null;
    defer if (options.tooltip) |value| t.allocator.free(value);
    defer if (menu) |value| t.allocator.free(value);
    var tip = "hint".*;
    try t.expectEqual(.ok, replace(t.allocator, &options.tooltip, null, Native.text, &tip));
    tip[0] = 'X';
    try t.expectEqual(.ok, replace(t.allocator, &menu, null, Native.text, "[]"));
    try t.expectEqual(0, Native.calls);
    Native.rejected = true;
    try t.expectEqual(.would_block, replace(t.allocator, &menu, &tip, Native.text, "[{}]"));
    try t.expectEqualStrings("[]", menu.?);
    try t.expectEqual(.would_block, options.restore(&tip, menu, Native.lookup));
    Native.rejected = false;
    try t.expectEqual(.ok, options.restore(&tip, menu, Native.lookup));
    try t.expectEqual(15, Native.calls);
}

test "tray bounds never expose partial or invalid native output" {
    const Native = struct {
        fn bad(_: Ptr, rect: *Rect) callconv(.c) u32 {
            rect.x = -5;
            return 0;
        }
        fn fail(_: Ptr, rect: *Rect) callconv(.c) u32 {
            rect.y = -5;
            return 999;
        }
    };
    const saved = Rect{ .x = 1, .y = 2, .width = 3, .height = 4 };
    var rect = saved;
    try std.testing.expectEqual(.unavailable, readBounds(Native.bad, null, &rect));
    try std.testing.expectEqual(.failed, readBounds(Native.fail, null, &rect));
    try std.testing.expectEqual(saved, rect);
}
