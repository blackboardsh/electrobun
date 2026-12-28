//! Per-view native file transfers. Core holds the WGPU registry lock for all
//! state changes and releases it before native dispatch or runtime wakes.
const std = @import("std");
const paths = @import("file_paths.zig");
const Status = @import("api.zig").Status;
const allocator = std.heap.c_allocator;

pub const DropWake = *const fn (u32) callconv(.c) void;
pub const DragWake = @import("operation_wake.zig").Wake;
pub const Deliver = *const fn (u32, u64, f64, f64, u32, ?[*:0]const u8) callconv(.c) u32;
pub const Install = *const fn (?*anyopaque, u32, u64, ?Deliver) callconv(.c) u32;
pub const Done = *const fn (u64, u32, u32) callconv(.c) void;
pub const PathList = [*]const ?[*:0]const u8;
pub const Start = *const fn (?*anyopaque, u32, PathList, u32, u32, u64, Done) callconv(.c) u32;
pub const limit = 64;
pub const byte_limit = 1024 * 1024;

pub fn valid(files: PathList, count: u32) bool {
    if (count == 0 or count > limit) return false;
    var remaining: usize = byte_limit;
    for (files[0..count]) |file| {
        const path = paths.bounded(file orelse return false, @min(remaining, paths.max_path)) orelse return false;
        if (!paths.validPath(path)) return false;
        remaining -= path.len;
    }
    return true;
}

const Item = struct {
    path: []const u8,
    x: f64,
    y: f64,
    action: u32,
};

pub const Drop = struct {
    generation: u64,
    actions: u32,
    wake: ?DropWake,
    items: [limit]Item = undefined,
    head: usize = 0,
    count: usize = 0,
    bytes: usize = 0,

    pub fn destroy(self: *Drop) void {
        while (self.count != 0) self.pop();
        allocator.destroy(self);
    }

    fn pop(self: *Drop) void {
        const path = self.items[self.head].path;
        self.bytes -= path.len;
        allocator.free(path);
        self.head = (self.head + 1) % limit;
        self.count -= 1;
    }

    pub fn accept(self: *Drop, x: f64, y: f64, offered: u32, file: ?[*:0]const u8) u32 {
        if (!std.math.isFinite(x) or !std.math.isFinite(y) or self.count == limit or self.bytes == byte_limit) return 0;
        const action: u32 = switch (self.actions & offered) {
            1, 3 => 1,
            2 => 2,
            else => return 0,
        };
        const path = paths.bounded(file orelse return action, @min(paths.max_path, byte_limit - self.bytes)) orelse return 0;
        if (!paths.validPath(path)) return 0;
        self.items[(self.head + self.count) % limit] = .{
            .path = allocator.dupe(u8, path) catch return 0,
            .x = x,
            .y = y,
            .action = action,
        };
        self.bytes += path.len;
        self.count += 1;
        return action;
    }

    pub fn read(self: *Drop, dst: ?[*]u8, capacity: u32, length: *u32, x: *f64, y: *f64, action: *u32) Status {
        if (self.count == 0) return .would_block;
        const first = self.items[self.head];
        length.* = @intCast(first.path.len);
        if (capacity < first.path.len) return .buffer_too_small;
        @memcpy(dst.?[0..first.path.len], first.path);
        x.* = first.x;
        y.* = first.y;
        action.* = first.action;
        self.pop();
        return .ok;
    }
};

pub const Source = struct {
    token: u64,
    actions: u32,
    wake: ?DragWake,
    status: Status = .would_block,
    action: u32 = 0,
    published: bool = false,

    pub fn finish(self: *Source, code: u32, action: u32) ?DragWake {
        if (self.status != .would_block) return null;
        self.status = switch (code) {
            0 => if ((action == 1 or action == 2) and action & self.actions != 0) .ok else .failed,
            1 => .unavailable,
            2 => .denied,
            3 => .cancelled,
            6 => .invalid_handle,
            9 => .closed,
            else => .failed,
        };
        if (self.status == .ok) self.action = action;
        return if (self.published) self.wake else null;
    }
};

pub const View = struct {
    target: ?*Drop = null,
    installing: u64 = 0,
    source: ?Source = null,

    pub fn destroy(self: *View) void {
        if (self.target) |target| target.destroy();
        allocator.destroy(self);
    }

    pub fn find(self: *View, token: u64) ?*Source {
        const source = if (self.source) |*s| s else return null;
        return if (source.token == token) source else null;
    }
};
