const std = @import("std");

pub const MainProcess = enum { bun, cottontail, spark, hop, zig, rust, go, odin };

pub const Metadata = struct {
    process: MainProcess = .bun,
    paired: bool = false,
};

pub fn metadata(allocator: std.mem.Allocator, content: []const u8) Metadata {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    var result: Metadata = .{};
    if (parsed.value.object.get("sidecarOwnerVersion")) |version| {
        result.paired = version == .integer and version.integer == 1;
    }
    const selected = parsed.value.object.get("mainProcess") orelse return result;
    if (selected == .string) result.process = std.meta.stringToEnum(MainProcess, selected.string) orelse .bun;
    return result;
}

pub fn fromMetadata(allocator: std.mem.Allocator, content: []const u8) MainProcess {
    return metadata(allocator, content).process;
}

test "only explicitly paired app metadata enables a sidecar channel" {
    const t = std.testing;
    try t.expect(!metadata(t.allocator, "{}").paired);
    try t.expect(!metadata(t.allocator, "{\"sidecarOwnerVersion\":2}").paired);
    try t.expect(!metadata(t.allocator, "{\"sidecarOwnerVersion\":\"1\"}").paired);
    const app = metadata(t.allocator, "{\"mainProcess\":\"spark\",\"sidecarOwnerVersion\":1}");
    try t.expect(app.paired and app.process == .spark);
}

test "missing or invalid metadata defaults to Bun" {
    for ([_][]const u8{ "", "not json", "null", "[]", "{}", "{\"mainProcess\":null}", "{\"mainProcess\":\"unknown\"}" }) |content| {
        try std.testing.expectEqual(MainProcess.bun, fromMetadata(std.testing.allocator, content));
    }
}

test "explicit Cottontail and native backends retain their launch selection" {
    inline for (@typeInfo(MainProcess).@"enum".field_names) |name| {
        try std.testing.expectEqual(@field(MainProcess, name), fromMetadata(std.testing.allocator, "{\"mainProcess\":\"" ++ name ++ "\"}"));
    }
}
