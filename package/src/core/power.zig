//! Native power and lock notifications and process-owned sleep inhibitors.
//! No worker, timer or OS subscription exists until an app opts in.
const std = @import("std");
const system = @import("system_observer.zig");
const Status = @import("api.zig").Status;
const Mutex = @import("synchronization.zig").Mutex;

pub const Handler = *const fn (u32, u32, u32, u32) callconv(.c) void;
pub const Getter = *const fn (*u32, *u32, *u32) callconv(.c) u32;
const Observer = system.Observer(Handler, struct {
    previous: ?Snapshot = null,
    last_edge: u32 = 0,
});
pub const Setter = Observer.Setter;
var observer: Observer = .{};

const Snapshot = struct {
    available: u32 = 0,
    flags: u32 = 0,
    percent: u32 = 0,

    fn normalized(value: Snapshot) Snapshot {
        var mask = value.available & 0x3f;
        if (value.percent > 100) mask &= ~@as(u32, 8);
        // A known-absent battery cannot have charge or charging state.
        if (mask & 2 != 0 and value.flags & 2 == 0) mask &= ~@as(u32, 4 | 8);
        return .{
            .available = mask,
            .flags = value.flags & mask & (1 | 2 | 4 | 16),
            .percent = if (mask & 8 == 0) 0 else value.percent,
        };
    }
};

pub fn get(native: ?Getter, available: *u32, flags: *u32, percent: *u32) Status {
    available.* = 0;
    flags.* = 0;
    percent.* = 0;
    const read = native orelse return .unavailable;
    var sample: Snapshot = .{};
    const result = system.status(read(&sample.available, &sample.flags, &sample.percent));
    if (result != .ok) return result;
    const value = sample.normalized();
    if (value.available == 0) return .unavailable;
    available.* = value.available;
    flags.* = value.flags;
    percent.* = value.percent;
    return .ok;
}

fn receive(event: u32, available: u32, flags: u32, percent: u32) callconv(.c) void {
    if (event > 2) return;
    const callback = observer.callback.load(.acquire) orelse return;
    const state = &observer.state;
    const value = (Snapshot{ .available = available, .flags = flags, .percent = percent }).normalized();
    const old = state.previous;
    state.previous = value;
    // Native install supplies a synchronous baseline. Sleep/wake transitions
    // can arrive with identical snapshots. Preserve them even after unrelated
    // source/lock changes, but never emit the same edge twice in succession.
    if (event != 0 and event != state.last_edge) {
        state.last_edge = event;
        callback(event, value.available, value.flags, value.percent);
    } else if (old != null and !std.meta.eql(old.?, value)) {
        callback(0, value.available, value.flags, value.percent);
    }
}

pub fn active() bool {
    return observer.active();
}

pub fn set(native: Setter, handler: ?Handler) Status {
    return observer.set(native, handler, receive);
}

pub const Acquire = *const fn (u32, [*:0]const u8, *u64) callconv(.c) u32;
pub const Release = *const fn (u64) callconv(.c) u32;
pub const limit = 64;

pub fn validRequest(kind: u32, reason: [*:0]const u8) bool {
    if (kind != 1 and kind != 2) return false;
    const bytes = @import("file_paths.zig").bounded(reason, 255) orelse return false;
    return bytes.len > 0 and std.unicode.utf8ValidateSlice(bytes);
}

const Entry = struct {
    token: u64 = 0,
    handle: u64 = 0,
    end: ?Release = null,

    fn dispose(entry: Entry) Status {
        if (entry.handle == 0) return .ok;
        return system.status(entry.end.?(entry.handle));
    }
};

