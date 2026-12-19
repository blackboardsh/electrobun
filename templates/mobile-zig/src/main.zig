const std = @import("std");

var count: u8 = 0;
const values = init: {
    @setEvalBranchQuota(500_000);
    var strings: [256][*:0]const u8 = undefined;
    for (&strings, 0..) |*entry, i| entry.* = std.fmt.comptimePrint("{d}", .{i});
    break :init strings;
};

export fn electrobun_mobile_dispatch(message: [*:0]const u8) callconv(.c) [*:0]const u8 {
    const action = std.mem.span(message);
    if (std.mem.eql(u8, action, "bump")) count +|= 1;
    if (std.mem.eql(u8, action, "reset")) count = 0;
    if (std.mem.eql(u8, action, "language")) return "Zig";
    if (std.mem.eql(u8, action, "🐇")) return "⚡";
    return values[count];
}
