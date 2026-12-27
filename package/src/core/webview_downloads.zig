//! Optional host-only download stream. All mutations are protected by
//! webview_registry_mutex; native control and SDK wakes run outside it.
const std = @import("std");
const paths = @import("file_paths.zig");
const Status = @import("api.zig").Status;
const C = ?[*:0]const u8;
pub const Wake = @import("webview_lifecycle.zig").Wake;
pub const Observer = *const fn (u32, u32, u32, u32, i64, i64, C, C, C, C) callconv(.c) Status;
pub const Install = *const fn (u32, Observer) callconv(.c) Status;
pub const Control = *const fn (u32, u32, u32, C) callconv(.c) Status;
const Phase = enum(u32) { requested, started, progress, completed, cancelled, failed, paused };
const limit = 16;
const max_path = 16 * 1024;

fn text(value: C, max: usize) ?[]const u8 {
    const s = paths.bounded(value orelse return "", max) orelse return null;
    return if (std.unicode.utf8ValidateSlice(s)) s else null;
}

fn validDestination(value: C) bool {
    const dest = text(value, max_path) orelse return false;
    return paths.validPath(dest);
}

const Event = struct {
    seq: u64 = 0,
    data: []const u8 = "",
    pinned: bool = false,
};

const Slot = struct {
    id: u32 = 0,
    accepted: bool = false,
    started: bool = false,
    cancelling: bool = false,
    busy: bool = false,
    caps: u32 = 0,
    // Reserve request, start and terminal independently. While a size
    // probe pins one progress sample the other can still be overwritten.
    events: [5]Event = @splat(.{}),
    fn terminal(self: *const Slot) bool {
        return self.events[4].seq != 0;
    }

    fn index(self: *const Slot, phase: Phase) usize {
        return switch (phase) {
            .requested => 0,
            .started => 1,
            .progress, .paused => if (self.events[2].pinned or (self.events[3].seq != 0 and !self.events[3].pinned)) 3 else 2,
            .completed, .cancelled, .failed => 4,
        };
    }
};

