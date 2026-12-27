//! Native, top-document lifecycle only. Never feed page events into this
//! stream. The caller holds the webview registry mutex for all operations,
//! including removing the view and queuing its last event.
const std = @import("std");
const Status = @import("api.zig").Status;
const A = std.mem.Allocator;
pub const Wake = *const fn (u32) callconv(.c) void;
pub const Native = *const fn (u32, u32, ?[*:0]const u8, i32, ?[*:0]const u8) callconv(.c) void;
pub const Setter = *const fn (?Native) callconv(.c) void;
pub const Phase = enum(u32) {
    started = 1,
    redirected = 2,
    committed = 3,
    finished = 4,
    failed = 5,
    blocked = 6,
    @"renderer-gone" = 7,
    cancelled = 8,
    destroyed = 9,
};

const Track = struct {
    sequence: u64 = 0,
    serial: u64 = 0,
    navigation: u64 = 0,
    epoch: u64 = 0,
    state: enum { idle, provisional, committed, gone } = .idle,

    fn active(self: Track) bool {
        return self.state == .provisional or self.state == .committed;
    }
};

const Entry = struct {
    id: u32,
    data: []u8,
    notify: bool = true,
};

const max_total = 256;
const max_per_view = 32;
pub const max_json = 32768;

// Never send truncated, potentially misleading URLs. Even in the worst
// JSON escaping case (6 bytes per input byte), the envelope fits max_json.
fn text(value: ?[*:0]const u8, max: usize) []const u8 {
    const p = value orelse return "";
    var len: usize = 0;
    while (len <= max and p[len] != 0) : (len += 1) {}
    if (len > max or !std.unicode.utf8ValidateSlice(p[0..len])) return "";
    return p[0..len];
}

pub const Stream = struct {
    allocator: A,
    tracks: std.AutoHashMapUnmanaged(u32, Track) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    pub fn clear(self: *Stream) void {
        for (self.entries.items) |entry| self.allocator.free(entry.data);
        self.entries.clearAndFree(self.allocator);
        self.tracks.clearAndFree(self.allocator);
    }

    fn drop(self: *Stream, index: usize) void {
        self.allocator.free(self.entries.orderedRemove(index).data);
    }

    pub fn discard(self: *Stream, id: u32) void {
        _ = self.tracks.remove(id);
        var n = self.entries.items.len;
        while (n > 0) {
            n -= 1;
            if (self.entries.items[n].id == id) self.drop(n);
        }
    }

    fn append(self: *Stream, id: u32, track: *Track, navigation: u64, phase: Phase, url: []const u8, code: i32, reason: []const u8) void {
        track.sequence += 1;
        const json = std.json.Stringify.valueAlloc(self.allocator, .{
            .webviewId = id,
            .sequence = track.sequence,
            .navigationId = navigation,
            .documentEpoch = track.epoch,
            .phase = @tagName(phase),
            .url = url,
            .code = code,
            .reason = reason,
        }, .{}) catch return;
        std.debug.assert(json.len <= max_json);
        var first: ?usize = null;
        var count: usize = 0;
        for (self.entries.items, 0..) |entry, i| {
            if (entry.id != id) continue;
            if (first == null) first = i;
            count += 1;
        }
        if (count == max_per_view) self.drop(first.?) else if (self.entries.items.len == max_total) self.drop(0);
        self.entries.append(self.allocator, .{ .id = id, .data = json }) catch self.allocator.free(json);
    }

    pub fn record(self: *Stream, id: u32, phase: Phase, raw_url: ?[*:0]const u8, code: i32, raw_reason: ?[*:0]const u8) void {
        const slot = self.tracks.getOrPut(self.allocator, id) catch return;
        const t = slot.value_ptr;
        if (!slot.found_existing) t.* = .{};
        if (t.state == .gone and phase != .destroyed) return;
        const url = text(raw_url, 4096);
        const reason = text(raw_reason, 256);
        switch (phase) {
            .started, .@"renderer-gone", .destroyed => {
                if (t.active()) self.append(id, t, t.navigation, .cancelled, "", 0, if (phase == .started) "superseded" else @tagName(phase));
                if (phase == .started) {
                    t.serial += 1;
                    t.navigation = t.serial;
                    t.state = .provisional;
                } else t.state = .gone;
            },
            .blocked => {
                // A denied navigation never replaces an in-flight load.
                t.serial += 1;
                self.append(id, t, t.serial, phase, url, code, reason);
                return;
            },
            .redirected => if (t.state != .provisional) return,
            .committed => {
                if (t.state != .provisional) return;
                t.state = .committed;
                t.epoch += 1;
            },
            .finished, .failed, .cancelled => {
                if (!t.active() or (phase == .finished and t.state != .committed)) return;
                t.state = .idle;
            },
        }
        self.append(id, t, if (t.state == .gone) 0 else t.navigation, phase, url, code, reason);
        if (phase == .destroyed) _ = self.tracks.remove(id);
    }

    pub fn nextWake(self: *Stream) ?u32 {
        for (self.entries.items) |*entry| {
            if (entry.notify) {
                entry.notify = false;
                return entry.id;
            }
        }
        return null;
    }

    pub fn read(self: *Stream, id: u32, live: bool, dst: ?[*]u8, capacity: u32, length: *u32) Status {
        length.* = 0;
        for (self.entries.items, 0..) |entry, i| {
            if (entry.id != id) continue;
            length.* = @intCast(entry.data.len);
            if (dst == null or capacity < entry.data.len) return .buffer_too_small;
            @memcpy(dst.?[0..entry.data.len], entry.data);
            self.drop(i);
            return .ok;
        }
        return if (live) .would_block else .invalid_handle;
    }
};

