// Native child views are positioned by the same CSS layout as the browser.
// Watches are sampled under the UI lock. Native calls run after unlocking.
const loop = @import("loop.zig");
const std = @import("std");
const ui = @import("electrobun_ui");
const eb = @import("electrobun");
extern fn hopThunder(view: *anyopaque, metal: *anyopaque, slot: u32) bool;
extern fn hopThunderTest() bool;
pub extern fn hopRepaintAfterResize(id: u32) bool;
var core: *eb.Core = undefined;
var window: u32 = 0;
var root: u32 = 0;
var root_view: u32 = 0;
var pending = false;
var testing = false;
var committed = false;
var gpu = Pane{};
var web = Pane{};
var source: []const u8 = "";
pub const Pane = struct {
    node: u32 = 0,
    id: u32 = 0,
    frame: ?eb.Rect = null,
    pub fn measure(self: Pane, inst: *ui.capi.Instance) ?eb.Rect {
        const state = inst.watches.get(self.node) orelse return null;
        if (!state.visible) return null;
        const rect = state.rect orelse return null;
        return .{ .x = rect[0], .y = rect[1], .width = rect[2], .height = rect[3] };
    }
    pub fn place(self: *Pane, rect: ?eb.Rect, scene_owner: ?i32, owner: u32, ctx: ?*anyopaque, attach: *const fn (?*anyopaque) callconv(.c) void) !void {
        const is_gpu = scene_owner != null;
        if (std.meta.eql(self.frame, rect)) return;
        if (rect) |frame| {
            if (testing) std.debug.print("surface {s} {d}x{d} at {d},{d}\n", .{ if (is_gpu) "gpu" else "web", frame.width, frame.height, frame.x, frame.y });
            if (self.id == 0) {
                if (is_gpu) {
                    if (!@import("hop_options").thunder) return error.ThunderDisabled;
                    self.id = try core.createWGPUView(.{ .window_id = owner, .frame = frame, .auto_resize = false });
                    loop.post(0, ctx, attach);
                } else {
                    self.id = try makeWebview(window, frame, source, false);
                    loop.post(12000, null, offline);
                }
            } else {
                if (is_gpu) try core.setWGPUViewFrame(self.id, frame) else try core.resizeWebview(self.id, frame, "[]");
                if (self.frame == null) {
                    try self.hide(is_gpu, false);
                    // An unchanged frame can reappear without a resize. Its
                    // independent Metal view needs a wake even in that case.
                    if (@import("builtin").os.tag == .macos and is_gpu) {
                        _ = @import("presenter.zig").requestSceneFrame(scene_owner.?);
                    }
                }
            }
        } else if (self.id != 0) try self.hide(is_gpu, true);
        self.frame = rect;
    }
    fn hide(self: Pane, is_gpu: bool, value: bool) !void {
        if (is_gpu) try core.setWGPUViewHidden(self.id, value) else try core.setWebviewHidden(self.id, value);
    }
};

const Child = struct { id: u32 = 0, name: []const u8 = "" };
var children: [32]Child = @splat(.{});

pub fn init(host: *eb.Core) void {
    core = host;
}

fn closed(id: u32) callconv(.c) void {
    for (&children) |*child| {
        if (child.id == id) {
            std.heap.c_allocator.free(child.name);
            child.* = .{};
            return;
        }
    }
}

fn makeWebview(parent: u32, frame: eb.Rect, url: []const u8, child: bool) !u32 {
    try core.setWebviewHostTransportEnabled(false);
    if (!core.symbols.configure_webview_runtime(0, "", "")) return error.NoWebRuntime;
    var bytes: [32]u8 = undefined;
    try eb.defaultIo().randomSecure(&bytes);
    var key: [128]u8 = undefined;
    var used: usize = 0;
    for (bytes) |byte| used += (try std.fmt.bufPrint(key[used..], "{d},", .{byte})).len;
    const id = try core.createWebview(.{
        .window_id = parent,
        .url = url,
        .frame = frame,
        .auto_resize = child,
        .sandbox = true,
        .secret_key = key[0 .. used - 1],
        .allowed_protocols = .{ .views = std.mem.startsWith(u8, url, "views://") },
        .callbacks = .{ .event = if (child) eb.noopWebviewEvent else webEvent },
    });
    if (id == 0) return error.NoWebview;
    return id;
}

