//! Spark desktop host. The guest and reactive tree live for
//! the process lifetime. Input and Wasm dispatch run on the native event thread.
const storage = @import("storage.zig");
const surfaces = @import("surfaces.zig");
const loop = @import("loop.zig");
const std = @import("std");
const eb = @import("electrobun");
const ui = @import("electrobun_ui");
const aot = @import("hop_options").aot;
const zw = if (aot) @import("aot/guest.zig") else @import("zwasm");
const guest_file = switch (@import("builtin").os.tag) {
    .windows => "spark-guest.dll",
    .macos => "spark-guest.dylib",
    else => "spark-guest.so",
};
const Caller = struct { bytes: ?[]u8 };

// Both backends derive their argument types from the same native callback.
// Acquire a fresh memory view on each call because Wasm memory can grow.
fn Bridge(comptime Context: type, comptime abi: std.builtin.CallingConvention, comptime callback: anytype) type {
    const info = @typeInfo(@TypeOf(callback)).@"fn";
    const P = info.param_types;
    const R = info.return_type.?;
    return struct {
        fn memory(ctx: *Context) Caller {
            if (Context == zw.Caller) return .{ .bytes = if (ctx.memory()) |mem| mem.slice() else null };
            return .{ .bytes = if (ctx.mem_limit > 0) ctx.vm_base[0..ctx.mem_limit] else null };
        }
        fn call0(ctx: *Context) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c);
        }
        fn call1(ctx: *Context, p1: P[1].?) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1);
        }
        fn call2(ctx: *Context, p1: P[1].?, p2: P[2].?) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1, p2);
        }
        fn call3(ctx: *Context, p1: P[1].?, p2: P[2].?, p3: P[3].?) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1, p2, p3);
        }
        fn call4(ctx: *Context, p1: P[1].?, p2: P[2].?, p3: P[3].?, p4: P[4].?) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1, p2, p3, p4);
        }
        fn call5(ctx: *Context, p1: P[1].?, p2: P[2].?, p3: P[3].?, p4: P[4].?, p5: P[5].?) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1, p2, p3, p4, p5);
        }
        fn call6(ctx: *Context, p1: i32, p2: i32, p3: i32, p4: i32, p5: i32, p6: i32) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, p1, p2, p3, p4, p5, p6);
        }
        fn call8(ctx: *Context, op: i32, slot: i32, ptr: i32, len: i32, x: f32, y: f32, z: f32, w: f32) callconv(abi) R {
            var c = memory(ctx);
            return callback(&c, op, slot, ptr, len, x, y, z, w);
        }
        const call = @field(@This(), std.fmt.comptimePrint("call{d}", .{P.len - 1}));
    };
}

fn bind(linker: *zw.Linker, module: []const u8, name: []const u8, comptime callback: anytype) !void {
    const interp = Bridge(zw.Caller, .auto, callback);
    try linker.defineFunc(module, name, @TypeOf(interp.call), interp.call);
    if (@import("hop_options").jit) {
        const jit = Bridge(zw.Linker.JitRuntime, .c, callback);
        linker.entries.items[linker.entries.items.len - 1].payload.host_func.jit_dispatch = @intFromPtr(&jit.call);
    }
}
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
var kitchen_test = false;
var probe_mode: []const u8 = "";
extern fn probeRoInitialize() i32;
extern fn probeRoUninitialize() void;
var probeRoActive = false;
fn scenario(key: []const u8) bool {
    return eq(probe_mode, key);
}
fn noopAppearance(_: eb.SystemAppearance) void {}
fn probeObserve() !void {
    checkpoint("start probe");
    if (scenario("get")) {
        _ = try core.getSystemAppearance();
        checkpoint("got");
    } else if (scenario("set")) {
        try core.setSystemAppearanceChangeHandler(noopAppearance);
        checkpoint("registered");
    } else {
        if (scenario("apartment")) {
            const result = probeRoInitialize();
            std.debug.print("outer apartment {d}\n", .{result});
            probeRoActive = result >= 0;
        }
        appearance.watchMotion();
    }
    checkpoint("completed probe");
}
fn asyncProbe(_: ?*anyopaque) callconv(.c) void {
    probeObserve() catch |e| fatal(e);
    launch() catch |e| fatal(e);
}
fn checkpoint(comptime key: []const u8) void {
    if (kitchen_test) std.debug.print("checkpoint " ++ key ++ "\n", .{});
}
fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const guest_string = @import("guest_string.zig");

fn string(c: *Caller, offset: i32) ![]u8 {
    return guest_string.owned(a, c.bytes, offset);
}

fn fail() void {
    failed = true;
}

const thunder = @import("thunder.zig");
extern fn thunderUpload(data: [*]const thunder.Vertex, count: u32) bool;
var accepting_frame = false;
var animated = false;
var uses_scene_input = false;

extern fn thunderCreate(data: [*]const u8, bytes: u32, indices: [*]const u32, count: u32, width: u32, height: u32) i32;
extern fn thunderRelease(handle: i32) bool;
extern fn thunderIndexed(records: [*]const f32, count: u32, background: i32) bool;
extern fn thunderBegin() void;
extern fn thunderInput(channel: i32) f32;

// Marshal the f32 bits through i32 because the pinned zwasm host
// marshaler cannot widen float results to its internal value type.
extern fn thunderPass(op: i32, slot: i32, bytes: [*]const u8, len: i32, x: f32, y: f32, z: f32, w: f32) bool;

fn encodePass(c: *Caller, op: i32, slot: i32, ptr: i32, len: i32, x: f32, y: f32, z: f32, w: f32) void {
    if (failed or !accepting_frame or op < 0 or op > 7 or slot < 0 or slot > 7 or len < 0 or len > 8388608) return fail();
    for ([_]f32{ x, y, z, w }) |v| if (!std.math.isFinite(v)) return fail();
    const size = if (op == 0 or op == 3 or op == 6) len * 2 else len;
    const bytes = destination(c, ptr, size) orelse return fail();
    if (!thunderPass(op, slot, bytes.ptr, len, x, y, z, w)) return fail();
    if (op == 5) accepting_frame = false;
}

fn gpuInput(_: *Caller, channel: i32) i32 {
    if (channel == 5) return @bitCast(@as(f32, if (appearance.reducedMotion()) 1 else 0));
    const value = thunderInput(channel);
    return if (channel == 2) @intFromFloat(value) else @bitCast(value);
}

const Ray = opaque {};
const BatchScene = opaque {};
extern fn thunderBVHCreate([*]const u8, u32, [*]const u8, u32) ?*BatchScene;
extern fn thunderBVHDestroy(*BatchScene) void;
extern fn thunderBVHInstances(*BatchScene, [*]const u8, u32) c_int;
extern fn thunderBVHTrace(*BatchScene, [*]u8, u32) c_int;
extern fn thunderBVHBackend(*BatchScene) c_int;
const batch_rays = @import("hop_options").thunder;
var active_batch: ?*BatchScene = null;
extern fn thunderRayBackend() c_int;
extern fn thunderRaySupported() c_int;
extern fn thunderRayCreate([*]const u8, u32, [*]const u8, u32, [*]const u8, u32) ?*Ray;
extern fn thunderRayDestroy(*Ray) void;
extern fn thunderRayInstances(*Ray, [*]const u8, u32) c_int;
extern fn thunderRayPresent(*Ray, u32) c_int;
extern fn thunderRayDispatch(*Ray, u32) c_int;
extern fn thunderRayTransfer(*Ray, [*]u8, u32, c_int) c_int;

// This runner owns one guest. Never recycle handles across scene lifetimes.
const native_rays = @import("builtin").os.tag == .macos and @import("hop_options").thunder;
var active_ray: ?*Ray = null;
var ray_generation: i32 = 0;
fn releaseRay() void {
    if (native_rays) if (active_ray) |s| thunderRayDestroy(s);
    if (batch_rays) if (active_batch) |s| thunderBVHDestroy(s);
    active_batch = null;
    active_ray = null;
}

fn rayCreate(c: *Caller, ptr: i32, n: i32, ip: i32, m: i32, source: i32, length: i32) i32 {
    if (!batch_rays or active_batch != null or active_ray != null or ray_generation == std.math.maxInt(i32)) return 0;
    if (n < 3 or n > 1048576 or m < 3 or m > 3145728 or length < 0 or length > 1048576) return 0;
    const xyz = destination(c, ptr, n * 12) orelse return 0;
    const indices = destination(c, ip, m * 4) orelse return 0;

    if (@intFromPtr(xyz.ptr) % 4 != 0 or @intFromPtr(indices.ptr) % 4 != 0) return 0;
    if (length == 0) {
        active_batch = thunderBVHCreate(xyz.ptr, @intCast(n), indices.ptr, @intCast(m)) orelse return 0;
    } else if (native_rays) {
        const code = destination(c, source, length) orelse return 0;
        active_ray = thunderRayCreate(xyz.ptr, @intCast(n), indices.ptr, @intCast(m), code.ptr, @intCast(length)) orelse return 0;
    } else return 0;
    ray_generation += 1;
    return ray_generation;
}

