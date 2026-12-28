const std = @import("std");
const reactive = @import("reactive");
const guest = @import("guest_string");
const a = std.heap.c_allocator;
const batches = 100_000;

// Give both production decoders identical lifetimes around defineValue.
const Owned = struct {
    heap: ?[]u8 = null,

    fn decode(self: *Owned, allocator: std.mem.Allocator, bytes: ?[]const u8, ptr: i32) ![]const u8 {
        self.heap = try guest.owned(allocator, bytes, ptr);
        return self.heap.?;
    }

    fn deinit(self: *Owned, allocator: std.mem.Allocator) void {
        if (self.heap) |str| allocator.free(str);
    }
};

var memory: [1024]u8 align(4) = undefined;
const names = [_][]const u8{ "seats", "first", "last", "admission", "session", "type", "isMotion", "isArt", "reminder", "notice", "2 guests", "3 guests", "Typography", "Reminder off" };

fn guestOffset(index: usize) i32 {
    return @intCast(index * 64 + 4);
}

fn update(comptime Temp: type, rt: *reactive.Runtime, sid: u32, iteration: usize) !void {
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
    for (0..1024) |i| try update(Temp, &rt, sid, i);
    const v = rt.global_version;
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..batches) |i| try update(Temp, &rt, sid, i);
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    if (rt.global_version - v != 2 * batches or rt.scopeValue(sid, "seats").number != 3 or
        !std.mem.eql(u8, rt.scopeValue(sid, "admission").string, "3 guests") or
        !std.mem.eql(u8, rt.scopeValue(sid, "session").string, "Typography")) return error.WrongUpdates;
    return elapsed;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSampleCount;
    const samples = try std.fmt.parseInt(usize, args[1], 10);
    for (names, 0..) |str, i| {
        const bytes = memory[i * 64 ..][0..64];
        const units = try std.unicode.utf8ToUtf16Le(@alignCast(std.mem.bytesAsSlice(u16, bytes[4..])), str);
        std.mem.writeInt(u32, bytes[0..4], @intCast(units * 2), .little);
    }
    for (0..samples) |i| {
        var base: i96 = 0;
        var next: i96 = 0;
        if (i % 2 == 0) {
            base = try run(Owned, init.io);
            next = try run(guest.Temporary, init.io);
        } else {
            next = try run(guest.Temporary, init.io);
            base = try run(Owned, init.io);
        }
        var buf: [128]u8 = undefined;
        const row = try std.fmt.bufPrint(&buf, "{d},{d},{d},{d}\n", .{ i, batches, base, next });
        try std.Io.File.stdout().writeStreamingAll(init.io, row);
    }
}
