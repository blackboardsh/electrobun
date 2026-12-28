//! Runs behind the actual launcher. Exit 77 proves the replacement ran.
//! No host runtime, installed bundle, desktop session or developer shell needed.
const std = @import("std");
const relaunch = @import("relaunch");
const automation = @import("automation.zig");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "exit-only")) return relaunch.exit_code;
    if (args.len == 2 and std.mem.eql(u8, args[1], "first")) {
        const ticket = init.environ_map.get(relaunch.key) orelse return error.MissingTicket;
        try relaunch.publish(a, init.io, ticket,
            \\["--uninstall","--automation","","--","a b","終","quote\\\"","C:\\tail\\","same","same"]
        );
        return relaunch.exit_code;
    }
    const expected = [_][]const u8{ "--uninstall", "--automation", "", "--", "a b", "終", "quote\\\"", "C:\\tail\\", "same", "same" };
    if (args.len != expected.len + 1) return error.WrongArgumentCount;
    for (args[1..], expected) |arg, value| {
        if (!std.mem.eql(u8, arg, value)) return error.WrongArgument;
    }
    if (init.environ_map.contains(automation.environment_variable)) return error.UnexpectedAutomation;
    return 77;
}
