//! Compile twice. The executable hosts the real Core. The library stands in
//! for a desktop wrapper whose queued stop cannot run until a callback unwinds.
const std = @import("std");
const os = @import("builtin").os.tag;
const Relaunch = *const fn ([*]const u8, u32) callconv(.c) u32;
const Run = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int;
const Bind = *const fn (Relaunch) callconv(.c) void;
const core_name = switch (os) {
    .windows => "ElectrobunCore.dll",
    .macos => "libElectrobunCore.dylib",
    else => "libElectrobunCore.so",
};
const wrapper_name = switch (os) {
    .windows => "libNativeWrapper.dll",
    .macos => "libNativeWrapper.dylib",
    else => "libNativeWrapper.so",
};

// Zig 0.17's std.DynLib omits Windows.
const Library = if (os != .windows) std.DynLib else struct {
    const win = std.os.windows;
    extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?win.FARPROC;
    module: win.HMODULE,

    fn open(path: []const u8) !@This() {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(std.heap.page_allocator, path);
        defer std.heap.page_allocator.free(wide);
        return .{ .module = LoadLibraryW(wide.ptr) orelse return error.LoadLibraryFailed };
    }

    fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.module, name.ptr) orelse return null));
    }
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 5 and std.mem.eql(u8, args[1], "--uninstall") and std.mem.eql(u8, args[2], "--automation") and
        args[3].len == 0 and std.mem.eql(u8, args[4], "雪 mobile")) return 77;
    if (args.len != 1) return error.WrongArgs;
    const dir = std.fs.path.dirname(try std.process.executablePathAlloc(init.io, a)).?;
    var core = try Library.open(try std.fs.path.join(a, &.{ dir, core_name }));
    var wrapper = try Library.open(try std.fs.path.join(a, &.{ dir, wrapper_name }));
    const run = core.lookup(Run, "electrobun_core_run_main_thread") orelse return error.NoEventLoop;
    const bind = wrapper.lookup(Bind, "bindRelaunch") orelse return error.NoBinding;
    bind(core.lookup(Relaunch, "electrobunRelaunchApproved") orelse return error.NoRelaunch);
    _ = run("org.electrobun.relaunch", "Desktop Relaunch", "dev", 73);
    return error.MissingExit;
}

var relaunch: Relaunch = undefined;
var phase: enum { initial, callback, stopping, unwound } = .initial;

export fn bindRelaunch(f: Relaunch) void {
    relaunch = f;
}

export fn startEventLoop(_: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8) void {
    phase = .callback;
    const args =
        \\["--uninstall","--automation","","雪 mobile"]
    ;
    if (relaunch("bad", 3) != 5) std.process.exit(81);
    if (relaunch(args, args.len) != 0 or phase != .stopping) std.process.exit(82);
    if (relaunch("[]", 2) != 8) std.process.exit(83);
    phase = .unwound;
}

export fn stopEventLoop() void {
    if (phase != .callback) std.process.exit(84);
    phase = .stopping;
}

export fn waitForShutdownComplete(_: c_int) void {
    // Deterministic failure instead of waiting five seconds on the UI thread.
    std.process.exit(85);
}

export fn forceExit(code: c_int) void {
    if (phase != .unwound or code != 217) std.process.exit(86);
    std.process.exit(217);
}
