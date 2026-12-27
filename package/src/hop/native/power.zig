// The desktop UI thread owns the observer and all inhibitor slots. Core
// callbacks enqueue values only. No timer or observer for snapshot reads.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const status = @import("windows.zig").status;

const Sample = struct { event: eb.PowerEvent, state: eb.PowerState };
const Lease = struct { id: i32 = 0, token: u64 = 0 };

fn field(value: ?bool) u8 {
    return if (value) |b| @intFromBool(b) else 255;
}

pub fn Power(comptime Host: type) type {
    return struct {
        var handler: ?[]const u8 = null;
        var queue: [32]Sample = undefined;
        var count: usize = 0;
        var posted = false;
        var current: ?Sample = null;
        var leases: [64]Lease = @splat(.{});
        var serial: i32 = 0;

        pub fn snapshot(out: []u8) i32 {
            if (out.len != 7) return -5;
            const state = if (current) |sample| sample.state else Host.backend.getPowerState() catch |err| return -status(err);
            @memcpy(out, &[_]u8{
                field(state.external_power),                                      field(state.battery_present), field(state.charging),
                state.battery_percent orelse 255,                                 field(state.locked),          @intFromBool(state.sleep_notifications),
                if (current) |sample| @intCast(@backingInt(sample.event)) else 3,
            });
            return 0;
        }

        pub fn listen(next: ?[]const u8) i32 {
            if ((handler == null) != (next == null)) {
                Host.backend.setPowerEventHandler(if (next == null) null else wake) catch |err| return -status(err);
            }
            count = 0;
            handler = next;
            return 0;
        }

        fn wake(event: eb.PowerEvent, state: eb.PowerState) void {
            if (handler == null) return;
            // Coalesce adjacent snapshots, preserving sleep and wake edges.
            if (event == .state_changed and count > 0 and queue[count - 1].event == event) count -= 1;
            if (count == queue.len) {
                std.mem.copyForwards(Sample, queue[0 .. queue.len - 1], queue[1..]);
                count -= 1;
            }
            queue[count] = .{ .event = event, .state = state };
            count += 1;
            if (!posted) posted = @import("builtin").is_test or loop.tryPost(0, null, deliver);
        }

        fn deliver(_: ?*anyopaque) callconv(.c) void {
            defer posted = false;
            while (count > 0) {
                const action = handler orelse return;
                current = queue[0];
                defer current = null;
                count -= 1;
                std.mem.copyForwards(Sample, queue[0..count], queue[1..][0..count]);
                Host.dispatch(action, null);
            }
        }

        // Core tokens never cross the guest boundary. IDs are never reused.
        pub fn acquire(kind: i32, reason: []const u8) i32 {
            if (kind != 1 and kind != 2) return -5;
            if (serial == std.math.maxInt(i32)) return -8;
            for (&leases) |*lease| {
                if (lease.id != 0) continue;
                const token = Host.backend.acquireSleepInhibitor(if (kind == 1) .system else .display, reason) catch |err| return -status(err);
                serial += 1;
                lease.* = .{ .id = serial, .token = token };
                return serial;
            }
            return -8;
        }

        pub fn release(id: i32) i32 {
            if (id <= 0) return -6;
            for (&leases) |*lease| {
                if (lease.id != id) continue;
                const token = lease.token;
                lease.* = .{};
                Host.backend.releaseSleepInhibitor(token) catch |err| return -status(err);
                return 0;
            }
            return -6;
        }

        pub fn shutdown() void {
            _ = listen(null);
            handler = null;
            for (&leases) |*lease| if (lease.id != 0) {
                _ = release(lease.id);
            };
        }
    };
}

test "power snapshots, listener replacement, sleep edges and scoped release" {
    const t = std.testing;
    const Mock = struct {
        var backend = @This(){};
        var wake: ?eb.PowerEventHandler = null;
        var reads: usize = 0;
        var events: usize = 0;
        var issued: u64 = 0;
        var released: u64 = 0;
        const state = eb.PowerState{ .external_power = false, .battery_present = true, .charging = null, .battery_percent = 0, .locked = null, .sleep_notifications = true };
        fn getPowerState(_: @This()) !eb.PowerState {
            reads += 1;
            return state;
        }
        fn setPowerEventHandler(_: @This(), listener: ?eb.PowerEventHandler) !void {
            wake = listener;
        }
        fn dispatch(name: []const u8, _: ?i32) void {
            var data: [7]u8 = undefined;
            t.expectEqualStrings("second", name) catch unreachable;
            t.expectEqual(0, Power(@This()).snapshot(&data)) catch unreachable;
            t.expectEqual(events, data[6]) catch unreachable;
            t.expectEqual(0, data[3]) catch unreachable;
            events += 1;
            if (events == 3) t.expectEqual(0, Power(@This()).listen(null)) catch unreachable;
        }
        fn acquireSleepInhibitor(_: @This(), kind: eb.SleepInhibitorKind, reason: []const u8) !u64 {
            if (kind == .display) return error.Unavailable;
            try t.expectEqualStrings("mock", reason);
            issued += 1;
            return 0x100000000 + issued;
        }
        fn releaseSleepInhibitor(_: @This(), token: u64) !void {
            released += 1;
            try t.expectEqual(0x100000000 + released, token);
        }
    };
    const api = Power(Mock);
    var data: [7]u8 = undefined;
    try t.expectEqual(0, api.snapshot(&data));
    try t.expectEqualSlices(u8, &.{ 0, 1, 255, 0, 255, 1, 3 }, &data);
    try t.expect(Mock.wake == null);
    try t.expectEqual(0, api.listen("first"));
    Mock.wake.?(.did_wake, Mock.state);
    try t.expectEqual(0, api.listen("second"));
    var previous = Mock.state;
    previous.battery_percent = 55;
    Mock.wake.?(.state_changed, previous);
    Mock.wake.?(.state_changed, Mock.state);
    Mock.wake.?(.will_sleep, Mock.state);
    Mock.wake.?(.did_wake, Mock.state);
    Mock.wake.?(.state_changed, Mock.state);
    try t.expectEqual(0, Mock.events);
    api.deliver(null);
    try t.expectEqual(3, Mock.events);
    try t.expectEqual(1, Mock.reads);
    try t.expect(Mock.wake == null);
    try t.expectEqual(-1, api.acquire(2, "mock"));
    try t.expectEqual(-5, api.acquire(3, "mock"));
    const id = api.acquire(1, "mock");
    try t.expectEqual(1, id);
    try t.expectEqual(0, api.release(id));
    try t.expectEqual(2, api.acquire(1, "mock"));
    try t.expectEqual(-6, api.release(id));
    try t.expectEqual(-6, api.release(0));
    try t.expectEqual(0, api.listen("second"));
    api.shutdown();
    try t.expectEqual(2, Mock.released);
    try t.expect(Mock.wake == null);
}