fn rayCommand(c: *Caller, handle: i32, op: i32, ptr: i32, size: i32) i32 {
    if (!batch_rays) return 0;
    if (op == 7) return 1;
    if (op == 10 and native_rays) return thunderRayBackend();
    if (op == 0 and native_rays) return thunderRaySupported();
    if (active_batch) |s| {
        if (handle != ray_generation or size < 0) return 0;
        if (op == 1) {
            releaseRay();
            return 1;
        }
        if (op == 9) return thunderBVHBackend(s);
        const bytes = destination(c, ptr, size) orelse return 0;
        if (@intFromPtr(bytes.ptr) % 4 != 0) return 0;
        return switch (op) {
            3 => if (@rem(size, 48) == 0) thunderBVHInstances(s, bytes.ptr, @intCast(@divTrunc(size, 48))) else 0,
            8 => if (@rem(size, 32) == 0) thunderBVHTrace(s, bytes.ptr, @intCast(@divTrunc(size, 32))) else 0,
            else => 0,
        };
    }
    if (!native_rays) return 0;
    const s = active_ray orelse return 0;
    if (handle != ray_generation or size < 0) return 0;
    if (op == 1) {
        releaseRay();
        return 1;
    }
    if (op == 6) {
        if (!accepting_frame or failed or presenter.overlay) return 0;
        if (thunderRayPresent(s, @intCast(size)) == 0) return 0;
        accepting_frame = false;
        return 1;
    }
    if (op == 2) return thunderRayDispatch(s, @intCast(size));
    const buf = destination(c, ptr, size) orelse return 0;
    return switch (op) {
        3 => if (@rem(size, 48) == 0 and @intFromPtr(buf.ptr) % 4 == 0) thunderRayInstances(s, buf.ptr, @intCast(@divTrunc(size, 48))) else 0,
        4, 5 => thunderRayTransfer(s, buf.ptr, @intCast(size), @intFromBool(op == 4)),
        else => 0,
    };
}

fn gpuResource(c: *Caller, kind: i32, ptr: i32, n: i32, ip: i32, m: i32) i32 {
    if (kind > 0) {
        if (!thunderRelease(kind)) fail();
        return 0;
    }
    if (!accepting_frame or failed) return 0;
    const memory = c.bytes orelse return 0;
    const upload = thunder.UploadData.fromWasm(memory, kind, ptr, n, ip, m) catch {
        fail();
        return 0;
    };
    const handle = thunderCreate(upload.data.ptr, @intCast(upload.data.len), upload.indices.ptr, @intCast(upload.indices.len), upload.width, upload.height);
    if (handle <= 0) fail();
    return handle;
}

fn indexed(c: *Caller, ptr: i32, n: i32, background: i32) void {
    if (!accepting_frame or failed) return fail();
    accepting_frame = false;
    const memory = c.bytes orelse return fail();
    const records = thunder.drawsFromWasm(memory, ptr, n) catch return fail();
    if (!thunderIndexed(records.ptr, @intCast(n), background)) fail();
}

fn submit(c: *Caller, ptr: i32, count: i32) void {
    if (!accepting_frame) return fail();
    accepting_frame = false;
    const memory = c.bytes orelse return fail();
    const frame = thunder.Frame.fromWasm(memory, ptr, count) catch return fail();
    frame.submit(thunderUpload) catch fail();
}

export fn thunderFrame(slot: u32, dt: f32, aspect: f32, dx: f32, dy: f32, down: i32) bool {
    if (!@import("hop_options").thunder or !animated or failed) return false;
    guest.setFuel(50000000);
    const owner = presenter.owner(slot) orelse return false;
    const previous = children_ui.current;
    children_ui.current = owner;
    defer children_ui.current = previous;
    thunderBegin();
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

extern fn hopApplicationNames(dest: [*]u8, capacity: u32) i32;
extern fn hopLaunchApplication(name: [*]const u8, count: usize) void;

fn destination(c: *Caller, dest: i32, capacity: i32) ?[]u8 {
    if (dest < 0 or capacity < 0) return null;
    const mem = c.bytes orelse return null;
    const start: usize = @intCast(dest);
    const n: usize = @intCast(capacity);
    if (start > mem.len or n > mem.len - start) return null;
    return mem[start..][0..n];
}

fn applications(c: *Caller, dest: i32, capacity: i32) i32 {
    const out = destination(c, dest, capacity) orelse return 0;
    return hopApplicationNames(out.ptr, @intCast(out.len));
}

fn launchApplication(c: *Caller, p: i32) void {
    const name = string(c, p) catch return fail();
    defer a.free(name);
    hopLaunchApplication(name.ptr, name.len);
}

fn clipboardWriteText(c: *Caller, p: i32) void {
    const data = string(c, p) catch return fail();
    defer a.free(data);
    core.clipboardWriteText(data) catch fail();
}

fn openExternal(c: *Caller, p: i32) void {
    const url = string(c, p) catch return fail();
    defer a.free(url);
    if (!std.mem.startsWith(u8, url, "https://")) return;
    _ = core.openExternal(url) catch return fail();
}

fn storageAccess(c: *Caller, op: i32, p: i32, ptr: i32, len: i32) i32 {
    const path = string(c, p) catch {
        storage.discardListing();
        return -1;
    };
    defer a.free(path);
    const bytes = destination(c, ptr, len) orelse {
        storage.discardListing();
        return -1;
    };
    return storage.access(op, path, bytes) catch -1;
}

fn insights(c: *Caller, op: i32, p: i32, v: i32, ptr: i32, capacity: i32) i32 {
    const name = string(c, p) catch return 0;
    defer a.free(name);
    const value = string(c, v) catch return 0;
    defer a.free(value);
    const out = destination(c, ptr, capacity) orelse return 0;
    return @import("insights.zig").handle(&core, op, name, value, out) catch 0;
}

const trays = @import("trays.zig").Trays(Caller, struct {
    pub const backend = &core;
    pub const paths_ptr = &paths;
    pub const read = string;
    pub const output = destination;
    pub const dispatch = handleDispatch;
    pub const post = @import("loop.zig").tryPost;
    pub const pair = windowEvent;
    pub const findPair = pairExport;
    pub const running = &desktop_running;
});

const SystemHost = struct {
    pub const backend = &core;
    pub const tray = &tray_id;
    pub const read = string;
    pub const output = destination;
    pub fn dispatch(name: []const u8) void {
        ui.capi.lock();
        defer ui.capi.unlock();
        invoke(name) catch |err| std.log.err("Spark system callback {s}: {s}", .{ name, @errorName(err) });
    }
};
const system_api = @import("system.zig").System(Caller, SystemHost);
const notifications = @import("notifications.zig").Notifications(Caller, SystemHost);

fn asset(c: *Caller, p: i32, dest: i32, capacity: i32) i32 {
    const name = string(c, p) catch return 0;
    defer a.free(name);
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.indexOfAny(u8, part, "\\:") != null) return 0;
    }
    const path = std.fs.path.join(a, &.{ paths.resources_dir, "app", "assets", name }) catch return 0;
    defer a.free(path);
    const io = eb.defaultIo();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer file.close(io);
    const size = file.length(io) catch return 0;
    if (size > 8 << 20) return 0;
    if (capacity == 0) return @intCast(size);
    const out = destination(c, dest, capacity) orelse return 0;
    if (out.len != size) return 0;
    return @intCast(file.readPositionalAll(io, out, 0) catch return 0);
}

