// One resettable alarm per Spark app. All access, including guest callbacks,
// runs on the native event thread. The clock, not the wakeup, determines
// which callbacks are due (old timer messages can outlive a cancellation).
const std = @import("std");
const builtin = @import("builtin");

pub fn Timers(comptime Host: type) type {
    return struct {
        const Timer = struct { id: i32, action: []u8, due: i64, period: i32 };
        var timers: [64]?Timer = @splat(null);
        var next_id: i32 = 0;
        var armed: ?i64 = null;
        var mounted = false;
        var dispatching = false;

        pub fn start() void {
            mounted = true;
            rearm();
        }

        // Takes ownership even when the timer is rejected.
        pub fn schedule(action: []u8, delay: i32, repeat: bool) i32 {
            if (action.len != 0 and action.len <= 256 and delay >= 0) {
                for (&timers) |*slot| {
                    if (slot.* != null) continue;
                    next_id = if (next_id == std.math.maxInt(i32)) 1 else next_id + 1;
                    const interval = @max(delay, 10);
                    slot.* = .{ .id = next_id, .action = action, .due = Host.now() + interval, .period = if (repeat) interval else 0 };
                    rearm();
                    return next_id;
                }
            }
            Host.allocator.free(action);
            return 0;
        }

        pub fn cancel(id: i32) void {
            for (&timers) |*slot| {
                const item = slot.* orelse continue;
                if (item.id != id) continue;
                Host.allocator.free(item.action);
                slot.* = null;
                rearm();
                return;
            }
        }

        fn rearm() void {
            if (!mounted or dispatching) return;
            var next: ?i64 = null;
            for (&timers) |*slot| {
                const item = slot.* orelse continue;
                if (next == null or item.due < next.?) next = item.due;
            }
            if (next == armed) return;
            armed = next;
            const delay: ?u32 = if (next) |due| @intCast(@max(0, due - Host.now())) else null;
            Host.arm(delay);
        }

        pub fn tick() void {
            armed = null;
            if (!mounted or dispatching) return;
            dispatching = true;
            defer {
                dispatching = false;
                rearm();
            }
            const time = Host.now();
            for (&timers) |*slot| {
                const item = slot.* orelse continue;
                if (item.due > time) continue;
                // A callback may cancel itself or replace another timer.
                var name: [256]u8 = undefined;
                @memcpy(name[0..item.action.len], item.action);
                if (item.period == 0) {
                    slot.* = null;
                    Host.allocator.free(item.action);
                } else slot.*.?.due = time + item.period;
                Host.dispatch(name[0..item.action.len]);
            }
        }
    };
}

// Generic loop.post jobs cannot be withdrawn. Replacing an alarm there
// would accumulate stale jobs and can exhaust the shared Win32 job table.
pub fn Alarm(comptime tick: fn () void) type {
    return switch (builtin.os.tag) {
        .macos => struct {
            extern var _dispatch_main_q: opaque {};
            extern var _dispatch_source_type_timer: opaque {};
            extern fn dispatch_source_create(*anyopaque, usize, usize, *anyopaque) ?*anyopaque;
            extern fn dispatch_source_set_event_handler_f(*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
            extern fn dispatch_source_set_timer(*anyopaque, u64, u64, u64) void;
            extern fn dispatch_time(u64, i64) u64;
            extern fn dispatch_resume(*anyopaque) void;
            var source: ?*anyopaque = null;
            fn fire(_: ?*anyopaque) callconv(.c) void {
                tick();
            }
            pub fn arm(ms: ?u32) void {
                const first = source == null;
                if (first) {
                    source = dispatch_source_create(&_dispatch_source_type_timer, 0, 0, &_dispatch_main_q) orelse @panic("Spark timer unavailable");
                    dispatch_source_set_event_handler_f(source.?, fire);
                }
                const never = std.math.maxInt(u64);
                const deadline = if (ms) |delay| dispatch_time(0, @as(i64, delay) * std.time.ns_per_ms) else never;
                dispatch_source_set_timer(source.?, deadline, never, 0);
                if (first) dispatch_resume(source.?);
            }
        },
        .windows => struct {
            const Callback = *const fn (?*anyopaque, u32, usize, u32) callconv(.winapi) void;
            extern "user32" fn SetTimer(?*anyopaque, usize, u32, Callback) callconv(.winapi) usize;
            extern "user32" fn KillTimer(?*anyopaque, usize) callconv(.winapi) c_int;
            var id: usize = 0;
            fn fire(_: ?*anyopaque, _: u32, token: usize, _: u32) callconv(.winapi) void {
                if (id != token) return;
                arm(null);
                tick();
            }
            pub fn arm(ms: ?u32) void {
                if (id != 0) _ = KillTimer(null, id);
                id = 0;
                if (ms) |delay| {
                    id = SetTimer(null, 0, delay, fire);
                    if (id == 0) @panic("Spark timer unavailable");
                }
            }
        },
        .linux => struct {
            const Add = *const fn (u32, *const fn (?*anyopaque) callconv(.c) c_int, ?*anyopaque) callconv(.c) u32;
            const Remove = *const fn (u32) callconv(.c) c_int;
            var add: ?Add = null;
            var remove: ?Remove = null;
            var id: u32 = 0;
            fn fire(_: ?*anyopaque) callconv(.c) c_int {
                id = 0;
                tick();
                return 0;
            }
            pub fn arm(ms: ?u32) void {
                if (add == null) {
                    const glib = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true }) orelse @panic("Missing GLib");
                    add = @ptrCast(@alignCast(std.c.dlsym(glib, "g_timeout_add") orelse @panic("Missing g_timeout_add")));
                    remove = @ptrCast(@alignCast(std.c.dlsym(glib, "g_source_remove") orelse @panic("Missing g_source_remove")));
                }
                if (id != 0) _ = remove.?(id);
                id = 0;
                if (ms) |delay| {
                    id = add.?(delay, fire, null);
                    if (id == 0) @panic("Spark timer unavailable");
                }
            }
        },
        else => @compileError("unsupported Spark desktop"),
    };
}

