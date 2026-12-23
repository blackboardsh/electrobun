//! A native Spark component host. The caller owns the Electrobun window and
//! view. The renderer owns no VM, WebView, second document or event loop.
//! All native input and drawing run on the event thread under capi.lock.
//! HOP_UI_PROFILE=1 logs aggregate per-window timing on the native host.
//! submit_ms is elapsed host time from draw entry to return, including
//! drawable waits. submit_cpu_ms measures the same thread's CPU time. No
//! fence is inserted and neither value measures GPU completion. frame_bytes
//! counts submitted primitive buffers or RGBA bytes (dirty regions on retained CPU surfaces). Separate atlas_bytes
//! includes glyph and gradient transfers, excluding standalone textures.
//! gpu includes all hardware primitive submissions. metal is its macOS
//! subset. Presenting a CPU bitmap does not count as a GPU draw.
const std = @import("std");
const eb = @import("electrobun_ui");
const host = eb.host_electrobun;
const alloc = std.heap.c_allocator;
const os = @import("builtin").os.tag;
const native_wrapper_names: []const [:0]const u8 = switch (os) {
    .windows => &.{"libNativeWrapper.dll"},
    .macos => &.{},
    .linux => &.{ "libNativeWrapper.so", "libNativeWrapper_cef.so" },
    else => @compileError("unsupported native UI target"),
};

const Device = opaque {};
const prefix = if (os == .macos) "componentMetal" else "componentNative";
const deviceCreate = @extern(*const fn (u32, *anyopaque) callconv(.c) ?*Device, .{ .name = prefix ++ "Create" });
const deviceDestroy = @extern(*const fn (*Device) callconv(.c) void, .{ .name = prefix ++ "Destroy" });
const deviceSoftware = @extern(*const fn (*Device) callconv(.c) bool, .{ .name = prefix ++ "Software" });
const deviceAtlas = @extern(*const fn (*Device, u32, u32, u32, u32, u32, [*]const u8) callconv(.c) void, .{ .name = prefix ++ "Atlas" });
const deviceRender = @extern(*const fn (*Device, u32, u32, f32, [*]const u8, usize, bool, ?[*]const [6]usize, usize, ?[*]const [2]u32, usize) callconv(.c) bool, .{ .name = prefix ++ "Render" });

// Report how primitives were drawn, even if a software frame is ultimately
// uploaded to a native GPU surface for presentation.
pub const Backend = enum { pending, metal, cpu, d3d12, opengl };
const hardware: Backend = switch (os) {
    .macos => .metal,
    .windows => .d3d12,
    .linux => .opengl,
    else => @compileError("unsupported native UI target"),
};
const deviceRasterRegions = @extern(*const fn (*Device, u32, u32, [*]const u8, usize, [*]const [4]u32, usize) callconv(.c) usize, .{ .name = prefix ++ "RasterRegions" });
extern fn componentNativeRepaint(*Device, u32, u32, [*]const u8, usize) void;
extern fn componentWakeAfter(u32, u64, *const fn (u64) callconv(.c) void) void;

