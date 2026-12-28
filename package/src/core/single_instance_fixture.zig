//! Standalone cross-process smoke test: zig run single_instance_fixture.zig -lc
const std = @import("std");
const Instance = @import("single_instance.zig").Instance;
const Identity = @import("single_instance.zig").Identity;
const Status = @import("api.zig").Status;
const cwd = "/Documents/Workspace 📘";
const link = "app://callback?id=🚀";
const payload_len = 256 * 1024 - cwd.len - link.len * 2;
var count: std.atomic.Value(usize) = .init(0);

fn receive(argv: []const []const u8, directory: []const u8) Status {
    if (!std.mem.eql(u8, directory, cwd) or argv.len != 4 or argv[1].len != 0 or
        !std.mem.eql(u8, argv[0], link) or !std.mem.eql(u8, argv[2], link) or
        argv[3].len != payload_len or !std.mem.allEqual(u8, argv[3], 'a')) return .failed;
    _ = count.fetchAdd(1, .monotonic);
    return .ok;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var uuid: [16]u8 = undefined;
    try io.randomSecure(&uuid);
    const name = std.fmt.bytesToHex(uuid, .lower);
    const secondary = args.len > 1;
    const identity: Identity = .{ .identifier = if (secondary) args[1] else &name, .channel = "test", .profile = "fixture" };
    var instance: Instance = undefined;
    if (secondary) {
        const bytes = try a.alloc(u8, payload_len);
        @memset(bytes, 'a');
        if (try instance.elect(init.gpa, io, identity, &.{ link, "", link, bytes }, cwd, receive)) |result| {
            if (result != .ok) return error.DeliveryFailed;
            return;
        }
        instance.stop();
        return error.UnexpectedElection;
    }
    if (try instance.elect(init.gpa, io, identity, &.{}, "", receive) != null) return error.ElectionFailed;
    defer instance.stop();
    const exe = try std.process.executablePathAlloc(io, a);
    for (0..2) |_| {
        const result = try std.process.run(a, io, .{
            .argv = &.{ exe, &name },
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(12) } },
        });
        if (!result.term.success()) {
            std.debug.print("Secondary failed: {s}\n", .{result.stderr});
            return error.LaunchFailed;
        }
    }
    if (count.load(.monotonic) != 2) return error.WrongLaunchCount;
}
