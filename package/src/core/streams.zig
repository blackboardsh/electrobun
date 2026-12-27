//! Bounded, single-direction byte streams. The trusted host supplies the
//! nonzero owner ID and passes only the opaque handle to a guest. Keep the
//! registry alive until all workers have joined. Stop admission before
//! releaseOwner, which wakes both ends and immediately frees payload storage.
const std = @import("std");
const sync = @import("synchronization.zig");
const Status = @import("api.zig").Status;

pub const max_capacity = 4 * 1024 * 1024;
pub const max_owner_capacity = 16 * 1024 * 1024;
pub const max_owner_streams = 64;
pub const max_total_capacity = 128 * 1024 * 1024;
pub const max_streams = 1024;

const Stream = struct {
    owner: u64,
    capacity: u32,
    buffer: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,
    terminal: Status = .ok,
    changed: sync.Condition = .init,
    waiters: usize = 0,

    fn readiness(self: *const Stream, reading: bool) Status {
        if (reading and self.len != 0) return .ok;
        if (self.terminal != .ok) return self.terminal;
        return if (reading or self.len == self.capacity) .would_block else .ok;
    }

    fn notify(self: *Stream, io: std.Io) void {
        if (self.waiters != 0) self.changed.broadcast(io);
    }
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: sync.Mutex = .init,
    streams: std.AutoHashMap(u64, *Stream),
    reserved: usize = 0,
    retiring: usize = 0,
    next: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Registry {
        return .{ .allocator = allocator, .io = io, .streams = .init(allocator) };
    }

    /// Only after all users have stopped. Remaining handles are abandoned.
    pub fn deinit(self: *Registry) void {
        std.debug.assert(self.retiring == 0);
        var it = self.streams.valueIterator();
        while (it.next()) |item| {
            std.debug.assert(item.*.waiters == 0);
            self.allocator.free(item.*.buffer);
            self.allocator.destroy(item.*);
        }
        self.streams.deinit();
        self.* = undefined;
    }

    /// Reserve the full capacity against both limits. Allocate payload bytes
    /// only on first use. Exhausted quotas require releasing an existing handle.
    pub fn create(self: *Registry, owner: u64, capacity: u32, out: *u64) Status {
        out.* = 0;
        if (owner == 0 or capacity == 0 or capacity > max_capacity) return .invalid_argument;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.next == 0) return .failed;
        if (self.streams.count() + self.retiring >= max_streams or self.reserved + capacity > max_total_capacity) return .would_block;
        var count: usize = 0;
        var bytes: usize = capacity;
        var it = self.streams.valueIterator();
        while (it.next()) |item| {
            if (item.*.owner != owner) continue;
            count += 1;
            bytes += item.*.capacity;
        }
        if (count >= max_owner_streams or bytes > max_owner_capacity) return .would_block;

        const stream = self.allocator.create(Stream) catch return .failed;
        stream.* = .{ .owner = owner, .capacity = capacity };
        self.streams.put(self.next, stream) catch {
            self.allocator.destroy(stream);
            return .failed;
        };
        out.* = self.next;
        self.next +%= 1; // Fail closed on exhaustion. Never recycle a handle.
        self.reserved += capacity;
        return .ok;
    }

    fn lookup(self: *Registry, owner: u64, handle: u64) ?*Stream {
        const stream = self.streams.get(handle) orelse return null;
        return if (stream.owner == owner) stream else null;
    }

    /// Nonblocking. On success, only the reported prefix has been copied.
    pub fn write(self: *Registry, owner: u64, handle: u64, bytes: []const u8, transferred: *usize) Status {
        transferred.* = 0;
        if (bytes.len == 0) return .invalid_argument;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.lookup(owner, handle) orelse return .invalid_handle;
        const status = s.readiness(false);
        if (status != .ok) return status;
        if (s.buffer.len == 0) {
            s.buffer = self.allocator.alloc(u8, s.capacity) catch {
                s.terminal = .failed;
                s.notify(self.io);
                return .failed;
            };
        }
        const tail = (s.head + s.len) % s.capacity;
        const n = @min(bytes.len, s.capacity - s.len);
        const first = @min(n, s.capacity - tail);
        @memcpy(s.buffer[tail..][0..first], bytes[0..first]);
        @memcpy(s.buffer[0 .. n - first], bytes[first..n]);
        const was_empty = s.len == 0;
        s.len += n;
        transferred.* = n;
        if (was_empty) s.notify(self.io);
        return .ok;
    }

    /// Nonblocking. The caller owns the destination and can reuse it immediately.
    pub fn read(self: *Registry, owner: u64, handle: u64, dst: []u8, transferred: *usize) Status {
        transferred.* = 0;
        if (dst.len == 0) return .invalid_argument;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.lookup(owner, handle) orelse return .invalid_handle;
        const status = s.readiness(true);
        if (status != .ok) return status;
        const n = @min(dst.len, s.len);
        const first = @min(n, s.capacity - s.head);
        @memcpy(dst[0..first], s.buffer[s.head..][0..first]);
        @memcpy(dst[first..n], s.buffer[0 .. n - first]);
        const was_full = s.len == s.capacity;
        s.head = (s.head + n) % s.capacity;
        s.len -= n;
        transferred.* = n;
        if (was_full) s.notify(self.io);
        return .ok;
    }

    /// Worker threads only. A successful wait does not reserve the bytes.
    pub fn waitReadable(self: *Registry, owner: u64, handle: u64) Status {
        return self.wait(owner, handle, true);
    }

    pub fn waitWritable(self: *Registry, owner: u64, handle: u64) Status {
        return self.wait(owner, handle, false);
    }

    fn wait(self: *Registry, owner: u64, handle: u64, reading: bool) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.lookup(owner, handle) orelse return .invalid_handle;
        s.waiters += 1;
        defer {
            s.waiters -= 1;
            if (s.waiters == 0 and s.terminal == .invalid_handle) {
                self.retiring -= 1;
                self.allocator.destroy(s);
            }
        }
        while (s.readiness(reading) == .would_block) {
            s.changed.waitUncancelable(self.io, &self.mutex);
        }
        return s.readiness(reading);
    }

    /// Producer closed normally. Buffered bytes remain readable until EOF.
    pub fn finish(self: *Registry, owner: u64, handle: u64) Status {
        return self.end(owner, handle, .closed, false);
    }

    /// An abort drops queued bytes. The first terminal decision wins.
    pub fn cancel(self: *Registry, owner: u64, handle: u64) Status {
        return self.end(owner, handle, .cancelled, false);
    }

    /// The consumer has gone away. Discard even a finished producer's queued
    /// bytes while preserving its terminal result and the handle until release.
    pub fn discard(self: *Registry, owner: u64, handle: u64, reason: enum { closed, cancelled }) void {
        _ = self.end(owner, handle, if (reason == .closed) .closed else .cancelled, true);
    }

    fn end(self: *Registry, owner: u64, handle: u64, terminal: Status, discard_pending: bool) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.lookup(owner, handle) orelse return .invalid_handle;
        if (discard_pending) s.len = 0;
        if (s.terminal == terminal) return .ok;
        if (s.terminal != .ok) return s.terminal;
        s.terminal = terminal;
        if (terminal == .cancelled) s.len = 0;
        s.notify(self.io);
        return .ok;
    }

    /// Invalidate both ends even if workers are asleep on this stream.
    pub fn release(self: *Registry, owner: u64, handle: u64) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.lookup(owner, handle) orelse return .invalid_handle;
        self.detach(handle, s);
        return .ok;
    }

    pub fn releaseOwner(self: *Registry, owner: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var handles: [max_owner_streams]u64 = undefined;
        var count: usize = 0;
        var it = self.streams.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.owner != owner) continue;
            handles[count] = entry.key_ptr.*;
            count += 1;
        }
        for (handles[0..count]) |handle| self.detach(handle, self.streams.get(handle).?);
    }

    fn detach(self: *Registry, handle: u64, s: *Stream) void {
        _ = self.streams.remove(handle);
        self.reserved -= s.capacity;
        self.allocator.free(s.buffer);
        s.len = 0;
        s.terminal = .invalid_handle;
        // A sleeper still references its condition, never the freed contents.
        if (s.waiters == 0) {
            self.allocator.destroy(s);
        } else {
            self.retiring += 1;
            s.notify(self.io);
        }
    }
};

