const std = @import("std");
const reactive = @import("package/src/ui-core/src/reactive.zig");
const a = std.heap.c_allocator;
const Caller = struct { bytes: ?[]u8 };
const Original = struct {
    heap: ?[]u8 = null,
    fn decode(self: *Original, allocator: std.mem.Allocator, bytes: ?[]const u8, ptr: i32) ![]const u8 {
        _ = allocator;
        var c = Caller{ .bytes = @constCast(bytes.?) };
        self.heap = try string(&c, ptr);
        return self.heap.?;
    }
    fn deinit(self: *Original, allocator: std.mem.Allocator) void {
        if (self.heap) |s| allocator.free(s);
    }
};
const Candidate = @import("package/src/hop/native/guest_string.zig").Temporary;
var memory: [1024]u8 align(4) = undefined;
const names = [_][]const u8{ "seats", "first", "last", "admission", "session", "type", "isMotion", "isArt", "reminder", "notice", "2 guests", "3 guests", "Typography", "Reminder off" };
fn guestOffset(index: usize) i32 {
    return @intCast(index * 64 + 4);
}
fn render(comptime Temp: type, rt: *reactive.Runtime, sid: u32, iteration: usize) !void {
    for (0..10) |id| {
        var n: Temp = .{};
        defer n.deinit(a);
        const name = try n.decode(a, &memory, guestOffset(id));
        const index: usize = switch (id) {
            3 => 10 + (iteration & 1),
            4 => 12,
            9 => 13,
            else => 0,
        };
        if (index != 0) {
            var v: Temp = .{};
            defer v.deinit(a);
            const value = try v.decode(a, &memory, guestOffset(index));
            _ = try rt.defineValue(sid, name, .{ .string = value });
        } else {
            const value: f64 = switch (id) {
                0 => @floatFromInt(2 + (iteration & 1)),
                5 => 1,
                else => 0,
            };
            _ = try rt.defineValue(sid, name, .{ .number = value });
        }
    }
}
fn run(comptime Temp: type, io: std.Io) !i96 {
    var rt = reactive.Runtime.init(a);
    defer rt.deinit();
    const sid = try rt.scope(0);
    for (0..1024) |i| try render(Temp, &rt, sid, i);
    const v = rt.global_version;
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..100000) |i| try render(Temp, &rt, sid, i);
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    if (rt.global_version - v != 200000 or rt.scopeValue(sid, "seats").number != 3 or
        !std.mem.eql(u8, rt.scopeValue(sid, "admission").string, "3 guests") or
        !std.mem.eql(u8, rt.scopeValue(sid, "session").string, "Typography")) return error.WrongUpdates;
    return elapsed;
}
pub fn main(init: std.process.Init) !void {
    for (names, 0..) |str, i| {
        const bytes = memory[i * 64 ..][0..64];
        const units = try std.unicode.utf8ToUtf16Le(@alignCast(std.mem.bytesAsSlice(u16, bytes[4..])), str);
        std.mem.writeInt(u32, bytes[0..4], @intCast(units * 2), .little);
    }
    for (0..10) |i| {
        var base: i96 = 0;
        var next: i96 = 0;
        if (i % 2 == 0) {
            base = try run(Original, init.io);
            next = try run(Candidate, init.io);
        } else {
            next = try run(Candidate, init.io);
            base = try run(Original, init.io);
        }
        std.debug.print("pair,{d},{d},{d}\n", .{ i, base, next });
    }
}

fn string(c: *Caller, offset: i32) ![]u8 {
    const mem = c.bytes orelse return error.NoMemory;
    const p: usize = @as(u32, @bitCast(offset));
    if (p < 4 or p > mem.len or p % 2 != 0) return error.InvalidPointer;
    const len = std.mem.readInt(u32, mem[p - 4 ..][0..4], .little);
    if (len > mem.len - p or len % 2 != 0 or len > 8192) return error.InvalidString;
    const str = try std.unicode.utf16LeToUtf8Alloc(a, @alignCast(std.mem.bytesAsSlice(u16, mem[p..][0..len])));
    if (std.mem.indexOfScalar(u8, str, 0) != null) {
        a.free(str);
        return error.InvalidString;
    }
    return str;
}
