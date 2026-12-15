//! Single-window Hop prototype. The guest and reactive tree live for
//! the process lifetime. Input and Wasm dispatch run on the native event thread.
const surfaces = @import("surfaces.zig");
const loop = @import("loop.zig");
const std = @import("std");
const eb = @import("electrobun");
const ui = @import("electrobun_ui");
const zw = @import("zwasm");
const Caller = zw.Caller;
const a = std.heap.c_allocator;
const Runtime = ui.reactive.Runtime;
const Item = struct { label: []const u8, action: []const u8, checked: bool = false, enabled: bool = true };
var core: eb.Core = undefined;
var paths: eb.BundlePaths = undefined;
var guest: zw.Instance = undefined;
var rt: Runtime = undefined;
var scope: u32 = 0;
var mount: ui.template.Mounter = undefined;
var title: []const u8 = "";
var show: []const u8 = "";
var items: std.ArrayList(Item) = .empty;
var window_id: u32 = 0;
var tray_id: u32 = 0;
var view_id: u32 = 0;
var dirty = false;
var failed = false;
var smoke = false;
fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// AssemblyScript references point past a little-endian byte length.
// Copy strings before returning to Wasm, which may grow or reuse memory.
fn string(c: *Caller, offset: i32) ![]u8 {
    const mem = (c.memory() orelse return error.NoMemory).slice();
    const p: usize = @as(u32, @bitCast(offset));
    if (p < 4 or p > mem.len or p % 2 != 0) return error.InvalidPointer;
    const len = std.mem.readInt(u32, mem[p - 4 ..][0..4], .little);
    if (len > mem.len - p or len % 2 != 0 or len > 8192) return error.InvalidString;
    const str = try std.unicode.utf16LeToUtf8Alloc(a, @alignCast(std.mem.bytesAsSlice(u16, mem[p..][0..len])));
    if (std.mem.indexOfScalar(u8, str, 0) != null) {
        a.free(str);
        return error.InvalidString;
    }
    return str;
}

fn fail() void {
    failed = true;
}

const thunder = @import("thunder.zig");
extern fn thunderUpload(data: [*]const thunder.Vertex, count: u32) bool;
var accepting_frame = false;
var animated = false;

fn submit(c: *Caller, ptr: i32, count: i32) void {
    if (!accepting_frame) return fail();
    accepting_frame = false;
    const memory = (c.memory() orelse return fail()).slice();
    const frame = thunder.Frame.fromWasm(memory, ptr, count) catch return fail();
    frame.submit(thunderUpload) catch fail();
}

export fn thunderFrame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32) bool {
    if (!animated or failed) return false;
    guest.setFuel(50000000);
    accepting_frame = true;
    defer accepting_frame = false;
    guest.typedFunc(fn (f32, f32, f32, f32, i32) void, "frame").call(.{ dt, aspect, dx, dy, down }) catch |err| {
        std.log.err("Thunder frame: {s}", .{@errorName(err)});
        return false;
    };
    return !failed;
}

fn window(c: *Caller, p: i32) void {
    title = string(c, p) catch return fail();
}

fn tray(c: *Caller, p: i32) void {
    show = string(c, p) catch return fail();
}

fn menu(c: *Caller, p: i32, h: i32) void {
    checkbox(c, p, h, 0);
}

fn checkbox(c: *Caller, p: i32, h: i32, v: i32) void {
    const label = string(c, p) catch return fail();
    const action = string(c, h) catch return fail();
    const item = Item{ .label = label, .action = action, .checked = v != 0 };
    dirty = true;
    for (items.items) |*old| if (eq(old.action, action)) {
        a.free(old.label);
        a.free(old.action);
        old.* = item;
        return;
    };
    items.append(a, item) catch fail();
}

fn signal(c: *Caller, p: i32, v: f64) void {
    const name = string(c, p) catch return fail();
    defer a.free(name);
    _ = rt.defineValue(scope, name, .{ .number = v }) catch return fail();
    if (smoke) std.debug.print("signal {s}={d}\n", .{ name, v });
}

fn abortGuest(_: *Caller, _: i32, _: i32, _: i32, _: i32) void {
    fail();
}

fn refresh() !void {
    if (tray_id == 0 or !dirty) return;
    const set = core.lib.lookup(*const fn (u32, [*:0]const u8) callconv(.c) void, "setTrayMenu") orelse return error.NoTrayMenu;
    const json = try std.json.Stringify.valueAlloc(a, items.items, .{});
    defer a.free(json);
    const z = try std.fmt.allocPrintSentinel(a, "{s}", .{json}, 0);
    defer a.free(z);
    set(tray_id, z.ptr);
    dirty = false;
    if (smoke) std.debug.print("menu {s}\n", .{json});
}

