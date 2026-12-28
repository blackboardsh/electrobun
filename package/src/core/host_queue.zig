//! FIFO shared by native bridge callbacks and host transport workers. The queue,
//! readiness edges and queue counters all change under the same mutex.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const sync = @import("synchronization.zig");
const wake_pipe = @import("wake_pipe.zig");
const Handler = @import("operation_wake.zig").Plain;
const Message = @import("host_message.zig");
const Queue = @This();

const batch_count_limit: usize = 256;
const batch_raw_byte_limit: usize = 1024 * 1024;
// A null pointer with length zero means empty. Reserve this length for errors.
pub const batch_error_length: u32 = std.math.maxInt(u32);

allocator: std.mem.Allocator,
mutex: sync.Mutex = .init,
entries: std.ArrayList(Message) = .empty,
head: usize = 0,
enqueued: u64 = 0,

handler: ?Handler = null,
notified: bool = false,
closed: bool = false,
active: ?Handler = null,
dispatch_thread: ?std.Thread.Id = null,
changed: sync.Condition = .init,

pipe: ?[2]c_int = null,
signaled: bool = false,
wakeup_signals: u64 = 0,
wakeup_write_errors: u64 = 0,

// Only after all producers, readers and callbacks have stopped. Runtime
// shutdown detaches the callback but lets legacy readers finish draining.
pub fn deinit(self: *Queue) void {
    if (builtin.os.tag != .windows) {
        if (self.pipe) |fds| {
            for (fds) |fd| _ = std.c.close(fd);
        }
    }
    for (self.entries.items[self.head..]) |entry| self.allocator.free(entry.message);
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

pub const Stats = struct {
    pending: usize,
    enqueued: u64,
    wakeup_initialized: bool,
    wakeup_signaled: bool,
    wakeup_signals: u64,
    wakeup_write_errors: u64,
};

pub fn stats(self: *Queue, io: std.Io) Stats {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    return .{
        .pending = self.entries.items.len - self.head,
        .enqueued = self.enqueued,
        .wakeup_initialized = self.pipe != null,
        .wakeup_signaled = self.signaled,
        .wakeup_signals = self.wakeup_signals,
        .wakeup_write_errors = self.wakeup_write_errors,
    };
}

// Transfer ownership even on allocation failure.
pub fn enqueue(self: *Queue, io: std.Io, entry: Message) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    // Reuse a substantial consumed prefix before growing a busy queue.
    // Compacting for every free slot would copy the backlog on every push.
    if (self.entries.items.len == self.entries.capacity and self.head >= 1024) self.compactLocked();
    self.entries.append(self.allocator, entry) catch {
        self.allocator.free(entry.message);
        return;
    };
    self.enqueued += 1;
    self.signalPipeLocked();
    self.dispatchLocked(io);
}

// The caller owns the returned message or serialized batch.
pub fn pop(self: *Queue, io: std.Io) ?Message {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.head == self.entries.items.len) return null;
    const entry = self.entries.items[self.head];
    self.consumeLocked(1);
    return entry;
}

pub fn popBatch(self: *Queue, io: std.Io, max_count: u32) !?[:0]u8 {
    if (max_count == 0) return null;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const pending = self.entries.items[self.head..];
    if (pending.len == 0) return null;

    const limit = @min(@as(usize, max_count), batch_count_limit, pending.len);
    var count: usize = 0;
    var raw_bytes: usize = 0;
    while (count < limit) : (count += 1) {
        const len = pending[count].message.len;
        // Always make progress on a large first message.
        if (count > 0 and len > batch_raw_byte_limit -| raw_bytes) break;
        raw_bytes += len;
    }

    const entries = pending[0..count];
    const batch = try Message.encodeBatch(self.allocator, entries, raw_bytes);
    if (batch.len >= batch_error_length) {
        self.allocator.free(batch);
        return error.BatchTooLarge;
    }
    for (entries) |entry| self.allocator.free(entry.message);
    self.consumeLocked(count);
    return batch;
}

fn consumeLocked(self: *Queue, count: usize) void {
    self.head += count;
    const len = self.entries.items.len;
    if (self.head == len) {
        self.entries.clearRetainingCapacity();
        self.head = 0;
        self.notified = false;
        self.drainPipeLocked();
        return;
    }
    // During a drain, move at most as many entries as we just consumed.
    // Moving the entire suffix every 1024 messages made a large burst quadratic.
    if (self.head >= len - self.head) self.compactLocked();
}

fn compactLocked(self: *Queue) void {
    const remaining = self.entries.items.len - self.head;
    std.mem.copyForwards(Message, self.entries.items[0..remaining], self.entries.items[self.head..]);
    self.entries.shrinkRetainingCapacity(remaining);
    self.head = 0;
}