pub const Queue = struct {
    allocator: std.mem.Allocator,
    wake: Wake,
    control: Control,
    installed: bool = false,
    notify: bool = false,
    waking: ?std.Thread.Id = null,
    destroy_after_wake: bool = false,
    slots: [limit]Slot = @splat(.{}),
    last_id: u32 = 0,
    seq: u64 = 0,
    count: usize = 0,

    pub fn destroy(self: *Queue) void {
        for (&self.slots) |*slot| for (&slot.events) |*event| self.allocator.free(event.data);
        self.allocator.destroy(self);
    }

    fn find(self: *Queue, id: u32) ?*Slot {
        for (&self.slots) |*slot| if (slot.id == id) return slot;
        return null;
    }

    pub fn begin(self: *Queue, id: u32, action: u32, destination: C) Status {
        if (id == 0 or action < 1 or action > 4) return .invalid_argument;
        if (if (action == 1) !validDestination(destination) else destination != null) return .invalid_argument;
        const slot = self.find(id) orelse return .invalid_handle;
        if (slot.terminal() or slot.cancelling) return .closed;
        if (slot.busy) return .would_block;
        switch (action) {
            1 => {
                if (slot.accepted) return .denied;
                slot.accepted = true;
            },
            2 => slot.cancelling = true,
            3 => if (slot.caps & 1 == 0) return .unavailable,
            4 => if (slot.caps & 2 == 0) return .unavailable,
            else => unreachable,
        }
        slot.busy = true;
        return .ok;
    }

    pub fn end(self: *Queue, id: u32, action: u32, status: Status) void {
        // Native control may have synchronously delivered a terminal
        // event and the SDK may already have consumed it.
        const slot = self.find(id) orelse return;
        slot.busy = false;
        if (status == .ok) return;
        if (action == 1 and !slot.started) slot.accepted = false;
        if (action == 2) slot.cancelling = false;
    }

    pub fn push(self: *Queue, view: u32, id: u32, raw: u32, caps: u32, received: i64, total: i64, url: C, name: C, destination: C, message: C) Status {
        const phase = std.enums.fromInt(Phase, raw) orelse return .invalid_argument;
        if (id == 0 or received < 0 or total < -1 or caps > 3) return .invalid_argument;
        const slot = if (phase == .requested) blk: {
            if (id <= self.last_id) return .denied;
            break :blk self.find(0) orelse return .would_block;
        } else self.find(id) orelse return .invalid_handle;
        if (slot.terminal()) return .closed;
        switch (phase) {
            .requested => if (destination != null and destination.?[0] != 0) return .invalid_argument,
            .started => if (!slot.accepted or slot.started or !validDestination(destination)) return .denied,
            .progress, .paused => if (!slot.started) return .denied,
            .completed => if (!slot.started or !validDestination(destination)) return .denied,
            .failed, .cancelled => {},
        }
        const active = phase == .started or phase == .progress or phase == .paused;
        const effective = if (active) caps else 0;
        const json = std.json.Stringify.valueAlloc(self.allocator, .{
            .webviewId = view,
            .downloadId = id,
            .phase = @tagName(phase),
            .canPause = effective & 1 != 0,
            .canResume = effective & 2 != 0,
            .receivedBytes = received,
            .totalBytes = total,
            .url = text(url, 16384) orelse if (phase == .requested) return .invalid_argument else "",
            .filename = text(name, 2048) orelse if (phase == .requested) return .invalid_argument else "",
            .destinationPath = text(destination, max_path) orelse "",
            .errorMessage = text(message, 4096) orelse "",
        }, .{}) catch return .failed;
        std.debug.assert(json.len <= 256 * 1024);
        if (phase == .requested) {
            self.last_id = id;
            slot.id = id;
        }
        if (phase == .started) slot.started = true;
        slot.caps = effective;
        const event = &slot.events[slot.index(phase)];
        if (event.seq == 0) {
            if (self.count == 0) self.notify = true;
            self.count += 1;
        } else self.allocator.free(event.data);
        self.seq += 1;
        event.* = .{ .data = json, .seq = self.seq };
        return .ok;
    }

    pub fn read(self: *Queue, dst: ?[*]u8, capacity: u32, length: *u32) Status {
        if (self.count == 0) return .would_block;
        var oldest: ?*Event = null;
        var owner: *Slot = undefined;
        for (&self.slots) |*slot| {
            if (slot.id == 0) continue;
            for (&slot.events) |*event| {
                if (event.seq == 0 or (oldest != null and oldest.?.seq < event.seq)) continue;
                oldest = event;
                owner = slot;
            }
        }
        const event = oldest.?;
        length.* = @intCast(event.data.len);
        if (capacity < length.*) {
            event.pinned = true;
            return .buffer_too_small;
        }
        @memcpy(dst.?[0..length.*], event.data);
        self.allocator.free(event.data);
        event.* = .{};
        if (event == &owner.events[4]) owner.* = .{};
        self.count -= 1;
        return .ok;
    }
};

const t = std.testing;
const path = if (@import("builtin").os.tag == .windows) "C:\\private\\report.txt" else "/private/report.txt";

fn newQueue() !*Queue {
    const Stub = struct {
        fn wake(_: u32) callconv(.c) void {}
        fn control(_: u32, _: u32, _: u32, _: C) callconv(.c) Status {
            return .ok;
        }
    };
    const q = try t.allocator.create(Queue);
    q.* = .{ .allocator = t.allocator, .wake = Stub.wake, .control = Stub.control };
    return q;
}

fn consume(q: *Queue, phase: []const u8, received: i64) !void {
    var buf: [1024]u8 = undefined;
    var n: u32 = 0;
    try t.expectEqual(Status.ok, q.read(&buf, buf.len, &n));
    const result = try std.json.parseFromSlice(std.json.Value, t.allocator, buf[0..n], .{});
    defer result.deinit();
    const obj = result.value.object;
    try t.expectEqualStrings(phase, obj.get("phase").?.string);
    try t.expectEqual(received, obj.get("receivedBytes").?.integer);
    if (std.mem.eql(u8, phase, "completed")) try t.expectEqualStrings(path, obj.get("destinationPath").?.string);
}