var window_frame: eb.Rect = .{ .x = 0, .y = 0, .width = 940, .height = 610 };
var topmost = false;
var translucent = false;
var pointer_passthrough = false;
extern fn hopEnablePointerPassthrough(window: *anyopaque, always_on_top: bool) bool;
fn pointerPassthrough(_: *Caller, enabled: i32) void {
    if (window_id == 0) pointer_passthrough = enabled != 0;
}
fn alwaysOnTop(_: *Caller, enabled: i32) void {
    topmost = enabled != 0;
}
fn transparent(_: *Caller, enabled: i32) void {
    translucent = enabled != 0;
}
fn setSize(_: *Caller, w: f32, h: f32) void {
    if (!(w >= 64 and w <= 8192 and h >= 64 and h <= 8192)) return fail();
    window_frame.width = w;
    window_frame.height = h;
}
const WindowAction = struct {
    kind: enum { minimize, maximize, restore, focus, center, fullscreen, resize, move, setTitle, notify },
    x: i32 = 0,
    y: i32 = 0,
    name: ?[]u8 = null,
    body: ?[]u8 = null,

    fn dispose(self: WindowAction) void {
        if (self.name) |v| a.free(v);
        if (self.body) |v| a.free(v);
    }
    fn post(self: WindowAction) void {
        const request = a.create(WindowAction) catch {
            self.dispose();
            return fail();
        };
        request.* = self;
        loop.post(0, request, perform);
    }
    fn perform(ptr: ?*anyopaque) callconv(.c) void {
        const self: *WindowAction = @ptrCast(@alignCast(ptr.?));
        defer a.destroy(self);
        defer self.dispose();
        self.apply() catch |err| std.log.warn("Spark {s}: {s}", .{ @tagName(self.kind), @errorName(err) });
    }
    fn apply(self: WindowAction) !void {
        if (self.kind == .notify) return core.showNotification(.{ .title = self.name.?, .body = self.body.? });
        if (window_id == 0) return;
        switch (self.kind) {
            .minimize => try core.minimizeWindow(window_id),
            .maximize => try core.maximizeWindow(window_id),
            .restore => {
                if (core.isWindowFullScreen(window_id)) try core.setWindowFullScreen(window_id, false);
                if (core.isWindowMaximized(window_id)) try core.unmaximizeWindow(window_id);
                try core.restoreWindow(window_id);
                try core.showWindow(window_id, !pointer_passthrough);
            },
            .center => try core.centerWindow(window_id),
            .focus => try core.activateWindow(window_id),
            .fullscreen => try core.setWindowFullScreen(window_id, self.x != 0),
            .resize => try core.setWindowSize(window_id, @floatFromInt(self.x), @floatFromInt(self.y)),
            .move => try core.setWindowPosition(window_id, @floatFromInt(self.x), @floatFromInt(self.y)),
            .setTitle => try core.setWindowTitle(window_id, self.name.?),
            .notify => unreachable,
        }
    }
};
fn minimize(_: *Caller) void {
    WindowAction.post(.{ .kind = .minimize });
}
fn maximize(_: *Caller) void {
    WindowAction.post(.{ .kind = .maximize });
}
fn restore(_: *Caller) void {
    WindowAction.post(.{ .kind = .restore });
}
fn center(_: *Caller) void {
    WindowAction.post(.{ .kind = .center });
}
fn focus(_: *Caller) void {
    WindowAction.post(.{ .kind = .focus });
}
fn fullscreen(_: *Caller, enabled: i32) void {
    WindowAction.post(.{ .kind = .fullscreen, .x = enabled });
}
fn move(_: *Caller, x: i32, y: i32) void {
    WindowAction.post(.{ .kind = .move, .x = x, .y = y });
}
fn resize(_: *Caller, w: i32, h: i32) void {
    if (w < 64 or h < 64 or w > 8192 or h > 8192) return fail();
    WindowAction.post(.{ .kind = .resize, .x = w, .y = h });
}
fn setTitle(c: *Caller, p: i32) void {
    WindowAction.post(.{ .kind = .setTitle, .name = string(c, p) catch return fail() });
}
fn notify(c: *Caller, p: i32, b: i32) void {
    const name = string(c, p) catch return fail();
    const body = string(c, b) catch {
        a.free(name);
        return fail();
    };
    WindowAction.post(.{ .kind = .notify, .name = name, .body = body });
}
fn displayRecord(d: eb.Display) [11]f64 {
    return .{ @floatFromInt(d.id), d.bounds.x, d.bounds.y, d.bounds.width, d.bounds.height, d.workArea.x, d.workArea.y, d.workArea.width, d.workArea.height, d.scaleFactor, @floatFromInt(@intFromBool(d.isPrimary)) };
}

const updates = @import("updates.zig");
const managed_updates = @import("managed_updates.zig");
var managed_controls = false;
var managed_tray = false;
var tray_command_visible = std.atomic.Value(bool).init(false);
const update_menu_supported = switch (@import("builtin").os.tag) {
    .macos, .windows, .linux => true,
    else => false,
};
extern fn hopInstallUpdates(*anyopaque, *const fn () callconv(.c) void) bool;
extern fn hopUpdateLabel([*:0]const u8) void;
var update_controller: managed_updates.Controller = .{};
var update_action_posted = std.atomic.Value(bool).init(false);
var update_poll_posted = false;

const UpdateHost = struct {
    core: *eb.Core,

    pub fn arm(_: @This()) bool {
        if (!update_poll_posted) update_poll_posted = loop.tryPost(500, null, pollUpdate);
        return update_poll_posted;
    }
    pub fn canRestart(_: @This()) bool {
        // A secondary window may have its own close guard. Let the app
        // close those windows itself before authorizing a restart.
        return !quit_posted and !lifecycle.active() and quit_handler == null and !windows.hasChildren();
    }
    pub fn quit(_: @This()) void {
        // The poll is already on the event thread, outside the guest.
        deliverQuit(null);
    }
};

fn driveUpdate(click: bool) void {
    if (quit_posted) return;
    const previous = update_controller.label();
    update_controller.run(UpdateHost{ .core = &core }, click);
    const next = update_controller.label();
    if (update_menu_supported and !eq(previous, next)) {
        hopUpdateLabel(next.ptr);
        if (managed_tray) {
            dirty = true;
            refresh() catch std.log.warn("Could not refresh the Updates command", .{});
        }
    }
}

fn pollUpdate(_: ?*anyopaque) callconv(.c) void {
    update_poll_posted = false;
    driveUpdate(false);
}

fn openUpdates(_: ?*anyopaque) callconv(.c) void {
    defer update_action_posted.store(false, .release);
    driveUpdate(true);
}

// Defer modal dialogs until the native menu has returned.
fn queueUpdates() callconv(.c) void {
    if (update_action_posted.swap(true, .acq_rel)) return;
    if (!loop.tryPost(0, null, openUpdates)) update_action_posted.store(false, .release);
}

fn wantsUpdates() bool {
    if (!updates_ready) return false;
    const bytes = read("build.json") catch return false;
    defer a.free(bytes);
    return managed_updates.enabled(a, bytes, &core);
}

var updates_ready = false;

fn updater(c: *Caller, action: i32, operation_ptr: i32, approval_ptr: i32, ptr: i32, capacity: i32) i32 {
    if (!updates_ready) return 0;
    if (action == 0) return 1;
    if (capacity != 16384) return -1;
    const out = destination(c, ptr, capacity) orelse return -1;
    const operation = string(c, operation_ptr) catch return -1;
    defer a.free(operation);
    const approval = string(c, approval_ptr) catch return -1;
    defer a.free(approval);
    return updates.handle(&core, action, operation, approval, out) catch -1;
}

fn displays(c: *Caller, ptr: i32, capacity: i32, primary: i32) i32 {
    if (capacity < 1 or capacity > 32) return 0;
    const stride = 11 * @sizeOf(f64);
    const out = destination(c, ptr, capacity * stride) orelse return 0;
    if (primary != 0) {
        const record = displayRecord(core.getPrimaryDisplay() catch return 0);
        @memcpy(out[0..stride], std.mem.asBytes(&record));
        return 1;
    }
    const list = core.getAllDisplays() catch return 0;
    defer a.free(list);
    const count = @min(list.len, @as(usize, @intCast(capacity)));
    for (list[0..count], 0..) |display, i| {
        const record = displayRecord(display);
        @memcpy(out[i * stride ..][0..stride], std.mem.asBytes(&record));
    }
    return @intCast(count);
}

const windows = @import("windows.zig");
const display_commands = @import("display_commands.zig");
const display_changes = display_commands.Changes(DesktopHost);
const power = @import("power.zig").Power(DesktopHost);
const appearance = @import("appearance.zig").Appearance(DesktopHost);
const views = @import("views.zig");
const children_ui = @import("child_ui.zig");
var handler_names: std.ArrayList(*const []const u8) = .empty;

fn browserView(c: *Caller, op: i32, id: i32, arg: i32, param: i32) i32 {
    const payload = string(c, arg) catch {
        // A malformed or oversized initial policy must also prevent the
        // queued first navigation if the guest ignores the false result.
        if (op == 24) _ = views.command(24, id, "", param);
        return 0;
    };
    defer a.free(payload);
    return views.command(op, id, payload, param);
}
fn browserViewOutput(c: *Caller, op: i32, id: i32, handler_ptr: i32, settings: i32) i32 {
    if (!desktop_running) return if (op == 0) 0 else -2;
    if (op == 0) return views.outputs.capabilities(id);
    if (op == -1) return views.outputs.cancel(id);
    const bytes: []const u8 = if (settings == 0) &.{} else destination(c, settings, 48) orelse return -5;
    return views.outputs.request(id, op, pairName(c, handler_ptr) orelse return -5, bytes, windowEvent);
}
fn browserViewEvent(c: *Caller, id: i32, field: i32, ptr: i32, cap: i32) i32 {
    return views.event(id, field, destination(c, ptr, cap) orelse return 0);
}
fn handleDispatch(action: []const u8, handle: i32) void {
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32) void, action).call(.{handle}) catch |err| {
        std.log.err("Spark desktop callback {s}: {s}", .{ action, @errorName(err) });
        return;
    };
    refresh() catch |err| fatal(err);
}