pub fn setWake(self: *Queue, io: std.Io, handler: Handler, enabled: bool) api.Status {
    return self.updateWake(io, handler, enabled);
}

pub fn shutdownWake(self: *Queue, io: std.Io) void {
    _ = self.updateWake(io, null, false);
}

// The runtime owns the callback and any work it queues after returning.
// Only shutdown (null owner) may detach another worker's handler.
fn updateWake(self: *Queue, io: std.Io, handler: ?Handler, enabled: bool) api.Status {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (handler == null) self.closed = true;
    if (enabled) {
        if (self.closed) return .closed;
        if (self.handler != handler) self.notified = false;
        self.handler = handler;
    } else if (handler == null or self.handler == handler) {
        self.handler = null;
        self.notified = false;
    }

    // A replaced owner may still be executing. Its unregister must join that
    // call, but must neither wait for nor disturb the new owner's dispatch.
    while (self.active) |active| {
        if (self.dispatch_thread == std.Thread.getCurrentId()) break;
        if (enabled and active == handler) break;
        if (!enabled and handler != null and active != handler) break;
        self.changed.waitUncancelable(io, &self.mutex);
    }
    if (enabled) self.dispatchLocked(io);
    return .ok;
}

// Enter and return locked. A callback may synchronously drain, enqueue or
// detach. The outer dispatch picks up any new edge without calling recursively.
fn dispatchLocked(self: *Queue, io: std.Io) void {
    if (self.active != null) return;
    while (!self.notified and self.head < self.entries.items.len) {
        const callback = self.handler orelse return;
        self.notified = true;
        self.active = callback;
        self.dispatch_thread = std.Thread.getCurrentId();
        self.mutex.unlock(io);
        callback();
        self.mutex.lockUncancelable(io);
        self.active = null;
        self.dispatch_thread = null;
        self.changed.broadcast(io);
    }
}

pub fn readFD(self: *Queue, io: std.Io) c_int {
    if (builtin.os.tag == .windows) return -1;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.pipe == null) self.pipe = wake_pipe.create() catch return -1;
    // A descriptor consumer may attach after a callback-only burst began.
    if (self.head < self.entries.items.len) self.signalPipeLocked();
    return self.pipe.?[0];
}

// The runtime stream owns the duplicate. Closing it leaves the queue's
// descriptor available for draining.
pub fn duplicateReadFD(self: *Queue, io: std.Io) c_int {
    if (builtin.os.tag == .windows) return -1;
    const fd = self.readFD(io);
    if (fd < 0) return -1;
    return std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
}

fn signalPipeLocked(self: *Queue) void {
    if (builtin.os.tag == .windows) return;
    if (self.signaled) return;
    const fds = self.pipe orelse return;
    if (!wake_pipe.notify(fds[1])) {
        self.wakeup_write_errors += 1;
        return;
    }
    self.wakeup_signals += 1;
    self.signaled = true;
}

fn drainPipeLocked(self: *Queue) void {
    if (builtin.os.tag == .windows) return;
    if (!self.signaled) return;
    self.signaled = false;
    var buffer: [64]u8 = undefined;
    while (true) {
        const n = std.c.read(self.pipe.?[0], &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0 or @as(usize, @intCast(n)) < buffer.len) break;
    }
}

fn pushTest(self: *Queue, id: u32, bytes: []const u8) void {
    self.enqueue(std.testing.io, Message.copy(self.allocator, id, bytes) catch unreachable);
}

test "host wake coalesces bursts, handles replacement and rearms after either final read" {
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    const Probe = struct {
        var first: usize = 0;
        var second: usize = 0;
        fn wake() callconv(.c) void {
            first += 1;
        }
        fn replacement() callconv(.c) void {
            second += 1;
        }
    };
    q.pushTest(1, "queued");
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    q.pushTest(1, "second");
    try t.expect((try q.popBatch(t.io, 0)) == null);
    t.allocator.free((try q.popBatch(t.io, 1)) orelse return error.EmptyBatch);
    q.pushTest(1, "third");
    try t.expectEqual(1, Probe.first);
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.replacement, true));
    try t.expectEqual(1, Probe.second);
    t.allocator.free((try q.popBatch(t.io, 2)) orelse return error.EmptyBatch);
    q.pushTest(1, "fourth");
    try t.expectEqual(2, Probe.second);
    t.allocator.free((q.pop(t.io) orelse return error.EmptyQueue).message);
    q.pushTest(1, "fifth");
    try t.expectEqual(3, Probe.second);
    q.shutdownWake(t.io);
    t.allocator.free((q.pop(t.io) orelse return error.EmptyQueue).message);
    q.pushTest(1, "after stop");
    try t.expectEqual(api.Status.closed, q.setWake(t.io, Probe.wake, true));
    try t.expectEqual(1, Probe.first);
    try t.expectEqual(3, Probe.second);
}

