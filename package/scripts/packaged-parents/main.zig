const std = @import("std");
const eb = @import("electrobun");

// The reader produces only a few bytes on each pipe. A general-purpose
// transfer would drain both streams concurrently while writing.
fn drain(child: eb.Sidecar, output: eb.Sidecar.Output, expected: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var used: usize = 0;
    while (true) {
        if (used == buffer.len) return error.ExcessOutput;
        const n = child.read(output, buffer[used..]) catch |err| switch (err) {
            error.Closed => break,
            error.WouldBlock => {
                child.ready(if (output == .stdout) .stdout else .stderr) catch |ready_err| {
                    if (ready_err != error.Closed) return ready_err;
                };
                continue;
            },
            else => return err,
        };
        used += n;
    }
    if (!std.mem.eql(u8, buffer[0..used], expected)) return error.WrongBytes;
}

fn exercise(core: *eb.Core) !void {
    if (core.startSidecar(.{ .name = "undeclared" })) |unexpected| {
        try unexpected.release();
        return error.UnexpectedLaunch;
    } else |err| {
        if (err != error.Denied) return err;
    }

    const allocator = std.heap.c_allocator;
    var options: eb.SidecarOptions = .{ .name = "reader", .args = &.{"text 🐇"} };
    defer options.env.deinit(allocator);
    try options.env.map.put(allocator, "READER_MODE", "ok");
    const reader = try core.startSidecar(options);
    errdefer reader.release() catch {};
    {
        const other = try core.startSidecar(.{ .name = "reader", .args = &.{"linger"} });
        errdefer other.release() catch {};
        if (other.id == reader.id) return error.SameHandle;
        if (other.wait(0)) |_| {
            return error.LingerExited;
        } else |err| {
            if (err != error.WouldBlock) return err;
        }
        try other.cancel();
        try other.release();
    }

    try reader.ready(.stdin);
    if (try reader.write("a\x00b") != 3) return error.ShortWrite;
    try reader.closeInput();
    try drain(reader, .stdout, "a\x00b");
    try drain(reader, .stderr, "text 🐇ok");
    const exit = try reader.wait(5000);
    if (exit != .exited or exit.exited != 17) return error.WrongExit;
    try reader.release();
}

const Result = anyerror!void;

fn worker(core: *eb.Core, result: *Result) void {
    result.* = exercise(core);
}

pub fn main() !void {
    var core = try eb.Core.load(std.heap.c_allocator);
    defer core.close();
    var result: Result = error.MissingResult;
    const thread = try std.Thread.spawn(.{}, worker, .{ &core, &result });
    thread.join();
    try result;
    std.debug.print("PASS packaged-parent zig\n", .{});
}
