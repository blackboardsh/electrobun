const std = @import("std");
const automation = @import("automation.zig");

/// Prefix the application's arguments with its native executable or runtime
/// and script. Uninstall requests have already been handled by the caller.
/// Only Linux's exact automation flag before `--` belongs to the launcher.
/// Preserve the separator itself for the application's own option parser.
/// Strings are borrowed from the input; the caller owns the returned slice.
pub fn childArgv(
    allocator: std.mem.Allocator,
    command: []const []const u8,
    launcher_args: []const []const u8,
    linux_automation: bool,
) ![][]const u8 {
    if (command.len == 0) return error.InvalidArguments;
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(allocator);
    try result.appendSlice(allocator, command);
    var launcher_options = true;
    if (launcher_args.len > 1) {
        for (launcher_args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--")) launcher_options = false;
            if (linux_automation and launcher_options and std.mem.eql(u8, arg, automation.launcher_flag)) continue;
            try result.append(allocator, arg);
        }
    }
    return result.toOwnedSlice(allocator);
}

test "native app arguments retain order and exact values" {
    const args = try childArgv(std.testing.allocator, &.{"/app/bin/main"}, &.{
        "launcher", "--headless",        "--settings-file",
        "a path/é.json",
        "",         "quote\"and\\slash", "--",
        "tail",
    }, false);
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualDeep(&[_][]const u8{
        "/app/bin/main", "--headless",        "--settings-file",
        "a path/é.json",
        "",              "quote\"and\\slash", "--",
        "tail",
    }, args);
}

test "Linux script arguments follow the script and consume only exact automation flags" {
    const args = try childArgv(std.testing.allocator, &.{ "/app/bin/bun", "/app/Resources/main.js" }, &.{
        "launcher", "--automation", "--headless", "--automation=true", "--automation", "--uninstall-option",
    }, true);
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualDeep(&[_][]const u8{
        "/app/bin/bun", "/app/Resources/main.js", "--headless", "--automation=true", "--uninstall-option",
    }, args);
}

test "launch without app arguments preserves the runtime command" {
    const args = try childArgv(std.testing.allocator, &.{"main"}, &.{"launcher"}, false);
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualDeep(&[_][]const u8{"main"}, args);
}

test "application argv preserves exact values for native and script processes" {
    const input = [_][]const u8{ "launcher", "", "two words", "日本語-é", "quote\"value", "C:\\directory with spaces\\", "--help", "--version", "--quiet", "--delete-data", "--uninstall", "--bootstrap-install", "&|;%$()", "same", "same" };
    for ([_][]const []const u8{ &.{"main"}, &.{ "bun", "main.js" }, &.{ "cottontail", "main.js" } }) |prefix| {
        const args = try childArgv(std.testing.allocator, prefix, &input, false);
        defer std.testing.allocator.free(args);
        try std.testing.expectEqual(prefix.len + input.len - 1, args.len);
        for (prefix, args[0..prefix.len]) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        for (input[1..], args[prefix.len..]) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

test "only Linux automation flags before the separator are consumed" {
    const input: []const []const u8 = &.{ "launcher", "file", "--automation", "--automation=true", "--", "--automation", "--uninstall" };
    const linux_args = try childArgv(std.testing.allocator, &.{"main"}, input, true);
    defer std.testing.allocator.free(linux_args);
    const expected = [_][]const u8{ "main", "file", "--automation=true", "--", "--automation", "--uninstall" };
    try std.testing.expectEqual(expected.len, linux_args.len);
    for (expected, linux_args) |a, b| try std.testing.expectEqualStrings(a, b);
    const other_args = try childArgv(std.testing.allocator, &.{"main"}, input, false);
    defer std.testing.allocator.free(other_args);
    try std.testing.expectEqual(input.len, other_args.len);
    for (input[1..], other_args[1..]) |a, b| try std.testing.expectEqualStrings(a, b);
}

test "application argv requires a command and accepts missing launcher args" {
    try std.testing.expectError(error.InvalidArguments, childArgv(std.testing.allocator, &.{}, &.{"launcher"}, false));
    const args = try childArgv(std.testing.allocator, &.{"main"}, &.{}, false);
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualDeep(&[_][]const u8{"main"}, args);
}