// Run Core calls outside the UI lock and the current Wasm invocation.
pub const Action = enum { open, close, navigate, back, forward, reload };
pub const Request = struct {
    action: Action,
    name: ?[]u8 = null,
    url: ?[]u8 = null,
    const allocator = std.heap.c_allocator;
    var pending_count: usize = 0;

    pub fn post(self: Request) void {
        if (pending_count >= 64) return self.clear();
        const req = allocator.create(Request) catch return self.clear();
        req.* = self;
        pending_count += 1;
        loop.post(0, req, dispatch);
    }

    fn clear(self: Request) void {
        if (self.name) |v| allocator.free(v);
        if (self.url) |v| allocator.free(v);
    }

    fn dispatch(ctx: ?*anyopaque) callconv(.c) void {
        const req: *Request = @ptrCast(@alignCast(ctx.?));
        defer allocator.destroy(req);
        defer req.clear();
        pending_count -= 1;
        req.perform() catch |e| std.log.err("Hop window: {s}", .{@errorName(e)});
    }

    fn perform(self: Request) !void {
        switch (self.action) {
            .open, .close => {
                const name = self.name.?;
                for (children) |child| {
                    if (child.id != 0 and std.mem.eql(u8, child.name, name)) {
                        if (self.action == .close) return core.closeWindow(child.id);
                        return core.showWindow(child.id, true);
                    }
                }
                if (self.action == .close) return;
                const url = self.url.?;
                if (!std.mem.startsWith(u8, url, "views://")) return error.ExpectedBundledView;
                for (&children, 0..) |*child, i| {
                    if (child.id != 0) continue;
                    const offset: f64 = @floatFromInt(24 * (i % 10));
                    const title = try allocator.dupe(u8, name);
                    errdefer allocator.free(title);
                    const id = try core.createWindow(.{ .title = name, .frame = .{ .x = 160 + offset, .y = 140 + offset, .width = 540, .height = 420 }, .callbacks = .{ .close = closed } });
                    if (id == 0) return error.NoWindow;
                    errdefer core.closeWindow(id) catch {};
                    _ = try makeWebview(id, .{ .x = 0, .y = 0, .width = 540, .height = 420 }, url, true);
                    child.* = .{ .id = id, .name = title };
                    return;
                }
                return error.WindowLimit;
            },
            else => if (web.id == 0) return,
        }
        switch (self.action) {
            .navigate => {
                const url = self.url.?;
                if (!supportedView(url)) return error.UnsupportedUrl;
                if (std.mem.startsWith(u8, source, "views://") != std.mem.startsWith(u8, url, "views://")) return error.MixedViewOrigins;
                try core.loadURLInWebview(web.id, url);
            },
            .back => try core.webviewGoBack(web.id),
            .forward => try core.webviewGoForward(web.id),
            .reload => try core.reloadWebview(web.id),
            else => unreachable,
        }
    }
};

fn supportedView(src: []const u8) bool {
    if (std.mem.startsWith(u8, src, "https://") or std.mem.startsWith(u8, src, "views://")) return true;
    const uri = std.Uri.parse(src) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "http") or uri.user != null or uri.password != null) return false;
    const host = (uri.host orelse return false).percent_encoded;
    return std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost");
}