test "download preflight, retry, capabilities, progress pinning and terminal order" {
    const q = try newQueue();
    defer q.destroy();
    try t.expectEqual(Status.invalid_argument, q.push(7, 1, 0, 0, 0, -1, "\xff", null, null, null));
    try t.expectEqual(Status.ok, q.push(7, 1, 0, 0, 0, -1, "https://test", "report.txt", null, null));
    try t.expectEqual(Status.denied, q.push(7, 1, 1, 1, 0, -1, null, null, path, null));
    try t.expectEqual(Status.invalid_argument, q.begin(1, 1, "relative"));
    try t.expectEqual(Status.invalid_argument, q.begin(1, 2, path));
    try t.expectEqual(Status.ok, q.begin(1, 1, path));
    try t.expectEqual(Status.would_block, q.begin(1, 2, null));
    q.end(1, 1, .denied);
    try t.expectEqual(Status.ok, q.begin(1, 1, path));
    q.end(1, 1, .ok);
    try t.expectEqual(Status.denied, q.begin(1, 1, path));
    try t.expectEqual(Status.ok, q.push(7, 1, 1, 1, 0, -1, null, null, path, null));
    try t.expectEqual(Status.unavailable, q.begin(1, 4, null));
    try t.expectEqual(Status.ok, q.begin(1, 3, null));
    q.end(1, 3, .ok);
    try t.expectEqual(Status.ok, q.push(7, 1, 6, 2, 10, -1, null, null, null, null));
    try t.expectEqual(Status.ok, q.begin(1, 4, null));
    q.end(1, 4, .ok);
    try consume(q, "requested", 0);
    try consume(q, "started", 0);
    var n: u32 = 0;
    try t.expectEqual(Status.buffer_too_small, q.read(null, 0, &n));
    for (11..101) |i| try t.expectEqual(Status.ok, q.push(7, 1, 2, 1, @intCast(i), 100, null, null, path, null));
    try t.expectEqual(Status.denied, q.push(7, 1, 3, 0, 100, 100, null, null, null, null));
    try t.expectEqual(Status.ok, q.push(7, 1, 3, 0, 100, 100, null, null, path, null));
    try t.expectEqual(Status.closed, q.push(7, 1, 4, 0, 100, 100, null, null, null, null));
    try consume(q, "paused", 10);
    try consume(q, "progress", 100);
    try consume(q, "completed", 100);
    try t.expectEqual(Status.invalid_handle, q.begin(1, 2, null));
    try t.expectEqual(Status.denied, q.push(7, 1, 0, 0, 0, -1, null, null, null, null));
    try t.expectEqual(Status.would_block, q.read(null, 0, &n));
}

test "download queue reserves terminal space even for an unresponsive consumer" {
    const q = try newQueue();
    defer q.destroy();
    for (1..limit + 1) |i| try t.expectEqual(Status.ok, q.push(7, @intCast(i), 0, 0, 0, -1, null, null, null, null));
    try t.expectEqual(Status.would_block, q.push(7, limit + 1, 0, 0, 0, -1, null, null, null, null));
    for (1..limit + 1) |i| {
        try t.expectEqual(Status.ok, q.begin(@intCast(i), 2, null));
        q.end(@intCast(i), 2, .ok);
        try t.expectEqual(Status.closed, q.begin(@intCast(i), 1, path));
        try t.expectEqual(Status.ok, q.push(7, @intCast(i), 4, 0, 0, -1, null, null, null, null));
    }
    for (0..limit) |_| try consume(q, "requested", 0);
    try t.expectEqual(Status.would_block, q.push(7, limit + 1, 0, 0, 0, -1, null, null, null, null));
    try consume(q, "cancelled", 0);
    try t.expectEqual(Status.ok, q.push(7, limit + 1, 0, 0, 0, -1, null, null, null, null));
}
