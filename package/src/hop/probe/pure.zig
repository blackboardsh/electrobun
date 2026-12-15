const std = @import("std");
const zw = @import("zwasm");
pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, "pure.wasm", a, .limited(1 << 20));
    defer a.free(wasm);
    var engine = try zw.Engine.init(a, .{});
    defer engine.deinit();
    var mod = try engine.compile(wasm);
    defer mod.deinit();
    var instance = try mod.instantiate(.{ .engine = .jit, .fuel = .{ .limited = 50000000 } });
    defer instance.deinit();
    if (instance.engine() != .jit) return error.NoJit;
    const work = instance.typedFunc(fn () i32, "work");
    if (try work.call(.{}) != -408214969) return error.WrongResult;
    const t = std.Io.Clock.awake.now(init.io);
    for (0..3) |_| {
        instance.setFuel(50000000);
        if (try work.call(.{}) != -408214969) return error.WrongResult;
    }
    std.debug.print("engine=jit pure_ns={d}\n", .{@divTrunc(t.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds(), 3)});
}
