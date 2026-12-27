//! Aggregate only. Avoid recording keys, positions, paths or document text.
const std = @import("std");

pub const Counters = struct {
    inputs: u64 = 0,
    requests: u64 = 0,
    coalesced: u64 = 0,
    wakeups: u64 = 0,
    carets: u64 = 0,
    callbacks: u64 = 0,
    changed: u64 = 0,
    update_ms: f64 = 0,
    draws: u64 = 0,
    cpu: u64 = 0,
    gpu: u64 = 0,
    metal: u64 = 0,
    failed: u64 = 0,
    submit_ms: f64 = 0,
    max_ms: f64 = 0,
    submit_cpu_ms: f64 = 0,
    cpu_samples: u64 = 0,
    frame_bytes: u64 = 0,
    atlas_bytes: u64 = 0,
    dirty_pixels: u64 = 0,

    pub fn active(c: Counters) bool {
        return c.requests != 0 or c.callbacks != 0 or c.inputs != 0 or c.wakeups != 0 or c.carets != 0;
    }

    pub fn draw(c: *Counters, seconds: f64, thread_seconds: ?f64) void {
        const ms = seconds * 1000;
        c.draws += 1;
        c.submit_ms += ms;
        c.max_ms = @max(c.max_ms, ms);
        if (thread_seconds) |delta| {
            c.cpu_samples += 1;
            c.submit_cpu_ms += delta * 1000;
        }
    }

    pub fn report(c: Counters, id: u32, seconds: f64) void {
        const activity = if (c.inputs != 0) "input" else if (c.active()) "background" else "idle";
        std.log.info("[hop-ui] id={d} period_ms={d:.1} activity={s} inputs={d} requests={d} coalesced={d} wakes={d} caret={d} callbacks={d} changed={d} update_ms={d:.3} draws={d} metal={d} cpu={d} failed={d} submit_ms={d:.3} max_submit_ms={d:.3} submit_cpu_ms={d:.3} cpu_samples={d} frame_bytes={d} atlas_bytes={d} cpu_dirty_px={d} gpu={d}", .{
            id, seconds * 1000, activity, c.inputs, c.requests, c.coalesced, c.wakeups, c.carets, c.callbacks, c.changed, c.update_ms, c.draws, c.metal, c.cpu, c.failed, c.submit_ms, c.max_ms, c.submit_cpu_ms, c.cpu_samples, c.frame_bytes, c.atlas_bytes, c.dirty_pixels, c.gpu,
        });
    }
};

/// A pending native display callback already promises an update. Avoid
/// posting redundant native main-queue closures on every UI unlock.
pub const FrameQueue = struct {
    pending: bool = false,
    counters: ?*Counters = null,

    pub fn request(q: *FrameQueue) bool {
        if (q.counters) |p| {
            p.requests += 1;
            if (q.pending) p.coalesced += 1;
        }
        if (q.pending) return false;
        q.pending = true;
        return true;
    }

    pub fn received(q: *FrameQueue) void {
        q.pending = false;
    }
};

test "multiple invalidations queue one callback and rearm at frame start" {
    var c: Counters = .{};
    var q: FrameQueue = .{ .counters = &c };
    try std.testing.expect(!c.active());
    try std.testing.expect(q.request());
    for (0..99) |_| try std.testing.expect(!q.request());
    try std.testing.expectEqual(100, c.requests);
    try std.testing.expectEqual(99, c.coalesced);
    q.received();
    try std.testing.expect(q.request());
    q.counters = null;
    q.received();
    try std.testing.expect(q.request());
    try std.testing.expect(!q.request());
    try std.testing.expectEqual(101, c.requests);
}

test "draw time is aggregate wall time and max, separate from actual submissions" {
    var c: Counters = .{ .callbacks = 3 };
    c.draw(0.005, 0.003);
    c.draw(0.002, null);
    c.cpu += 1;
    try std.testing.expectEqual(2, c.draws);
    try std.testing.expectEqual(7, c.submit_ms);
    try std.testing.expectEqual(5, c.max_ms);
    try std.testing.expectEqual(3, c.submit_cpu_ms);
    try std.testing.expectEqual(1, c.cpu_samples);
    try std.testing.expectEqual(1, c.cpu + c.gpu);
}

/// Deadline state for one attached view. Native alarms never retain a view
/// or slot pointer. A late wake only processes deadlines which are due now.
pub const Deadlines = struct {
    caret: ?f64 = null,
    interval: ?f64 = null,

    pub fn next(d: Deadlines) ?f64 {
        if (d.interval) |start| return @min(start + 1, d.caret orelse (start + 1));
        return d.caret;
    }

    pub fn schedule(d: *Deadlines, now: f64, blink_ms: ?u32, profile: bool) bool {
        const before = d.next();
        if (profile and d.interval == null) d.interval = now;
        // Input can restart the blink clock. The pending alarm can safely
        // check again then, without resetting a native timer on each key.
        if (blink_ms) |ms| {
            if (d.caret == null) d.caret = now + @as(f64, @floatFromInt(ms)) / 1000;
        } else d.caret = null;
        return d.next() != before;
    }

    pub fn takeCaret(d: *Deadlines, now: f64) bool {
        if (now < (d.caret orelse return false)) return false;
        d.caret = null;
        return true;
    }

    // After an active interval, report one idle interval and stop.
    pub fn takeInterval(d: *Deadlines, now: f64, active: bool) ?f64 {
        const start = d.interval orelse return null;
        if (now < start + 1) return null;
        d.interval = if (active) now else null;
        return now - start;
    }
};

test "a caret wake rechecks the blink clock after typing and cannot target a replaced view" {
    var d: Deadlines = .{};
    try std.testing.expect(!d.schedule(0, null, false));
    try std.testing.expect(d.schedule(0, 500, false));
    try std.testing.expect(!d.schedule(0.25, 500, false));
    try std.testing.expect(d.takeCaret(0.5));
    try std.testing.expect(d.schedule(0.5, 250, false));
    try std.testing.expectEqual(0.75, d.next().?);
    // Blur, detach, and reuse the same presenter slot before the wake.
    try std.testing.expect(d.schedule(0.6, null, false));
    try std.testing.expectEqual(null, d.next());
    d = .{};
    try std.testing.expect(d.schedule(0.625, 500, true));
    try std.testing.expect(!d.takeCaret(0.75));
    try std.testing.expect(d.takeCaret(1.125));
    try std.testing.expect(!d.takeCaret(1.125));
    try std.testing.expectEqual(null, d.takeInterval(1.125, true));
    try std.testing.expectEqual(1, d.takeInterval(1.625, true).?);
    try std.testing.expectEqual(1, d.takeInterval(2.625, false).?);
    try std.testing.expectEqual(null, d.next());
}

extern "kernel32" fn GetCurrentThread() callconv(.winapi) *anyopaque;
extern "kernel32" fn GetThreadTimes(*anyopaque, *u64, *u64, *u64, *u64) callconv(.winapi) c_int;

pub fn threadTime() ?f64 {
    if (@import("builtin").os.tag == .windows) {
        // FILETIME is a pair of little-endian DWORDs, in 100 ns units.
        var creation: u64 = undefined;
        var exit: u64 = undefined;
        var kernel: u64 = undefined;
        var user: u64 = undefined;
        if (GetThreadTimes(GetCurrentThread(), &creation, &exit, &kernel, &user) == 0) return null;
        return @as(f64, @floatFromInt(kernel + user)) * 1e-7;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return null;
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}
