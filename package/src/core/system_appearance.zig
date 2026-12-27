//! Event-driven system preferences. Native code samples settings on the UI
//! thread. Keep platform-independent normalization and deduplication here.
const std = @import("std");
const Status = @import("api.zig").Status;

pub const Handler = *const fn (u32, u32, u32) callconv(.c) void;
const system = @import("system_observer.zig");
const Observer = system.Observer(Handler, struct { previous: ?Snapshot = null });
pub const Setter = Observer.Setter;
pub const Getter = *const fn (*u32, *u32, *u32) callconv(.c) u32;

const Snapshot = struct {
    available: u32 = 0,
    flags: u32 = 0,
    accent: u32 = 0,

    fn normalized(value: Snapshot) Snapshot {
        return .{
            .available = value.available & 0xf,
            .flags = value.flags & value.available & 0xd,
            .accent = if (value.available & 2 != 0) value.accent else 0,
        };
    }
};

pub fn get(native: ?Getter, available: *u32, flags: *u32, accent: *u32) Status {
    available.* = 0;
    flags.* = 0;
    accent.* = 0;
    const read = native orelse return .unavailable;
    var sample: Snapshot = .{};
    const result = system.status(read(&sample.available, &sample.flags, &sample.accent));
    if (result != .ok) return result;
    const value = sample.normalized();
    if (value.available == 0) return .unavailable;
    available.* = value.available;
    flags.* = value.flags;
    accent.* = value.accent;
    return .ok;
}

var observer: Observer = .{};

fn receive(available: u32, flags: u32, accent: u32) callconv(.c) void {
    const callback = observer.callback.load(.acquire) orelse return;
    const value = (Snapshot{ .available = available, .flags = flags, .accent = accent }).normalized();
    const old = observer.state.previous;
    observer.state.previous = value;
    // Installation always sends the baseline before returning. Subsequent
    // notifications may repeat a sample or change only unavailable fields.
    if (old == null or std.meta.eql(old.?, value)) return;
    callback(value.available, value.flags, value.accent);
}

pub fn active() bool {
    return observer.active();
}

pub fn set(native: Setter, handler: ?Handler) Status {
    return observer.set(native, handler, receive);
}

test "system appearance flags never assert unsupported settings or leak failed snapshots" {
    const Native = struct {
        var sample: Snapshot = .{ .available = 0x15, .flags = 0xff, .accent = 0x11223344 };
        var result: u32 = 0;
        fn read(out: *u32, bits: *u32, rgba: *u32) callconv(.c) u32 {
            out.* = sample.available;
            bits.* = sample.flags;
            rgba.* = sample.accent;
            return result;
        }
    };
    var available: u32 = undefined;
    var flags: u32 = undefined;
    var accent: u32 = undefined;
    try std.testing.expectEqual(.unavailable, get(null, &available, &flags, &accent));
    try std.testing.expectEqual(.ok, get(Native.read, &available, &flags, &accent));
    try std.testing.expect(available == 5 and flags == 5 and accent == 0);
    Native.sample.available = 0xf;
    try std.testing.expectEqual(.ok, get(Native.read, &available, &flags, &accent));
    try std.testing.expect(available == 15 and flags == 13 and accent == 0x11223344);
    Native.result = 42;
    try std.testing.expectEqual(.failed, get(Native.read, &available, &flags, &accent));
    try std.testing.expect(available == 0 and flags == 0 and accent == 0);
    Native.result = 0;
    Native.sample.available = 0;
    try std.testing.expectEqual(.unavailable, get(Native.read, &available, &flags, &accent));
}

test "system appearance changes suppress baselines and duplicates and allow reentrant detach" {
    const Native = struct {
        var callback: ?Handler = null;
        var result: u32 = 0;
        var installs: usize = 0;
        var events: usize = 0;
        var last: Snapshot = .{};
        fn install(next: ?Handler) callconv(.c) u32 {
            if (result != 0) return result;
            callback = next;
            if (next) |push| {
                installs += 1;
                push(1, 0, 0);
            }
            return 0;
        }
        fn record(available: u32, flags: u32, accent: u32) callconv(.c) void {
            events += 1;
            last = .{ .available = available, .flags = flags, .accent = accent };
        }
        fn detach(_: u32, _: u32, _: u32) callconv(.c) void {
            _ = set(install, null);
        }
    };
    defer {
        Native.result = 0;
        _ = set(Native.install, null);
    }
    Native.result = 1;
    try std.testing.expectEqual(.unavailable, set(Native.install, Native.record));
    try std.testing.expect(!active());
    Native.result = 0;
    try std.testing.expectEqual(.ok, set(Native.install, Native.record));
    Native.callback.?(1, 8, 0xffffffff);
    try std.testing.expectEqual(0, Native.events);
    Native.callback.?(1, 1, 0);
    Native.callback.?(1, 1, 0);
    Native.callback.?(3, 3, 0x123456ff);
    Native.callback.?(3, 1, 0x123456ff);
    Native.callback.?(3, 1, 0x12345680);
    try std.testing.expectEqual(3, Native.events);
    try std.testing.expectEqual(Snapshot{ .available = 3, .flags = 1, .accent = 0x12345680 }, Native.last);
    Native.result = 9;
    try std.testing.expectEqual(.closed, set(Native.install, null));
    try std.testing.expect(active());
    Native.result = 0;
    try std.testing.expectEqual(.ok, set(Native.install, Native.detach));
    try std.testing.expectEqual(1, Native.installs);
    Native.callback.?(3, 1, 0x12345680);
    try std.testing.expect(active());
    Native.callback.?(11, 9, 0x12345680);
    try std.testing.expect(!active() and Native.callback == null);
    try std.testing.expectEqual(.ok, set(Native.install, Native.record));
    try std.testing.expectEqual(3, Native.events);
}
