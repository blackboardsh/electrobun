// Desktop Wasm only. The event thread owns the guest ID table and delivers
// callbacks. Workers have native copies of their arguments, never Wasm memory.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const a = std.heap.c_allocator;
const String = []const u8;
const Action = *const fn (u64) callconv(.c) u32;
const Api = struct {
    Start: *const fn ([*]const u8, u32, *u64) callconv(.c) u32,
    Read: *const fn (u64, u32, [*]u8, u32, *u32) callconv(.c) u32,
    Write: *const fn (u64, [*]const u8, u32, *u32) callconv(.c) u32,
    CloseInput: Action,
    Cancel: Action,
    Wait: *const fn (u64, u32, *u32, *u32) callconv(.c) u32,
    Release: Action,
    Ready: *const fn (u64, u32) callconv(.c) u32,
    Shutdown: *const fn (u32) callconv(.c) u32,
};

const unavailable = -1;
const failed = -4;
const invalid_argument = -5;
const invalid_handle = -6;
const would_block = -8;
const closed = -9;
pub const Event = enum(i32) { start = 1, wait, release, ready };
pub const Callback = *const fn (String, i32, Event, i32, u32, u32) void;
var api: Api = undefined;
var callback: Callback = undefined;
var initialized = std.atomic.Value(bool).init(false);
var stopped = std.atomic.Value(bool).init(false);
var slots: [16]Slot = @splat(.{});
var serial: i32 = 0;

pub fn init(core: *eb.Core, notify: Callback) bool {
    if (initialized.load(.acquire)) return true;
    inline for (@typeInfo(Api).@"struct".field_names) |field| {
        @field(api, field) = core.lib.lookup(@FieldType(Api, field), "electrobunSidecar" ++ field) orelse return false;
    }
    callback = notify;
    initialized.store(true, .release);
    return true;
}

const Slot = struct {
    id: i32 = 0,
    native: u64 = 0,
    handler: String = "",
    // Start or release, exit wait, and one readiness request per stream.
    tasks: [5]Task = @splat(.{}),
    closing: bool = false,
    released: bool = false,

    fn submit(slot: *Slot, event: Event, value: u32, request: String) i32 {
        const index: usize = switch (event) {
            .start, .release => 0,
            .wait => 1,
            .ready => 2 + value,
        };
        const task = &slot.tasks[index];
        if (task.worker != null) return would_block;
        task.* = .{
            .owner = slot,
            .native = slot.native,
            .event = event,
            .value = value,
            .request = request,
        };
        task.worker = std.Thread.spawn(.{}, Task.run, .{task}) catch return failed;
        if (event == .release) slot.closing = true;
        return 0;
    }

    fn retire(slot: *Slot, event: Event, status: i32) void {
        const name = slot.handler;
        defer a.free(name);
        const id = slot.id;
        slot.* = .{};
        callback(name, id, event, status, 0, 0);
    }
};

const Task = struct {
    worker: ?std.Thread = null,
    owner: *Slot = undefined,
    native: u64 = 0,
    event: Event = .start,
    value: u32 = 0,
    request: String = "",
    status: u32 = 0,
    kind: u32 = 0,
    code: u32 = 0,

    fn run(task: *Task) void {
        task.status = switch (task.event) {
            .start => blk: {
                defer a.free(task.request);
                break :blk api.Start(task.request.ptr, @intCast(task.request.len), &task.native);
            },
            .wait => api.Wait(task.native, task.value, &task.kind, &task.code),
            .ready => api.Ready(task.native, task.value),
            .release => api.Release(task.native),
        };
        if (@import("builtin").is_test) return;
        // The bounded Windows dispatcher can be temporarily full. Back off
        // only on a rejected post. No timer is needed while waiting for I/O.
        while (!stopped.load(.acquire)) {
            if (loop.tryPost(0, task, deliver)) return;
            std.Io.sleep(eb.defaultIo(), .fromMilliseconds(16), .awake) catch return;
        }
    }

    fn deliver(ctx: ?*anyopaque) callconv(.c) void {
        if (stopped.load(.acquire)) return;
        const task: *Task = @ptrCast(@alignCast(ctx.?));
        task.worker.?.join();
        task.worker = null;
        const slot = task.owner;
        const status = -@as(i32, @intCast(task.status));
        switch (task.event) {
            .start => {
                if (status != 0 or task.native == 0) return slot.retire(.start, if (status == 0) failed else status);
                slot.native = task.native;
            },
            .release => {
                if (status == 0 or status == invalid_handle) {
                    slot.released = true;
                } else slot.closing = false;
            },
            .ready => task.kind = task.value,
            .wait => {},
        }
        if (task.event != .release or !slot.released)
            callback(slot.handler, slot.id, task.event, status, task.kind, task.code);
        // Release interrupts any outstanding waits. Deliver their terminal
        // callbacks before freeing the handler, regardless of posting order.
        if (slot.released) {
            for (&slot.tasks) |*other| if (other.worker != null) return;
            slot.retire(.release, -@as(i32, @intCast(slot.tasks[0].status)));
        }
    }
};

