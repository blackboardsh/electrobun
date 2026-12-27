// The Windows loopback fixture uses event-driven delivery even while timing.
// The normal driver sleeps for 1 ms between pump calls and would skew idle CPU.
const std = @import("std");
const io = std.testing.io;
const Io = std.Io;
const sockets = @import("sockets.zig");
const w = std.os.windows;
const alloc = std.heap.c_allocator;
extern "kernel32" fn GetProcessTimes(w.HANDLE, *u64, *u64, *u64, *u64) callconv(.winapi) i32;
extern "kernel32" fn GetProcessHandleCount(w.HANDLE, *u32) callconv(.winapi) i32;

pub var timeouts = std.atomic.Value(u32).init(0);
pub var interruptions = std.atomic.Value(u32).init(0);
pub var force_poll = false;
var ready: Io.Event = .unset;
var opens: usize = 0;
var echoes: usize = 0;
var closes: usize = 0;
var failures: usize = 0;

fn cpu() u64 {
    var created: u64 = 0;
    var exited: u64 = 0;
    var kernel: u64 = 0;
    var user: u64 = 0;
    std.debug.assert(GetProcessTimes(w.GetCurrentProcess(), &created, &exited, &kernel, &user) != 0);
    return (kernel + user) / 10;
}

pub fn handles() u32 {
    var n: u32 = 0;
    std.debug.assert(GetProcessHandleCount(w.GetCurrentProcess(), &n) != 0);
    return n;
}

fn timestamp() i64 {
    return Io.Clock.awake.now(io).toMicroseconds();
}

fn notify() void {
    ready.set(io);
}

fn callback(_: []const u8, id: i32, event: i32) void {
    switch (event) {
        1 => opens += 1,
        2 => {
            std.debug.assert(std.mem.eql(u8, sockets.read(id), "X"));
            echoes += 1;
        },
        4 => closes += 1,
        5 => failures += 1,
        else => unreachable,
    }
}

fn awaitCount(value: *const usize, n: usize) !void {
    const start = timestamp();
    while (value.* < n) {
        if (timestamp() - start > 10000000) return error.SocketDeadline;
        ready.reset();
        _ = sockets.pump(callback);
        if (value.* >= n) return;
        if (value != &failures and failures != 0) return error.UnexpectedSocketFailure;
        ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } }) catch |err| switch (err) {
            error.Timeout => continue, // May also be a spurious wakeup.
            else => return err,
        };
    }
}

fn silent(url: []const u8, count: usize, idle_ms: u32, comptime sample_count: usize) !void {
    opens = 0;
    echoes = 0;
    closes = 0;
    var ids: [4]i32 = undefined;
    for (ids[0..count]) |*id| {
        id.* = sockets.connectNotifying(io, url, "probe", notify);
        try std.testing.expect(id.* > 0);
    }
    try awaitCount(&opens, count);
    try Io.sleep(io, .fromMilliseconds(100), .awake);
    const start = timestamp();
    const start_cpu = cpu();
    timeouts.store(0, .monotonic);
    try Io.sleep(io, .fromMilliseconds(idle_ms), .awake);
    const polls = timeouts.load(.monotonic);
    const elapsed = timestamp() - start;
    const cpu_us = cpu() - start_cpu;
    // Bound idle work directly instead of asserting a latency budget on CI.
    if (!force_poll) try std.testing.expect(polls <= count * (2 + @as(usize, @intCast(@divTrunc(elapsed, 1000000)))));
    if (force_poll) try std.testing.expect(polls > 0);
    interruptions.store(0, .monotonic);
    var samples: [sample_count]i64 = undefined;
    for (&samples, 0..) |*sample, i| {
        try Io.sleep(io, .fromMilliseconds(@intCast(21 + i * 17 % 39)), .awake);
        const before = timestamp();
        try std.testing.expect(sockets.write(ids[i % count], "X", false));
        try awaitCount(&echoes, i + 1);
        sample.* = timestamp() - before;
    }
    // An eventual echo after the 1s safety timeout would also pass the
    // payload check. Require actual interruption without timing assertions.
    try std.testing.expectEqual(!force_poll, interruptions.load(.monotonic) != 0);
    std.mem.sort(i64, &samples, {}, std.sort.asc(i64));
    const before_close = timestamp();
    for (ids[0..count]) |id| sockets.close(id);
    try awaitCount(&closes, count);
    const close_us = timestamp() - before_close;
    const p50 = samples[(sample_count - 1) / 2];
    const p95 = samples[(sample_count * 95 - 1) / 100];
    std.debug.print("Socket probe n={d} fallback={} idle_us={d} timeouts={d} cpu_us={d} echo_us_p50={d} p95={d} max={d} close_us={d} handles_after={d}\n", .{
        count, force_poll, elapsed, polls, cpu_us, p50, p95, samples[sample_count - 1], close_us, handles(),
    });
    try std.testing.expect(!sockets.hasConnections() and failures == 0);
}