fn powerCommand(c: *Caller, op: i32, arg: i32, text_ptr: i32) i32 {
    if (!desktop_running) return -2;
    if (op == 0) return power.snapshot(destination(c, arg, 7) orelse return -5);
    if (op == 3) return power.release(arg);
    const payload = string(c, text_ptr) catch return -5;
    defer a.free(payload);
    if (op == 2) return power.acquire(arg, payload);
    if (op != 1) return -5;
    return power.listen(noArgHandler(payload) catch return -5);
}

fn noArgHandler(payload: []const u8) !?[]const u8 {
    if (payload.len == 0) return null;
    for (handler_names.items) |item| {
        if (eq(payload, item.*) and DesktopHost.validLaunchHandler(item.*)) return item.*;
    }
    return error.InvalidArgument;
}

fn windowCommand(c: *Caller, op: i32, handle: i32, text_ptr: i32, x: i32, y: i32) i32 {
    if (op == 33) return appearance.snapshot(destination(c, x, y) orelse return 0);
    if (op == 24) return windows.listWindowIds(destination(c, x, y) orelse return 0);
    if (op >= 29 and op <= 31) {
        const len = display_commands.bufferSize(op, y) orelse return 0;
        return display_commands.geometry(&core, op, destination(c, x, len) orelse return 0);
    }
    const payload = string(c, text_ptr) catch return if (op == 0) -1 else 0;
    defer a.free(payload);
    if (op == 28 or op == 34) {
        const action = noArgHandler(payload) catch return 0;
        if (op == 34) {
            appearance.listen(action) catch return 0;
        } else display_changes.listen(action) catch return 0;
        return 1;
    }
    if (op >= 25 and op <= 27 and payload.len != 0 and !validPairHandler(payload)) return 0;
    const data = switch (op) {
        16, 23 => destination(c, x, 32),
        22, 25 => destination(c, x, 16),
        else => null,
    };
    return windows.command(op, handle, payload, x, y, data);
}

fn windowEvent(action: []const u8, handle: i32, event: i32) void {
    _ = dispatchPair(action, handle, event);
}

fn dispatchPair(action: []const u8, handle: i32, event: i32) bool {
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32, i32) void, action).call(.{ handle, event }) catch |err| {
        std.log.err("Spark window callback {s}: {s}", .{ action, @errorName(err) });
        return false;
    };
    refresh() catch |err| fatal(err);
    return true;
}

fn pairName(c: *Caller, ptr: i32) ?[]const u8 {
    const name = string(c, ptr) catch return null;
    defer a.free(name);
    return pairExport(name);
}

fn pairExport(name: []const u8) ?[]const u8 {
    for (handler_names.items) |item| {
        if (eq(name, item.*) and validPairHandler(item.*)) return item.*;
    }
    return null;
}

const file_drag = @import("file_drag.zig");
const drags = file_drag.Drag(struct {
    pub const backend = &core;
    pub fn resolve(guest_id: i32) ?file_drag.Owner {
        const owner = windows.resolve(guest_id) orelse return null;
        const view = if (guest_id == 0)
            (if (mounted and window_id == owner and view_id != 0) view_id else return null)
        else
            children_ui.mountedView(guest_id, owner) orelse return null;
        return .{ .guest = guest_id, .window = owner, .view = view };
    }
    pub fn currentGuest() i32 {
        return children_ui.current;
    }
    pub fn dispatch(owner: i32, name: []const u8, id: i32, result: i32) bool {
        const previous = children_ui.current;
        children_ui.current = owner;
        defer children_ui.current = previous;
        return dispatchPair(name, id, result);
    }
});

fn fileDrag(c: *Caller, op: i32, id: i32, ptr: i32, size: i32, handler_ptr: i32) i32 {
    if (!desktop_running) return -2;
    const bytes = destination(c, ptr, size) orelse return -5;
    if (op >= 0 and op <= 7) return drags.enqueue(op, id, pairName(c, handler_ptr) orelse return -5, bytes);
    return drags.access(op, id, bytes, if (op == 10) pairName(c, handler_ptr) orelse return -5 else "");
}

const saves = @import("save_as.zig");
fn saveAs(c: *Caller, op: i32, id: i32, ptr: i32, size: i32, handler_ptr: i32) i32 {
    if (!desktop_running) return -2;
    const bytes = destination(c, ptr, size) orelse return -5;
    if (op != 0) return saves.command(op, id, bytes);
    const action = pairName(c, handler_ptr) orelse return -5;
    return saves.start(&core, saveEvent, id, bytes, action);
}

fn saveEvent(action: []const u8, id: i32, result: i32) void {
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32, i32) void, action).call(.{ id, result }) catch |err| {
        _ = saves.command(3, id, &.{});
        std.log.err("Spark save callback: {s}", .{@errorName(err)});
        return;
    };
    refresh() catch |err| fatal(err);
}

fn validPairHandler(action: []const u8) bool {
    const sig = guest.exportFuncSig(action) orelse return false;
    if (aot) return eq(sig, "vii");
    return sig.results.len == 0 and sig.params.len == 2 and sig.params[0] == .i32 and sig.params[1] == .i32;
}

fn windowCleanup(native: u32) void {
    drags.close(native);
    saves.closeWindow(native);
    if (native == window_id) window_id = 0;
    children_ui.removeForWindow(native);
    @import("views.zig").removeForWindow(native);
}

fn windowFrame(c: *Caller, ptr: i32) i32 {
    if (window_id == 0) return 0;
    const out = destination(c, ptr, 4 * @sizeOf(f64)) orelse return 0;
    const frame = core.getWindowFrame(window_id) catch return 0;
    const values = [4]f64{ frame.x, frame.y, frame.width, frame.height };
    @memcpy(out, std.mem.asBytes(&values));
    return 1;
}

fn cursorPoint(c: *Caller, ptr: i32) i32 {
    const out = destination(c, ptr, 2 * @sizeOf(f64)) orelse return 0;
    const cursor = core.getCursorScreenPoint() catch return 0;
    const values = [2]f64{ cursor.x, cursor.y };
    @memcpy(out, std.mem.asBytes(&values));
    return 1;
}

const network = @import("network.zig");

fn httpRequest(c: *Caller, method: i32, url: i32, handler_ptr: i32, body: i32, headers: i32) i32 {
    var fields: [5][]u8 = undefined;
    for ([_]i32{ method, url, handler_ptr, body, headers }, 0..) |ptr, i| {
        fields[i] = string(c, ptr) catch {
            for (fields[0..i]) |field| a.free(field);
            return 0;
        };
    }
    return network.start(eb.defaultIo(), fields, httpComplete);
}

fn httpComplete(action: []const u8, id: i32) void {
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32) void, action).call(.{id}) catch |err| {
        network.release(id);
        std.log.err("Spark HTTP callback: {s}", .{@errorName(err)});
    };
}

fn httpStatus(_: *Caller, id: i32) i32 {
    return (network.get(id) orelse return 0).code;
}

fn httpRead(c: *Caller, id: i32, ptr: i32, capacity: i32) i32 {
    const req = network.get(id) orelse return 0;
    if (capacity != 0) {
        const out = destination(c, ptr, capacity) orelse return 0;
        if (out.len != req.length) return 0;
        @memcpy(out, req.buffer[0..req.length]);
    }
    return @intCast(req.length);
}

// Only the local desktop guest imports this function. BrowserView messages
// and component guests have no sidecar binding.
const sidecars = @import("sidecars.zig");
var desktop_running = false;

fn sidecar(c: *Caller, op: i32, id: i32, ptr: i32, size: i32, value: i32) i32 {
    if (!desktop_running) return -2;
    const bytes = destination(c, ptr, size) orelse return -5;
    if (op == 1) {
        const action = string(c, value) catch return -5;
        defer a.free(action);
        if (guest.exportFuncSig(action) == null) return -5;
        if (!sidecars.init(&core, sidecarEvent)) return -1;
        return sidecars.start(bytes, action);
    }
    return sidecars.command(op, id, value, bytes);
}

fn sidecarEvent(action: []const u8, id: i32, event: sidecars.Event, status: i32, kind: u32, code: u32) void {
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32, i32, i32, i32, i32) void, action).call(.{ id, @backingInt(event), status, @bitCast(kind), @bitCast(code) }) catch |err| {
        // A trapped handler cannot drain output. Release its helper off-thread.
        _ = sidecars.command(3, id, 0, &.{});
        std.log.err("Spark sidecar callback: {s}", .{@errorName(err)});
        return;
    };
    refresh() catch |err| fatal(err);
}

const sockets = @import("sockets.zig");
var socket_wake = sockets.Wake{};
var socket_stopped = std.atomic.Value(bool).init(false);
var socket_retry = std.atomic.Value(bool).init(false);
var checking_socket_posts = false;
const windows_host = @import("builtin").os.tag == .windows;

fn socketConnect(c: *Caller, p: i32, action: i32) i32 {
    const url = string(c, p) catch return 0;
    defer a.free(url);
    const name = string(c, action) catch return 0;
    defer a.free(name);
    const id = sockets.connectNotifying(eb.defaultIo(), url, name, notifySockets);
    if (windows_host and id != 0 and !checking_socket_posts) {
        checking_socket_posts = true;
        loop.post(1000, null, retrySocketPosts);
    }
    return id;
}

