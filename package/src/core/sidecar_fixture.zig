//! Tiny standalone program used by the sidecar process tests. No Electrobun SDK.
const std = @import("std");
const File = std.Io.File;

extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (init.environ_map.contains("ELECTROBUN_SIDECAR_FIXTURE")) return 33;
    if (@import("builtin").os.tag == .windows and args.len == 2 and std.mem.startsWith(u8, args[1], "exit=")) {
        ExitProcess(try std.fmt.parseInt(u32, args[1][5..], 0));
    }
    const io = init.io;
    if (args.len == 2 and std.mem.eql(u8, std.fs.path.basename(args[1]), "report-system-root.js")) {
        try File.stdout().writeStreamingAll(io, init.environ_map.get("SystemRoot") orelse "<absent>");
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "nested")) {
        // Descendant inherits stderr. EOF is possible only after both exit.
        _ = try std.process.spawn(io, .{ .argv = &.{ args[0], "linger" }, .create_no_window = true });
        try File.stderr().writeStreamingAll(io, "spawned");
        return 19;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "linger")) {
        try std.Io.sleep(io, .fromSeconds(12), .awake);
        return 36;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "flood")) {
        const block: [8192]u8 = @splat('x');
        for (0..4096) |_| try File.stderr().writeStreamingAll(io, &block);
        return 34;
    }
    if (args.len != 2) return 35;
    try File.stderr().writeStreamingAll(io, args[1]);
    try File.stderr().writeStreamingAll(io, init.environ_map.get("READER_MODE") orelse "");
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = File.stdin().readStreaming(io, &.{&buffer}) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        if (n == 0) break;
        try File.stdout().writeStreamingAll(io, buffer[0..n]);
    }
    return 17;
}
