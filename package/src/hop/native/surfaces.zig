// Native child views are positioned by the same CSS layout as the browser.
// Watches are sampled under the UI lock. Native calls run after unlocking.
const std = @import("std");
const ui = @import("electrobun_ui");
const eb = @import("electrobun");
extern fn hopCube(view: *anyopaque, metal: *anyopaque) bool;
extern fn hopCubeTest() bool;
extern var _dispatch_main_q: opaque {};
const Work = *const fn (?*anyopaque) callconv(.c) void;
extern fn dispatch_async_f(*anyopaque, ?*anyopaque, Work) void;
extern fn dispatch_time(u64, i64) u64;
extern fn dispatch_after_f(u64, *anyopaque, ?*anyopaque, Work) void;
var core: *eb.Core = undefined;
var window: u32 = 0;
var root: u32 = 0;
var pending = false;
var testing = false;
var committed = false;
var cube = Pane{};
var web = Pane{};
var source: []const u8 = "";
const Pane = struct {
    node: u32 = 0,
    id: u32 = 0,
    frame: ?eb.Rect = null,
    fn measure(self: Pane, inst: *ui.capi.Instance) ?eb.Rect {
        const state = inst.watches.get(self.node) orelse return null;
        if (!state.visible) return null;
        const rect = state.rect orelse return null;
        return .{ .x = rect[0], .y = rect[1], .width = rect[2], .height = rect[3] };
    }
    fn place(self: *Pane, rect: ?eb.Rect, is_cube: bool) !void {
        if (std.meta.eql(self.frame, rect)) return;
        if (rect) |frame| {
            if (testing) std.debug.print("surface {s} {d}x{d} at {d},{d}\n", .{ if (is_cube) "cube" else "web", frame.width, frame.height, frame.x, frame.y });
            if (self.id == 0) {
                if (is_cube) {
                    self.id = try core.createWGPUView(.{ .window_id = window, .frame = frame, .auto_resize = false });
                    dispatch_async_f(&_dispatch_main_q, null, attachCube);
                } else {
                    try core.setWebviewHostTransportEnabled(false);
                    if (!core.symbols.configure_webview_runtime(0, "", "")) return error.NoWebRuntime;
                    // Core expects a comma-separated AES key even for sandboxed webviews.
                    var bytes: [32]u8 = undefined;
                    try eb.defaultIo().randomSecure(&bytes);
                    var key: [128]u8 = undefined;
                    var used: usize = 0;
                    for (bytes) |byte| {
                        used += (try std.fmt.bufPrint(key[used..], "{d},", .{byte})).len;
                    }
                    self.id = try core.createWebview(.{
                        .window_id = window,
                        .url = source,
                        .frame = frame,
                        .auto_resize = false,
                        .sandbox = true,
                        .secret_key = key[0 .. used - 1],
                        .allowed_protocols = .{ .views = false },
                        .callbacks = .{ .event = webEvent },
                    });
                    dispatch_after_f(dispatch_time(0, 12000000000), &_dispatch_main_q, null, offline);
                }
            } else {
                if (is_cube) try core.setWGPUViewFrame(self.id, frame) else try core.resizeWebview(self.id, frame, "[]");
                if (self.frame == null) try self.hide(is_cube, false);
            }
        } else if (self.id != 0) try self.hide(is_cube, true);
        self.frame = rect;
    }
    fn hide(self: Pane, is_cube: bool, value: bool) !void {
        if (is_cube) try core.setWGPUViewHidden(self.id, value) else try core.setWebviewHidden(self.id, value);
    }
};

pub fn watch(host: *eb.Core, window_id: u32, id: u32, smoke: bool) !void {
    core = host;
    window = window_id;
    root = id;
    testing = smoke;
    const inst = ui.capi.instance(id) orelse return error.NoUI;
    const doc = inst.ui.doc;
    var node = doc.root;
    while (node != ui.dom.null_id) : (node = doc.nextInTree(node, doc.root)) {
        const tag = doc.tagName(node);
        const src = doc.getAttribute(node, "src") orelse continue;
        if (std.mem.eql(u8, tag, "gpuview") and std.mem.eql(u8, src, "cube") and cube.node == 0) {
            cube.node = node;
        } else if (std.mem.eql(u8, tag, "webview") and std.mem.startsWith(u8, src, "https://") and web.node == 0) {
            web.node = node;
            source = try doc.gpa.dupe(u8, src);
        } else continue;
        try inst.watches.put(doc.gpa, node, .{ .client = node });
    }
    inst.wakeup = wake;
}

fn wake(_: ?*anyopaque) callconv(.c) void {
    if (pending) return;
    pending = true;
    dispatch_async_f(&_dispatch_main_q, null, syncViews);
}

fn syncViews(_: ?*anyopaque) callconv(.c) void {
    ui.capi.lock();
    pending = false;
    const inst = ui.capi.instance(root) orelse {
        ui.capi.unlock();
        return;
    };
    const left = cube.measure(inst);
    const right = web.measure(inst);
    // The only queued C ABI events in this host are rect notifications.
    inst.queue.clearRetainingCapacity();
    ui.capi.unlock();
    tryPlace(left, right) catch |err| std.log.err("Hop surfaces: {s}", .{@errorName(err)});
}

fn tryPlace(left: ?eb.Rect, right: ?eb.Rect) !void {
    try cube.place(left, true);
    try web.place(right, false);
}

fn attachCube(_: ?*anyopaque) callconv(.c) void {
    const view = (core.getWGPUViewPointer(cube.id) catch null) orelse return;
    const layer = (core.getWGPUViewNativeHandle(cube.id) catch null) orelse return;
    if (!hopCube(view, layer)) std.log.err("Hop cube unavailable", .{});
}

fn webEvent(_: u32, event: [*:0]const u8, url: [*:0]const u8) callconv(.c) void {
    if (std.mem.eql(u8, std.mem.span(event), "did-commit-navigation")) {
        committed = true;
        if (testing) std.debug.print("WebKit committed {s}\n", .{url});
    }
}

fn offline(_: ?*anyopaque) callconv(.c) void {
    if (committed or web.id == 0) return;
    core.loadHTMLInWebview(web.id,
        \\<!doctype html><meta name="viewport" content="width=device-width">
        \\<style>body{font:16px system-ui;margin:10%;color:#352957;background:#f2edff}a{color:#6137cc}</style>
        \\<h2>Page unavailable</h2><p>The rest of Hello Hop works offline.</p>
        \\<a href="https://en.wikipedia.org/wiki/Special:Random">Try Wikipedia again</a>
    ) catch |err| std.log.err("Offline view: {s}", .{@errorName(err)});
}

pub fn testPanes() !f64 {
    if (web.id == 0 or cube.id == 0 or web.frame == null or cube.frame == null) return error.MissingSurface;
    if (!hopCubeTest()) return error.CubeNotDrawing;
    return cube.frame.?.width;
}

pub fn testResize(width: f64) !void {
    const l = cube.frame orelse return error.NoCube;
    const r = web.frame orelse return error.NoWebview;
    if (width == l.width or r.x < l.x + l.width or r.height != l.height) return error.BadSurfaceLayout;
    if (testing) std.debug.print("Surface resize passed, WebKit committed={}\n", .{committed});
}