fn socketClose(_: *Caller, id: i32) void {
    sockets.close(id);
}

fn socketWrite(c: *Caller, id: i32, ptr: i32, len: i32, binary: i32) i32 {
    const bytes = destination(c, ptr, len) orelse return 0;
    return @intFromBool(sockets.write(id, bytes, binary != 0));
}

fn socketRead(c: *Caller, id: i32, ptr: i32, capacity: i32) i32 {
    const data = sockets.read(id);
    if (capacity != 0) {
        const dest = destination(c, ptr, capacity) orelse return 0;
        if (dest.len != data.len) return 0;
        @memcpy(dest, data);
    }
    return @intCast(data.len);
}

fn notifySockets() void {
    if (socket_wake.signal()) scheduleSockets();
}

fn scheduleSockets() void {
    if (socket_stopped.load(.acquire)) return;
    if (windows_host) {
        // A worker must never install a Win32 timer on its own thread.
        if (!loop.tryPost(0, null, pollSockets)) socket_retry.store(true, .release);
    } else loop.post(0, null, pollSockets);
}

fn retrySocketPosts(_: ?*anyopaque) callconv(.c) void {
    if (socket_stopped.load(.acquire)) return;
    if (socket_retry.swap(false, .acq_rel)) pollSockets(null);
    if (sockets.hasConnections() or socket_wake.begin() != 0) {
        loop.post(1000, null, retrySocketPosts);
    } else checking_socket_posts = false;
}

fn pollSockets(_: ?*anyopaque) callconv(.c) void {
    if (socket_stopped.load(.acquire)) return;
    const pending = socket_wake.begin();
    ui.capi.lock();
    _ = sockets.pump(socketEvent);
    ui.capi.unlock();
    if (socket_wake.finish(pending)) scheduleSockets();
}

fn socketEvent(action: []const u8, id: i32, event: i32) void {
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32, i32) void, action).call(.{ id, event }) catch |err| {
        sockets.close(id);
        std.log.err("Spark socket callback: {s}", .{@errorName(err)});
    };
    refresh() catch |err| fatal(err);
}

fn httpRelease(_: *Caller, id: i32) void {
    network.release(id);
}

// Only the local desktop guest can call these imports. The handler name
// must be a real export, never an address retained from guest memory.
const lifecycle = @import("lifecycle.zig").Lifecycle(struct {
    pub const backend = &core;
    pub const dispatch = DesktopHost.dispatch;
    pub fn ask() bool {
        const name = quit_handler orelse return lifecycle.approveQuit();
        const action = a.dupe(u8, name) catch return false;
        defer a.free(action);
        ui.capi.lock();
        defer ui.capi.unlock();
        invoke(action) catch return false;
        return true;
    }
});
fn appLifecycle(c: *Caller, op: i32, ptr: i32, len: i32, handler_ptr: i32) i32 {
    if (!desktop_running) return -2;
    switch (op) {
        0...2 => return lifecycle.login(op, destination(c, ptr, len) orelse return -5),
        3 => {
            if (quit_posted) return -9;
            const json = destination(c, ptr, len) orelse return -5;
            const name = string(c, handler_ptr) catch return -5;
            defer a.free(name);
            const action = for (handler_names.items) |item| {
                if (eq(name, item.*)) break item.*;
            } else return -5;
            const sig = guest.exportFuncSig(action) orelse return -5;
            if (aot) {
                if (!eq(sig, "vi")) return -5;
            } else if (sig.results.len != 0 or sig.params.len != 1 or sig.params[0] != .i32) return -5;
            return lifecycle.request(json, action);
        },
        4 => return lifecycle.deferApproval(),
        5 => return lifecycle.cancel(),
        else => return -5,
    }
}

var quit_handler: ?[]u8 = null;
var last_window_override: ?bool = null;
fn onQuitRequested(c: *Caller, p: i32) void {
    const name = string(c, p) catch return fail();
    if (quit_handler) |old| a.free(old);
    quit_handler = if (name.len == 0) null else name;
    if (name.len == 0) a.free(name);
    core.setQuitRequestedHandler(if (quit_handler != null) requestExit else null) catch fail();
}
fn requestExit() callconv(.c) void {
    loop.post(0, null, deliverQuit);
}
fn requestQuit(_: *Caller) void {
    requestExit();
}
fn deliverQuit(_: ?*anyopaque) callconv(.c) void {
    if (lifecycle.active()) return;
    if (quit_handler) |name| {
        const action = a.dupe(u8, name) catch return fail();
        defer a.free(action);
        DesktopHost.dispatch(action, null);
    } else quitApp(null);
}
fn exitOnLastWindow(_: *Caller, enabled: i32) void {
    last_window_override = enabled != 0;
    core.setExitOnLastWindowClosed(enabled != 0) catch fail();
}
var app_info: eb.AppInfo = .{ .identifier = "dev.electrobun.hello-spark", .name = "Hello Spark", .channel = "dev" };
var app_version: []const u8 = "";

fn buildInfo(c: *Caller, field: i32, ptr: i32, cap: i32) i32 {
    const value = switch (field) {
        0 => app_info.channel,
        1 => app_info.identifier,
        2 => app_info.name,
        3 => app_version,
        4 => @as([]const u8, switch (@import("builtin").os.tag) {
            .macos => "macos",
            .windows => "windows",
            .linux => "linux",
            else => "unknown",
        }),
        5 => @as([]const u8, if (@import("builtin").cpu.arch == .aarch64) "arm64" else "x64"),
        else => return 0,
    };
    if (cap == 0) return @intCast(value.len);
    const out = destination(c, ptr, cap) orelse return 0;
    if (value.len > out.len) return 0;
    @memcpy(out[0..value.len], value);
    return @intCast(value.len);
}

fn installationId(c: *Caller, ptr: i32, cap: i32) i32 {
    const out = destination(c, ptr, cap) orelse return 0;
    const id = (core.getInstallationId() catch return 0) orelse return 0;
    defer a.free(id);
    if (id.len > out.len) return 0;
    @memcpy(out[0..id.len], id);
    return @intCast(id.len);
}
fn captureRegion(c: *Caller, x: i32, y: i32, w: i32, h: i32, ptr: i32) i32 {
    if (w <= 0 or h <= 0 or @as(i64, w) * h > 2097152 or accepting_frame) return 0;
    const out = destination(c, ptr, w * h * 4) orelse return 0;
    const rgba = core.captureScreenRegion(.{ .x = @floatFromInt(x), .y = @floatFromInt(y), .width = @floatFromInt(w), .height = @floatFromInt(h) }) catch return 0;
    defer a.free(rgba);
    if (out.len != rgba.len) return 0;
    @memcpy(out, rgba);
    return 1;
}
fn dockIcon(_: *Caller, command: i32) i32 {
    if (@import("builtin").os.tag != .macos) return 0;
    if (command == 2) return @intFromBool(core.isDockIconVisible());
    core.setDockIconVisible(command != 0) catch return 0;
    return 1;
}

var quit_posted = false;
fn quit(_: *Caller) void {
    if (lifecycle.approveQuit()) return;
    lifecycle.shutdown();
    quit_posted = true;
    loop.post(0, null, quitApp);
}
fn quitApp(_: ?*anyopaque) callconv(.c) void {
    if (kitchen_test) {
        if (failed or (!mounted and !windows.hasOpenChildren() and tray_id == 0 and !trays.hasTrays())) fatal(error.IncompleteKitchenTest);
        std.debug.print("Spark guest quit requested\n", .{});
    }
    core.stopEventLoop() catch |e| fatal(e);
}

fn clipboardReadText(c: *Caller, ptr: i32, capacity: i32) i32 {
    const out = destination(c, ptr, capacity) orelse return 0;
    const data = (core.clipboardReadText() catch return 0) orelse return 0;
    defer a.free(data);
    if (data.len > out.len) return 0;
    @memcpy(out[0..data.len], data);
    return @intCast(data.len);
}
fn clipboardImage(c: *Caller, write: i32, ptr: i32, capacity: i32) i32 {
    if (capacity < 0 or capacity > 16 << 20) return 0;
    const bytes = destination(c, ptr, capacity) orelse return 0;
    if (write != 0) {
        if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return 0;
        const put = core.lib.lookup(*const fn (*const anyopaque, usize) callconv(.c) void, "clipboardWriteImage") orelse return 0;
        put(bytes.ptr, bytes.len);
        return 1;
    }
    const copy = core.lib.lookup(*const fn (?[*]u8, usize) callconv(.c) usize, "clipboardCopyPNG") orelse return 0;
    return @intCast(copy(if (capacity == 0) null else bytes.ptr, bytes.len));
}
var images: @import("images.zig").Images = .{};
fn nativeImage(c: *Caller, op: i32, id: i32, x: i32, y: i32, width: i32, height: i32) i32 {
    if (!desktop_running) return -2;
    return images.command(&core, trays.owns, c.bytes orelse return -5, op, id, x, y, width, height);
}

