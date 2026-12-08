//! Focused CI smoke for the real hostname/TLS path in the production supervisor.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("prepare_update_http.zig");

pub fn run(init: std.process.Init) !void {
    const Context = struct {
        allocator: std.mem.Allocator,
        bytes: ?[]u8 = null,
        fn consume(pointer: *anyopaque, reader: *std.Io.Reader) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            self.bytes = try reader.allocRemaining(self.allocator, .limited(1024 * 1024));
        }
    };
    var context: Context = .{ .allocator = init.gpa };
    defer if (context.bytes) |bytes| init.gpa.free(bytes);
    const arch = if (builtin.cpu.arch == .aarch64) "arm64" else "x64";
    try http.fetch(init.gpa, init.io, "https://electrobun-artifacts.blackboard.sh/kitchen/canary-win-" ++ arch ++ "-update.json", &context, Context.consume, .{ .timeout_ms = 30000, .max_bytes = 1024 * 1024 });
    var document = try std.json.parseFromSlice(std.json.Value, init.gpa, context.bytes orelse return error.MissingManifest, .{});
    defer document.deinit();
    if (document.value != .object) return error.InvalidManifest;
    for ([_][]const u8{ "version", "hash" }) |name| {
        const field = document.value.object.get(name) orelse return error.InvalidManifest;
        if (field != .string or field.string.len == 0) return error.InvalidManifest;
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "Windows update HTTPS worker smoke passed.\n");
}