const Trial = struct {
    const allocator = std.testing.allocator;
    const T = Timers(@This());
    var time: i64 = 0;
    var delay: ?u32 = null;
    var arms: u32 = 0;
    var delivered: [64]u8 = undefined;
    var n: usize = 0;
    var self_id: i32 = 0;
    var other: i32 = 0;
    fn now() i64 {
        return time;
    }
    fn arm(ms: ?u32) void {
        delay = ms;
        arms += 1;
    }
    fn dispatch(name: []const u8) void {
        if (name[0] == 'X') {
            T.cancel(self_id);
            T.cancel(other);
            _ = after("Y", 0, false) catch unreachable;
            time += 3;
        }
        delivered[n] = name[0];
        n += 1;
    }
    fn after(name: []const u8, ms: i32, repeat: bool) !i32 {
        return T.schedule(try allocator.dupe(u8, name), ms, repeat);
    }
    fn reset() void {
        T.mounted = false;
        time = 0;
        n = 0;
        arms = 0;
        delay = null;
    }
};

test "a minute timeout has one deadline, earlier insertions replace it and cancellation restores it" {
    const h = Trial;
    h.reset();
    const long = try h.after("A", 60000, false);
    try std.testing.expectEqual(0, h.arms);
    h.time = 50;
    h.T.start();
    try std.testing.expectEqual(59950, h.delay.?);
    const late = try h.after("B", 90000, false);
    try std.testing.expectEqual(1, h.arms);
    const early = try h.after("C", 15, false);
    try std.testing.expectEqual(15, h.delay.?);
    h.time += 5;
    h.T.cancel(early);
    try std.testing.expectEqual(59945, h.delay.?);
    h.time += 10;
    h.T.tick(); // simulate stale wake from cancelled C
    try std.testing.expectEqual(0, h.n);
    try std.testing.expectEqual(59935, h.delay.?);
    h.time = 60000;
    h.T.tick();
    try std.testing.expectEqualStrings("A", h.delivered[0..h.n]);
    h.T.cancel(long);
    h.T.cancel(late);
    try std.testing.expectEqual(null, h.delay);
}

test "mount delay, self cancellation, replacement and callback time are respected" {
    const h = Trial;
    h.reset();
    h.self_id = try h.after("X", 10, true);
    h.other = try h.after("Z", 10, false);
    h.time = 100;
    h.T.start();
    try std.testing.expectEqual(0, h.delay.?);
    h.T.tick();
    try std.testing.expectEqualStrings("X", h.delivered[0..h.n]);
    try std.testing.expectEqual(7, h.delay.?);
    try std.testing.expectEqual(2, h.arms);
    h.time = 110;
    h.T.tick();
    try std.testing.expectEqualStrings("XY", h.delivered[0..h.n]);
    try std.testing.expectEqual(2, h.arms);
}

test "guest timers preserve bounds, repeat period and one native alarm" {
    const h = Trial;
    h.reset();
    h.T.start();
    try std.testing.expectEqual(0, try h.after("", 5, false));
    try std.testing.expectEqual(0, try h.after(&@as([257]u8, @splat(0)), 5, false));
    try std.testing.expectEqual(0, try h.after("a", -1, false));
    const id = try h.after("R", 0, true);
    for (1..64) |_| try std.testing.expect(try h.after("S", 10, false) != 0);
    try std.testing.expectEqual(0, try h.after("a", 5, false));
    try std.testing.expectEqual(1, h.arms);
    h.time = 11;
    h.T.tick();
    try std.testing.expectEqual(64, h.n);
    try std.testing.expectEqual(10, h.delay.?);
    h.T.cancel(id);
    try std.testing.expectEqual(null, h.delay);
}

test "native alarm supports repeated changes without allocating pending jobs" {
    const alarm = Alarm(struct {
        fn fire() void {
            unreachable;
        }
    }.fire);
    const second = Alarm(struct {
        fn fire() void {
            @panic("unexpected alarm");
        }
    }.fire);
    second.arm(60000);
    for (0..100) |i| alarm.arm(@intCast(60000 - i));
    second.arm(null);
    alarm.arm(null);
}