pub fn watch(host: *eb.Core, window_id: u32, view_id: u32, id: u32, smoke: bool) !void {
    root_view = view_id;
    core = host;
    window = window_id;
    root = id;
    testing = smoke;
    const inst = ui.capi.instance(id) orelse return error.NoUI;
    const doc = inst.ui.doc;
    var node = doc.root;
    while (node != ui.dom.null_id) : (node = doc.nextInTree(node, doc.root)) {
        const tag = doc.tagName(node);
        const src = doc.getAttribute(node, "src") orelse "";
        if (std.mem.eql(u8, tag, "gpuview") and gpu.node == 0) {
            // On Linux and Windows programmable scenes share the UI swapchain.
            if (@import("builtin").os.tag != .macos and @import("presenter.zig").overlay) continue;
            gpu.node = node;
        } else if (std.mem.eql(u8, tag, "webview") and supportedView(src) and web.node == 0) {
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
    loop.post(0, null, syncViews);
}

fn syncViews(_: ?*anyopaque) callconv(.c) void {
    ui.capi.lock();
    pending = false;
    const inst = ui.capi.instance(root) orelse {
        ui.capi.unlock();
        return;
    };
    const left = gpu.measure(inst);
    const right = web.measure(inst);
    const bounds = eb.Rect{ .x = 0, .y = 0, .width = inst.ui.width, .height = inst.ui.height };
    // The only queued C ABI events in this host are rect notifications.
    inst.queue.clearRetainingCapacity();
    ui.capi.unlock();
    tryPlace(bounds, left, right) catch |err| std.log.err("Hop surfaces: {s}", .{@errorName(err)});
}

fn tryPlace(bounds: eb.Rect, left: ?eb.Rect, right: ?eb.Rect) !void {
    const changed = !std.meta.eql(left, gpu.frame) or !std.meta.eql(right, web.frame);
    try gpu.place(left, 0, window, null, attachThunder);
    try web.place(right, null, window, null, attachThunder);
    // The root X11 drawing and input windows sit above GTK's WebKit widget.
    // Exclude both panes so raising the root on resize cannot swallow drags.
    if (@import("builtin").os.tag == .linux and changed) {
        var holes: [2]eb.Rect = undefined;
        var n: usize = 0;
        for ([_]?eb.Rect{ left, right }) |pane| {
            if (pane) |rect| {
                holes[n] = rect;
                n += 1;
            }
        }
        const masks = try std.json.Stringify.valueAlloc(std.heap.c_allocator, holes[0..n], .{});
        defer std.heap.c_allocator.free(masks);
        try core.resizeWGPUView(root_view, bounds, masks);
        // The layout frame was presented through the previous X11 shape.
        // Repaint pixels exposed by the queued mask update, even when idle.
        if (!hopRepaintAfterResize(root)) return error.RepaintUnavailable;
    }
}

fn attachThunder(_: ?*anyopaque) callconv(.c) void {
    bindScene(gpu.id, 0);
}
pub fn bindScene(id: u32, slot: u32) void {
    const view = (core.getWGPUViewPointer(id) catch null) orelse return;
    const layer = (core.getWGPUViewNativeHandle(id) catch null) orelse return;
    if (!hopThunder(view, layer, slot)) std.log.err("Hop gpu unavailable", .{});
}

fn webEvent(_: u32, event: [*:0]const u8, url: [*:0]const u8) callconv(.c) void {
    if (std.mem.eql(u8, std.mem.span(event), "did-commit-navigation")) {
        committed = true;
        if (testing) std.debug.print("Webview committed {s}\n", .{url});
    }
}

fn offline(_: ?*anyopaque) callconv(.c) void {
    if (committed or web.id == 0) return;
    core.loadHTMLInWebview(web.id,
        \\<!doctype html><meta name="viewport" content="width=device-width">
        \\<style>body{font:16px system-ui;margin:10%;color:#352957;background:#f2edff}a{color:#6137cc}</style>
        \\<h2>Page unavailable</h2><p>Please check your connection.</p>
    ) catch |err| std.log.err("Offline view: {s}", .{@errorName(err)});
}

extern fn hopThunderReady() bool;

pub fn ready() bool {
    if (!@import("hop_options").thunder) return false;
    return web.id != 0 and gpu.id != 0 and web.frame != null and gpu.frame != null and hopThunderReady();
}

pub fn testPanes() !f64 {
    if (web.id == 0 or gpu.id == 0 or web.frame == null or gpu.frame == null) return error.MissingSurface;
    if (!@import("hop_options").thunder or !hopThunderTest()) return error.ThunderNotDrawing;
    return gpu.frame.?.width;
}

pub fn testResize(width: f64) !void {
    const l = gpu.frame orelse return error.NoThunder;
    const r = web.frame orelse return error.NoWebview;
    if (width == l.width or r.x < l.x + l.width or r.height <= 0 or l.height <= 0) return error.BadSurfaceLayout;
    if (testing) std.debug.print("Surface resize passed, Webview committed={}\n", .{committed});
}