// Reuse the same slot after a server-initiated message, without any write
// that could have triggered the first read. Then race a burst against replies.
fn reconnect(base: []const u8) !void {
    const url = try std.fmt.allocPrint(alloc, "{s}&wait=push", .{base});
    defer alloc.free(url);
    for (0..8) |_| {
        opens = 0;
        echoes = 0;
        closes = 0;
        const id = sockets.connectNotifying(io, url, "probe", notify);
        try std.testing.expect(id > 0);
        try awaitCount(&echoes, 1);
        try std.testing.expectEqual(1, opens);
        for (0..4) |_| try std.testing.expect(sockets.write(id, "X", false));
        try awaitCount(&echoes, 5);
        sockets.close(id);
        try awaitCount(&closes, 1);
        try std.testing.expect(!sockets.hasConnections() and failures == 0);
    }
}

// One peer ignores the close frame. The other leaves the reader blocked
// inside a frame. The watchdog must cancel and join both without UI polling.
fn stalled(base: []const u8) !void {
    opens = 0;
    closes = 0;
    failures = 0;
    var ids: [2]i32 = undefined;
    for ([_][]const u8{ "no-close", "partial" }, &ids) |mode, *id| {
        const url = try std.fmt.allocPrint(alloc, "{s}&wait={s}", .{ base, mode });
        defer alloc.free(url);
        id.* = sockets.connectNotifying(io, url, "probe", notify);
        try std.testing.expect(id.* > 0);
    }
    try awaitCount(&opens, 2);
    try Io.sleep(io, .fromMilliseconds(200), .awake);
    const started = timestamp();
    for (ids) |id| sockets.close(id);
    try awaitCount(&failures, 2);
    const elapsed = timestamp() - started;
    std.debug.print("Socket stalled read and unacknowledged close cancelled in {d} us\n", .{elapsed});
    try std.testing.expect(elapsed < 10000000);
    try std.testing.expect(!sockets.hasConnections() and closes == 0);
    failures = 0;
}

pub fn run() !void {
    const base = std.process.Environ.getAlloc(std.testing.environ, alloc, "SPARK_SOCKET_TEST_URL") catch return error.SkipZigTest;
    defer alloc.free(base);
    const url = try std.fmt.allocPrint(alloc, "{s}&wait=echo", .{base});
    defer alloc.free(url);
    const ms = std.process.Environ.getAlloc(std.testing.environ, alloc, "SPARK_SOCKET_IDLE_MS") catch null;
    defer if (ms) |m| alloc.free(m);
    const idle_ms = if (ms) |m| try std.fmt.parseInt(u32, m, 10) else 1200;
    if (idle_ms > 1200) {
        try silent(url, 1, idle_ms, 32);
        try silent(url, 4, idle_ms, 32);
    } else {
        try silent(url, 1, idle_ms, 4);
        try silent(url, 4, idle_ms, 4);
    }
    try reconnect(base);
    {
        force_poll = true;
        defer force_poll = false;
        try silent(url, 1, 400, 4);
    }
    try stalled(base);
}

// Hold the worker after observing an empty outbox. Both UI operations
// finish before it decides whether to send a close frame.
var pause_once = std.atomic.Value(bool).init(false);
var empty: Io.Event = .unset;
var resume_worker: Io.Event = .unset;

// Event.waitTimeout may report a spurious timeout. Keep the original
// deadline on retries and let worker cancellation propagate immediately.
fn waitBarrier(event: *Io.Event) !void {
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(10) });
    while (true) {
        event.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Timeout => if (deadline.durationFromNow(io).raw.nanoseconds > 0) continue else return err,
            else => return err,
        };
        return;
    }
}

pub fn afterEmpty() !void {
    if (!pause_once.swap(false, .acq_rel)) return;
    empty.set(io);
    try waitBarrier(&resume_worker);
}

pub fn writeThenClose() !void {
    const base = std.process.Environ.getAlloc(std.testing.environ, alloc, "SPARK_SOCKET_TEST_URL") catch return error.SkipZigTest;
    defer alloc.free(base);
    const url = try std.fmt.allocPrint(alloc, "{s}&wait=drain", .{base});
    defer alloc.free(url);
    opens = 0;
    closes = 0;
    failures = 0;
    pause_once.store(true, .release);
    defer resume_worker.set(io);
    const id = sockets.connectNotifying(io, url, "probe", notify);
    try std.testing.expect(id > 0);
    try awaitCount(&opens, 1);
    try waitBarrier(&empty);
    try std.testing.expect(sockets.write(id, "X", false));
    sockets.close(id);
    resume_worker.set(io);
    try awaitCount(&closes, 1);
    try std.testing.expect(!sockets.hasConnections() and failures == 0);
}
