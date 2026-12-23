//! Exercise the actual compiled library via the same API used by main.zig.
const std = @import("std");
const zw = @import("guest.zig");
const t = std.testing;

test {
    _ = @import("component_vm.zig");
}

const State = struct {
    seen: i32 = 0,
    number: f64 = 0,
    abort_line: u32 = 0,
};
fn signal(c: *zw.Caller, value: i32, number: f64) void {
    const s = c.data(State);
    s.seen = value;
    s.number = number;
}
fn read(c: *zw.Caller, f: f32) i32 {
    return @as(i32, c.memory().?.slice()[0]) + @as(i32, @intFromFloat(f));
}
fn abort(c: *zw.Caller, _: i32, _: i32, line: u32, _: i32) void {
    c.data(State).abort_line = line;
}
fn worker(g: *zw.Instance, ok: *bool) void {
    for (0..1000) |_| {
        const result = g.typedFunc(fn (f32) i32, "get").call(.{-1.0}) catch return;
        if (result != 98) return;
    }
    ok.* = true;
}
test "typed host calls, per-window memories, thread handoff and trap isolation" {
    const a = t.allocator;
    const path = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "fixture.bin", a);
    defer a.free(path);
    var engine = try zw.Engine.init(a, .{});
    try t.expectError(error.InvalidLibraryPath, engine.compile("fixture.bin"));
    var mod = try engine.compile(path);
    defer mod.deinit();
    var links = zw.Linker.init(&engine);
    try t.expectError(error.MissingHostFunction, links.instantiate(&mod, .{}));
    try links.defineFunc("env", "abort", @TypeOf(abort), abort);
    try links.defineFunc("hop", "signal", @TypeOf(signal), signal);
    var bad = links;
    try bad.defineFunc("hop", "get", @TypeOf(signal), signal);
    try t.expectError(error.ImportSignatureMismatch, bad.instantiate(&mod, .{}));
    try links.defineFunc("hop", "get", @TypeOf(read), read);
    var a_state: State = .{};
    var b_state: State = .{};
    links.user = &a_state;
    var first = try links.instantiate(&mod, .{});
    defer first.deinit();
    links.user = &b_state;
    var second = try links.instantiate(&mod, .{});
    defer second.deinit();
    try t.expectError(error.ExportSignatureMismatch, first.typedFunc(fn () void, "get").call(.{}));
    try t.expectError(error.ExportNotFound, first.call("unknown", &.{}));
    try t.expectError(error.ArgArityMismatch, first.call("get", &.{}));
    try first.typedFunc(fn () void, "start").call(.{});
    try t.expectEqual(-9, a_state.seen);
    try t.expectEqual(2.5, a_state.number);
    try t.expectEqual(0, b_state.seen);
    try t.expectEqual(0, second.memory().?.slice()[0]);
    try t.expectEqual(1, try first.call("grow", &.{1}));
    try t.expectEqual(2 * 65536, first.memory().?.slice().len);
    try t.expectEqual(65536, second.memory().?.slice().len);
    try t.expectEqual(@as(u32, 0xffffffff), try first.call("grow", &.{255}));
    var ok = false;
    const thread = try std.Thread.spawn(.{}, worker, .{ &first, &ok });
    {
        defer thread.join();
        try t.expectError(error.GuestAborted, second.call("abort", &.{}));
        try t.expectEqual(3, b_state.abort_line);
        try t.expectEqual(0, a_state.abort_line);
        try t.expectError(error.GuestFailed, second.call("start", &.{}));
    }
    try t.expect(ok);
    try t.expectEqual(101, try first.typedFunc(fn (f32) i32, "get").call(.{2.0}));
    try t.expectError(error.GuestTrapped, first.call("trap", &.{}));
    try t.expectError(error.GuestFailed, first.call("start", &.{}));
}