pub const Inhibitors = struct {
    mutex: Mutex = .init,
    entries: [limit]Entry = @splat(.{}),
    next: u64 = 1,
    closed: bool = false,

    /// Reserve before native acquisition. Never hold the registry lock over
    /// platform calls, including UI dispatch or teardown.
    pub fn acquire(self: *Inhibitors, io: std.Io, begin: Acquire, end: Release, kind: u32, reason: [*:0]const u8, out: *u64) Status {
        out.* = 0;
        const slot, const token = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.closed or self.next == 0) return .closed;
            for (&self.entries) |*entry| {
                if (entry.token != 0) continue;
                entry.token = self.next;
                self.next +%= 1;
                break :blk .{ entry, entry.token };
            }
            return .would_block;
        };

        var handle: u64 = 0;
        const result = system.status(begin(kind, reason, &handle));
        self.mutex.lockUncancelable(io);
        if (slot.token != token) {
            // Concurrent release-all invalidated the reservation. The slot
            // may already belong to another request.
            self.mutex.unlock(io);
            if (result == .ok and handle != 0) _ = end(handle);
            return .closed;
        }
        defer self.mutex.unlock(io);
        if (result != .ok or handle == 0) {
            slot.* = .{};
            return if (result == .ok) .failed else result;
        }
        slot.* = .{ .token = token, .handle = handle, .end = end };
        out.* = token;
        return .ok;
    }

    pub fn release(self: *Inhibitors, io: std.Io, token: u64) Status {
        const removed = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (&self.entries) |*entry| {
                if (entry.token != token or entry.handle == 0) continue;
                const old = entry.*;
                entry.* = .{};
                break :blk old;
            }
            return .invalid_handle;
        };
        return removed.dispose();
    }

    pub fn releaseAll(self: *Inhibitors, io: std.Io, close: bool) Status {
        self.mutex.lockUncancelable(io);
        if (close) self.closed = true;
        const pending = self.entries;
        self.entries = @splat(.{});
        self.mutex.unlock(io);
        var first: Status = .ok;
        for (pending) |entry| {
            const result = entry.dispose();
            if (first == .ok) first = result;
        }
        return first;
    }
};

test "power snapshots represent unknown fields, absent battery and real zero separately" {
    const Native = struct {
        var sample: Snapshot = .{ .available = 0xff, .flags = 0xff, .percent = 0 };
        var result: u32 = 0;
        fn read(mask: *u32, flags: *u32, percent: *u32) callconv(.c) u32 {
            mask.* = sample.available;
            flags.* = sample.flags;
            percent.* = sample.percent;
            return result;
        }
    };
    var value: Snapshot = .{};
    try std.testing.expectEqual(.unavailable, get(null, &value.available, &value.flags, &value.percent));
    try std.testing.expectEqual(.ok, get(Native.read, &value.available, &value.flags, &value.percent));
    try std.testing.expectEqual(Snapshot{ .available = 63, .flags = 23, .percent = 0 }, value);
    Native.sample.percent = 101;
    try std.testing.expectEqual(.ok, get(Native.read, &value.available, &value.flags, &value.percent));
    try std.testing.expectEqual(Snapshot{ .available = 55, .flags = 23, .percent = 0 }, value);
    Native.sample = .{ .available = 15, .flags = 5, .percent = 50 };
    try std.testing.expectEqual(.ok, get(Native.read, &value.available, &value.flags, &value.percent));
    try std.testing.expectEqual(Snapshot{ .available = 3, .flags = 1, .percent = 0 }, value);
    Native.result = 9;
    try std.testing.expectEqual(.closed, get(Native.read, &value.available, &value.flags, &value.percent));
    try std.testing.expectEqual(Snapshot{}, value);
}

