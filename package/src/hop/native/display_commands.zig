// Geometry uses the caller's display snapshot. Never look up a current
// monitor by index after a disconnect or a change of display order.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");

pub fn bufferSize(op: i32, count: i32) ?i32 {
    if (op < 29 or op > 31 or count < 1 or count > 32 or (op != 29 and count != 1)) return null;
    return (4 + 6 * count) * @sizeOf(f64);
}

fn rect(values: []const f64) eb.Rect {
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}

// Copy before reading: guest buffers can be unaligned. The first four
// doubles are the input rectangle and receive the conversion result.
pub fn geometry(core: anytype, op: i32, bytes: []u8) i32 {
    var items: [32]eb.Display = undefined;
    if (bytes.len < 80 or bytes.len > 32 + 48 * items.len) return 0;
    const n = (bytes.len - 32) / 48;
    if (bytes.len != (bufferSize(op, @intCast(n)) orelse return 0)) return 0;
    const input = std.mem.bytesToValue([4]f64, bytes[0..32]);
    const area = rect(&input);
    for (items[0..n], 0..) |*item, i| {
        const values = std.mem.bytesToValue([6]f64, bytes[32 + i * 48 ..][0..48]);
        if (values[5] != 0 and values[5] != 1) return 0;
        item.* = .{ .id = 0, .bounds = rect(&values), .scaleFactor = values[4], .isPrimary = values[5] == 1, .workArea = .{} };
    }
    if (op == 29) {
        const index = core.bestDisplay(items[0..n], area) catch return 0;
        return @intCast(index + 1);
    }
    const result = (if (op == 30) core.logicalToPhysical(items[0], area) else core.physicalToLogical(items[0], area)) catch return 0;
    const out = [4]f64{ result.x, result.y, result.width, result.height };
    @memcpy(bytes[0..32], std.mem.asBytes(&out));
    return 1;
}

// Both the native wake and the guest handler run on the desktop thread.
// Handler names point into the module's stable export table. Replacing or
// detaching the listener cancels any pending delivery to the previous one.
pub fn Changes(comptime Host: type) type {
    return struct {
        var handler: ?[]const u8 = null;
        var posted = false;
        var changed = false;

        pub fn listen(next: ?[]const u8) !void {
            if ((handler == null) != (next == null))
                try Host.backend.setDisplayChangeHandler(if (next != null) wake else null);
            handler = next;
            changed = false;
        }
        fn wake() callconv(.c) void {
            if (handler == null) return;
            changed = true;
            if (posted) return;
            posted = true;
            if (@import("builtin").is_test) return;
            if (!loop.tryPost(0, null, deliver)) posted = false;
        }
        fn deliver(_: ?*anyopaque) callconv(.c) void {
            posted = false;
            if (!changed) return;
            changed = false;
            Host.dispatch(handler orelse return, null);
        }
    };
}

test "display changes coalesce and listeners can unsubscribe inside delivery" {
    const Host = struct {
        var backend = @This(){};
        var hook: ?eb.DisplayChangeHandler = null;
        var calls: usize = 0;
        fn setDisplayChangeHandler(_: @This(), fn_ptr: ?eb.DisplayChangeHandler) !void {
            hook = fn_ptr;
        }
        fn dispatch(name: []const u8, _: ?i32) void {
            std.testing.expectEqualStrings("new", name) catch unreachable;
            calls += 1;
            Changes(@This()).listen(null) catch unreachable;
        }
    };
    const Listener = Changes(Host);
    try Listener.listen("old");
    const signal = Host.hook.?;
    signal();
    try Listener.listen("new");
    Listener.deliver(null);
    try std.testing.expectEqual(0, Host.calls);
    signal();
    signal();
    try std.testing.expect(Listener.posted);
    try std.testing.expectEqual(0, Host.calls);
    Listener.deliver(null);
    try std.testing.expectEqual(1, Host.calls);
    try std.testing.expect(Host.hook == null);
    signal();
    try std.testing.expect(!Listener.posted);
}

test "display geometry rejects invalid input and preserves signed fractional coordinates" {
    const Fake = struct {
        fn bestDisplay(_: @This(), items: []const eb.Display, area: eb.Rect) !usize {
            try std.testing.expectEqual(2, items.len);
            try std.testing.expectEqual(-15.5, area.x);
            try std.testing.expectEqual(2.5, items[1].scaleFactor);
            return 1;
        }
        fn logicalToPhysical(_: @This(), d: eb.Display, r: eb.Rect) !eb.Rect {
            return .{ .x = (r.x - d.bounds.x) * d.scaleFactor };
        }
        fn physicalToLogical(_: @This(), _: eb.Display, _: eb.Rect) !eb.Rect {
            return error.Unavailable;
        }
    };
    try std.testing.expect(bufferSize(29, 33) == null and bufferSize(30, 2) == null and bufferSize(29, -1) == null);
    var data = [16]f64{ -15.5, 0, 40, 50, -100, 0, 100, 100, 2, 0, 0, 0, 90, 120, 2.5, 1 };
    const bytes = std.mem.asBytes(&data);
    try std.testing.expectEqual(0, geometry(Fake{}, 29, bytes[0..79]));
    try std.testing.expectEqual(0, geometry(Fake{}, 29, bytes[0..81]));
    try std.testing.expectEqual(2, geometry(Fake{}, 29, bytes));
    try std.testing.expectEqual(0, geometry(Fake{}, 31, bytes[0..80]));
    try std.testing.expectEqual(1, geometry(Fake{}, 30, bytes[0..80]));
    try std.testing.expectEqual(169, data[0]);
}