test "host wake stale worker detach preserves the replacement and its pending notification" {
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    const Probe = struct {
        var previous_calls: usize = 0;
        var current_calls: usize = 0;
        fn previous() callconv(.c) void {
            previous_calls += 1;
        }
        fn current() callconv(.c) void {
            current_calls += 1;
        }
    };
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.previous, true));
    q.pushTest(1, "pending");
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.current, true));
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.previous, false));
    q.pushTest(1, "same burst");
    try t.expectEqual(1, Probe.current_calls);
    t.allocator.free((try q.popBatch(t.io, 2)) orelse return error.EmptyBatch);
    q.pushTest(1, "next burst");
    try t.expectEqual(1, Probe.previous_calls);
    try t.expectEqual(2, Probe.current_calls);
}

test "host wake dispatches a reentrant edge without recursion and allows self-detach" {
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    const Probe = struct {
        var current: *Queue = undefined;
        var calls: usize = 0;
        var inside = false;
        var recursive = false;
        var detached: api.Status = .failed;
        fn wake() callconv(.c) void {
            if (inside) recursive = true;
            inside = true;
            defer inside = false;
            calls += 1;
            t.allocator.free(current.pop(t.io).?.message);
            if (calls == 1) {
                current.pushTest(2, "during dispatch");
            } else {
                detached = current.setWake(t.io, wake, false);
            }
        }
    };
    Probe.current = &q;
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    q.pushTest(1, "first");
    try t.expectEqual(api.Status.ok, Probe.detached);
    try t.expect(!Probe.recursive);
    q.pushTest(3, "detached");
    try t.expectEqual(2, Probe.calls);
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    try t.expectEqual(3, Probe.calls);
}

test "host wake unregister joins a foreign native dispatch" {
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    const Probe = struct {
        var current: *Queue = undefined;
        var entered = std.atomic.Value(bool).init(false);
        var exited = std.atomic.Value(bool).init(false);
        fn wake() callconv(.c) void {
            const io = t.io;
            entered.store(true, .release);
            while (true) {
                current.mutex.lockUncancelable(io);
                const detached = current.handler == null;
                current.mutex.unlock(io);
                if (detached) break;
                std.atomic.spinLoopHint();
            }
            exited.store(true, .release);
        }
        fn produce() void {
            current.pushTest(1, "from worker");
        }
    };
    Probe.current = &q;
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    const producer = try std.Thread.spawn(.{}, Probe.produce, .{});
    defer producer.join();
    while (!Probe.entered.load(.acquire)) std.atomic.spinLoopHint();
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, false));
    try t.expect(Probe.exited.load(.acquire));
}

test "host wake keeps callback-only bursts pipe-free and preserves late descriptor readiness" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    const Probe = struct {
        var calls: usize = 0;
        fn wake() callconv(.c) void {
            calls += 1;
        }
    };
    try t.expectEqual(api.Status.ok, q.setWake(t.io, Probe.wake, true));
    q.pushTest(1, "queued");
    try t.expect(!q.stats(t.io).wakeup_initialized);
    const fd = q.duplicateReadFD(t.io);
    try t.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var bytes: [2]u8 = undefined;
    try t.expectEqual(1, std.c.read(fd, &bytes, bytes.len));
    t.allocator.free((q.pop(t.io) orelse return error.EmptyQueue).message);
    q.pushTest(1, "rearmed");
    q.pushTest(1, "same burst");
    try t.expectEqual(1, std.c.read(fd, &bytes, bytes.len));
    try t.expectEqual(2, Probe.calls);
    const snapshot = q.stats(t.io);
    try t.expectEqual(3, snapshot.enqueued);
    try t.expectEqual(2, snapshot.pending);
    try t.expect(snapshot.wakeup_initialized and snapshot.wakeup_signaled);
    try t.expectEqual(2, snapshot.wakeup_signals);
    try t.expectEqual(0, snapshot.wakeup_write_errors);
    t.allocator.free((try q.popBatch(t.io, 2)) orelse return error.EmptyBatch);
    try t.expect(!q.stats(t.io).wakeup_signaled);
}