const Event = struct {
    webviewId: u32,
    sequence: u64,
    navigationId: u64,
    documentEpoch: u64,
    phase: Phase,
    url: []const u8,
    code: i32,
    reason: []const u8,
};

fn expectEvent(stream: *Stream, id: u32, seq: u64, nav: u64, epoch: u64, phase: Phase) !void {
    var length: u32 = undefined;
    var buf: [max_json]u8 = undefined;
    const t = std.testing;
    try t.expectEqual(Status.buffer_too_small, stream.read(id, true, null, 0, &length));
    try t.expectEqual(Status.buffer_too_small, stream.read(id, true, &buf, length - 1, &length));
    try t.expectEqual(Status.ok, stream.read(id, true, &buf, length, &length));
    const parsed = try std.json.parseFromSlice(Event, t.allocator, buf[0..length], .{});
    defer parsed.deinit();
    const ev = parsed.value;
    try t.expectEqual(id, ev.webviewId);
    try t.expectEqual(seq, ev.sequence);
    try t.expectEqual(nav, ev.navigationId);
    try t.expectEqual(epoch, ev.documentEpoch);
    try t.expectEqual(phase, ev.phase);
}

test "WebView lifecycle isolates denied decisions from active load and increments epoch only on commit" {
    var s: Stream = .{ .allocator = std.testing.allocator };
    defer s.clear();
    var raw = "https://example.org/test".*;
    s.record(7, .started, &raw, 0, null);
    raw[0] = '!';
    try std.testing.expect(std.mem.indexOf(u8, s.entries.items[0].data, "https://example.org/test") != null);
    s.record(7, .redirected, null, 0, null);
    s.record(8, .started, null, 0, null);
    s.record(7, .blocked, null, 0, "policy");
    s.record(7, .committed, null, 0, null);
    s.record(7, .committed, null, 0, null);
    s.record(7, .finished, null, 200, null);
    s.record(7, .failed, null, -3, "network");
    s.record(7, .started, null, 0, null);
    s.record(7, .committed, null, 0, null);
    try expectEvent(&s, 8, 1, 1, 0, .started);
    try expectEvent(&s, 7, 1, 1, 0, .started);
    try expectEvent(&s, 7, 2, 1, 0, .redirected);
    try expectEvent(&s, 7, 3, 2, 0, .blocked);
    try expectEvent(&s, 7, 4, 1, 1, .committed);
    try expectEvent(&s, 7, 5, 1, 1, .finished);
    try expectEvent(&s, 7, 6, 3, 1, .started);
    try expectEvent(&s, 7, 7, 3, 2, .committed);
}

test "WebView lifecycle supersession, failure and renderer loss each end one load" {
    var s: Stream = .{ .allocator = std.testing.allocator };
    defer s.clear();
    for ([_]Phase{ .started, .started, .failed, .finished, .started, .@"renderer-gone", .started, .@"renderer-gone", .destroyed }) |phase|
        s.record(1, phase, null, 0, null);
    try expectEvent(&s, 1, 1, 1, 0, .started);
    try expectEvent(&s, 1, 2, 1, 0, .cancelled);
    try expectEvent(&s, 1, 3, 2, 0, .started);
    try expectEvent(&s, 1, 4, 2, 0, .failed);
    try expectEvent(&s, 1, 5, 3, 0, .started);
    try expectEvent(&s, 1, 6, 3, 0, .cancelled);
    try expectEvent(&s, 1, 7, 0, 0, .@"renderer-gone");
    try expectEvent(&s, 1, 8, 0, 0, .destroyed);
    try std.testing.expectEqual(0, s.tracks.count());
    var len: u32 = 1;
    try std.testing.expectEqual(Status.invalid_handle, s.read(1, false, null, 0, &len));
    try std.testing.expectEqual(0, len);
}

test "WebView lifecycle bounds queued history and omits invalid or oversized native text" {
    var s: Stream = .{ .allocator = std.testing.allocator };
    defer s.clear();
    const huge: [4097:0]u8 = @splat('Z');
    for (0..max_per_view + 2) |_| s.record(1, .blocked, &huge, 0, "\xff");
    try std.testing.expectEqual(max_per_view, s.entries.items.len);
    try expectEvent(&s, 1, 3, 3, 0, .blocked);
    s.discard(1);
    try std.testing.expectEqual(0, s.entries.items.len);
    for (1..max_total + 4) |id| s.record(@intCast(id), .destroyed, null, 0, null);
    try std.testing.expectEqual(max_total, s.entries.items.len);
    try std.testing.expectEqual(@as(?u32, 4), s.nextWake());
    try std.testing.expectEqual(0, s.tracks.count());
}
