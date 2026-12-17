// Core.load owns configuration, saved consent and session lifetime. Guests
// cannot replace the app identity, storage path, or ingestion endpoint.
const std = @import("std");

pub fn handle(core: anytype, op: i32, name: []const u8, value: []const u8, bytes: []u8) !i32 {
    switch (op) {
        0, 7 => {
            const id = (try core.insightsGetInstallationId()) orelse return 0;
            defer core.allocator.free(id);
            if (op == 0) return 1;
            if (bytes.len < id.len) return 0;
            @memcpy(bytes[0..id.len], id);
            return @intCast(id.len);
        },
        1, 2 => core.insightsSetEnabled(op == 1),
        3 => return @intFromBool(try core.insightsTrackJson(name, value)),
        4 => try core.insightsIdentify(name),
        5 => core.insightsReset(),
        6 => core.insightsFlush(),
        else => return 0,
    }
    return 1;
}

test "Spark delegates consent and events to the core and bounds identity writes" {
    const Mock = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        enabled: bool = false,
        fn insightsGetInstallationId(self: *@This()) !?[]u8 {
            return try self.allocator.dupe(u8, "identifier");
        }
        fn insightsSetEnabled(self: *@This(), enabled: bool) void {
            self.enabled = enabled;
        }
        fn insightsTrackJson(self: *@This(), name: []const u8, value: []const u8) !bool {
            return self.enabled and std.mem.eql(u8, name, "event") and std.mem.eql(u8, value, "{}");
        }
        fn insightsIdentify(_: *@This(), _: []const u8) !void {}
        fn insightsReset(_: *@This()) void {}
        fn insightsFlush(_: *@This()) void {}
    };
    var mock = Mock{};
    var out: [10]u8 = undefined;
    const expect = std.testing.expect;
    try expect(try handle(&mock, 0, "", "", &out) == 1);
    try expect(try handle(&mock, 3, "event", "{}", &out) == 0);
    _ = try handle(&mock, 1, "", "", &out);
    try expect(try handle(&mock, 3, "event", "{}", &out) == 1);
    _ = try handle(&mock, 2, "", "", &out);
    try expect(!mock.enabled);
    try expect(try handle(&mock, 7, "", "", out[0..9]) == 0);
    try expect(try handle(&mock, 7, "", "", &out) == 10);
    try std.testing.expectEqualStrings("identifier", &out);
}