test "power events distinguish transitions from state updates and reset across detach" {
    const Native = struct {
        var callback: ?Handler = null;
        var events: [12]u32 = undefined;
        var count: usize = 0;
        var last: Snapshot = .{};

        fn install(next: ?Handler) callconv(.c) u32 {
            callback = next;
            if (next) |send| send(0, 63, 2, 70);
            return 0;
        }
        fn record(event: u32, mask: u32, flags: u32, percent: u32) callconv(.c) void {
            events[count] = event;
            count += 1;
            last = .{ .available = mask, .flags = flags, .percent = percent };
        }
    };
    defer _ = set(Native.install, null);
    try std.testing.expectEqual(.ok, set(Native.install, Native.record));
    Native.callback.?(0, 63, 2, 70);
    Native.callback.?(99, 0, 0, 0);
    try std.testing.expectEqual(0, Native.count);
    Native.callback.?(0, 63, 7, 71); // connected and charging
    Native.callback.?(1, 63, 7, 71);
    Native.callback.?(1, 63, 7, 71);
    Native.callback.?(0, 63, 23, 71); // lock
    Native.callback.?(1, 63, 23, 71);
    Native.callback.?(2, 63, 23, 71);
    Native.callback.?(2, 63, 7, 72); // duplicate edge with fresh state
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 0, 2, 0 }, Native.events[0..Native.count]);
    try std.testing.expectEqual(Snapshot{ .available = 63, .flags = 7, .percent = 72 }, Native.last);
    try std.testing.expectEqual(.ok, set(Native.install, null));
    try std.testing.expect(!active() and Native.callback == null);
    try std.testing.expectEqual(.ok, set(Native.install, Native.record));
    Native.callback.?(2, 63, 2, 70);
    try std.testing.expectEqual(6, Native.count);
    try std.testing.expectEqual(2, Native.events[5]);
}

test "power inhibitor tokens never expose native handles and release every scope exactly once" {
    const Native = struct {
        var created: usize = 0;
        var released: [limit + 2]bool = @splat(false);
        var result: u32 = 0;
        fn begin(kind: u32, reason: [*:0]const u8, handle: *u64) callconv(.c) u32 {
            if (result != 0) return result;
            if (kind == 2 and !std.mem.eql(u8, std.mem.span(reason), "视频")) return 5;
            handle.* = 1000 + created;
            created += 1;
            return 0;
        }
        fn end(handle: u64) callconv(.c) u32 {
            const index = handle - 1000;
            std.debug.assert(!released[index]);
            released[index] = true;
            return if (index == 1) 4 else 0;
        }
    };
    const io = std.testing.io;
    var book: Inhibitors = .{};
    var token: u64 = 99;
    Native.result = 2;
    try std.testing.expectEqual(.denied, book.acquire(io, Native.begin, Native.end, 1, "sync", &token));
    try std.testing.expectEqual(0, token);
    Native.result = 0;
    try std.testing.expectEqual(.ok, book.acquire(io, Native.begin, Native.end, 2, "视频", &token));
    const first = token;
    try std.testing.expect(first != 0 and first != 1000);
    try std.testing.expectEqual(.ok, book.release(io, first));
    for (0..limit) |_| try std.testing.expectEqual(.ok, book.acquire(io, Native.begin, Native.end, 1, "sync", &token));
    try std.testing.expectEqual(.invalid_handle, book.release(io, first));
    try std.testing.expectEqual(.would_block, book.acquire(io, Native.begin, Native.end, 1, "sync", &token));
    try std.testing.expectEqual(0, token);
    try std.testing.expectEqual(.failed, book.releaseAll(io, false));
    try std.testing.expectEqual(.ok, book.releaseAll(io, false));
    try std.testing.expectEqual(.ok, book.acquire(io, Native.begin, Native.end, 1, "sync", &token));
    try std.testing.expectEqual(.ok, book.releaseAll(io, true));
    for (Native.released) |released| try std.testing.expect(released);
    try std.testing.expectEqual(.closed, book.acquire(io, Native.begin, Native.end, 1, "sync", &token));
}

test "power inhibitor acquisition loses a teardown race without leaking or publishing a token" {
    const Native = struct {
        var registry: *Inhibitors = undefined;
        var released: u64 = 0;
        fn begin(_: u32, _: [*:0]const u8, out: *u64) callconv(.c) u32 {
            _ = registry.releaseAll(std.testing.io, true);
            out.* = 42;
            return 0;
        }
        fn end(handle: u64) callconv(.c) u32 {
            released = handle;
            return 0;
        }
    };
    var book: Inhibitors = .{};
    Native.registry = &book;
    var token: u64 = 99;
    try std.testing.expectEqual(.closed, book.acquire(std.testing.io, Native.begin, Native.end, 1, "sync", &token));
    try std.testing.expectEqual(0, token);
    try std.testing.expectEqual(42, Native.released);
}