pub const FrameCallback = *const fn (?*anyopaque, f64, f64, f64, f64) bool;
const Slot = struct {
    device: *Device,
    id: u32,
    ticket: u64,
    context: ?*anyopaque = null,
    frame: ?FrameCallback = null,
    caret_pending: bool = false,
    previous_caret: bool = false,
    backend: Backend = .pending,
    frames: u64 = 0,
    queue: host.frame_profile.FrameQueue = .{},
    counters: host.frame_profile.Counters = .{},
    interval: ?f64 = null,

    gpu: ?eb.gpu.Renderer = null,
    gpu_target: ?struct { w: u32, h: u32, scale: f32 } = null,
    cpu: ?eb.cpu.Renderer = null,
    image: ?eb.cpu.Image = null,
    damage: eb.damage.Cache = .{ .arena = .init(alloc) },
    // One sample per active second and one idle sample, then sleep. The
    // timer never requests a frame and stale tickets die with their slot.
    fn startInterval(self: *Slot, time: f64) void {
        if (self.interval != null) return;
        self.interval = time;
        componentWakeAfter(1000, self.ticket, report);
    }

    fn releaseRaster(self: *Slot) void {
        if (self.cpu) |*r| r.deinit();
        if (self.image) |*img| img.deinit(alloc);
        self.cpu = null;
        self.image = null;
        self.damage.deinit();
        self.damage = .{ .arena = .init(alloc) };
    }

    fn presented(self: *Slot, backend: Backend, reason: []const u8, frame_bytes: usize) void {
        if (self.queue.counters) |p| {
            p.frame_bytes += frame_bytes;
            if (backend == .cpu) {
                p.cpu += 1;
            } else {
                p.gpu += 1;
                if (backend == .metal) p.metal += 1;
            }
        }
        self.frames += 1;
        if (self.backend != backend) {
            // A temporary unsupported effect must not keep an entire
            // second framebuffer alive once the GPU path resumes.
            if (backend != .cpu and self.cpu != null) self.releaseRaster();
            self.backend = backend;
            std.log.info("Thunder UI {d}: {s} ({s}), frame {d}", .{ self.id, @tagName(backend), reason, self.frames });
        }
    }
};
var slots: [33]?Slot = @splat(null);
var next_ticket: u64 = 1;

pub const Mounted = struct {
    id: u32,
    slot: usize,
    ticket: u64,

    pub fn lock(_: Mounted) void {
        eb.capi.lock();
    }
    pub fn unlock(_: Mounted) void {
        eb.capi.unlock();
    }
    /// Borrow the live engine only under the UI lock.
    pub fn ui(self: Mounted) *eb.Ui {
        return eb.capi.engine(self.id).?;
    }
    /// Successful submissions for this mount, excluding failed paints and
    /// empty frame callbacks. Not a GPU fence. Read under the UI lock, e.g.
    /// from a frame callback. Detached or replaced mounts return null.
    pub fn presentedFramesLocked(self: Mounted) ?u64 {
        if (slots[self.slot]) |*slot| {
            if (slot.ticket == self.ticket and slot.id == self.id) return slot.frames;
        }
        return null;
    }
    pub fn backend(self: Mounted) Backend {
        self.lock();
        defer self.unlock();
        if (slots[self.slot]) |*s| if (self.ticket == s.ticket) return s.backend;
        return .pending;
    }
    /// Replacing pixel content for an existing image id leaves display
    /// commands unchanged. Invalidate the retained CPU snapshot explicitly.
    pub fn invalidateImages(self: Mounted) void {
        self.lock();
        defer self.unlock();
        if (slots[self.slot]) |*s| if (s.ticket == self.ticket) {
            s.damage.valid = false;
            self.ui().doc.needs_paint = true;
        };
    }
    /// After native layout and drawing, including resize. Return true to
    /// request another frame. Do not destroy the view inside a callback.
    pub fn setFrameCallback(self: Mounted, ctx: ?*anyopaque, callback: ?FrameCallback) void {
        self.lock();
        defer self.unlock();
        if (slots[self.slot]) |*s| if (s.ticket == self.ticket) {
            s.context = ctx;
            s.frame = callback;
            request(s.id);
        };
    }
    /// Wake a frame even if no paint is dirty, e.g. a worker has replied.
    pub fn requestFrame(self: Mounted) void {
        self.lock();
        defer self.unlock();
        if (slots[self.slot]) |*s| if (s.ticket == self.ticket) request(s.id);
    }
    /// A one-shot wake. Late events cannot wake a replacement document.
    pub fn wakeAfter(self: Mounted, ms: u32) void {
        componentWakeAfter(ms, self.ticket, wake);
    }
    /// Call once outside the UI lock, after releasing guest-owned state.
    /// Native close may already have detached the renderer.
    pub fn destroy(self: Mounted) void {
        host.ebui_detach_view(self.id);
        eb.capi.ebui_destroy(self.id);
    }
};

fn request(id: u32) void {
    const inst = eb.capi.instance(id) orelse return;
    if (inst.request_frame) |f| f(inst.request_frame_ctx);
}

