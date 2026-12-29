const std = @import("std");

pub const MainProcess = enum { bun, cottontail, spark, hop, zig, rust, go, odin };

pub const Metadata = struct {
    process: MainProcess = .bun,
    paired: bool = false,
    bun_aot: bool = false,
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
    if (selected != .string) return result;
    result.process = std.meta.stringToEnum(MainProcess, selected.string) orelse return result;
    // The legacy fallback to Bun must never opt a bundle into a new argv layout.
    if (parsed.value.object.get("bunAotVersion")) |version| {
        result.bun_aot = result.process == .bun and version == .integer and version.integer == 1;
    }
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

test "only explicit Bun with a recognized integer marker launches standalone" {
    const t = std.testing;
    const app = metadata(t.allocator, "{\"mainProcess\":\"bun\",\"bunAotVersion\":1,\"sidecarOwnerVersion\":1}");
    try t.expect(app.bun_aot and app.process == .bun and app.paired);
    for ([_][]const u8{
        "{\"mainProcess\":\"bun\"}",
        "{\"bunAotVersion\":1}",
        "{\"mainProcess\":null,\"bunAotVersion\":1}",
        "{\"mainProcess\":\"unknown\",\"bunAotVersion\":1}",
        "{\"mainProcess\":\"bun\",\"bunAotVersion\":true}",
        "{\"mainProcess\":\"bun\",\"bunAotVersion\":\"1\"}",
        "{\"mainProcess\":\"bun\",\"bunAotVersion\":1.0}",
        "{\"mainProcess\":\"bun\",\"bunAotVersion\":2}",
    }) |content| try t.expect(!metadata(t.allocator, content).bun_aot);
    inline for (@typeInfo(MainProcess).@"enum".field_names) |name| {
        const parsed = metadata(t.allocator, "{\"mainProcess\":\"" ++ name ++ "\",\"bunAotVersion\":1}");
        try t.expectEqual(@field(MainProcess, name), parsed.process);
        try t.expectEqual(parsed.process == .bun, parsed.bun_aot);
    }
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