const rich_clipboard = @import("clipboard.zig");
fn clipboardReadHTML(c: *Caller, ptr: i32, capacity: i32) i32 {
    return rich_clipboard.read(&core, destination(c, ptr, capacity) orelse return -1);
}
fn clipboardWriteHTML(c: *Caller, html: i32, html_len: i32, text_ptr: i32, text_len: i32, png: i32, png_len: i32) i32 {
    return rich_clipboard.write(&core, c.bytes orelse return 0, html, html_len, text_ptr, text_len, png, png_len);
}

fn clipboardClear(_: *Caller) void {
    core.clipboardClear() catch fail();
}

fn showMain(_: ?*anyopaque) callconv(.c) void {
    onTray(0, "@show");
}
fn hideMain(_: ?*anyopaque) callconv(.c) void {
    core.hideWindow(window_id) catch return;
}
fn showApp(_: *Caller) void {
    loop.post(0, null, showMain);
}
fn hideApp(_: *Caller) void {
    loop.post(0, null, hideMain);
}
const DesktopHost = struct {
    pub const backend = &core;
    pub const handlers = &handler_names;
    pub const id = &window_id;
    pub const read = string;
    pub const output = destination;
    pub const invalid = fail;

    pub fn validLaunchHandler(name: []const u8) bool {
        const sig = guest.exportFuncSig(name) orelse return false;
        if (aot) return eq(sig, "v");
        return sig.params.len == 0 and sig.results.len == 0;
    }

    pub fn dispatch(name: []const u8, value: ?i32) void {
        ui.capi.lock();
        defer ui.capi.unlock();
        if (value) |v| {
            guest.setFuel(50000000);
            guest.typedFunc(fn (i32) void, name).call(.{v}) catch |err| {
                std.log.err("Spark desktop callback {s}: {s}", .{ name, @errorName(err) });
                if (kitchen_test) fatal(err);
                return;
            };
            refresh() catch |err| fatal(err);
        } else invoke(name) catch |err| {
            std.log.err("Spark desktop callback {s}: {s}", .{ name, @errorName(err) });
            if (kitchen_test) fatal(err);
        };
    }
};
const desktop = @import("desktop.zig").Desktop(Caller, DesktopHost);
const sessions = @import("sessions.zig").Sessions(Caller, DesktopHost);
const launches = @import("launch.zig").Launch(Caller, DesktopHost, desktop);

extern fn hopSampleColor(callback: *const fn (i32) callconv(.c) void) void;
var sample_action: ?[]u8 = null;
fn sampleColor(c: *Caller, p: i32) void {
    if (!mounted or sample_action != null) return;
    sample_action = string(c, p) catch return fail();
    loop.post(0, null, beginSample);
}
fn beginSample(_: ?*anyopaque) callconv(.c) void {
    if (@import("builtin").os.tag == .macos) return hopSampleColor(deliverColor);
    const point = core.getCursorScreenPoint() catch return deliverColor(-1);
    const bytes = core.captureScreenRegion(.{ .x = point.x, .y = point.y, .width = 1, .height = 1 }) catch return deliverColor(-1);
    defer a.free(bytes);
    deliverColor((@as(i32, bytes[0]) << 16) | (@as(i32, bytes[1]) << 8) | bytes[2]);
}
fn deliverColor(rgb: i32) callconv(.c) void {
    const action = sample_action orelse return;
    sample_action = null;
    defer a.free(action);
    if (rgb < 0) return;
    ui.capi.lock();
    defer ui.capi.unlock();
    guest.setFuel(50000000);
    guest.typedFunc(fn (i32) void, action).call(.{rgb}) catch |err| std.log.err("Hop color: {s}", .{@errorName(err)});
}

fn openWindow(c: *Caller, p: i32, url: i32) void {
    const name = string(c, p) catch return fail();
    const address = string(c, url) catch {
        a.free(name);
        return fail();
    };
    surfaces.Request.post(.{ .action = .open, .name = name, .url = address });
}
fn closeWindow(c: *Caller, p: i32) void {
    surfaces.Request.post(.{ .action = .close, .name = string(c, p) catch return fail() });
}
fn navigate(c: *Caller, p: i32) void {
    surfaces.Request.post(.{ .action = .navigate, .url = string(c, p) catch return fail() });
}
fn back(_: *Caller) void {
    surfaces.Request.post(.{ .action = .back });
}
fn forward(_: *Caller) void {
    surfaces.Request.post(.{ .action = .forward });
}
fn reload(_: *Caller) void {
    surfaces.Request.post(.{ .action = .reload });
}
var mounted = false;
fn setValue(c: *Caller, p: i32, v: i32) void {
    if (!mounted or accepting_frame) return;
    var key: guest_string.Temporary = .{};
    defer key.deinit(a);
    const name = key.decode(a, c.bytes, p) catch return fail();
    const id = mount.ui.doc.elementById(name);
    if (id == ui.dom.null_id) return;
    var input: guest_string.Temporary = .{};
    defer input.deinit(a);
    const value = input.decode(a, c.bytes, v) catch return fail();
    mount.ui.ix.setValue(id, value) catch fail();
}

fn readValue(c: *Caller, p: i32, dest: i32, capacity: i32) i32 {
    if (!mounted or accepting_frame or dest < 0 or capacity < 0) return 0;
    var key: guest_string.Temporary = .{};
    defer key.deinit(a);
    const name = key.decode(a, c.bytes, p) catch return 0;
    const id = mount.ui.doc.elementById(name);
    if (id == ui.dom.null_id) return 0;
    const bytes = mount.ui.ix.value(id);
    const out = destination(c, dest, capacity) orelse return 0;
    if (bytes.len > out.len) return 0;
    @memcpy(out[0..bytes.len], bytes);
    return @intCast(bytes.len);
}

// Frame exports can change reactive values outside the GPU UI event loop.
// The outermost unlock schedules a repaint when the document changed.
fn text(c: *Caller, p: i32, v: i32) void {
    var key: guest_string.Temporary = .{};
    defer key.deinit(a);
    const name = key.decode(a, c.bytes, p) catch return fail();
    var input: guest_string.Temporary = .{};
    defer input.deinit(a);
    const value = input.decode(a, c.bytes, v) catch return fail();
    ui.capi.lock();
    defer ui.capi.unlock();
    _ = rt.defineValue(scope, name, .{ .string = value }) catch return fail();
}

fn signal(c: *Caller, p: i32, v: f64) void {
    var key: guest_string.Temporary = .{};
    defer key.deinit(a);
    const name = key.decode(a, c.bytes, p) catch return fail();
    ui.capi.lock();
    defer ui.capi.unlock();
    _ = rt.defineValue(scope, name, .{ .number = v }) catch return fail();
    if (smoke) std.debug.print("signal {s}={d}\n", .{ name, v });
}

fn abortGuest(_: *Caller, _: i32, _: i32, _: i32, _: i32) void {
    fail();
}

fn refresh() !void {
    if (tray_id == 0 or !dirty) return;
    const set = core.lib.lookup(*const fn (u32, [*:0]const u8) callconv(.c) void, "setTrayMenu") orelse return error.NoTrayMenu;
    const command = if (managed_tray) try managed_updates.insertTrayCommand(a, &items, update_controller.label()) else null;
    const json = blk: {
        defer if (command) |index| {
            _ = items.orderedRemove(index);
        };
        break :blk try std.json.Stringify.valueAlloc(a, items.items, .{});
    };
    defer a.free(json);
    const z = try std.fmt.allocPrintSentinel(a, "{s}", .{json}, 0);
    defer a.free(z);
    tray_command_visible.store(command != null, .release);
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
    if (eq(name, managed_updates.tray_action) and tray_command_visible.load(.acquire)) return queueUpdates();
    if (eq(name, "@quit")) {
        if (quit_handler != null) return requestExit();
        // The native loop schedules shutdown on this same main queue.
        core.stopEventLoop() catch |e| fatal(e);
        return;
    }
    if (name.len == 0) return;
    if (eq(name, "@show")) {
        // Activating a visible HWND does not restore it from the taskbar.
        if (@import("builtin").os.tag == .windows and core.isWindowMinimized(window_id))
            core.restoreWindow(window_id) catch |e| fatal(e);
        core.showWindow(window_id, !pointer_passthrough) catch |e| fatal(e);
        return;
    }
    ui.capi.lock();
    defer ui.capi.unlock();
    invoke(name) catch |e| fatal(e);
}

fn fatal(e: anyerror) noreturn {
    std.debug.print("Hop failed: {s}\n", .{@errorName(e)});
    sidecars.abortHelpers();
    std.process.exit(1);
}

fn resource(name: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ paths.resources_dir, name }, 0);
}

fn read(name: []const u8) ![]u8 {
    const path = try resource(name);
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(eb.defaultIo(), path, a, .limited(16 << 20));
}

