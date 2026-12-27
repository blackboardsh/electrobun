//! Installed as bin/main by normal-installer.integration.test.mjs. Exercise
//! only the shipped C ABI. In particular, never synthesize association argv.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const win = std.os.windows;

extern "kernel32" fn LoadLibraryW(path: [*:0]const u16) callconv(.winapi) ?win.HMODULE;
extern "kernel32" fn GetProcAddress(lib: win.HMODULE, name: [*:0]const u8) callconv(.winapi) ?win.FARPROC;
const Core = if (windows) win.HMODULE else std.DynLib;
fn symbol(lib: *Core, comptime T: type, comptime name: [:0]const u8) !T {
    if (windows) return @ptrCast(@alignCast(GetProcAddress(lib.*, name.ptr) orelse return error.MissingSymbol));
    return lib.lookup(T, name) orelse error.MissingSymbol;
}

var wakes = std.atomic.Value(u32).init(0);
fn wake() callconv(.c) void {
    _ = wakes.fetchAdd(1, .release);
}

fn record(init: std.process.Init, suffix: []const u8, data: []const u8) !void {
    const base = init.environ_map.get("NORMAL_INSTALLER_LAUNCH_SENTINEL") orelse return error.NoSentinel;
    const path = try std.mem.concat(init.arena.allocator(), u8, &.{ base, suffix });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = data });
}

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        record(init, ".error", @errorName(err)) catch {};
        return err;
    };
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = (try init.minimal.args.toSlice(a))[1..];
    if (argv.len == 0) return record(init, "", "launched"); // installer autostart

    // The launcher sets the installed bin directory as the working directory.
    var lib = if (windows)
        LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral(".\\ElectrobunCore.dll")) orelse return error.NoCore
    else
        try std.DynLib.open("./libElectrobunCore.so");
    const claim = try symbol(&lib, *const fn ([*]const u8, u32, *u32) callconv(.c) u32, "electrobunClaimInstance");
    const read = try symbol(&lib, *const fn ([*]u8, u32, *u32) callconv(.c) u32, "electrobunReadLaunchEvent");
    const setWake = try symbol(&lib, *const fn (?*const fn () callconv(.c) void) callconv(.c) u32, "electrobunSetLaunchWakeHandler");
    const release = try symbol(&lib, *const fn () callconv(.c) u32, "electrobunReleaseInstance");
    const request = try std.json.Stringify.valueAlloc(a, .{
        .identifier = init.environ_map.get("NORMAL_INSTALLER_ID") orelse return error.NoIdentifier,
        .channel = "canary",
        .argv = argv,
    }, .{});
    if (setWake(wake) != 0) return error.WakeFailed;
    defer _ = setWake(null);
    var primary: u32 = undefined;
    const status = claim(request.ptr, @intCast(request.len), &primary);
    if (status != 0) {
        std.debug.print("claim failed: {d}\n", .{status});
        return error.ClaimFailed;
    }
    if (primary == 0) return record(init, ".forwarded", "secondary");
    if (primary != 1) return error.UnknownRole;
    var released = false;
    defer if (!released) {
        _ = release();
    };
    var buf: [8192]u8 = undefined;
    var n: u32 = undefined;
    for ([_][]const u8{ ".cold", ".warm" }) |suffix| {
        for (0..600) |_| {
            if (wakes.swap(0, .acquire) != 0) break;
            try std.Io.sleep(init.io, .fromMilliseconds(50), .awake);
        } else return error.WakeTimeout;
        if (read(&buf, buf.len, &n) != 0) return error.NoEvent;
        try record(init, suffix, buf[0..n]);
    }
    // Don't close the transport while the listener is still sending the
    // admission acknowledgement to the secondary.
    const base = init.environ_map.get("NORMAL_INSTALLER_LAUNCH_SENTINEL") orelse return error.NoSentinel;
    const forwarded = try std.mem.concat(a, u8, &.{ base, ".forwarded" });
    for (0..200) |_| {
        std.Io.Dir.accessAbsolute(init.io, forwarded, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            try std.Io.sleep(init.io, .fromMilliseconds(50), .awake);
            continue;
        };
        break;
    } else return error.ForwardTimeout;
    if (release() != 0) return error.ReleaseFailed;
    released = true;
    if (read(&buf, buf.len, &n) != 8) return error.ExpectedEmptyQueue;
    try record(init, ".done", "primary");
}
