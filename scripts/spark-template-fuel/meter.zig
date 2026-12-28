//! Headless interpreter smoke for the optimized desktop templates. Match the
//! limits and per-call fuel resets in package/src/hop/native/main.zig. This
//! measures guest execution. Rendering, native UI, I/O and frame pacing need
//! separate desktop tests.
const std = @import("std");
const zw = @import("zwasm");
const thunder = @import("thunder.zig");
const Caller = zw.Caller;
const log = std.debug.print;
const fuel: u64 = 50_000_000;
const frames = 60;

var width: f32 = 960;
var height: f32 = 540;
var tick: usize = 0;
var accepting = false;
var presented = false;

// Simulate one display, a moving pointer and key presses after two idle frames.
// Input channel 2 carries a bit mask. All other channels carry f32 bits.
fn size(_: *Caller, w: f32, h: f32) void {
    width = w;
    height = h;
}
fn pressed() bool {
    // Click again once staged artwork has loaded (e.g. Prism Break).
    return (tick >= 2 and tick < 10) or (tick >= 45 and tick < 51);
}
fn input(_: *Caller, channel: i32) i32 {
    if (channel == 2) {
        if (tick < 2) return 0;
        const direction: i32 = if (tick < 30) 2 | 4 else 1 | 8;
        return if (pressed()) direction | 16 else direction;
    }
    const t: f32 = @floatFromInt(tick);
    const value: f32 = switch (channel) {
        0 => 0.8 * @sin(t * 0.041),
        1 => 0.7 * @cos(t * 0.065),
        3, 6 => width,
        4, 7 => height,
        else => 0,
    };
    return @bitCast(value);
}
fn store(c: *Caller, ptr: i32, data: []const f64) !i32 {
    if (ptr < 0) return error.InvalidOffset;
    const bytes = std.mem.sliceAsBytes(data);
    const dst = try c.memory().?.sliceAt(@intCast(ptr), @intCast(bytes.len));
    @memcpy(dst, bytes);
    return 1;
}
fn displays(c: *Caller, ptr: i32, capacity: i32, _: i32) !i32 {
    if (capacity <= 0) return 0;
    return store(c, ptr, &.{ 1, 0, 0, 1440, 900, 0, 24, 1440, 840, 2, 1 });
}
fn cursorPoint(c: *Caller, ptr: i32) !i32 {
    const t: f64 = @floatFromInt(tick);
    return store(c, ptr, &.{ 720 + 688 * @sin(t * 0.07), 440 + 398 * @cos(t * 0.064) });
}

// Keep the retained-resource caps from indexed.h and validate guest memory
// with the runner's Thunder code. Only sizes and handles survive a call.
var resources: [1025]usize = @splat(0);
var retained: usize = 0;
fn resource(c: *Caller, kind: i32, ptr: i32, n: i32, ip: i32, m: i32) !i32 {
    if (kind > 0) {
        const id: usize = @intCast(kind);
        if (id >= resources.len or resources[id] == 0) return error.UnknownResource;
        retained -= resources[id];
        resources[id] = 0;
        return 0;
    }
    if (!accepting) return 0;
    const data = try thunder.UploadData.fromWasm(c.memory().?.slice(), kind, ptr, n, ip, m);
    const bytes = data.data.len + data.indices.len * 4;
    if (retained + bytes > 32 * 1024 * 1024) return error.ResourceBytesExceeded;
    for (1..resources.len) |id| {
        if (resources[id] != 0) continue;
        resources[id] = bytes;
        retained += bytes;
        return @intCast(id);
    }
    return error.ResourceHandlesExceeded;
}
fn indexed(c: *Caller, ptr: i32, count: i32, _: i32) !void {
    if (!accepting) return error.UnexpectedPresent;
    _ = try thunder.drawsFromWasm(c.memory().?.slice(), ptr, count);
    accepting = false;
    if (count > 0) presented = true;
}
fn submit(c: *Caller, ptr: i32, count: i32) !void {
    if (!accepting) return error.UnexpectedPresent;
    _ = try thunder.Frame.fromWasm(c.memory().?.slice(), ptr, count);
    accepting = false;
    if (count > 0) presented = true;
}

