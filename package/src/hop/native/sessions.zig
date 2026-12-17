// The native wrapper may pump the desktop event loop while completing cookie
// calls. Serialize requests and never enter it from a Wasm import or UI lock.
const std = @import("std");
const eb = @import("electrobun");
const loop = @import("loop.zig");
const alloc = std.heap.c_allocator;

pub fn Sessions(comptime Caller: type, comptime Host: type) type {
    return struct {
        const Request = struct {
            id: i32,
            op: i32,
            partition: []u8,
            data: []u8,
            extra: []u8,
            handler: []u8,
            fn dispose(self: Request) void {
                alloc.free(self.partition);
                alloc.free(self.data);
                alloc.free(self.extra);
                alloc.free(self.handler);
            }

            fn perform(self: Request) !?[*:0]const u8 {
                const core = Host.backend;
                switch (self.op) {
                    1 => {
                        const p = try alloc.dupeSentinel(u8, self.partition, 0);
                        defer alloc.free(p);
                        const filter = try alloc.dupeSentinel(u8, self.data, 0);
                        defer alloc.free(filter);
                        return core.symbols.session_get_cookies(p.ptr, filter.ptr) orelse error.ReadFailed;
                    },
                    2 => if (!try core.sessionSetCookie(self.partition, self.data)) return error.WriteFailed,
                    3 => if (!try core.sessionRemoveCookie(self.partition, self.data, self.extra)) return error.RemoveFailed,
                    4 => try core.sessionClearCookies(self.partition),
                    5 => try core.sessionClearStorageData(self.partition, self.data),
                    else => return error.UnsupportedOperation,
                }
                return null;
            }
        };
        var queue: [32]Request = undefined;
        var size: usize = 0;
        var serial: i32 = 0;
        var active: i32 = 0;
        var response: []const u8 = "";

        pub fn request(c: *Caller, op: i32, pp: i32, pd: i32, pe: i32, ph: i32) i32 {
            if (op == 0) return 1;
            if (op < 1 or op > 5 or size == queue.len) return 0;
            const partition = Host.read(c, pp) catch return 0;
            var owned = true;
            defer if (owned) alloc.free(partition);
            const data = Host.read(c, pd) catch return 0;
            defer if (owned) alloc.free(data);
            const extra = Host.read(c, pe) catch return 0;
            defer if (owned) alloc.free(extra);
            const handler = Host.read(c, ph) catch return 0;
            defer if (owned) alloc.free(handler);
            if (handler.len == 0 or handler.len > 256 or !valid(op, partition, data, extra)) return 0;
            serial = if (serial == std.math.maxInt(i32)) 1 else serial + 1;
            queue[size] = .{ .id = serial, .op = op, .partition = partition, .data = data, .extra = extra, .handler = handler };
            owned = false;
            size += 1;
            if (size == 1) schedule();
            return serial;
        }

        extern fn sparkScheduleSession(callback: *const fn (?*anyopaque) callconv(.c) void) void;
        fn schedule() void {
            if (@import("builtin").os.tag == .macos) {
                sparkScheduleSession(process);
            } else loop.post(0, null, process);
        }

        fn process(_: ?*anyopaque) callconv(.c) void {
            const job = queue[0];
            defer {
                job.dispose();
                size -= 1;
                if (size != 0) {
                    std.mem.copyForwards(Request, queue[0..size], queue[1..][0..size]);
                    schedule();
                }
            }
            const result = job.perform() catch {
                Host.dispatch(job.handler, job.id);
                return;
            };
            // All three native sessionGetCookies implementations return strdup.
            defer if (result) |p| std.c.free(@ptrCast(@constCast(p)));
            response = if (result) |p| std.mem.span(p) else "";
            if (response.len <= 1 << 20) active = job.id;
            Host.dispatch(job.handler, job.id);
            active = 0;
            response = "";
        }

        pub fn read(c: *Caller, id: i32, ptr: i32, capacity: i32) i32 {
            if (active == 0 or active != id) return -1;
            if (capacity != 0) {
                const out = Host.output(c, ptr, capacity) orelse return -1;
                if (out.len != response.len) return -1;
                @memcpy(out, response);
            }
            return @intCast(response.len);
        }
    };
}

fn valid(op: i32, partition: []const u8, data: []const u8, extra: []const u8) bool {
    const name = if (std.mem.startsWith(u8, partition, "persist:")) partition[8..] else partition;
    if (name.len == 0 or name.len > 128 or name[0] == '.') return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    if (op == 4) return true;
    if (op == 3) return extra.len != 0 and (std.mem.startsWith(u8, data, "https://") or std.mem.startsWith(u8, data, "http://"));
    const doc = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return false;
    defer doc.deinit();
    if (op == 5) {
        if (doc.value != .array or doc.value.array.items.len == 0) return false;
        for (doc.value.array.items) |item| {
            if (item != .string or std.meta.stringToEnum(eb.StorageType, item.string) == null) return false;
        }
        return true;
    }
    if (doc.value != .object) return false;
    var fields = doc.value.object.iterator();
    while (fields.next()) |entry| {
        const key = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "secure") or std.mem.eql(u8, key, "httpOnly") or std.mem.eql(u8, key, "session")) {
            if (v != .bool) return false;
        } else if (std.mem.eql(u8, key, "expirationDate")) {
            if (v != .integer and v != .float) return false;
        } else if (v != .string) return false;
    }
    if (op == 2) return doc.value.object.contains("name") and doc.value.object.contains("value") and (doc.value.object.contains("domain") or doc.value.object.contains("url"));
    return true;
}

test "reject invalid cookie and storage arguments before crossing the ABI" {
    try std.testing.expect(valid(1, "persist:default", "{}", ""));
    try std.testing.expect(!valid(1, "../outside", "{}", ""));
    try std.testing.expect(!valid(2, "scratch", "[]", ""));
    try std.testing.expect(!valid(5, "scratch", "[]", ""));
    try std.testing.expect(!valid(5, "scratch", "[\"unknown\"]", ""));
    try std.testing.expect(valid(5, "scratch", "[\"cookies\"]", ""));
}
