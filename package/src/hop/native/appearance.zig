// The Core callback never enters the guest, retains its memory or looks up an
// export. Keep only the latest snapshot while a desktop turn is outstanding.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");

// One atomic mailbox. The low bytes preserve Core's availability and flag
// masks. A transparent black accent and an absent accent are distinct.
const posted = @as(u64, 1) << 16;
const changed = @as(u64, 1) << 17;
fn encode(value: eb.SystemAppearance) u64 {
    var bits: u64 = 0;
    if (value.color_scheme) |scheme| bits |= if (scheme == .dark) 0x101 else 1;
    if (value.accent_rgba) |accent| bits |= 2 | (@as(u64, accent) << 32);
    if (value.high_contrast) |high| bits |= if (high) 0x404 else 4;
    if (value.reduced_motion) |reduced| bits |= if (reduced) 0x808 else 8;
    return bits;
}

pub const size = 3 * @sizeOf(u32);

pub fn Appearance(comptime Host: type) type {
    return struct {
        var handler: ?[]const u8 = null;
        var pending = std.atomic.Value(u64).init(0);
        var current: ?u64 = null;

        // On the guest thread. Export names live in the module's table.
        pub fn listen(next: ?[]const u8) !void {
            if (handler == null and next != null) {
                try Host.backend.setSystemAppearanceChangeHandler(wake);
            } else {
                if (handler != null and next == null)
                    try Host.backend.setSystemAppearanceChangeHandler(null);
                // An already scheduled job can serve the new listener, but
                // must never deliver a previous listener's pending sample.
                _ = pending.fetchAnd(posted, .acq_rel);
            }
            handler = next;
        }

        pub fn snapshot(out: []u8) i32 {
            if (out.len != size) return 0;
            const bits = current orelse encode(Host.backend.getSystemAppearance() catch return 0);
            // The guest can supply an unaligned destination.
            std.mem.writeInt(u32, out[0..4], @intCast(bits & 0xf), .little);
            std.mem.writeInt(u32, out[4..8], @intCast((bits >> 8) & 0xf), .little);
            std.mem.writeInt(u32, out[8..12], @intCast(bits >> 32), .little);
            return 1;
        }

        fn wake(value: eb.SystemAppearance) void {
            const previous = pending.swap(encode(value) | changed | posted, .acq_rel);
            if (previous & posted != 0) return;
            if (@import("builtin").is_test) return;
            if (!loop.tryPost(0, null, deliver)) _ = pending.fetchAnd(~posted, .acq_rel);
        }

        fn deliver(_: ?*anyopaque) callconv(.c) void {
            const bits = pending.swap(0, .acq_rel);
            if (bits & changed == 0) return;
            const action = handler orelse return;
            current = bits;
            defer current = null;
            Host.dispatch(action, null);
        }
    };
}

test "appearance keeps partial snapshots, coalesces changes, detaches and handles unavailable hosts" {
    const Host = struct {
        var backend = @This(){};
        var hook: ?eb.SystemAppearanceChangeHandler = null;
        var unavailable = true;
        var queries: usize = 0;
        var calls: usize = 0;
        fn getSystemAppearance(_: @This()) !eb.SystemAppearance {
            queries += 1;
            if (unavailable) return error.Unavailable;
            return .{ .color_scheme = .light, .accent_rgba = null, .high_contrast = false, .reduced_motion = null };
        }
        fn setSystemAppearanceChangeHandler(_: @This(), listener: ?eb.SystemAppearanceChangeHandler) !void {
            if (unavailable) return error.Unavailable;
            hook = listener;
        }
        fn dispatch(name: []const u8, _: ?i32) void {
            const listener = Appearance(@This());
            const t = std.testing;
            t.expectEqualStrings("new", name) catch unreachable;
            calls += 1;
            var buf: [size]u8 = undefined;
            t.expectEqual(1, listener.snapshot(&buf)) catch unreachable;
            t.expectEqualSlices(u8, &.{ 11, 0, 0, 0, 9, 0, 0, 0, 0xff, 0x33, 0x22, 0xff }, &buf) catch unreachable;
            listener.listen(null) catch unreachable;
        }
    };
    const listener = Appearance(Host);
    const t = std.testing;
    var buf: [size + 1]u8 = @splat(255);
    try t.expectError(error.Unavailable, listener.listen("old"));
    try t.expectEqual(0, listener.snapshot(buf[1..]));
    try t.expectEqual(255, buf[1]);
    Host.unavailable = false;
    try listener.listen("old");
    try t.expectEqual(0, listener.snapshot(buf[2..]));
    try t.expectEqual(1, listener.snapshot(buf[1..]));
    try t.expectEqualSlices(u8, &.{ 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, buf[1..]);
    try t.expectEqual(0, listener.pending.load(.acquire));
    const value = eb.SystemAppearance{ .color_scheme = null, .accent_rgba = 0, .high_contrast = true, .reduced_motion = false };
    try t.expectEqual(0x40e, encode(value));
    Host.hook.?(value);
    try listener.listen("new");
    listener.deliver(null);
    try t.expectEqual(0, Host.calls);
    Host.hook.?(value);
    Host.hook.?(.{ .color_scheme = .dark, .accent_rgba = 0xff2233ff, .high_contrast = null, .reduced_motion = true });
    Host.unavailable = true;
    try t.expectError(error.Unavailable, listener.listen(null));
    Host.unavailable = false;
    try t.expectEqual(0, Host.calls);
    listener.deliver(null);
    try t.expectEqual(1, Host.calls);
    try t.expectEqual(2, Host.queries);
    try t.expect(Host.hook == null);
    try listener.listen("old");
    Host.hook.?(value);
    try listener.listen(null);
    listener.deliver(null);
    try t.expectEqual(1, Host.calls);
    try t.expectEqual(1, listener.snapshot(buf[1..]));
    try t.expectEqual(3, Host.queries);
}
