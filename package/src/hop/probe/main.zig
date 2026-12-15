const std = @import("std");
const zw = @import("zwasm");
const Caller = zw.Caller;
const Host = @import("host.zig").Host;
fn memory(c: *Caller) []const u8 {
    return if (c.memory()) |m| m.slice() else &.{};
}
fn window(c: *Caller, p: i32) void {
    c.data(Host).record(memory(c), .window, @bitCast(p), 0, 0);
}
fn tray(c: *Caller, p: i32) void {
    c.data(Host).record(memory(c), .tray, @bitCast(p), 0, 0);
}
fn menu(c: *Caller, p: i32, h: i32) void {
    c.data(Host).record(memory(c), .menu, @bitCast(p), @bitCast(h), 0);
}
fn checkbox(c: *Caller, p: i32, h: i32, v: i32) void {
    c.data(Host).record(memory(c), .checkbox, @bitCast(p), @bitCast(h), @floatFromInt(v));
}
fn signal(c: *Caller, p: i32, v: f64) void {
    c.data(Host).record(memory(c), .signal, @bitCast(p), 0, v);
}
fn abortGuest(c: *Caller, _: i32, _: i32, _: i32, _: i32) void {
    c.data(Host).failed = true;
}
pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.ExpectedFixturePath;
    const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(16 << 20));
    defer a.free(wasm);
    var host = Host{};
    const t0 = std.Io.Clock.awake.now(init.io);
    var engine = try zw.Engine.init(a, .{});
    defer engine.deinit();
    var mod = try engine.compile(wasm);
    defer mod.deinit();
    var linker = zw.Linker.init(&engine);
    defer linker.deinit();
    inline for (.{ .{ "hop", "window", window }, .{ "hop", "tray", tray }, .{ "hop", "trayItem", menu }, .{ "hop", "trayCheckbox", checkbox }, .{ "hop", "signal", signal }, .{ "env", "abort", abortGuest } }) |spec| {
        try linker.defineFuncCtx(spec[0], spec[1], &host, @TypeOf(spec[2]), spec[2]);
    }
    var instance = try linker.instantiate(&mod, .{ .max_memory_pages = .{ .limited = 256 }, .fuel = .{ .limited = 50000000 } });
    defer instance.deinit();
    var runner = Runner{ .instance = &instance };
    try host.bench(&runner, init.io, t0, args.len > 2);
    std.debug.print("engine={s}\n", .{@tagName(instance.engine())});
}
const Runner = struct {
    instance: *zw.Instance,
    pub fn event(self: *Runner, comptime name: []const u8) !void {
        self.instance.setFuel(50000000);
        try self.instance.typedFunc(fn () void, name).call(.{});
    }
    pub fn work(self: *Runner) !i32 {
        self.instance.setFuel(50000000);
        return self.instance.typedFunc(fn () i32, "work").call(.{});
    }
};