fn installTray() !void {
    if (show.len > 0) {
        if (title.len > 0) try items.insert(a, 0, .{ .label = show, .action = "@show" });
        try items.append(a, .{ .label = "Quit", .action = "@quit" });
        const icon = if (@import("builtin").os.tag == .windows) "icon.ico" else "icon.png";
        tray_id = core.symbols.create_tray("", (try resource(icon)).ptr, false, 22, 22, onTray);
        if (tray_id == 0 and (title.len == 0 or @import("builtin").os.tag == .macos)) return error.NoTray;
        managed_tray = managed_controls and tray_id != 0 and (title.len == 0 or translucent);
        dirty = true;
        try refresh();
    }
}

fn launch() !void {
    checkpoint("launch");
    try core.setExitOnLastWindowClosed(true);
    if (uses_scene_input and animated and !scenario("async") and !scenario("late")) {
        checkpoint("observe");
        try probeObserve();
        checkpoint("observed");
    }
    surfaces.init(&core);
    windows.init(&core, windowEvent, windowCleanup, if (@import("hop_options").thunder) presenter.blurSceneInput else null);
    views.init(&core, handleDispatch);
    checkpoint("start");
    try invoke("start");
    if (quit_posted and launches.forwarded) return; // Secondary callers can exit before creating a primary window.
    const tray_app = show.len != 0 or trays.hasTrays();
    if (title.len == 0 and (tray_app or windows.hasChildren())) {
        if (tray_app and last_window_override == null) try core.setExitOnLastWindowClosed(false);
        checkpoint("tray");
        try installTray();
        checkpoint("notify");
        desktop.didMount();
        std.debug.print("Hop {s} ready\n", .{if (tray_app) "tray" else "windows"});
        if (smoke) onTray(0, "@quit");
        return;
    }
    const frame = window_frame;
    checkpoint("window");
    window_id = try core.createWindow(.{ .callbacks = windows.callbacks, .title = title, .frame = frame, .centered = true, .hidden = pointer_passthrough, .transparent = translucent, .style = if (translucent) .{ .borderless = true, .titled = false, .closable = false, .miniaturizable = false, .resizable = false } else .{}, .title_bar_style = if (translucent) "hidden" else "default" });
    if (scenario("late")) try probeObserve();
    checkpoint("primary");
    windows.attachPrimary(window_id);
    if (pointer_passthrough) {
        // Never show a click-blocking overlay if a platform lacks support.
        const GetWindow = *const fn (u32) callconv(.c) ?*anyopaque;
        const get = core.lib.lookup(GetWindow, "getWindowPointer") orelse return error.PointerPassthroughUnavailable;
        const native = get(window_id) orelse return error.NoWindow;
        if (!hopEnablePointerPassthrough(native, topmost)) return error.PointerPassthroughUnavailable;
        try core.showWindow(window_id, false);
    }
    // The Win32 passthrough path sets the level without activating the overlay.
    if (topmost and !(pointer_passthrough and @import("builtin").os.tag == .windows))
        try core.setWindowAlwaysOnTop(window_id, true);
    checkpoint("view");
    view_id = try core.createWGPUView(.{ .window_id = window_id, .frame = frame, .auto_resize = true });
    checkpoint("pointer");
    const view = (try core.getWGPUViewPointer(view_id)) orelse return error.NoView;
    // NativeWrapper queues CAMetalLayer creation on the main queue.
    // Enqueue attachment behind it instead of racing it on this turn.
    checkpoint("enqueue");
    loop.post(0, view, attach);
}

fn attach(view: ?*anyopaque) callconv(.c) void {
    checkpoint("attach");
    mountView(view.?) catch |e| fatal(e);
}