// Empty text fields, no saved tasks, successful writes, and a blank browser
// tab. Keep callbacks typed so the linker catches import signature changes.
fn readValue(_: *Caller, _: i32, _: i32, _: i32) i32 {
    return 0;
}
fn file(_: *Caller, op: i32, _: i32, _: i32, _: i32) i32 {
    return if (op == 2) 0 else -1;
}
fn windowCommand(c: *Caller, op: i32, _: i32, _: i32, x: i32, _: i32) !i32 {
    if (op == 23 or op == 16) return store(c, x, &.{ 0, 0, width, height });
    return 1;
}
fn noView(_: *Caller, _: i32, _: i32, _: i32, _: i32) i32 {
    return 0;
}
fn ignoreOne(_: *Caller, _: i32) void {}
fn ignoreTwo(_: *Caller, _: i32, _: i32) void {}
fn trayCheckbox(_: *Caller, _: i32, _: i32, _: i32) void {}
fn signal(_: *Caller, _: i32, _: f64) void {}
fn abortGuest(_: *Caller, _: i32, _: i32, line: i32, col: i32) error{GuestAborted}!void {
    log(" AssemblyScript abort at {d}:{d}\n", .{ line, col });
    return error.GuestAborted;
}
fn defineImports(linker: *zw.Linker) !void {
    inline for (.{
        "size",         "input",  "resource",  "indexed", "submit",        "displays", "cursorPoint",
        "trayCheckbox", "signal", "readValue", "file",    "windowCommand",
    }) |name| {
        const callback = @field(@This(), name);
        try linker.defineFunc("hop", name, @TypeOf(callback), callback);
    }
    inline for (.{
        "window", "tray", "alwaysOnTop", "transparent", "pointerPassthrough", "onReady", "clipboardWriteText",
    }) |name| try linker.defineFunc("hop", name, @TypeOf(ignoreOne), ignoreOne);
    inline for (.{ "text", "trayItem", "setValue", "move" }) |name|
        try linker.defineFunc("hop", name, @TypeOf(ignoreTwo), ignoreTwo);
    inline for (.{ "browserView", "browserViewEvent" }) |name|
        try linker.defineFunc("hop", name, @TypeOf(noView), noView);
    try linker.defineFunc("env", "abort", @TypeOf(abortGuest), abortGuest);
}

fn invoke(guest: *zw.Instance, name: []const u8) !void {
    guest.setFuel(fuel);
    errdefer log(" failed in {s} after {d} fuel\n", .{ name, fuel - guest.fuelRemaining().? });
    try guest.typedFunc(fn () void, name).call(.{});
    log(" {s}={d}", .{ name, fuel - guest.fuelRemaining().? });
}

fn runFrames(guest: *zw.Instance) !void {
    const callback = guest.typedFunc(fn (f32, f32, f32, f32, i32) void, "frame");
    var peak: u64 = 0;
    var peak_index: usize = 0;
    for (0..frames) |i| {
        tick = i;
        const down: i32 = @intFromBool(pressed());
        guest.setFuel(fuel);
        accepting = true;
        defer accepting = false;
        errdefer log(" failed in frame[{d}] after {d} fuel\n", .{ i, fuel - guest.fuelRemaining().? });
        try callback.call(.{ 1.0 / 60.0, width / height, 0.002, -0.003, down });
        const used = fuel - guest.fuelRemaining().?;
        if (used > peak) {
            peak = used;
            peak_index = i;
        }
    }
    if (!presented) {
        log(" no draws in {d} frames\n", .{frames});
        return error.NoDrawsSubmitted;
    }
    log(" frames={d} peak={d} at frame[{d}]", .{ frames, peak, peak_index });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    const allocator = std.heap.c_allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(16 << 20));
    defer allocator.free(bytes);
    var engine = try zw.Engine.init(allocator, .{});
    defer engine.deinit();
    var module = try engine.compile(bytes);
    defer module.deinit();
    var linker = zw.Linker.init(&engine);
    defer linker.deinit();
    try defineImports(&linker);

    // Module initializers run during instantiation, before the start export.
    var guest = linker.instantiate(&module, .{
        .engine = .interp,
        .max_memory_pages = .{ .limited = 256 },
        .fuel = .{ .limited = fuel },
    }) catch |err| {
        log("Failed to instantiate with {d} fuel\n", .{fuel});
        return err;
    };
    defer guest.deinit();
    log("fuel limit={d} init={d}", .{ fuel, fuel - guest.fuelRemaining().? });
    try invoke(&guest, "start");
    if (guest.exportFuncSig("mounted") != null) try invoke(&guest, "mounted");
    if (std.mem.eql(u8, args[2], "tasks")) {
        try invoke(&guest, "showActive");
        try invoke(&guest, "theme");
    } else {
        try runFrames(&guest);
    }
    log(" pages={d}/256\n", .{guest.memory().?.size()});
}