// Copy out only numeric totals. Never hold the UI lock during periodic
// stderr writes, and never retain a slot pointer after releasing the lock.
fn report(ticket: u64) callconv(.c) void {
    eb.capi.lock();
    for (&slots) |*entry| if (entry.*) |*s| {
        if (s.ticket != ticket) continue;
        const id = s.id;
        const counters = s.counters;
        const time = host.profileNow();
        const elapsed = time - s.interval.?;
        s.interval = null;
        s.counters = .{};
        if (counters.active()) s.startInterval(time);
        eb.capi.unlock();
        counters.report(id, elapsed);
        return;
    };
    eb.capi.unlock();
}

fn notify(ticket: u64, caret: bool) void {
    eb.capi.lock();
    defer eb.capi.unlock();
    for (&slots) |*entry| if (entry.*) |*s| {
        if (s.ticket != ticket) continue;
        if (s.queue.counters) |p| {
            if (caret) p.carets += 1 else p.wakeups += 1;
        }
        if (caret) {
            s.caret_pending = false;
            host.pollCaret(s.id);
            // Input can restart the clock before this timer fires, leaving
            // the caret visible. The next transition still needs a wake.
            if (eb.capi.engine(s.id)) |engine| scheduleCaret(s, engine);
        } else request(s.id);
        break;
    };
}
fn wake(ticket: u64) callconv(.c) void {
    notify(ticket, false);
}
fn blink(ticket: u64) callconv(.c) void {
    notify(ticket, true);
}

fn scheduleCaret(s: *Slot, engine: *eb.Ui) void {
    if (!s.caret_pending and engine.ix.edits.contains(engine.doc.focused)) {
        const elapsed = @max(0, engine.ix.now - engine.ix.caret_time);
        const remaining = 0.5 - @mod(elapsed, 0.5);
        s.caret_pending = true;
        componentWakeAfter(@intFromFloat(@ceil(remaining * 1000)), s.ticket, blink);
    }
}

extern "kernel32" fn GetCurrentThread() callconv(.winapi) *anyopaque;
extern "kernel32" fn GetThreadTimes(*anyopaque, *u64, *u64, *u64, *u64) callconv(.winapi) c_int;