const presenter = @import("presenter.zig");
const view_sources = @import("view_sources.zig");
export fn thunderOverlayEnabled() bool {
    return presenter.overlay;
}
fn mountView(view: *anyopaque) !void {
    if (@import("builtin").os.tag == .linux) presenter.linux_update_menu = managed_controls;
    {
        // Compilation uses a private document. Do both reads and compile
        // before taking the shared UI lock or installing frame callbacks.
        checkpoint("html");
        const tpl = try view_sources.compileOwned(a, try read("view.html"));
        errdefer tpl.destroy(); // Live reactive bindings retain this template.
        const css = try read("style.css");
        checkpoint("create");
        const id = ui.capi.ebui_create();
        checkpoint("presenter");
        if (id == 0 or !presenter.attach(id, view)) {
            a.free(css);
            return error.AttachFailed;
        }
        if (translucent or presenter.overlay) ui.capi.ebui_set_transparent(id, true);
        ui.capi.lock();
        defer ui.capi.unlock();
        checkpoint("style");
        const engine = try view_sources.styleOwned(a, css, ui.capi.engine(id));
        mount = .{ .gpa = a, .ui = engine, .rt = &rt };
        checkpoint("mount");
        const instance = try mount.mount(tpl, scope, try ui.html.ensureBody(engine.doc), ui.dom.null_id);
        errdefer instance.destroy();
        checkpoint("surface");
        try surfaces.watch(&core, window_id, view_id, id, smoke);
        checkpoint("mounted");
        mounted = true;
    }
    checkpoint("tray");
    try installTray();
    checkpoint("notify");
    desktop.didMount();
    // On macOS the default Quit action must exist before adding Updates.
    // A transparent app with a tray uses that command. Keep Linux F10
    // available even if this desktop does not display its tray indicator.
    if (update_menu_supported and managed_controls and (!managed_tray or @import("builtin").os.tag == .linux)) {
        if (!hopInstallUpdates(view, queueUpdates)) std.log.warn("Managed update menu unavailable", .{});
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
    // Cold renderer initialization can outlast the first timer. Wait for the
    // child windows and their frames before dispatching any test input.
    if (!surfaces.ready() and startup_retries < 100) {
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
        checkView("Sparks: 0", false) catch |e| fatal(e);
        mount.ui.ix.pointerDown(48, 38, 0, .{});
        mount.ui.ix.pointerUp(48, 38, 0, .{});
        checkView("Sparks: 1", false) catch |e| fatal(e);
    }
    onTray(0, "toggleDark");
    onTray(0, "reset");
    ui.capi.lock();
    checkView("Sparks: 0", true) catch |e| fatal(e);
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
    if (scenario("async")) return loop.post(0, null, asyncProbe);
    launch() catch |e| fatal(e);
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const launched = args.len > 1 and (if (aot) eq(std.fs.path.basename(args[1]), guest_file) else std.mem.endsWith(u8, args[1], ".wasm"));
    const first: usize = if (launched) 2 else 1;
    smoke = args.len > first and eq(args[first], "--smoke");
    kitchen_test = !launched and args.len > first and eq(args[first], "--kitchen-test");
    if (kitchen_test and args.len > 2) probe_mode = args[2];
    checkpoint("load");
    core = try eb.Core.load(a);
    // Core.load already configures from validated local bundle metadata.
    updates_ready = launched and core.updater_configured;
    defer if (core.updater_configured) core.updaterShutdown();
    checkpoint("paths");
    paths = try eb.resolveBundlePaths(a);
    if (!launched) try std.process.setCurrentPath(eb.defaultIo(), paths.exe_dir);
    rt = Runtime.init(a);
    scope = try rt.scope(0);
    var engine = try zw.Engine.init(a, .{});
    // Always derive the library path from the trusted executable directory.
    // Launcher arguments are only checked for consistency.
    const module_path = if (aot) try std.fs.path.join(a, &.{ paths.exe_dir, guest_file }) else try resource("main.wasm");
    if (launched and !eq(try std.fs.path.resolve(a, &.{args[1]}), try std.fs.path.resolve(a, &.{module_path}))) return error.UnexpectedModule;
    checkpoint("compile");
    var mod = try engine.compile(if (aot) module_path else try read("main.wasm"));
    defer if (aot) mod.deinit();
    checkpoint("imports");
    var imports = try mod.imports(a);
    defer imports.deinit();

    var app_owns_updates = false;
    for (imports.items) |item| {
        if (eq(item.module, "hop") and eq(item.name, "input")) uses_scene_input = true;
        if (managed_updates.conflicts(item.module, item.name)) app_owns_updates = true;
        if (eq(item.module, "hop") and eq(item.name, "pass")) {
            if (!@import("hop_options").thunder) return error.ProgrammablePassesUnavailable;
            presenter.overlay = true;
        }
    }
    var linker = zw.Linker.init(&engine);
    defer releaseRay();
    try bind(&linker, "hop", "rayCreate", rayCreate);
    try bind(&linker, "hop", "rayCommand", rayCommand);
    if (@import("hop_options").thunder) {
        try bind(&linker, "hop", "pass", encodePass);
        inline for (.{ .{ "hop", "submit", submit }, .{ "hop", "resource", gpuResource }, .{ "hop", "indexed", indexed }, .{ "hop", "input", gpuInput } }) |spec| {
            try bind(&linker, spec[0], spec[1], spec[2]);
        }
    }
    inline for (.{
        .{ "hop", "updater", updater },
        .{ "hop", "displays", displays },
        .{ "hop", "windowFrame", windowFrame },
        .{ "hop", "windowCommand", windowCommand },
        .{ "hop", "uiWindow", children_ui.ChildUI(Caller, DesktopHost).command },
        .{ "hop", "cursorPoint", cursorPoint },
        .{ "hop", "httpRequest", httpRequest },
        .{ "hop", "httpStatus", httpStatus },
        .{ "hop", "httpRead", httpRead },
        .{ "hop", "httpRelease", httpRelease },
        .{ "hop", "sidecar", sidecar },
        .{ "hop", "socketConnect", socketConnect },
        .{ "hop", "socketRead", socketRead },
        .{ "hop", "socketWrite", socketWrite },
        .{ "hop", "socketClose", socketClose },
        .{ "hop", "quit", quit },
        .{ "hop", "requestQuit", requestQuit },
        .{ "hop", "appLifecycle", appLifecycle },
        .{ "hop", "saveAs", saveAs },
        .{ "hop", "fileDrag", fileDrag },
        .{ "hop", "onQuitRequested", onQuitRequested },
        .{ "hop", "setExitOnLastWindowClosed", exitOnLastWindow },
        .{ "hop", "buildInfo", buildInfo },
        .{ "hop", "installationId", installationId },
        .{ "hop", "captureScreenRegion", captureRegion },
        .{ "hop", "dockIcon", dockIcon },
        .{ "hop", "minimize", minimize },
        .{ "hop", "maximize", maximize },
        .{ "hop", "restore", restore },
        .{ "hop", "focus", focus },
        .{ "hop", "center", center },
        .{ "hop", "fullscreen", fullscreen },
        .{ "hop", "move", move },
        .{ "hop", "resize", resize },
        .{ "hop", "setTitle", setTitle },
        .{ "hop", "notify", notify },
        .{ "hop", "setApplicationMenu", desktop.setApplicationMenu },
        .{ "hop", "showContextMenu", desktop.showContextMenu },
        .{ "hop", "showMessageBox", desktop.showMessageBox },
        .{ "hop", "openFileDialog", desktop.openFileDialog },
        .{ "hop", "dialogPath", desktop.dialogPath },
        .{ "hop", "sessionRequest", sessions.request },
        .{ "hop", "sessionResult", sessions.read },
        .{ "hop", "onReady", desktop.onReady },
        .{ "hop", "scheduleTimer", desktop.scheduleTimer },
        .{ "hop", "cancelTimer", desktop.cancelTimer },
        .{ "hop", "onOpenURL", desktop.onOpenURL },
        .{ "hop", "claimInstance", launches.claim },
        .{ "hop", "releaseInstance", launches.releaseInstance },
        .{ "hop", "onLaunch", launches.listen },
        .{ "hop", "launchEventJSON", launches.payload },
        .{ "hop", "onReopen", desktop.onReopen },
        .{ "hop", "openedURL", desktop.openedURL },
        .{ "hop", "windowState", desktop.windowState },
        .{ "hop", "clipboardFormats", desktop.clipboardFormats },
        .{ "hop", "isShortcutRegistered", desktop.isShortcutRegistered },
        .{ "hop", "unregisterShortcut", desktop.unregisterShortcut },
        .{ "hop", "unregisterAllShortcuts", desktop.unregisterAllShortcuts },
        .{ "hop", "clipboardReadText", clipboardReadText },
        .{ "hop", "nativeImage", nativeImage },
        .{ "hop", "clipboardImage", clipboardImage },
        .{ "hop", "clipboardReadHTML", clipboardReadHTML },
        .{ "hop", "clipboardWriteHTML", clipboardWriteHTML },
        .{ "hop", "clipboardClear", clipboardClear },
        .{ "hop", "show", showApp },
        .{ "hop", "hide", hideApp },
        .{ "hop", "alwaysOnTop", alwaysOnTop },
        .{ "hop", "transparent", transparent },
        .{ "hop", "pointerPassthrough", pointerPassthrough },
        .{ "hop", "size", setSize },
        .{ "hop", "shortcut", desktop.shortcut },
        .{ "hop", "sampleColor", sampleColor },
        .{ "hop", "applications", applications },
        .{ "hop", "launchApplication", launchApplication },
        .{ "hop", "openExternal", openExternal },
        .{ "hop", "clipboardWriteText", clipboardWriteText },
        .{ "hop", "file", storageAccess },
        .{ "hop", "asset", asset },
        .{ "hop", "pickPaths", system_api.pickPaths },
        .{ "hop", "pickedPath", system_api.pickedPath },
        .{ "hop", "appDataPath", system_api.appDataPath },
        .{ "hop", "systemPath", system_api.systemPath },
        .{ "hop", "shellPath", system_api.shellPath },
        .{ "hop", "powerCommand", powerCommand },
        .{ "hop", "trayCommand", system_api.trayCommand },
        .{ "hop", "trayBounds", system_api.trayBounds },
        .{ "hop", "createTray", trays.create },
        .{ "hop", "trayControl", trays.control },
        .{ "hop", "trayAction", trays.action },
        .{ "hop", "trayFrame", trays.frame },
        .{ "hop", "trayEventAction", trays.eventAction },
        .{ "hop", "showNotification", system_api.showNotification },
        .{ "hop", "notificationCapabilities", notifications.capabilities },
        .{ "hop", "showNotificationWithOptions", notifications.show },
        .{ "hop", "onNotificationClick", notifications.listen },
        .{ "hop", "notificationClick", notifications.read },
        .{ "hop", "insights", insights },
        .{ "hop", "openWindow", openWindow },
        .{ "hop", "closeWindow", closeWindow },
        .{ "hop", "readValue", readValue },
        .{ "hop", "setValue", setValue },
        .{ "hop", "browserView", browserView },
        .{ "hop", "browserViewEvent", browserViewEvent },
        .{ "hop", "browserViewOutput", browserViewOutput },
        .{ "hop", "navigate", navigate },
        .{ "hop", "back", back },
        .{ "hop", "forward", forward },
        .{ "hop", "reload", reload },
        .{ "hop", "window", window },
        .{ "hop", "tray", tray },
        .{ "hop", "trayItem", menu },
        .{ "hop", "trayCheckbox", checkbox },
        .{ "hop", "signal", signal },
        .{ "hop", "text", text },
        .{ "env", "abort", abortGuest },
    }) |spec| {
        try bind(&linker, spec[0], spec[1], spec[2]);
    }
    checkpoint("instantiate");
    guest = try linker.instantiate(&mod, .{ .engine = if (@import("hop_options").jit) .jit else .interp, .max_memory_pages = .{ .limited = 256 }, .fuel = .{ .limited = 50000000 } });
    defer if (aot) guest.deinit();
    if (smoke) std.debug.print("engine {s}\n", .{@tagName(guest.engine())});
    checkpoint("exports");
    animated = guest.exportFuncSig("frame") != null;
    const exports = try mod.exports(a);
    for (exports.items) |*item| {
        if (eq(item.name, "frame") or eq(item.name, "start") or guest.exportFuncSig(item.name) == null) continue;
        try handler_names.append(a, &item.name);
        try rt.defineHandler(scope, item.name, .{ .func = handler, .ctx = @ptrCast(@constCast(&item.name)) });
    }
    managed_controls = update_menu_supported and !app_owns_updates and wantsUpdates();
    checkpoint("post");
    loop.post(0, null, begin);
    // Keep decoded identity and version from one bounded read alive through
    // the event loop. In particular, escaped strings belong to the parser.
    var metadata = std.heap.ArenaAllocator.init(a);
    defer metadata.deinit();
    if (launched) {
        const path = try resource("version.json");
        defer a.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(eb.defaultIo(), path, a, .limited(1 << 20));
        defer a.free(bytes);
        const info = try std.json.parseFromSliceLeaky(struct {
            identifier: []const u8,
            name: []const u8,
            channel: []const u8,
            version: []const u8 = "",
        }, metadata.allocator(), bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        app_info = .{ .identifier = info.identifier, .name = info.name, .channel = info.channel };
        app_version = info.version;
    }
    launches.configure(app_info, args[first..]);
    defer launches.shutdown();
    defer lifecycle.shutdown();
    defer saves.shutdown();
    defer views.outputs.shutdown();
    defer drags.shutdown();
    defer display_changes.listen(null) catch {};
    defer images.shutdown();
    defer power.shutdown();
    defer if (probeRoActive) probeRoUninitialize();
    defer appearance.shutdown();
    storage.configure(app_info);
    defer storage.shutdown();
    defer desktop.shutdownPicker();
    defer system_api.shutdownPicker();
    defer socket_stopped.store(true, .release);
    desktop_running = true;
    defer sidecars.shutdown();
    defer desktop_running = false;
    checkpoint("run");
    try core.runMainThread(app_info);
}