// Fatal errors can originate off the event thread. Only stop the native
// supervisor here. Slot memory and worker joins belong to the event thread.
pub fn abortHelpers() void {
    if (initialized.load(.acquire)) _ = api.Shutdown(0);
}

pub fn shutdown() void {
    if (!initialized.load(.acquire) or stopped.swap(true, .acq_rel)) return;
    // Idempotent after approved Core quit. Also unblock any workers if the
    // event loop returned early. Posted callbacks observe stopped first.
    _ = api.Shutdown(0);
    for (&slots) |*slot| {
        for (&slot.tasks) |*task| if (task.worker) |worker| worker.join();
        a.free(slot.handler);
        slot.* = .{};
    }
}

pub fn start(request: String, name: String) i32 {
    if (!initialized.load(.acquire)) return unavailable;
    if (stopped.load(.acquire)) return closed;
    if (request.len == 0 or request.len > 65536 or name.len == 0 or name.len > 256) return invalid_argument;
    // On Windows the bootstrap may have fallen back to owner-only timers.
    // Reject before assigning a handle or launching a child whose worker
    // would never be able to deliver a completion.
    if (!loop.canPostFromWorker()) return unavailable;
    if (serial == std.math.maxInt(i32)) return failed;
    const slot = for (&slots) |*s| {
        if (s.id == 0) break s;
    } else return would_block;
    const options = a.dupe(u8, request) catch return failed;
    const handler = a.dupe(u8, name) catch {
        a.free(options);
        return failed;
    };
    serial += 1;
    slot.* = .{ .id = serial, .handler = handler };
    const status = slot.submit(.start, 0, options);
    if (status == 0) return slot.id;
    a.free(handler);
    a.free(options);
    slot.* = .{};
    return status;
}

pub fn command(op: i32, id: i32, value: i32, bytes: []u8) i32 {
    if (id <= 0) return invalid_handle;
    const slot = for (&slots) |*s| {
        if (s.id == id) break s;
    } else return invalid_handle;
    if (slot.closing) return closed;
    if (slot.native == 0) return would_block;
    switch (op) {
        2 => return if (value < 0) invalid_argument else slot.submit(.wait, @intCast(value), ""),
        3 => return slot.submit(.release, 0, ""),
        4 => return if (value < 0 or value > 2) invalid_argument else slot.submit(.ready, @intCast(value), ""),
        5 => return -@as(i32, @intCast(api.CloseInput(slot.native))),
        6 => return -@as(i32, @intCast(api.Cancel(slot.native))),
        7, 8 => {
            if (op == 7 and value != 1 and value != 2) return invalid_argument;
            const n: u32 = @intCast(@min(bytes.len, 65536));
            var used: u32 = 0;
            const status = if (op == 7)
                api.Read(slot.native, @intCast(value), bytes.ptr, n, &used)
            else
                api.Write(slot.native, bytes.ptr, n, &used);
            if (status != 0) return -@as(i32, @intCast(status));
            return if (used > n) failed else @intCast(used);
        },
        else => return invalid_argument,
    }
}

