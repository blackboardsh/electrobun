const std = @import("std");

// Native SDK tags normally send an array. Accept the serialized representation
// used by JavaScript SDK callers too, but never turn invalid policy into allow-all.
pub fn serialize(gpa: std.mem.Allocator, input: ?std.json.Value) !?[]u8 {
    const value = input orelse return null;
    if (value == .null) return null;
    if (value == .string) {
        if (value.string.len == 0) return null;
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, value.string, .{});
        defer parsed.deinit();
        return try serializeArray(gpa, parsed.value);
    }
    return try serializeArray(gpa, value);
}

fn serializeArray(gpa: std.mem.Allocator, value: std.json.Value) ![]u8 {
    if (value != .array) return error.InvalidNavigationRules;
    for (value.array.items) |rule| {
        if (rule != .string) return error.InvalidNavigationRules;
    }
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}

test "initial navigation policy accepts arrays and serialized arrays" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "[\"^*\",\"https://example.com/*\"]", "\"[\\\"^*\\\",\\\"https://example.com/*\\\"]\"" }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
        defer parsed.deinit();
        const encoded = (try serialize(gpa, parsed.value)).?;
        defer gpa.free(encoded);
        try std.testing.expectEqualStrings("[\"^*\",\"https://example.com/*\"]", encoded);
    }
}

test "omitted null and intentionally empty policies remain unrestricted" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(null, try serialize(gpa, null));
    try std.testing.expectEqual(null, try serialize(gpa, .null));
    try std.testing.expectEqual(null, try serialize(gpa, .{ .string = "" }));
    const encoded = (try serialize(gpa, .{ .string = "[]" })).?;
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("[]", encoded);
}

test "invalid policies cannot become unrestricted before initial navigation" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "{}", "false", "[42]", "[\"^*\",null]", "\"null\"", "\"{}\"" }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidNavigationRules, serialize(gpa, parsed.value));
    }
    try std.testing.expectError(error.UnexpectedEndOfInput, serialize(gpa, .{ .string = "{" }));
}
