const std = @import("std");
const Host = @import("host.zig").Host;
extern fn wamr_open(bytes: [*]u8, len: u32, host: *Host) bool;
extern fn wamr_event(name: [*:0]const u8, out: *i32) bool;
extern fn wamr_close() void;
export fn hop_record(host: ?*Host, mem: [*]const u8, len: usize, tag: u32, p: u32, h: u32, v: f64) void {
    if (host) |ctx| ctx.record(mem[0..len], @fromBackingInt(@intCast(tag)), p, h, v);
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const a = std.heap.c_allocator;
    if (args.len < 2) return error.ExpectedFixturePath;
    const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(16 << 20));
    defer a.free(wasm);
    var host = Host{};
    const start = std.Io.Clock.awake.now(init.io);
    if (!wamr_open(wasm.ptr, @intCast(wasm.len), &host)) return error.WamrInitialization;
    defer wamr_close();
    var runner = Runner{};
    try host.bench(&runner, init.io, start, args.len > 2);
}
const Runner = struct {
    pub fn event(_: *Runner, comptime name: [:0]const u8) !void {
        var result: i32 = 0;
        if (!wamr_event(name, &result)) return error.WamrTrap;
    }
    pub fn work(_: *Runner) !i32 {
        var result: i32 = 0;
        if (!wamr_event("work", &result)) return error.WamrTrap;
        return result;
    }
};