fn threadTime() ?f64 {
    if (os == .windows) {
        // FILETIME is a pair of little-endian DWORDs, in 100 ns units.
        var creation: u64 = undefined;
        var exit: u64 = undefined;
        var kernel: u64 = undefined;
        var user: u64 = undefined;
        if (GetThreadTimes(GetCurrentThread(), &creation, &exit, &kernel, &user) == 0) return null;
        return @as(f64, @floatFromInt(kernel + user)) * 1e-7;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return null;
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}

// The event host's presenter ABI has no context pointer. Bind the slot
// statically, just as for the Spark native application presenter.
fn Callbacks(comptime index: usize) type {
    return struct {
        fn upload(kind: u32, x: u32, y: u32, w: u32, h: u32, bytes: [*]const u8) callconv(.c) void {
            const s = &slots[index].?;
            if (s.queue.counters) |p| p.atlas_bytes += @as(u64, w) * h * (if (kind == 0) @as(u64, 1) else 4);
            deviceAtlas(s.device, kind, x, y, w, h, bytes);
        }
        fn paint(engine: *eb.Ui, w: u32, h: u32, scale: f32) !void {
            const s = &slots[index].?;
            const profile = s.queue.counters;
            const start = if (profile != null) host.profileNow() else 0;
            const cpu = if (profile != null) threadTime() else null;
            defer if (profile) |p| {
                const elapsed = host.profileNow() - start;
                const end = threadTime();
                p.draw(elapsed, if (cpu != null and end != null) end.? - cpu.? else null);
            };
            errdefer if (profile) |p| {
                p.failed += 1;
            };
            try draw(s, engine, w, h, scale, upload);
        }
        fn frame(time: f64, w: f64, h: f64, scale: f64) bool {
            const s = &slots[index].?;
            const engine = eb.capi.engine(s.id) orelse return false;
            if (s.queue.counters != null) s.startInterval(time);
            scheduleCaret(s, engine);
            // WM_PAINT can expose a GDI surface even when the document
            // has not changed. Borrow the retained pixels for this callback.
            if (os == .windows and s.backend == .cpu) {
                if (s.image) |img| componentNativeRepaint(s.device, img.w, img.h, img.px.ptr, img.px.len);
            }
            return if (s.frame) |f| f(s.context, time, w, h, scale) else false;
        }
        fn release() void {
            const s = &slots[index].?;
            if (eb.capi.engine(s.id)) |ui| ui.host_ticks_caret = s.previous_caret;
            if (s.gpu) |*r| r.deinitSinglePass();
            s.releaseRaster();
            deviceDestroy(s.device);
            slots[index] = null;
        }
    };
}

const presenters = blk: {
    var list: [slots.len]host.Presenter = undefined;
    for (&list, 0..) |*item, i| item.* = .{
        .draw = Callbacks(i).paint,
        .scene_frame = Callbacks(i).frame,
        .release = Callbacks(i).release,
    };
    break :blk list;
};

/// Pass the native pointer from Core.getWGPUViewPointer outside the UI lock.
/// The SDK view name is historical. No Dawn device is opened on this path.
pub const MountError = error{ NativeWrapperUnavailable, CreateFailed, TooManyWindows, NoNativeLayer, AttachFailed };
pub fn mount(view: *anyopaque) MountError!Mounted {
    return dispatchMount(view, null);
}

/// Attach a caller-owned, unattached document. On success the caller must
/// detach the view before destroying the document. Never hold the UI lock
/// across this call. Compatible with electrobun.mountAppWithPresenter.
pub fn attach(id: u32, view: *anyopaque) bool {
    _ = dispatchMount(view, id) catch return false;
    return true;
}

fn dispatchMount(view: *anyopaque, existing: ?u32) MountError!Mounted {
    // Dispatch before taking the lock. The SDK native host already applies
    // the same rule on detach, so it is safe to close from an app worker.
    const dispatch = eb.dynlib.loadedSymbol(eb.capi.ThreadDispatch, native_wrapper_names, "uiRunOnMainThread") orelse return error.NativeWrapperUnavailable;
    const Args = struct {
        native_view: *anyopaque,
        existing_id: ?u32,
        result: MountError!Mounted = error.AttachFailed,
        fn run(ptr: ?*anyopaque) callconv(.c) void {
            const args: *@This() = @ptrCast(@alignCast(ptr.?));
            args.result = mountOnMain(args.native_view, args.existing_id);
        }
    };
    var args = Args{ .native_view = view, .existing_id = existing };
    dispatch(Args.run, &args);
    return args.result;
}

fn mountOnMain(view: *anyopaque, existing: ?u32) MountError!Mounted {
    const id = existing orelse eb.capi.ebui_create();
    if (id == 0) return error.CreateFailed;
    errdefer if (existing == null) eb.capi.ebui_destroy(id);
    // Reject stale IDs and duplicate attachment before creating a device.
    if (existing != null) {
        eb.capi.lock();
        defer eb.capi.unlock();
        const inst = eb.capi.instance(id) orelse return error.AttachFailed;
        if (inst.request_frame != null) return error.AttachFailed;
    }
    const index = for (slots, 0..) |entry, i| {
        if (entry == null) break i;
    } else return error.TooManyWindows;
    const device = deviceCreate(@intCast(index), view) orelse return error.NoNativeLayer;
    const ticket = next_ticket;
    next_ticket += 1;
    eb.capi.lock();
    const engine = eb.capi.engine(id) orelse {
        eb.capi.unlock();
        deviceDestroy(device);
        return error.AttachFailed;
    };
    slots[index] = .{ .id = id, .ticket = ticket, .device = device, .previous_caret = engine.host_ticks_caret };
    engine.host_ticks_caret = true;
    eb.capi.unlock();
    errdefer {
        eb.capi.lock();
        defer eb.capi.unlock();
        presenters[index].release();
    }
    var presenter = presenters[index];
    const s = &slots[index].?;
    presenter.queue = &s.queue;
    if (std.c.getenv("HOP_UI_PROFILE")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) {
            s.queue.counters = &s.counters;
            s.startInterval(host.profileNow());
        }
    }
    if (!host.attachPresenter(id, view, presenter)) return error.AttachFailed;
    return .{ .id = id, .ticket = ticket, .slot = index };
}