fn invoke(name: []const u8) !void {
    guest.setFuel(50000000);
    try guest.typedFunc(fn () void, name).call(.{});
    if (failed) return error.BadGuest;
    try refresh();
}

fn handler(ctx: ?*anyopaque, _: *Runtime, _: u32, _: ?*anyopaque) void {
    const name: *const []const u8 = @ptrCast(@alignCast(ctx.?));
    invoke(name.*) catch |e| fatal(e);
}

fn onTray(_: u32, action: [*:0]const u8) callconv(.c) void {
    const name = std.mem.span(action);
    if (eq(name, "@quit")) {
        // The native loop schedules shutdown on this same main queue.
        core.stopEventLoop() catch |e| fatal(e);
        return;
    }
    if (name.len == 0) return;
    if (eq(name, "@show")) {
        // Activating a visible HWND does not restore it from the taskbar.
        if (@import("builtin").os.tag == .windows and core.isWindowMinimized(window_id))
            core.restoreWindow(window_id) catch |e| fatal(e);
        core.showWindow(window_id, true) catch |e| fatal(e);
        return;
    }
    ui.capi.lock();
    defer ui.capi.unlock();
    invoke(name) catch |e| fatal(e);
}

fn fatal(e: anyerror) noreturn {
    std.debug.print("Hop failed: {s}\n", .{@errorName(e)});
    std.process.exit(1);
}

fn resource(name: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ paths.resources_dir, name }, 0);
}

fn read(name: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(eb.defaultIo(), try resource(name), a, .limited(16 << 20));
}

fn launch() !void {
    try core.setExitOnLastWindowClosed(true);
    try invoke("start");
    const frame: eb.Rect = .{ .x = 0, .y = 0, .width = 940, .height = 610 };
    window_id = try core.createWindow(.{ .title = title, .frame = frame, .centered = true });
    view_id = try core.createWGPUView(.{ .window_id = window_id, .frame = frame, .auto_resize = true });
    const view = (try core.getWGPUViewPointer(view_id)) orelse return error.NoView;
    // NativeWrapper queues CAMetalLayer creation on the main queue.
    // Enqueue attachment behind it instead of racing it on this turn.
    loop.post(0, view, attach);
}

fn attach(view: ?*anyopaque) callconv(.c) void {
    mountView(view.?) catch |e| fatal(e);
}

const presenter = @import("presenter.zig");
fn mountView(view: *anyopaque) !void {
    const id = ui.capi.ebui_create();
    if (id == 0 or !presenter.attach(id, view)) return error.AttachFailed;
    {
        ui.capi.lock();
        defer ui.capi.unlock();
        const engine = ui.capi.engine(id) orelse return error.NoUI;
        _ = try engine.doc.addStylesheet(try read("style.css"));
        const tpl = try ui.template.compile(a, try read("view.html"), null);
        mount = .{ .gpa = a, .ui = engine, .rt = &rt };
        _ = try mount.mount(tpl, scope, try ui.html.ensureBody(engine.doc), ui.dom.null_id);
        try surfaces.watch(&core, window_id, view_id, id, smoke);
    }
    if (show.len > 0) {
        try items.insert(a, 0, .{ .label = show, .action = "@show" });
        try items.append(a, .{ .label = "Quit", .action = "@quit" });
        const icon = if (@import("builtin").os.tag == .windows) "icon.ico" else "icon.png";
        tray_id = core.symbols.create_tray("", (try resource(icon)).ptr, false, 22, 22, onTray);
        if (tray_id == 0 and @import("builtin").os.tag == .macos) return error.NoTray;
        dirty = true;
        try refresh();
    }
    std.debug.print("Hop ready\n", .{});
    if (smoke) loop.post(1000, null, testWindow);
}
fn checkView(expected: []const u8, dark: bool) !void {
    const doc = mount.ui.doc;
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(doc.gpa);
    try doc.serialize(doc.root, &html);
    if (std.mem.indexOf(u8, html.items, expected) == null or (std.mem.indexOf(u8, html.items, "class=\"dark\"") != null) != dark) {
        std.debug.print("{s}\n", .{html.items});
        return error.UnexpectedView;
    }
}