test "only opaque IDs cross the bridge, and release follows all outstanding wakeups" {
    const Fake = struct {
        const handle = 0x123456789;
        var events: [8]Event = undefined;
        var n: usize = 0;
        fn launch(p: [*]const u8, len: u32, id: *u64) callconv(.c) u32 {
            if (!std.mem.eql(u8, p[0..len], "{\"name\":\"reader\"}")) return 2;
            id.* = handle;
            return 0;
        }
        fn write(id: u64, _: [*]const u8, len: u32, used: *u32) callconv(.c) u32 {
            std.debug.assert(id == handle and len == 65536);
            used.* = 3;
            return 0;
        }
        fn read(id: u64, output: u32, _: [*]u8, _: u32, _: *u32) callconv(.c) u32 {
            std.debug.assert(id == handle and output == 2);
            return 8;
        }
        fn action(id: u64) callconv(.c) u32 {
            std.debug.assert(id == handle);
            return 0;
        }
        fn ready(id: u64, stream: u32) callconv(.c) u32 {
            std.debug.assert(id == handle and stream < 3);
            return 9;
        }
        fn wait(id: u64, timeout: u32, kind: *u32, code: *u32) callconv(.c) u32 {
            std.debug.assert(id == handle and timeout == 2000);
            kind.* = 1;
            code.* = 42;
            return 0;
        }
        var stopped_helpers = false;
        fn stop(grace_ms: u32) callconv(.c) u32 {
            std.debug.assert(grace_ms == 0);
            stopped_helpers = true;
            return 0;
        }
        fn event(name: String, id: i32, kind: Event, status: i32, detail: u32, code: u32) void {
            std.debug.assert(std.mem.eql(u8, name, "notify") and id == serial);
            switch (kind) {
                .start => std.debug.assert(status == (if (n == 0) @as(i32, -2) else 0)),
                .wait => std.debug.assert(status == 0 and detail == 1 and code == 42),
                .ready => std.debug.assert(status == closed and detail < 3),
                .release => std.debug.assert(status == 0 and command(6, id, 0, &.{}) == invalid_handle),
            }
            events[n] = kind;
            n += 1;
        }
    };
    const expect = std.testing.expectEqual;
    try expect(unavailable, start("{}", "notify"));
    api = .{ .Start = Fake.launch, .Read = Fake.read, .Write = Fake.write, .CloseInput = Fake.action, .Cancel = Fake.action, .Wait = Fake.wait, .Ready = Fake.ready, .Release = Fake.action, .Shutdown = Fake.stop };
    callback = Fake.event;
    initialized.store(true, .release);
    defer shutdown();
    const request = "{\"name\":\"reader\"}";
    loop.test_worker_posts = false;
    try expect(unavailable, start(request, "notify"));
    try expect(0, serial);
    try std.testing.expect(slots[0].id == 0 and slots[0].tasks[0].worker == null);
    loop.test_worker_posts = true;
    const denied = start("{}", "notify");
    const tasks = &slots[0].tasks;
    try expect(would_block, command(6, denied, 0, &.{}));
    Task.deliver(&tasks[0]);
    const id = start(request, "notify");
    try std.testing.expect(id > denied and denied > 0);
    Task.deliver(&tasks[0]);
    try expect(invalid_handle, command(5, denied, 0, &.{}));
    try expect(invalid_handle, command(5, 0, 0, &.{}));
    try expect(invalid_argument, command(7, id, 0, &.{}));
    var buf: [65537]u8 = undefined;
    try expect(3, command(8, id, 0, &buf));
    try expect(would_block, command(7, id, 2, &buf));
    try expect(0, command(5, id, 0, &.{}));
    try expect(invalid_argument, command(4, id, 3, &.{}));
    for (0..3) |stream| try expect(0, command(4, id, @intCast(stream), &.{}));
    try expect(would_block, command(4, id, 1, &.{}));
    try expect(0, command(2, id, 2000, &.{}));
    try expect(0, command(6, id, 0, &.{}));
    try expect(0, command(3, id, 0, &.{}));
    try expect(closed, command(8, id, 0, &buf));
    Task.deliver(&tasks[0]);
    try expect(2, Fake.n);
    for (tasks[1..]) |*task| Task.deliver(task);
    try std.testing.expectEqualSlices(Event, &.{ .start, .start, .wait, .ready, .ready, .ready, .release }, Fake.events[0..Fake.n]);
    // Teardown also joins in-flight starts. An already posted callback
    // cannot call the guest after the Wasm memory has gone away.
    try std.testing.expect(start(request, "notify") > id);
    abortHelpers();
    try std.testing.expect(Fake.stopped_helpers);
    shutdown();
    Task.deliver(&tasks[0]);
    try expect(7, Fake.n);
    try expect(closed, start(request, "notify"));
}
