const std = @import("std");
const uninstall = @import("uninstall.zig");

pub const temporary_root_variable = "COTTONTAIL_TMP_DIR";

/// Cottontail otherwise creates `.cottontail-tmp` below cwd, which is inside
/// Contents/MacOS. Even an empty new directory invalidates the bundle's seal.
/// Match Utils.paths.userCache, including legacy roots attested by the launcher;
/// Cottontail appends its own `cottontail/{run,cache}` directories to this root.
pub fn configureMacosTemporaryRoot(
    allocator: std.mem.Allocator,
    environment: *std.process.Environ.Map,
    version: std.json.Value,
) !void {
    if (environment.get(temporary_root_variable)) |override| {
        // A relative override would still resolve inside the signed bundle.
        if (std.fs.path.isAbsolutePosix(override)) return;
    }
    if (version != .object) return;
    const identifier = version.object.get("identifier") orelse return;
    const channel = version.object.get("channel") orelse return;
    if (identifier != .string or channel != .string or
        !uninstall.isSafePathComponent(identifier.string) or
        !uninstall.isBuildChannel(channel.string)) return;

    const home = environment.get("HOME") orelse return error.MissingHomeDirectory;
    if (!std.fs.path.isAbsolutePosix(home)) return error.InvalidHomeDirectory;
    const root_name = if (environment.get(uninstall.install_root_name_environment_variable)) |name|
        if (uninstall.isSafeInstallRootName(name, .macos)) name else channel.string
    else
        channel.string;
    const cache = try std.fs.path.resolveAllocPosix(allocator, &.{ home, "Library", "Caches", identifier.string, root_name });
    defer allocator.free(cache);
    try environment.put(temporary_root_variable, cache);
}

test "macOS Cottontail uses each application's channel cache outside the bundle" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "dev", "canary", "stable" }) |channel| {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("HOME", "/Users/test");
        const json = try std.fmt.allocPrint(allocator, "{{\"identifier\":\"dev.example.fixture\",\"channel\":\"{s}\"}}", .{channel});
        defer allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
        const expected = try std.fmt.allocPrint(allocator, "/Users/test/Library/Caches/dev.example.fixture/{s}", .{channel});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, environment.get(temporary_root_variable).?);
    }
}

test "macOS Cottontail cache follows the attested legacy install root" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", "/Users/test");
    try environment.put(uninstall.install_root_name_environment_variable, "My App-canary");
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"identifier":"dev.example.fixture","channel":"canary"}
    , .{});
    defer parsed.deinit();
    try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
    try std.testing.expectEqualStrings("/Users/test/Library/Caches/dev.example.fixture/My App-canary", environment.get(temporary_root_variable).?);
}

test "macOS Cottontail respects absolute temp overrides but replaces empty and relative roots" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"identifier":"dev.example.fixture","channel":"stable"}
    , .{});
    defer parsed.deinit();
    for ([_][]const u8{ "/private/custom runtime", "", ".cottontail-tmp", "../runtime" }) |override| {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("HOME", "/Users/test");
        try environment.put(temporary_root_variable, override);
        try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
        try std.testing.expectEqualStrings(
            if (std.fs.path.isAbsolutePosix(override)) override else "/Users/test/Library/Caches/dev.example.fixture/stable",
            environment.get(temporary_root_variable).?,
        );
    }
}

test "macOS Cottontail rejects invalid cache identity and unsafe inherited root names" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        \\{"identifier":"../outside","channel":"stable"}
        ,
        \\{"identifier":"dev.example.fixture","channel":"../outside"}
        ,
        "null",
    }) |json| {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("HOME", "/Users/test");
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
        try std.testing.expect(environment.get(temporary_root_variable) == null);
    }
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", "/Users/test");
    try environment.put(uninstall.install_root_name_environment_variable, "../outside");
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"identifier":"dev.example.fixture","channel":"stable"}
    , .{});
    defer parsed.deinit();
    try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
    try std.testing.expectEqualStrings("/Users/test/Library/Caches/dev.example.fixture/stable", environment.get(temporary_root_variable).?);
}

test "macOS Cottontail cannot fall back inside the bundle when the home directory is missing" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"identifier":"dev.example.fixture","channel":"stable"}
    , .{});
    defer parsed.deinit();
    try std.testing.expectError(error.MissingHomeDirectory, configureMacosTemporaryRoot(allocator, &environment, parsed.value));
    try environment.put("HOME", "relative");
    try std.testing.expectError(error.InvalidHomeDirectory, configureMacosTemporaryRoot(allocator, &environment, parsed.value));
    try environment.put(temporary_root_variable, "/private/runtime");
    try configureMacosTemporaryRoot(allocator, &environment, parsed.value);
    try std.testing.expectEqualStrings("/private/runtime", environment.get(temporary_root_variable).?);
}
