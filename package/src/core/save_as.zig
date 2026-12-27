//! Bounded pull-based results. The window registry mutex protects all state
//! so removing an owner and invalidating its token form one transaction.
const std = @import("std");
const Status = @import("api.zig").Status;

pub const Wake = *const fn (u64) callconv(.c) void;
pub const Done = *const fn (u64, u32, ?[*:0]const u8) callconv(.c) void;
pub const Cancel = *const fn (u64) callconv(.c) void;
pub const Start = *const fn (?*anyopaque, u32, [*:0]const u8, [*:0]const u8, [*:0]const u8, u64, Done) callconv(.c) u32;
pub const limit = 32;
const max_path = 128 * 1024;

fn bounded(text: [*:0]const u8, max: usize) ?[]const u8 {
    var len: usize = 0;
    while (len <= max) : (len += 1) {
        if (text[len] == 0) return text[0..len];
    }
    return null;
}

fn validPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path)) return false;
    if (@import("builtin").os.tag == .windows) {
        // A lone leading slash is relative to the current drive.
        if (path.len < 3) return false;
        if (path[1] == ':') return std.ascii.isAlphabetic(path[0]);
        return path[1] == '/' or path[1] == '\\';
    }
    return true;
}

pub fn valid(folder: [*:0]const u8, filename: [*:0]const u8, extensions: [*:0]const u8) bool {
    const dir = bounded(folder, max_path) orelse return false;
    if (dir.len != 0 and !validPath(dir)) return false;
    const name = bounded(filename, 255) orelse return false;
    if (!std.unicode.utf8ValidateSlice(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| if (ch == '/' or ch == '\\' or ch == ':' or std.ascii.isControl(ch)) return false;
    const csv = bounded(extensions, 32 * 64 - 1) orelse return false;
    if (csv.len == 0) return true;
    var parts = std.mem.splitScalar(u8, csv, ',');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 32 or part.len > 63) return false;
        var components = std.mem.splitScalar(u8, part, '.');
        while (components.next()) |component| {
            if (component.len == 0) return false;
            for (component) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '_') return false;
        }
    }
    return true;
}

pub const Dismiss = struct {
    token: u64,
    cancel: Cancel,

    pub fn run(self: Dismiss) void {
        self.cancel(self.token);
    }
};

pub const Entry = struct {
    token: u64,
    owner: u32,
    cancel: Cancel,
    wake: ?Wake,
    published: bool = false,
    status: Status = .would_block,
    path: []const u8 = &.{},

    pub fn complete(self: *Entry, code: u32, path: ?[*:0]const u8) ?Wake {
        if (self.status != .would_block) return null;
        self.status = switch (code) {
            0 => if (self.copyPath(path)) .ok else .failed,
            1 => .unavailable,
            2 => .denied,
            3 => .cancelled,
            6 => .invalid_handle,
            9 => .closed,
            else => .failed,
        };
        return if (self.published) self.wake else null;
    }

    fn copyPath(self: *Entry, path: ?[*:0]const u8) bool {
        const bytes = bounded(path orelse return false, max_path) orelse return false;
        if (!validPath(bytes)) return false;
        self.path = std.heap.c_allocator.dupe(u8, bytes) catch return false;
        return true;
    }

    pub fn read(self: Entry, dst: ?[*]u8, capacity: u32, length: *u32) Status {
        if (self.status != .ok) return self.status;
        length.* = @intCast(self.path.len);
        if (capacity < self.path.len) return .buffer_too_small;
        @memcpy(dst.?[0..self.path.len], self.path);
        return .ok;
    }

    pub fn dismiss(self: Entry) Dismiss {
        return .{ .token = self.token, .cancel = self.cancel };
    }
};

pub const Registry = struct {
    entries: [limit]?Entry = @splat(null),
    next: u64 = 0x5341000000000001,
    closed: bool = false,

    pub fn reserve(self: *Registry, owner: u32, cancel: Cancel, wake: ?Wake) ?u64 {
        var empty: ?*?Entry = null;
        for (&self.entries) |*slot| {
            if (slot.*) |entry| {
                if (entry.owner == owner) return null;
            } else empty = slot;
        }
        const slot = empty orelse return null;
        if (self.next == 0) return null;
        const token = self.next;
        self.next +%= 1;
        slot.* = .{ .token = token, .owner = owner, .cancel = cancel, .wake = wake };
        return token;
    }

    pub fn find(self: *Registry, token: u64) ?*Entry {
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| if (entry.token == token) return entry;
        }
        return null;
    }

    pub fn owned(self: *Registry, owner: u32, token: u64) ?*Entry {
        const entry = self.find(token) orelse return null;
        return if (entry.owner == owner and entry.published) entry else null;
    }

    pub fn remove(self: *Registry, owner: u32) ?Dismiss {
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            if (entry.owner != owner) continue;
            slot.* = null;
            std.heap.c_allocator.free(entry.path);
            // If still starting, the issuer will dismiss after native acceptance.
            return if (entry.published and entry.status == .would_block) entry.dismiss() else null;
        }
        return null;
    }
};

test "Save As validates suggested names and filter boundaries" {
    const expect = std.testing.expect;
    try expect(valid("", "résumé.txt", "txt,md,tar.gz,c++"));
    try expect(valid("", "", ""));
    for ([_][*:0]const u8{ ".", "..", "../a", "a/b", "a\\b", "c:a", "bad\n", "\xff", &@as([256:0]u8, @splat('a')) }) |name| try expect(!valid("", name, ""));
    for ([_][*:0]const u8{ ".", "*.png", ",txt", "a,", "tar..gz", &@as([64:0]u8, @splat('a')), "a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a,a" }) |ext| try expect(!valid("", "", ext));
    try expect(!valid("relative", "", ""));
}