test "bounded stream copies partial binary chunks across ring wrap and drains on disconnect" {
    var r = Registry.init(std.testing.allocator, std.testing.io);
    defer r.deinit();
    var id: u64 = undefined;
    try std.testing.expectEqual(Status.ok, r.create(1, 5, &id));
    var n: usize = undefined;
    var bytes: [7]u8 = @splat(0);
    try std.testing.expectEqual(Status.would_block, r.read(1, id, &bytes, &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, r.write(1, id, "ab\x00d", &n));
    try std.testing.expectEqual(4, n);
    try std.testing.expectEqual(Status.ok, r.read(1, id, bytes[0..3], &n));
    try std.testing.expectEqualStrings("ab\x00", bytes[0..n]);
    try std.testing.expectEqual(Status.ok, r.write(1, id, "efghi", &n));
    try std.testing.expectEqual(4, n);
    try std.testing.expectEqual(Status.would_block, r.write(1, id, "i", &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, r.finish(1, id));
    try std.testing.expectEqual(Status.closed, r.cancel(1, id));
    try std.testing.expectEqual(Status.closed, r.waitWritable(1, id));
    try std.testing.expectEqual(Status.ok, r.waitReadable(1, id));
    try std.testing.expectEqual(Status.ok, r.read(1, id, &bytes, &n));
    try std.testing.expectEqualStrings("defgh", bytes[0..n]);
    try std.testing.expectEqual(Status.closed, r.read(1, id, &bytes, &n));
    try std.testing.expectEqual(Status.ok, r.release(1, id));
    try std.testing.expectEqual(Status.invalid_handle, r.release(1, id));
    r.releaseOwner(1);
}

test "only the owning consumer can discard unread data after producer EOF" {
    const t = std.testing;
    var r = Registry.init(t.allocator, t.io);
    defer r.deinit();
    var id: u64 = undefined;
    try t.expectEqual(Status.ok, r.create(1, 8, &id));
    var n: usize = 0;
    try t.expectEqual(Status.ok, r.write(1, id, "buffered", &n));
    try t.expectEqual(Status.ok, r.finish(1, id));
    r.discard(2, id, .cancelled);
    try t.expectEqual(Status.ok, r.waitReadable(1, id));
    r.discard(1, id, .cancelled);
    try t.expectEqual(Status.closed, r.waitReadable(1, id));
    var buf: [8]u8 = undefined;
    try t.expectEqual(Status.closed, r.read(1, id, &buf, &n));
    try t.expectEqual(0, n);
    try t.expectEqual(Status.ok, r.release(1, id));
}

test "owner isolation, cancellation and stale handles" {
    var r = Registry.init(std.testing.allocator, std.testing.io);
    defer r.deinit();
    var a: u64 = undefined;
    var b: u64 = undefined;
    try std.testing.expectEqual(Status.invalid_argument, r.create(0, 1, &a));
    try std.testing.expectEqual(Status.invalid_argument, r.create(1, 0, &a));
    try std.testing.expectEqual(Status.invalid_argument, r.create(1, max_capacity + 1, &a));
    try std.testing.expectEqual(Status.ok, r.create(1, 8, &a));
    try std.testing.expectEqual(Status.ok, r.create(2, 8, &b));
    try std.testing.expect(a != b and a != 0 and b != 0);
    var n: usize = undefined;
    var dst: [8]u8 = undefined;
    try std.testing.expectEqual(Status.ok, r.write(2, b, "private", &n));
    try std.testing.expectEqual(Status.invalid_handle, r.read(1, b, &dst, &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.invalid_handle, r.write(1, b, "x", &n));
    try std.testing.expectEqual(Status.invalid_handle, r.waitReadable(1, b));
    try std.testing.expectEqual(Status.invalid_handle, r.waitWritable(1, b));
    try std.testing.expectEqual(Status.invalid_handle, r.cancel(1, b));
    try std.testing.expectEqual(Status.invalid_handle, r.finish(1, b));
    try std.testing.expectEqual(Status.invalid_handle, r.release(1, b));
    try std.testing.expectEqual(Status.ok, r.write(1, a, "discard", &n));
    try std.testing.expectEqual(Status.ok, r.cancel(1, a));
    try std.testing.expectEqual(Status.ok, r.cancel(1, a));
    try std.testing.expectEqual(Status.cancelled, r.finish(1, a));
    try std.testing.expectEqual(Status.cancelled, r.read(1, a, &dst, &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.cancelled, r.write(1, a, "x", &n));
    r.releaseOwner(1);
    try std.testing.expectEqual(Status.ok, r.read(2, b, &dst, &n));
    try std.testing.expectEqualStrings("private", dst[0..n]);
    var fresh: u64 = undefined;
    try std.testing.expectEqual(Status.ok, r.create(1, 8, &fresh));
    try std.testing.expect(fresh != a);
    try std.testing.expectEqual(Status.invalid_handle, r.write(1, a, "x", &n));
    r.next = std.math.maxInt(u64);
    try std.testing.expectEqual(Status.ok, r.create(1, 1, &a));
    try std.testing.expectEqual(Status.failed, r.create(1, 1, &a));
    try std.testing.expectEqual(0, a);
}

test "owner and registry quotas bound stream counts and capacity before allocating payloads" {
    var alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var r = Registry.init(alloc.allocator(), std.testing.io);
    defer r.deinit();
    try std.testing.expectEqual(0, alloc.allocations);
    var id: u64 = undefined;
    for (0..max_owner_streams) |_| try std.testing.expectEqual(Status.ok, r.create(1, 1, &id));
    try std.testing.expectEqual(Status.would_block, r.create(1, 1, &id));
    try std.testing.expectEqual(0, id);
    for (max_owner_streams..max_streams) |i| try std.testing.expectEqual(Status.ok, r.create(i + 1, 1, &id));
    try std.testing.expectEqual(Status.would_block, r.create(2, 1, &id));
    for (1..max_streams + 1) |i| r.releaseOwner(i);
    try std.testing.expectEqual(0, r.reserved);
    for (0..max_total_capacity / max_capacity) |i| {
        const owner = i / (max_owner_capacity / max_capacity) + 1;
        try std.testing.expectEqual(Status.ok, r.create(owner, max_capacity, &id));
        if (r.reserved == max_owner_capacity) try std.testing.expectEqual(Status.would_block, r.create(owner, 1, &id));
    }
    try std.testing.expect(alloc.allocated_bytes < max_capacity);
    try std.testing.expectEqual(Status.would_block, r.create(999, 1, &id));
    r.releaseOwner(1);
    try std.testing.expectEqual(Status.ok, r.create(999, max_capacity, &id));
}

test "allocation failure leaves no phantom reservation or stalled consumer" {
    var alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var r = Registry.init(alloc.allocator(), std.testing.io);
    defer r.deinit();
    var id: u64 = undefined;
    try std.testing.expectEqual(Status.failed, r.create(1, 8, &id));
    try std.testing.expectEqual(0, r.reserved);
    alloc.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(Status.ok, r.create(1, 8, &id));
    alloc.fail_index = alloc.alloc_index;
    var n: usize = undefined;
    try std.testing.expectEqual(Status.failed, r.write(1, id, "x", &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.failed, r.waitReadable(1, id));
    try std.testing.expectEqual(Status.failed, r.waitWritable(1, id));
    try std.testing.expectEqual(Status.ok, r.release(1, id));
    try std.testing.expectEqual(0, r.reserved);
}

test "readiness changes, EOF, abort and owner teardown wake blocked workers" {
    const Worker = struct {
        status: Status = .failed,
        fn run(w: *@This(), r: *Registry, id: u64, reading: bool) void {
            w.status = if (reading) r.waitReadable(1, id) else r.waitWritable(1, id);
        }
    };
    var r = Registry.init(std.testing.allocator, std.testing.io);
    defer r.deinit();
    for ([_]bool{ true, false }) |reading| {
        for ([_]Status{ .ok, .closed, .cancelled, .invalid_handle }) |expected| {
            var id: u64 = undefined;
            try std.testing.expectEqual(Status.ok, r.create(1, 1, &id));
            var n: usize = undefined;
            if (!reading) try std.testing.expectEqual(Status.ok, r.write(1, id, "x", &n));
            var workers = [_]Worker{ .{}, .{} };
            {
                var threads: [workers.len]std.Thread = undefined;
                var started: usize = 0;
                defer for (threads[0..started]) |thread| thread.join();
                errdefer r.releaseOwner(1);
                for (&workers, &threads) |*worker, *thread| {
                    thread.* = try std.Thread.spawn(.{}, Worker.run, .{ worker, &r, id, reading });
                    started += 1;
                }
                // Ensure both workers entered the condition wait before changing
                // state. A pre-waited signal would not test the wakeup path.
                for (0..2000) |_| {
                    r.mutex.lockUncancelable(r.io);
                    const waiting = r.lookup(1, id).?.waiters;
                    r.mutex.unlock(r.io);
                    if (waiting == workers.len) break;
                    try std.Io.sleep(r.io, .fromMilliseconds(1), .awake);
                } else return error.WorkersDidNotBlock;
                var byte: [1]u8 = undefined;
                switch (expected) {
                    .ok => try std.testing.expectEqual(Status.ok, if (reading) r.write(1, id, "y", &n) else r.read(1, id, &byte, &n)),
                    .closed => try std.testing.expectEqual(Status.ok, r.finish(1, id)),
                    .cancelled => try std.testing.expectEqual(Status.ok, r.cancel(1, id)),
                    .invalid_handle => r.releaseOwner(1),
                    else => unreachable,
                }
            }
            for (workers) |worker| try std.testing.expectEqual(expected, worker.status);
            r.releaseOwner(1);
        }
    }
}

test "worker transfer preserves byte order across repeated backpressure" {
    const Producer = struct {
        fn run(registry: *Registry, handle: u64, source: []const u8) void {
            defer _ = registry.finish(1, handle);
            var offset: usize = 0;
            while (offset < source.len) {
                var n: usize = undefined;
                switch (registry.write(1, handle, source[offset..], &n)) {
                    .ok => offset += n,
                    .would_block => if (registry.waitWritable(1, handle) != .ok) return,
                    else => return,
                }
            }
        }
    };
    var r = Registry.init(std.testing.allocator, std.testing.io);
    defer r.deinit();
    var id: u64 = undefined;
    try std.testing.expectEqual(Status.ok, r.create(1, 1031, &id));
    const input = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(input);
    for (input, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8) ^ (i >> 16));
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &r, id, input });
    defer producer.join();
    defer r.releaseOwner(1);
    var offset: usize = 0;
    var dst: [307]u8 = undefined;
    while (true) {
        var n: usize = undefined;
        switch (r.read(1, id, &dst, &n)) {
            .ok => {
                try std.testing.expect(n > 0 and offset + n <= input.len);
                try std.testing.expectEqualSlices(u8, input[offset..][0..n], dst[0..n]);
                offset += n;
            },
            .would_block => switch (r.waitReadable(1, id)) {
                .ok => continue,
                .closed => break,
                else => return error.UnexpectedWaitStatus,
            },
            .closed => break,
            else => return error.UnexpectedReadStatus,
        }
    }
    try std.testing.expectEqual(input.len, offset);
}