test "host queue counts failed pipe writes and retries readiness without losing messages" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    // Simulate a failed write without closing a descriptor another thread could reuse.
    q.pipe = .{ -1, -1 };
    q.pushTest(1, "pending");
    q.pipe = null;
    const failed = q.stats(t.io);
    try t.expectEqual(1, failed.wakeup_write_errors);
    try t.expectEqual(0, failed.wakeup_signals);
    try t.expect(!failed.wakeup_signaled);
    try t.expect(q.readFD(t.io) >= 0);
    const retry = q.stats(t.io);
    try t.expectEqual(1, retry.pending);
    try t.expectEqual(1, retry.wakeup_write_errors);
    try t.expectEqual(1, retry.wakeup_signals);
    try t.expect(retry.wakeup_signaled);
}

test "host queue bounds batches by count and payload, including oversized first entries" {
    const t = std.testing;
    var q: Queue = .{ .allocator = t.allocator };
    defer q.deinit();
    for (0..257) |i| q.pushTest(@intCast(i), "tiny");
    t.allocator.free((try q.popBatch(t.io, 999)) orelse return error.EmptyBatch);
    const last = q.pop(t.io) orelse return error.EmptyQueue;
    defer t.allocator.free(last.message);
    try t.expectEqual(256, last.webviewId);
    try t.expectEqual(0, q.stats(t.io).pending);

    const large = try t.allocator.allocSentinel(u8, 1024 * 1024 + 1, 0);
    @memset(large, 'x');
    q.pushTest(1, "first");
    q.enqueue(t.io, .{ .webviewId = 2, .message = large });
    q.pushTest(3, "third");
    t.allocator.free((try q.popBatch(t.io, 3)) orelse return error.EmptyBatch);
    try t.expectEqual(2, q.stats(t.io).pending);
    t.allocator.free((try q.popBatch(t.io, 3)) orelse return error.EmptyBatch);
    const third = q.pop(t.io) orelse return error.EmptyQueue;
    defer t.allocator.free(third.message);
    try t.expectEqual(3, third.webviewId);
    try t.expectEqual(260, q.stats(t.io).enqueued);
}

test "host queue counts accepted messages and retries a failed batch without dropping ownership" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var q: Queue = .{ .allocator = failing.allocator() };
    defer q.deinit();
    const rejected = try Message.copy(q.allocator, 1, "reject");
    failing.fail_index = failing.alloc_index;
    q.enqueue(t.io, rejected);
    try t.expectEqual(0, q.stats(t.io).enqueued);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    failing.fail_index = std.math.maxInt(usize);
    q.pushTest(2, "retry");
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, q.popBatch(t.io, 1));
    try t.expectEqual(1, q.stats(t.io).pending);
    failing.fail_index = std.math.maxInt(usize);
    const batch = (try q.popBatch(t.io, 1)) orelse return error.EmptyBatch;
    defer q.allocator.free(batch);
    try t.expectEqualStrings(
        \\[{"webviewId":2,"message":"retry"}]
    , batch);
    try t.expectEqual(1, q.stats(t.io).enqueued);
    try t.expectEqual(0, q.stats(t.io).pending);
}

test "draining a burst preserves FIFO and moves at most one burst worth of entries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var q: Queue = .{ .allocator = arena.allocator() };
    defer q.deinit();

    const count = 8192;
    for (0..count) |i| q.pushTest(@intCast(i), "payload");
    var moved: usize = 0;
    for (0..count) |i| {
        const entry = q.pop(t.io).?;
        defer q.allocator.free(entry.message);
        try t.expectEqual(i, entry.webviewId);
        try t.expectEqualStrings("payload", entry.message);
        if (q.head == 0) moved += q.entries.items.len;
    }
    try t.expect(moved <= count);
    try t.expect(q.pop(t.io) == null);
}

test "a producer reuses a consumed prefix before growing a full queue" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var q: Queue = .{ .allocator = arena.allocator() };
    defer q.deinit();

    try q.entries.ensureTotalCapacityPrecise(q.allocator, 4096);
    const capacity = q.entries.capacity;
    for (0..capacity) |i| q.pushTest(@intCast(i), "first");
    for (0..4) |_| {
        const batch = (try q.popBatch(t.io, 256)).?;
        q.allocator.free(batch);
    }
    for (capacity..capacity + 1024) |i| q.pushTest(@intCast(i), "second");
    try t.expectEqual(capacity, q.entries.capacity);
    for (1024..capacity + 1024) |i| {
        const entry = q.pop(t.io).?;
        defer q.allocator.free(entry.message);
        try t.expectEqual(i, entry.webviewId);
        try t.expectEqualStrings(if (i < capacity) "first" else "second", entry.message);
    }
    try t.expect(q.pop(t.io) == null);
}