fn draw(s: *Slot, engine: *eb.Ui, w: u32, h: u32, scale: f32, upload: @FieldType(eb.gpu.Renderer, "atlas_upload")) !void {
    const previous = s.gpu_target;
    s.gpu_target = null;
    if (!deviceSoftware(s.device)) {
        if (s.gpu == null) {
            s.gpu = eb.gpu.Renderer.initBrowser(alloc, engine.fonts);
            s.gpu.?.atlas_upload = upload;
        }
        const gpu = &s.gpu.?;
        gpu.store = &engine.images;
        gpu.image_limit = 8192;
        gpu.allow_backdrop = true;
        gpu.layer_limit = @intCast(@min(8, 128 * 1024 * 1024 / (@as(u64, w) * h * 4)));
        const reuse = if (previous) |target| engine.composite_only and target.w == w and target.h == h and target.scale == scale else false;
        const patched = if (reuse) gpu.recomposeGradients(&engine.dl) else null;
        const bytes = patched orelse gpu.browserFrame(&engine.dl, w, h, scale) catch |err| switch (err) {
            error.RequiresCPU => return raster(s, engine, w, h, scale, "unsupported frame"),
            else => return err,
        };
        if (deviceRender(s.device, w, h, scale, bytes.ptr, bytes.len, false, gpu.image_draws.items.ptr, gpu.image_draws.items.len, gpu.layer_commands.items.ptr, gpu.layer_commands.items.len)) {
            s.gpu_target = .{ .w = w, .h = h, .scale = scale };
            s.presented(hardware, "native", bytes.len);
            return;
        }
        return raster(s, engine, w, h, scale, "GPU presentation failed");
    }
    try raster(s, engine, w, h, scale, "forced or unavailable");
}

fn raster(s: *Slot, engine: *eb.Ui, w: u32, h: u32, scale: f32, reason: []const u8) !void {
    if (s.cpu == null) {
        s.cpu = eb.cpu.Renderer.init(alloc, engine.fonts);
        s.cpu.?.store = &engine.images;
    }
    if (s.image) |*old| {
        if (old.w != w or old.h != h) {
            s.damage.valid = false;
            old.deinit(alloc);
            s.image = null;
        }
    }
    if (s.image == null) s.image = try eb.cpu.Image.init(alloc, w, h);
    const image = &s.image.?;
    if (s.backend != .cpu) s.damage.valid = false;
    const dirty = try s.damage.render(&s.cpu.?, &engine.dl, image, scale);
    if (dirty[2] == 0 or dirty[3] == 0) return;
    const regions = s.damage.rects();
    const bytes = if (deviceSoftware(s.device))
        deviceRasterRegions(s.device, w, h, image.px.ptr, image.px.len, regions.ptr, regions.len)
    else if (deviceRender(s.device, w, h, scale, image.px.ptr, image.px.len, true, null, 0, null, 0))
        image.px.len
    else
        0;
    if (bytes == 0) {
        s.damage.valid = false;
        return error.RasterPresent;
    }
    if (s.queue.counters) |p| {
        for (regions) |rect| p.dirty_pixels += @as(u64, rect[2]) * rect[3];
    }
    s.presented(.cpu, reason, bytes);
}

test "presented frames belong to one live component mount" {
    const m: Mounted = .{ .slot = 0, .id = 17, .ticket = 2 };
    try std.testing.expectEqual(null, m.presentedFramesLocked());
    slots[0] = .{ .device = undefined, .id = m.id, .ticket = m.ticket };
    defer slots[0] = null;
    try std.testing.expectEqual(@as(u64, 0), m.presentedFramesLocked().?);
    slots[0].?.backend = .cpu;
    slots[0].?.presented(.cpu, "test", 4);
    try std.testing.expectEqual(@as(u64, 1), m.presentedFramesLocked().?);
    slots[0].?.ticket += 1;
    try std.testing.expectEqual(null, m.presentedFramesLocked());
}