var original_width: f64 = 0;
var startup_retries: u32 = 0;
fn testWindow(_: ?*anyopaque) callconv(.c) void {
    // Cold WARP initialization can outlast the first timer. Wait for the
    // child windows and their frames before dispatching any test input.
    if (@import("builtin").os.tag == .windows and !surfaces.ready() and startup_retries < 100) {
        startup_retries += 1;
        loop.post(100, null, testWindow);
        return;
    }
    {
        ui.capi.lock();
        defer ui.capi.unlock();
        if (tray_id != 0 and @import("builtin").os.tag == .macos) {
            const bounds = core.getTrayBounds(tray_id) catch |e| fatal(e);
            std.debug.print("Tray bounds {d} x {d}\n", .{ bounds.width, bounds.height });
            if (bounds.width > 44) fatal(error.OversizeTray);
        }
        checkView("Hops: 0", false) catch |e| fatal(e);
        mount.ui.ix.pointerDown(48, 38, 0, .{});
        mount.ui.ix.pointerUp(48, 38, 0, .{});
        checkView("Hops: 1", false) catch |e| fatal(e);
    }
    onTray(0, "toggleDark");
    onTray(0, "reset");
    ui.capi.lock();
    checkView("Hops: 0", true) catch |e| fatal(e);
    ui.capi.unlock();
    if (!items.items[1].checked) fatal(error.Unchecked);
    original_width = surfaces.testPanes() catch |e| fatal(e);
    core.setWindowSize(window_id, 760, 520) catch |e| fatal(e);
    loop.post(1500, null, finish);
}
fn finish(_: ?*anyopaque) callconv(.c) void {
    surfaces.testResize(original_width) catch |e| fatal(e);
    if (@import("builtin").os.tag == .windows) {
        if (tray_id == 0) fatal(error.NoTray);
        core.minimizeWindow(window_id) catch |e| fatal(e);
        loop.post(300, null, testRestore);
        return;
    }
    pass();
}

fn testRestore(_: ?*anyopaque) callconv(.c) void {
    if (!core.isWindowMinimized(window_id)) fatal(error.NotMinimized);
    onTray(0, "@show");
    loop.post(500, null, checkRestore);
}

fn checkRestore(_: ?*anyopaque) callconv(.c) void {
    if (core.isWindowMinimized(window_id)) fatal(error.NotRestored);
    _ = surfaces.testPanes() catch |e| fatal(e);
    std.debug.print("Tray restore passed\n", .{});
    pass();
}

fn pass() void {
    std.debug.print("Hop smoke passed\n", .{});
    onTray(0, "@quit");
}

fn begin(_: ?*anyopaque) callconv(.c) void {
    launch() catch |e| fatal(e);
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const launched = args.len > 1 and std.mem.endsWith(u8, args[1], ".wasm");
    const first: usize = if (launched) 2 else 1;
    smoke = args.len > first and eq(args[first], "--smoke");
    core = try eb.Core.load(a);
    paths = try eb.resolveBundlePaths(a);
    rt = Runtime.init(a);
    scope = try rt.scope(0);
    var engine = try zw.Engine.init(a, .{});
    const module_path = try resource("main.wasm");
    if (launched and !eq(try std.fs.path.resolve(a, &.{args[1]}), try std.fs.path.resolve(a, &.{module_path}))) return error.UnexpectedModule;
    var mod = try engine.compile(try read("main.wasm"));
    var linker = zw.Linker.init(&engine);
    inline for (.{ .{ "hop", "submit", submit }, .{ "hop", "window", window }, .{ "hop", "tray", tray }, .{ "hop", "trayItem", menu }, .{ "hop", "trayCheckbox", checkbox }, .{ "hop", "signal", signal }, .{ "env", "abort", abortGuest } }) |spec| {
        try linker.defineFunc(spec[0], spec[1], @TypeOf(spec[2]), spec[2]);
    }
    guest = try linker.instantiate(&mod, .{ .max_memory_pages = .{ .limited = 256 }, .fuel = .{ .limited = 50000000 } });
    animated = guest.exportFuncSig("frame") != null;
    const exports = try mod.exports(a);
    for (exports.items) |*item| {
        if (eq(item.name, "frame") or eq(item.name, "start") or guest.exportFuncSig(item.name) == null) continue;
        try rt.defineHandler(scope, item.name, .{ .func = handler, .ctx = @ptrCast(@constCast(&item.name)) });
    }
    loop.post(0, null, begin);
    if (launched) {
        const info = try eb.resolveAppInfoFromBundle(a, &paths);
        try core.runMainThread(info.borrowed());
        return;
    }
    try core.runMainThread(.{ .identifier = "dev.electrobun.hello-hop", .name = "Hello Hop", .channel = "dev" });
}
