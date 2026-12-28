//! Electrobun host: renders a UI instance into an Electrobun WGPU view.
//! Input, IME and frame callbacks arrive on the main thread from
//! libNativeWrapper (wgpuViewSetUIHandlers); the app thread mutates the UI
//! through the C ABI. Both take the UI lock (capi.lock).
const std = @import("std");
const builtin = @import("builtin");
const capi = @import("../capi.zig");
const ui_mod = @import("../ui.zig");
const events = @import("../events.zig");
const ime = @import("ime.zig");
const wgpu = @import("../render/wgpu.zig");
const gpu = @import("../render/gpu.zig");
const geom = @import("../geom.zig");
const a11y = @import("../a11y.zig");
const dynlib = @import("../platform/dynlib.zig");

const gpa = std.heap.c_allocator;

const PointerCb = *const fn (?*anyopaque, u32, f64, f64, f64, f64, u32) callconv(.c) void;
const KeyCb = *const fn (?*anyopaque, u32, u32, u32, u32, [*:0]const u8, [*:0]const u8) callconv(.c) u32;
const TextCb = *const fn (?*anyopaque, u32, [*:0]const u8, u32) callconv(.c) void;
const ImeEditCb = *const fn (?*anyopaque, u32, [*:0]const u8, usize, usize, usize, usize) callconv(.c) void;
const ImeRangesCb = *const fn (?*anyopaque, *[4]usize) callconv(.c) bool;
const FrameCb = *const fn (?*anyopaque, f64) callconv(.c) void;
const RequestFrameAfter = *const fn (?*anyopaque, u32) callconv(.c) bool;
const MotionCb = *const fn (?*anyopaque, bool) callconv(.c) void;
const SetMotion = *const fn (?*anyopaque, ?*anyopaque, MotionCb) callconv(.c) void;
const DestroyCb = *const fn (?*anyopaque) callconv(.c) void;
const A11yRequestCb = *const fn (?*anyopaque) callconv(.c) void;
const A11yActionCb = *const fn (?*anyopaque, u32, u32, [*:0]const u8) callconv(.c) void;

// Optional system text drag. A null payload invalidates this session.
// The wrapper calls back with 0 move, 1 local drop, 2 external end or
// cancellation, 3 authorization check before supplying the pasteboard.
const FileDropCb = *const fn (?*anyopaque, f64, f64, ?[*:0]const u8) callconv(.c) bool;
const FileDropFn = *const fn (?*anyopaque, ?*anyopaque, FileDropCb) callconv(.c) void;
const TextDragCb = *const fn (usize, u32, f64, f64, u32) callconv(.c) bool;
const TextDragFn = *const fn (?*anyopaque, ?[*]const u8, usize, bool, usize, TextDragCb) callconv(.c) bool;
const TextOffer = struct { bytes: []u8, move: bool };
var next_text_drag: usize = 1;

const HandleGetter = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

const Native = struct {
    /// Synthetic input can call native clipboard/window-drag APIs. Dispatch
    /// input before acquiring capi.lock, just like real native input.
    runOnMainThread: ?capi.ThreadDispatch,
    setUIDestroyHandler: *const fn (?*anyopaque, ?*anyopaque, ?DestroyCb) callconv(.c) void,
    setUIHandlers: *const fn (?*anyopaque, ?*anyopaque, ?PointerCb, ?KeyCb, ?TextCb, ?FrameCb) callconv(.c) void,
    requestFrame: *const fn (?*anyopaque) callconv(.c) void,
    /// One normal frame after a positive delay. Called on the event thread
    /// under the UI lock. Ordinary requests preempt the native timer.
    requestFrameAfter: ?RequestFrameAfter = null,
    // Optional on older wrappers. Clearing UI handlers retires this callback too.
    setMotion: ?SetMotion = null,
    setImeHandlers: ?*const fn (?*anyopaque, ?*anyopaque, ImeEditCb, ImeRangesCb) callconv(.c) void = null,
    setImeRect: *const fn (?*anyopaque, f64, f64, f64, f64) callconv(.c) void,
    getMetrics: *const fn (?*anyopaque, *f64, *f64, *f64) callconv(.c) void,
    /// macOS: the CAMetalLayer; Windows: the HWND; Linux: the X11 window XID
    getNativeHandle: HandleGetter,
    /// Linux: the Xlib Display* borrowed by Dawn through deferred destruction.
    getPresentationDisplay: ?HandleGetter,
    /// Older wrappers only expose the window owner's Display*.
    getNativeDisplay: ?HandleGetter,
    /// modal on macOS: returns after release, true if the window moved
    beginWindowDrag: *const fn (?*anyopaque) callconv(.c) bool,
    fileDrop: ?FileDropFn = null,
    textDrag: ?TextDragFn = null,
    setCursor: *const fn ([*:0]const u8) callconv(.c) void,
    setA11yHandlers: ?*const fn (?*anyopaque, ?*anyopaque, ?A11yRequestCb, ?A11yActionCb) callconv(.c) void,
    setA11yTree: ?*const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void,
    clipboardReadText: ?*const fn () callconv(.c) ?[*:0]const u8,
    clipboardWriteText: ?*const fn ([*:0]const u8) callconv(.c) void,
    /// frees clipboardReadText's result with the wrapper's C runtime
    clipboardFreeText: ?*const fn ([*:0]const u8) callconv(.c) void,
    /// Windows: render through a premultiplied DirectComposition swapchain
    /// instead of the view's (opaque) HWND surface; see `Composition`
    composition: ?Composition = null,
};

/// The Windows wrapper's composition bridge (wgpuViewComposition*). Dawn's
/// own swapchains ignore alpha on Windows, so a transparent UI renders into
/// a texture the wrapper shows with DirectComposition. Main thread.
const Composition = struct {
    configure: *const fn (?*anyopaque, wgpu.Device, u32, u32) callconv(.c) bool,
    acquire: *const fn (?*anyopaque) callconv(.c) ?wgpu.Texture,
    present: *const fn (?*anyopaque) callconv(.c) bool,
    release: *const fn (?*anyopaque) callconv(.c) void,

    fn load() ?Composition {
        if (builtin.os.tag != .windows) return null;
        return .{
            .configure = sym(@FieldType(Composition, "configure"), "wgpuViewCompositionConfigure") orelse return null,
            .acquire = sym(@FieldType(Composition, "acquire"), "wgpuViewCompositionAcquire") orelse return null,
            .present = sym(@FieldType(Composition, "present"), "wgpuViewCompositionPresent") orelse return null,
            .release = sym(@FieldType(Composition, "release"), "wgpuViewCompositionRelease") orelse return null,
        };
    }
};

var native: ?Native = null;

/// Electrobun's native wrapper is already loaded in the process; its file
/// names per platform (CEF builds on Linux use a separate wrapper).
const native_wrapper_names: []const [:0]const u8 = switch (builtin.os.tag) {
    .windows => &.{"libNativeWrapper.dll"},
    .macos => &.{},
    else => &.{ "libNativeWrapper.so", "libNativeWrapper_cef.so" },
};

fn sym(comptime T: type, name: [:0]const u8) ?T {
    return dynlib.loadedSymbol(T, native_wrapper_names, name);
}

fn loadNative() ?Native {
    if (native) |n| return n;
    native = .{
        .runOnMainThread = sym(capi.ThreadDispatch, "uiRunOnMainThread") orelse return null,
        .setUIDestroyHandler = sym(@FieldType(Native, "setUIDestroyHandler"), "wgpuViewSetUIDestroyHandler") orelse return null,
        .setUIHandlers = sym(@FieldType(Native, "setUIHandlers"), "wgpuViewSetUIHandlers") orelse return null,
        .requestFrame = sym(@FieldType(Native, "requestFrame"), "wgpuViewRequestFrame") orelse return null,
        .requestFrameAfter = sym(RequestFrameAfter, "wgpuViewRequestFrameAfter"),
        .setMotion = sym(SetMotion, "wgpuViewSetUIMotionHandler"),
        .setImeHandlers = sym(*const fn (?*anyopaque, ?*anyopaque, ImeEditCb, ImeRangesCb) callconv(.c) void, "wgpuViewSetUIImeHandlers"),
        .setImeRect = sym(@FieldType(Native, "setImeRect"), "wgpuViewSetImeRect") orelse return null,
        .getMetrics = sym(@FieldType(Native, "getMetrics"), "wgpuViewGetMetrics") orelse return null,
        .getNativeHandle = sym(HandleGetter, "wgpuViewGetNativeHandle") orelse return null,
        .getPresentationDisplay = if (builtin.os.tag == .linux) sym(HandleGetter, "wgpuViewGetPresentationDisplay") else null,
        .getNativeDisplay = sym(HandleGetter, "wgpuViewGetNativeDisplay"),
        .beginWindowDrag = sym(@FieldType(Native, "beginWindowDrag"), "wgpuViewBeginWindowDrag") orelse return null,
        .fileDrop = sym(FileDropFn, "wgpuViewSetUIFileDropHandler"),
        .textDrag = if (builtin.os.tag == .macos) sym(TextDragFn, "wgpuViewTextDrag") else null,
        .setCursor = sym(@FieldType(Native, "setCursor"), "uiSetCursor") orelse return null,
        .setA11yHandlers = sym(*const fn (?*anyopaque, ?*anyopaque, ?A11yRequestCb, ?A11yActionCb) callconv(.c) void, "wgpuViewSetAccessibilityHandlers"),
        .setA11yTree = sym(*const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void, "wgpuViewSetAccessibilityTree"),
        .clipboardReadText = sym(*const fn () callconv(.c) ?[*:0]const u8, "clipboardReadText"),
        .clipboardWriteText = sym(*const fn ([*:0]const u8) callconv(.c) void, "clipboardWriteText"),
        .clipboardFreeText = sym(*const fn ([*:0]const u8) callconv(.c) void, "clipboardFreeText"),
        .composition = Composition.load(),
    };
    return native;
}

// Dawn is shared by every view.
var dawn_api: ?*wgpu.Api = null;
var dawn_instance: ?wgpu.Instance = null;
var dawn_ctx: ?wgpu.Context = null;

pub const frame_profile = @import("frame_profile.zig");
pub const profileNow = now;

/// A native presenter owns its device and consumes the same UI display list.
/// Input, animation, accessibility and view lifetime stay with this host.
pub const Presenter = struct {
    /// Optional component-owned state. Host operations use it only under
    /// the UI lock, and never after release.
    queue: ?*frame_profile.FrameQueue = null,
    // Optional input for a scene underneath transparent UI. Called under
    // the UI lock, before the normal document event dispatch.
    scene_frame: ?*const fn (f64, f64, f64, f64) bool = null,
    scene_pointer: ?*const fn (*ui_mod.Ui, u32, f32, f32, f64, f64) void = null,
    scene_key: ?*const fn (*ui_mod.Ui, u32, u32, u32, [*:0]const u8) bool = null,
    draw: *const fn (*ui_mod.Ui, u32, u32, f32) anyerror!void,
    release: *const fn () void,
};

const View = struct {
    composition_input: ime.Session = .{},
    drag_requested: bool = false,
    text_offer: ?TextOffer = null,
    text_session: usize = 0,
    copy_requested: ?[]u8 = null,
    /// Never reused: a queued callback must not resolve to a new attachment
    /// merely because its predecessor's allocation address was recycled.
    callback_id: usize,
    ui_id: u32,
    view: *anyopaque,
    surface: wgpu.Surface,
    renderer: *gpu.Renderer,
    presenter: ?Presenter = null,
    px_w: u32 = 0,
    px_h: u32 = 0,
    scale: f32 = 2,
    alpha_mode: u32 = wgpu.alpha_mode_premultiplied,
    /// how frames reach the screen; decided at the first frame from
    /// Ui.transparent (a transparent UI on Windows needs composition)
    present_path: enum { undecided, surface, composition } = .undecided,
    /// the surface or composition bridge matches px_w x px_h
    configured: bool = false,
    start: f64 = 0,
    force: bool = true,
    render_failed: bool = false,
    in_frame: bool = false,
    /// A display list may already exist from an accessibility query, a
    /// detached update, or a previous attachment with a different viewport.
    input_layout_ready: bool = false,
    preparing_input: bool = false,
    zero_sized: bool = false,
    /// Set only while this Dawn attachment owns the caret deadline.
    previous_caret: ?bool = null,
    /// an assistive technology has queried the view
    a11y_active: bool = false,
    semantic: a11y.Cache = .{},
    a11y_version: u64 = 0,
    a11y_time: f64 = 0,
    /// presented frames (tests)
    frames: u64 = 0,
    capture_requested: bool = false,
    capture: ?[]u8 = null,
    capture_w: u32 = 0,
    capture_h: u32 = 0,

    fn queue(self: *View) ?*frame_profile.FrameQueue {
        return if (self.presenter) |*p| p.queue else null;
    }
    fn request(self: *View, n: Native) void {
        if (self.queue()) |q| if (!q.request()) return;
        n.requestFrame(self.view);
    }
    fn scheduleNext(self: *View, ui: *ui_mod.Ui, n: Native, immediate: bool) void {
        if (immediate or ui.wantsFrames()) return self.request(n);
        if (self.previous_caret == null) return;
        const delay = ui.caretBlinkDelay() orelse return;
        // A rejected deadline falls back to refresh pacing for this frame.
        if (!n.requestFrameAfter.?(self.view, delay)) self.request(n);
    }
    fn input(self: *View) void {
        if (self.queue()) |q| if (q.counters) |p| {
            p.inputs += 1;
        };
    }
};

var views: std.ArrayList(*View) = .empty;
var next_callback_id: usize = 1;

/// Called with the UI lock held. Use the same time origin as onFrame so a
/// long idle period cannot make a newly typed character blink immediately.
pub fn pollCaret(ui_id: u32) void {
    const hv = viewFor(ui_id) orelse return;
    const ui = uiOf(hv) orelse return;
    ui.host_ticks_caret = true;
    ui.tick(now() - hv.start);
}

/// Called with the UI lock held. Only the attached presenter can schedule
/// its own scene callback. Leave the UI and any pending capture untouched.
pub fn requestSceneFrame(ui_id: u32, queue: *frame_profile.FrameQueue) bool {
    const hv = viewFor(ui_id) orelse return false;
    if (hv.queue() != queue) return false;
    hv.request(native orelse return false);
    return true;
}

fn viewFor(ui_id: u32) ?*View {
    for (views.items) |v| if (v.ui_id == ui_id) return v;
    return null;
}

/// The view behind a native callback's ctx, or null once it is detached.
/// Callbacks run on the main thread and can race ebui_detach_view on the app
/// thread (a callback already dispatched when the handlers are cleared), so
/// every callback resolves its opaque attachment ID here, under the lock,
/// before using it. Native callbacks never retain a dereferenceable View*.
fn liveView(ctx: ?*anyopaque) ?*View {
    const p = ctx orelse return null;
    for (views.items) |v| if (v.callback_id == @intFromPtr(p)) return v;
    return null;
}

fn callbackContext(hv: *View) ?*anyopaque {
    return @ptrFromInt(hv.callback_id);
}

const SurfaceHandles = struct {
    handle: *anyopaque,
    display: ?*anyopaque = null,

    /// Native handle lookup may synchronously dispatch to the event thread
    /// (AppKit's CAMetalLayer). Do this before locking the shared UI state.
    /// The caller owns the native view for the entire attach/detach operation.
    fn resolve(n: Native, v: *anyopaque) ?SurfaceHandles {
        const handle = n.getNativeHandle(v) orelse {
            std.log.err("ebui: view has no native surface handle", .{});
            return null;
        };
        if (builtin.os.tag == .macos or builtin.os.tag == .windows) return .{ .handle = handle };
        // Fall back only for a missing symbol. A null result from the new
        // getter means this view has no safe presentation connection.
        const getDisplay = n.getPresentationDisplay orelse n.getNativeDisplay orelse {
            std.log.err("ebui: native wrapper lacks an X11 display getter", .{});
            return null;
        };
        const display = getDisplay(v) orelse {
            std.log.err("ebui: view has no X11 display", .{});
            return null;
        };
        return .{ .handle = handle, .display = display };
    }
};

/// A Dawn surface using handles already sampled outside the UI lock.
fn createSurface(api: *wgpu.Api, instance: wgpu.Instance, handles: SurfaceHandles) ?wgpu.Surface {
    switch (builtin.os.tag) {
        .macos => {
            var src = wgpu.SurfaceSourceMetalLayer{ .layer = handles.handle };
            return api.instanceCreateSurface(instance, &.{ .next = &src.chain });
        },
        .windows => {
            var src = wgpu.SurfaceSourceWindowsHWND{ .hinstance = GetModuleHandleW(null), .hwnd = handles.handle };
            return api.instanceCreateSurface(instance, &.{ .next = &src.chain });
        },
        else => {
            var src = wgpu.SurfaceSourceXlibWindow{ .display = handles.display.?, .window = @intFromPtr(handles.handle) };
            return api.instanceCreateSurface(instance, &.{ .next = &src.chain });
        },
    }
}

extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;

/// Premultiplied alpha where the surface supports it (Metal, DirectComposition),
/// opaque otherwise (X11/Vulkan surfaces usually offer only opaque/inherit).
fn pickAlphaMode(api: *wgpu.Api, surface: wgpu.Surface, adapter: wgpu.Adapter) u32 {
    var caps = wgpu.SurfaceCapabilities{};
    if (api.surfaceGetCapabilities(surface, adapter, &caps) != wgpu.status_success) return wgpu.alpha_mode_auto;
    defer api.surfaceCapabilitiesFreeMembers(caps);
    const modes = if (caps.alpha_modes) |m| m[0..caps.alpha_mode_count] else &[_]u32{};
    for ([_]u32{ wgpu.alpha_mode_premultiplied, wgpu.alpha_mode_opaque }) |want| {
        for (modes) |m| if (m == want) return want;
    }
    return wgpu.alpha_mode_auto;
}

/// Attach a UI instance to an Electrobun WGPU view (AbstractView*). Call
/// from any thread; returns false if the native wrapper or Dawn is missing.
pub export fn ebui_attach_wgpu_view(ui_id: u32, view: ?*anyopaque, dawn_path: ?[*:0]const u8) bool {
    capi.lock();
    const resolved = loadNative();
    capi.unlock();
    const n = resolved orelse {
        std.log.err("ebui: native wrapper symbols missing", .{});
        return false;
    };
    const v = view orelse return false;
    const Attach = struct {
        ui_id: u32,
        view: *anyopaque,
        dawn_path: ?[*:0]const u8,
        native: Native,
        attached: bool = false,

        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const op: *@This() = @ptrCast(@alignCast(ctx.?));
            op.attached = attachOnMain(op.ui_id, op.view, op.dawn_path, op.native);
        }
    };
    var op = Attach{ .ui_id = ui_id, .view = v, .dawn_path = dawn_path, .native = n };
    // Resolve handles and publish all handlers in one event-thread operation.
    // Native removal must not interleave with a partially attached UI.
    n.runOnMainThread.?(Attach.run, &op);
    return op.attached;
}

fn attachOnMain(ui_id: u32, v: *anyopaque, dawn_path: ?[*:0]const u8, n: Native) bool {
    const handles = SurfaceHandles.resolve(n, v) orelse return false;
    capi.lock();
    const hv = attachLocked(ui_id, v, dawn_path, n, handles) catch null;
    capi.unlock();
    return publish(n, hv);
}

/// Called on the native event thread with the view already created.
pub fn attachPresenter(ui_id: u32, v: *anyopaque, presenter: Presenter) bool {
    capi.lock();
    const n = loadNative() orelse {
        capi.unlock();
        return false;
    };
    const hv = attachPresenterLocked(ui_id, v, n, presenter) catch null;
    capi.unlock();
    return publish(n, hv);
}

// Each native view has one input and destruction callback slot. Check both
// owners under the same capi lock that registers the attachment.
fn attachableUi(ui_id: u32, v: *anyopaque) !*ui_mod.Ui {
    const ui = capi.engine(ui_id) orelse return error.MissingUi;
    for (views.items) |attached| {
        if (attached.ui_id == ui_id or attached.view == v) return error.AlreadyAttached;
    }
    if (next_callback_id == std.math.maxInt(usize)) return error.CallbackIdsExhausted;
    return ui;
}

fn attachPresenterLocked(ui_id: u32, v: *anyopaque, n: Native, presenter: Presenter) !*View {
    const ui = try attachableUi(ui_id, v);
    const hv = try gpa.create(View);
    // The caller still owns the presenter if registration fails.
    errdefer gpa.destroy(hv);
    hv.* = .{ .callback_id = next_callback_id, .ui_id = ui_id, .view = v, .surface = undefined, .renderer = undefined, .presenter = presenter, .start = now() };
    return register(hv, ui, n);
}

fn publish(n: Native, hv: ?*View) bool {
    const attached = hv orelse return false;
    // Publish only the fully initialized context. AppKit handler registration
    // waits for main, whose existing frame callbacks may need the UI lock.
    n.setUIHandlers(attached.view, callbackContext(attached), onPointer, onKey, onText, onFrame);
    if (n.fileDrop) |install| install(attached.view, callbackContext(attached), onFileDrop);
    if (n.setImeHandlers) |install| install(attached.view, callbackContext(attached), onImeEdit, onImeRanges);
    if (n.setA11yHandlers) |f| f(attached.view, callbackContext(attached), onA11yRequest, onA11yAction);
    n.setUIDestroyHandler(attached.view, callbackContext(attached), onNativeViewDestroyed);
    // The first frame is asynchronous. The optional setter delivers an
    // initial sample synchronously and can request a frame via capi.unlock.
    // Do not dereference the attachment after publishing the callback.
    const view = attached.view;
    const ctx = callbackContext(attached);
    n.requestFrame(view);
    if (n.setMotion) |install| install(view, ctx, onMotion);
    return true;
}

fn attachLocked(ui_id: u32, v: *anyopaque, dawn_path: ?[*:0]const u8, n: Native, handles: SurfaceHandles) !*View {
    const ui = try attachableUi(ui_id, v);
    if (dawn_api == null) {
        const api = try gpa.create(wgpu.Api);
        errdefer gpa.destroy(api);
        const path = if (dawn_path) |p| std.mem.span(p) else wgpu.defaultLibraryPath();
        api.* = wgpu.Api.load(path) catch |e| {
            std.log.err("ebui: cannot load Dawn from {s}: {}", .{ path, e });
            return e;
        };
        errdefer api.lib.close();
        // Cache only a usable pair. A failed first attach can be retried.
        dawn_instance = api.createInstance(null) orelse return error.NoInstance;
        dawn_api = api;
    }
    const api = dawn_api.?;
    const instance = dawn_instance.?;
    // The instance and device are shared. Only the surface, renderer and
    // view transfer to releaseView when registration succeeds.
    const surface = createSurface(api, instance, handles) orelse return error.NoSurface;
    errdefer api.surfaceRelease(surface);
    if (dawn_ctx == null) {
        dawn_ctx = wgpu.Context.createWithInstance(api, instance, surface) catch |e| {
            std.log.err("ebui: no WebGPU device: {}", .{e});
            return e;
        };
        dawn_ctx.?.logAdapter();
    }
    const r = try gpu.Renderer.init(gpa, api, dawn_ctx.?, ui.fonts, wgpu.TextureFormat.bgra8_unorm);
    errdefer r.deinit();
    r.store = &ui.images;
    const hv = try gpa.create(View);
    errdefer gpa.destroy(hv);
    hv.* = .{ .callback_id = next_callback_id, .ui_id = ui_id, .view = v, .surface = surface, .renderer = r, .start = now(), .alpha_mode = pickAlphaMode(api, surface, dawn_ctx.?.adapter) };
    return register(hv, ui, n);
}

fn register(hv: *View, ui: *ui_mod.Ui, n: Native) !*View {
    const ui_id = hv.ui_id;
    try views.append(gpa, hv);
    next_callback_id += 1;
    // capi.unlock also checks wantsFrames(). Suppress continuous refreshes
    // only for a successfully registered Dawn view with a timer-capable host.
    // Spark and the native component presenter manage their own deadlines.
    if (hv.presenter == null and n.requestFrameAfter != null) {
        hv.previous_caret = ui.host_ticks_caret;
        ui.host_ticks_caret = true;
    }
    ui.ix.host = .{
        .ctx = callbackContext(hv),
        .set_cursor = setCursor,
        .clipboard_read = clipboardRead,
        .clipboard_write = clipboardWrite,
        .ime_rect = imeRect,
        .begin_window_drag = beginDrag,
        .drag_text = if (n.textDrag != null) stageTextDrag else null,
        .request_frame = requestFrameCb,
    };
    if (capi.instance(ui_id)) |inst| {
        inst.request_frame = requestFrameFromCapi;
        inst.request_frame_ctx = callbackContext(hv);
        inst.input_dispatch = n.runOnMainThread;
    }
    return hv;
}

pub export fn ebui_detach_view(ui_id: u32) void {
    detachView(ui_id, releaseView);
}

fn detachView(ui_id: u32, comptime release: fn (*View) void) void {
    capi.lock();
    const n = native;
    capi.unlock();
    const Detach = struct {
        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const id: *const u32 = @ptrCast(@alignCast(ctx.?));
            detachOnMain(id.*, release);
        }
    };
    var id = ui_id;
    if (n) |api| {
        // Dispatch before taking the UI lock, and keep retirement, handler
        // removal and GPU release together. A queued JS close listener may
        // run after native removal; it then finds an already retired UI.
        api.runOnMainThread.?(Detach.run, &id);
    } else {
        detachOnMain(ui_id, release);
    }
}

fn onNativeViewDestroyed(ctx: ?*anyopaque) callconv(.c) void {
    nativeViewDestroyed(ctx, releaseView);
}

fn nativeViewDestroyed(ctx: ?*anyopaque, comptime release: fn (*View) void) void {
    capi.lock();
    const id = if (liveView(ctx)) |hv| hv.ui_id else null;
    capi.unlock();
    // The wrapper invokes this on its event thread, before destroying the
    // native view. The monotonic callback token also rejects stale delivery.
    if (id) |ui_id| detachOnMain(ui_id, release);
}

fn detachOnMain(ui_id: u32, comptime release: fn (*View) void) void {
    capi.lock();
    const hv = retireView(ui_id);
    const n = native;
    capi.unlock();
    const retired = hv orelse return;
    // Keep the context allocated until main has removed its handlers. A frame
    // already dispatched before retirement can acquire the lock and find no
    // liveView; it cannot mistake this address for a subsequently attached UI.
    // Never wait for main while holding capi.lock (main may be in onFrame).
    if (n) |api| {
        api.setUIDestroyHandler(retired.view, null, null);
        api.setUIHandlers(retired.view, null, null, null, null, null);
        if (api.setA11yHandlers) |f| f(retired.view, null, null, null);
        if (retired.present_path == .composition) if (api.composition) |c| c.release(retired.view);
    }
    capi.lock();
    defer capi.unlock();
    release(retired);
}

/// Stop accepting callbacks before dropping the lock to unregister with the
/// native host. An in-progress callback holds this lock, so it finishes first.
fn retireView(ui_id: u32) ?*View {
    const hv = viewFor(ui_id) orelse return null;
    if (hv.text_session != 0 or hv.text_offer != null) {
        if (uiOf(hv)) |ui| ui.ix.cancelPress(0);
        clearTextDrag(hv);
    }
    for (views.items, 0..) |x, i| if (x == hv) {
        _ = views.swapRemove(i);
        break;
    };
    if (capi.instance(ui_id)) |inst| {
        if (hv.previous_caret) |previous| inst.ui.host_ticks_caret = previous;
        hv.composition_input.reset(inst.ui.gpa);
        inst.ui.ix.cancelComposition();
        inst.request_frame = null;
        inst.request_frame_ctx = null;
        inst.input_dispatch = null;
        inst.ui.ix.host = .{};
    }
    return hv;
}

fn releaseView(hv: *View) void {
    hv.semantic.deinit(gpa);
    if (hv.presenter) |p| p.release() else {
        hv.renderer.deinit();
        if (dawn_api) |api| api.surfaceRelease(hv.surface);
    }
    if (hv.capture) |pixels| gpa.free(pixels);
    gpa.destroy(hv);
}

fn now() f64 {
    if (builtin.os.tag == .windows) {
        var freq: i64 = 0;
        var counter: i64 = 0;
        _ = QueryPerformanceFrequency(&freq);
        _ = QueryPerformanceCounter(&counter);
        return @as(f64, @floatFromInt(counter)) / @as(f64, @floatFromInt(@max(freq, 1)));
    }
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) c_int;

fn requestFrameFromCapi(ctx: ?*anyopaque) void {
    const hv = liveView(ctx) orelse return;
    // A zero-size frame cannot consume dirty flags or advance animations.
    // Native resize events and explicit requests can still wake the view.
    if (hv.in_frame or hv.zero_sized) return;
    if (native) |n| hv.request(n);
}

fn requestFrameCb(ctx: ?*anyopaque) void {
    requestFrameFromCapi(ctx);
}

fn uiOf(hv: *View) ?*ui_mod.Ui {
    return capi.engine(hv.ui_id);
}

fn inputFor(hv: *View) ?capi.NativeInput {
    return (capi.instance(hv.ui_id) orelse return null).native_input;
}

// A native move can enter an OS event loop. Request it while dispatching
// the press, but begin the move only after the guest has unwound.
fn requestWindowDrag(ctx: ?*anyopaque) bool {
    const hv = liveView(ctx) orelse return false;
    hv.drag_requested = true;
    return true;
}

fn clearTextDrag(hv: *View) void {
    if (hv.text_offer) |offer| gpa.free(offer.bytes);
    hv.text_offer = null;
    const token = hv.text_session;
    hv.text_session = 0;
    if (token != 0) {
        if (native) |n| if (n.textDrag) |send| {
            // Clearing never waits on the event thread while we own the UI lock.
            _ = send(hv.view, null, 0, false, token, onTextDrag);
        };
    }
}

fn stageTextDrag(ctx: ?*anyopaque, text: []const u8, move: bool) void {
    const hv = liveView(ctx) orelse return;
    if (text.len == 0) return clearTextDrag(hv);
    if (hv.text_session != 0 or hv.text_offer != null) return;
    hv.text_offer = .{ .bytes = gpa.dupe(u8, text) catch return, .move = move };
}

fn onTextDrag(token: usize, kind: u32, x: f64, y: f64, flags: u32) callconv(.c) bool {
    capi.lock();
    defer capi.unlock();
    if (token == 0) return false;
    for (views.items) |hv| {
        if (hv.text_session != token) continue;
        const ui = uiOf(hv) orelse return false;
        const current = ui.ix.dragging() and ui.ix.canDragText();
        if (kind == 3) return current;
        const fx: f32 = @floatCast(x);
        const fy: f32 = @floatCast(y);
        const m = mods(flags);
        var accepted = false;
        if (!current or kind == 2) {
            hv.text_session = 0;
            ui.ix.cancelPress(0);
            ui.ix.pointerLeaveWindow();
        } else if (kind <= 1) {
            ui.ix.pointerMove(fx, fy, m);
            accepted = ui.ix.internal_drag.accepted;
            if (kind == 1) {
                hv.text_session = 0;
                ui.ix.pointerUp(fx, fy, 0, m);
            }
        }
        hv.force = hv.force or ui.doc.needs_paint;
        if (native) |n| hv.request(n);
        return accepted;
    }
    return false;
}

// Keep the ordinary pointer path until a real drag leaves the view. The
// wrapper verifies its current platform event before it accepts a handoff.
fn exportTextDrag(hv: *View, ui: *ui_mod.Ui, send: TextDragFn, x: f32, y: f32) void {
    const offer = hv.text_offer orelse return;
    if (x >= 0 and y >= 0 and x < ui.ix.L.viewport_w and y < ui.ix.L.viewport_h) return;
    hv.text_offer = null;
    defer gpa.free(offer.bytes);
    if (!ui.ix.dragging() or !ui.ix.canDragText() or next_text_drag == 0) return;
    const view = hv.view;
    const ctx = callbackContext(hv);
    const token = next_text_drag;
    next_text_drag +%= 1;
    hv.text_session = token;
    capi.unlock();
    const started = send(view, offer.bytes.ptr, offer.bytes.len, offer.move, token, onTextDrag);
    capi.lock();
    // A synchronous callback can detach or replace the view.
    if (!started) {
        const attached = liveView(ctx) orelse return;
        if (attached.text_session == token) attached.text_session = 0;
    }
}

// All three native wrappers send 0 primary, 1 secondary, 2 middle.
// The retained event dispatcher uses DOM numbering for contextmenu.
fn domButton(button: f64) u8 {
    return if (button == 1) 2 else if (button == 2) 1 else 0;
}

test "native secondary presses become DOM right clicks" {
    try std.testing.expectEqual(@as(u8, 0), domButton(0));
    try std.testing.expectEqual(@as(u8, 2), domButton(1));
    try std.testing.expectEqual(@as(u8, 1), domButton(2));
}

fn onFileDrop(ctx: ?*anyopaque, x: f64, y: f64, name: ?[*:0]const u8) callconv(.c) bool {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return false;
    const input = inputFor(hv) orelse return false;
    const drop = input.file_drop orelse return false;
    if (hv.text_session != 0 or !std.math.isFinite(x) or !std.math.isFinite(y)) return false;
    const path = if (name) |ptr| std.mem.span(ptr) else "";
    if (name != null and (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path))) return false;
    const accepted = drop(input.context, @floatCast(x), @floatCast(y), path);
    if (accepted and name != null) {
        hv.input();
        if (native) |n| hv.request(n);
    }
    return accepted;
}

// publish() requests a frame before Spark mounts its template. An empty
// scene can already handle controls, but its layout cannot hit mounted UI.
fn hasInputContent(ui: *const ui_mod.Ui) bool {
    const root = ui.doc.documentElement();
    if (root == 0) return false;
    const body = ui.doc.node(root).last_child;
    return body != 0 and (ui.doc.node(body).tag != ui.doc.atoms.body or
        ui.doc.node(body).first_child != 0 or ui.pending_autofocus != 0);
}

// Input can arrive before the first paced frame with content. Hit regions
// and autofocus both come from Ui.update. Build the initial display list
// on demand, leaving surface configuration and submission to onFrame.
fn prepareFirstInput(hv: *View, ui: *ui_mod.Ui) bool {
    if (hv.input_layout_ready) return true;
    if (hv.in_frame) return false;
    const n = native orelse return true;
    if (!hasInputContent(ui)) return true;
    const ctx = callbackContext(hv);
    hv.preparing_input = true;
    defer if (liveView(ctx)) |current| {
        current.preparing_input = false;
    };
    var w: f64 = 0;
    var h: f64 = 0;
    var scale: f64 = 1;
    n.getMetrics(hv.view, &w, &h, &scale);
    if (w < 1 or h < 1 or liveView(ctx) != hv or uiOf(hv) != ui) return false;
    hv.force = true;
    ui.resize(@floatCast(w), @floatCast(h), @floatCast(scale));
    ui.tick(now() - hv.start);
    _ = ui.update() catch return false;
    // Autofocus can call application code and retire the attachment.
    if (liveView(ctx) != hv or uiOf(hv) != ui) return false;
    hv.input_layout_ready = hasInputContent(ui);
    return true;
}

fn onPointer(ctx: ?*anyopaque, kind: u32, x: f64, y: f64, a: f64, b: f64, mods_raw: u32) callconv(.c) void {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    if (hv.preparing_input) return;
    // Only system callbacks own a transferred gesture. A stray mouse-up
    // from the original press must not turn into a second local drop.
    if (hv.text_session != 0 and (kind == 0 or kind == 2 or kind == 5)) return;
    hv.input();
    const ui = uiOf(hv) orelse return;
    if ((kind == 1 or kind == 3) and !prepareFirstInput(hv, ui)) return;
    const m = mods(mods_raw);
    const fx: f32 = @floatCast(x);
    const fy: f32 = @floatCast(y);
    if (kind == 3) if (inputFor(hv)) |filter| {
        const result = filter.send(filter.context, .{ .wheel = .{
            .x = fx,
            .y = fy,
            .dx = @floatCast(-a),
            .dy = @floatCast(-b),
        } });
        if (liveView(ctx) != hv or uiOf(hv) != ui) return;
        if (result == .handled) {
            if (native) |n| hv.request(n);
            return;
        }
    };
    if (hv.presenter) |p| if (p.scene_pointer) |send| {
        send(ui, kind, fx, fy, a, b);
        if (liveView(ctx) != hv or uiOf(hv) != ui) return;
    };
    const saved = if (kind == 1 and inputFor(hv) != null) ui.ix.host.begin_window_drag else null;
    switch (kind) {
        0 => ui.ix.pointerMove(fx, fy, m),
        1 => {
            if (saved != null) ui.ix.host.begin_window_drag = requestWindowDrag;
            ui.ix.pointerDown(fx, fy, domButton(a), m);
        },
        2 => ui.ix.pointerUp(fx, fy, domButton(a), m),
        3 => ui.ix.wheel(fx, fy, @floatCast(-a), @floatCast(-b), m),
        5 => if (ui.ix.host.drag_text == null or !ui.ix.canDragText()) ui.ix.pointerLeaveWindow(),
        else => {},
    }
    // Event handlers can close or reattach the UI. Do not restore the old
    // host's drag hook or schedule work on a retired attachment.
    if (liveView(ctx) != hv or uiOf(hv) != ui) return;
    if (saved != null) ui.ix.host.begin_window_drag = saved;
    hv.force = hv.force or ui.doc.needs_paint;
    const drag = hv.drag_requested;
    hv.drag_requested = false;
    if (native) |n| {
        const view = hv.view;
        hv.request(n);
        if (drag) {
            capi.unlock();
            defer capi.lock();
            _ = n.beginWindowDrag(view);
        } else if (kind == 0 and hv.text_offer != null) {
            if (n.textDrag) |send| exportTextDrag(hv, ui, send, fx, fy);
        }
    }
}

fn mods(raw: u32) events.Modifiers {
    return .{ .shift = raw & 1 != 0, .ctrl = raw & 2 != 0, .alt = raw & 4 != 0, .meta = raw & 8 != 0 };
}

/// The DOM key name of a non-printable key, or null for printable keys.
///
/// Key contract: on Windows and Linux `code` is unused (0) and
/// `charactersIgnoringModifiers` carries the DOM `key` value ("Enter",
/// "ArrowLeft", "a", "A", ...), so each wrapper maps its own key codes once.
/// The macOS wrapper still sends virtual key codes (TODO: move it to the same
/// contract and drop macNamedKey).
fn namedKey(code: u32, key: []const u8) ?[]const u8 {
    if (builtin.os.tag == .macos) return macNamedKey(code);
    return if (isNamedKeyValue(key)) key else null;
}

/// DOM named key values are ASCII identifiers ("Enter", "F5"); printable key
/// values are a single character (possibly multi-byte).
fn isNamedKeyValue(key: []const u8) bool {
    if (key.len < 2) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return std.ascii.isUpper(key[0]);
}

const macNamedKey = @import("macos_keys.zig").namedKey;

fn onKey(ctx: ?*anyopaque, code: u32, mods_raw: u32, down: u32, repeat: u32, chars: [*:0]const u8, raw: [*:0]const u8) callconv(.c) u32 {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return 0;
    const ui = uiOf(hv) orelse return 0;
    // Standalone Shift belongs only to a scene. Preserve the modifier on
    // ordinary keys, and let a held scene key release even during composition.
    if (std.mem.eql(u8, std.mem.span(raw), "Shift")) {
        const send = (hv.presenter orelse return 0).scene_key orelse return 0;
        if (down != 0) {
            if (hv.preparing_input or repeat != 0 or mods_raw & 14 != 0 or hv.composition_input.active(&ui.ix)) return 0;
            if (!prepareFirstInput(hv, ui)) return 0;
        }
        if (!send(ui, code, mods_raw, down, raw)) return 0;
        if (liveView(ctx)) |view| if (native) |n| view.request(n);
        return 1;
    }
    if (hv.preparing_input) return 0;
    hv.input();
    if (down != 0 and !prepareFirstInput(hv, ui)) return 0;
    const m = mods(mods_raw);
    defer if (liveView(ctx)) |view| {
        if (native) |n| view.request(n);
    };
    // Input methods own navigation, confirmation and deletion while
    // composing. In particular, Return must not also reach a terminal.
    if (hv.composition_input.active(&ui.ix)) return 0;
    if (down != 0 and hv.composition_input.owner != null) hv.composition_input.reset(ui.gpa);
    if (hv.presenter) |p| if (p.scene_key) |send| {
        if (send(ui, code, mods_raw, down, raw)) return 1;
    };
    if (inputFor(hv)) |filter| {
        const named = namedKey(code, std.mem.span(raw));
        const key = named orelse if (m.ctrl or m.meta or down == 0) std.mem.span(raw) else std.mem.span(chars);
        const saved = ui.ix.host.clipboard_write;
        if (saved != null) ui.ix.host.clipboard_write = collectClipboardWrite;
        const result = filter.send(filter.context, .{ .key = .{ .key = key, .mods = m, .down = down != 0, .named = named != null } });
        ui.ix.host.clipboard_write = saved;
        if (hv.copy_requested) |copy| {
            hv.copy_requested = null;
            capi.unlock();
            defer capi.lock();
            defer gpa.free(copy);
            clipboardWrite(null, copy);
            return 1;
        }
        switch (result) {
            .handled => return 1,
            .allow_text => return 0,
            .pass => {},
            .request_paste => {
                // Platform clipboard access may pump the native event loop.
                const focused = ui.doc.focused;
                capi.unlock();
                const clip = clipboardRead(null, gpa);
                capi.lock();
                if (clip) |bytes| {
                    defer {
                        @memset(@as([]volatile u8, bytes), 0);
                        gpa.free(bytes);
                    }
                    const current = liveView(ctx) orelse return 1;
                    const fresh = inputFor(current) orelse return 1;
                    const engine = uiOf(current) orelse return 1;
                    if (fresh.context == filter.context and focused == engine.doc.focused)
                        _ = fresh.send(fresh.context, .{ .paste = bytes });
                }
                return 1;
            },
        }
    }
    if (namedKey(code, std.mem.span(raw))) |k| {
        if (down != 0) ui.ix.keyDown(k, m) else ui.ix.keyUp(k, m);
        return 1;
    }
    if (m.meta or m.ctrl) {
        const k = std.mem.span(raw);
        if (down != 0) ui.ix.keyDown(k, m) else ui.ix.keyUp(k, m);
        return 1;
    }
    const k = std.mem.span(chars);
    if (down != 0) ui.ix.keyDown(k, m) else ui.ix.keyUp(std.mem.span(raw), m);
    // printable keys go on to the input method for text insertion
    return 0;
}

fn onText(ctx: ?*anyopaque, kind: u32, text: [*:0]const u8, sel: u32) callconv(.c) void {
    textEvent(ctx, kind, std.mem.span(text), .{ .bytes = sel }, .{});
}

// Only the current attachment may invalidate the UI, even when a delayed
// desktop notification targets a reused native view. A real change marks
// the document dirty and capi.unlock schedules the normal presenter once.
fn onMotion(ctx: ?*anyopaque, reduced: bool) callconv(.c) void {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    const ui = uiOf(hv) orelse return;
    _ = ui.setReducedMotion(reduced);
}

fn onImeEdit(ctx: ?*anyopaque, kind: u32, text: [*:0]const u8, start: usize, len: usize, replace_start: usize, replace_len: usize) callconv(.c) void {
    textEvent(ctx, kind, std.mem.span(text), .{ .utf16 = .{ .start = start, .len = len } }, .{ .start = replace_start, .len = replace_len });
}

fn onImeRanges(ctx: ?*anyopaque, result: *[4]usize) callconv(.c) bool {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return false;
    const ui = uiOf(hv) orelse return false;
    result.* = hv.composition_input.ranges(&ui.ix) orelse return false;
    return true;
}

fn textEvent(ctx: ?*anyopaque, kind: u32, text: []const u8, selection: ime.Selection, replacement: ime.Range) void {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    if (hv.preparing_input) return;
    hv.input();
    const ui = uiOf(hv) orelse return;
    if (kind <= 1 and text.len != 0 and !prepareFirstInput(hv, ui)) return;
    hv.composition_input.deliver(&ui.ix, inputFor(hv), kind, text, selection, replacement);
    if (liveView(ctx)) |view| if (native) |n| view.request(n);
}

// register and retireView install and clear this attachment's unique callback
// ID. Recheck it in constant time after callbacks without touching a retired
// View or scanning the other windows.
fn frameInstance(ui_id: u32, ctx: ?*anyopaque) ?*capi.Instance {
    const inst = capi.instance(ui_id) orelse return null;
    return if (inst.request_frame_ctx == ctx) inst else null;
}

fn onFrame(ctx: ?*anyopaque, t: f64) callconv(.c) void {
    _ = t;
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    const queue = hv.queue();
    if (queue) |q| q.received();
    if (hv.preparing_input or hv.in_frame) return;
    const profile = if (queue) |q| q.counters else null;
    const ui_id = hv.ui_id;
    const ui = uiOf(hv) orelse return;
    const n = native orelse return;
    hv.in_frame = true;
    defer if (frameInstance(ui_id, ctx) != null) {
        hv.in_frame = false;
    };
    var w: f64 = 0;
    var h: f64 = 0;
    var scale: f64 = 2;
    n.getMetrics(hv.view, &w, &h, &scale);
    if (frameInstance(ui_id, ctx) == null) return;
    hv.zero_sized = w < 1 or h < 1;
    if (hv.zero_sized) {
        hv.force = true;
        hv.render_failed = false;
        return;
    }
    const pw: u32 = @intFromFloat(@round(w * scale));
    const ph: u32 = @intFromFloat(@round(h * scale));
    if (pw != hv.px_w or ph != hv.px_h or @as(f32, @floatCast(scale)) != hv.scale) {
        hv.px_w = pw;
        hv.px_h = ph;
        hv.scale = @floatCast(scale);
        hv.configured = false;
        hv.render_failed = false;
        ui.resize(@floatCast(w), @floatCast(h), hv.scale);
        hv.force = true;
    }
    if (!hv.configured) {
        if (hv.presenter == null) configurePresent(hv, ui, n);
        if (frameInstance(ui_id, ctx) == null) return;
        hv.configured = true;
    }
    const update_start = now();
    ui.tick(update_start - hv.start);
    const updated: ?bool = ui.update() catch null;
    // Autofocus may retire or replace the attachment inside update().
    const inst = frameInstance(ui_id, ctx) orelse return;
    if (!hv.input_layout_ready and updated != null) hv.input_layout_ready = hasInputContent(ui);
    const changed = updated orelse false;
    if (profile) |p| {
        p.callbacks += 1;
        p.changed += @intFromBool(changed);
        p.update_ms += (now() - update_start) * 1000;
    }
    if (inst.watches.count() != 0) {
        capi.reportWatchedRects(inst);
        if (frameInstance(ui_id, ctx) == null) return;
    }
    var retry = false;
    if (changed or hv.force or hv.capture_requested) {
        hv.force = false;
        const presented = render(hv, ui) catch |e| failed: {
            if (frameInstance(ui_id, ctx) == null) return;
            if (!hv.render_failed) std.log.warn("ebui render failed ({}), retrying once", .{e});
            break :failed false;
        };
        if (frameInstance(ui_id, ctx) == null) return;
        // update() may have consumed all dirty flags. Retry once, then
        // keep the frame and capture pending for the next natural wake.
        if (presented) {
            hv.frames += 1;
        } else {
            retry = !hv.render_failed;
            hv.force = true;
        }
        hv.render_failed = !presented;
        if (presented and hv.capture_requested) {
            hv.capture_requested = false;
            if (hv.capture) |c| gpa.free(c);
            hv.capture = if (hv.presenter != null) null else hv.renderer.readPixels(gpa) catch null;
            hv.capture_w = hv.px_w;
            hv.capture_h = hv.px_h;
        }
    }
    if (hv.a11y_active and ui.doc.version != hv.a11y_version and now() - hv.a11y_time > 0.1) {
        pushA11y(hv, ui, false);
        if (frameInstance(ui_id, ctx) == null) return;
    }
    var animate = false;
    if (hv.presenter) |p| if (p.scene_frame) |frame| {
        animate = frame(now(), w, h, scale);
        if (frameInstance(ui_id, ctx) == null) return;
    };
    hv.scheduleNext(ui, n, animate or retry);
}

fn pushA11y(hv: *View, ui: *ui_mod.Ui, requested: bool) void {
    const n = native orelse return;
    const f = n.setA11yTree orelse return;
    const ui_id = hv.ui_id;
    const ctx = callbackContext(hv);
    _ = ui.update() catch return;
    if (frameInstance(ui_id, ctx) == null) return;
    const changed = hv.semantic.update(gpa, ui) catch return;
    hv.a11y_version = ui.doc.version;
    hv.a11y_time = now();
    // Answer explicit requests even if the wrapper has cleared its copy.
    // Repeated automatic pushes would reparse the tree and emit UIA events.
    if (requested or changed) f(hv.view, hv.semantic.bytes.items.ptr, hv.semantic.bytes.items.len);
}

fn onA11yRequest(ctx: ?*anyopaque) callconv(.c) void {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    const ui = uiOf(hv) orelse return;
    hv.a11y_active = true;
    pushA11y(hv, ui, true);
}

fn onA11yAction(ctx: ?*anyopaque, node: u32, action: u32, value: [*:0]const u8) callconv(.c) void {
    capi.lock();
    defer capi.unlock();
    const hv = liveView(ctx) orelse return;
    hv.input();
    const ui = uiOf(hv) orelse return;
    const act = std.enums.fromInt(a11y.Action, action) orelse return;
    a11y.perform(ui, node, act, std.mem.span(value));
    if (native) |n| hv.request(n);
}

/// Size the surface (or composition bridge) to px_w x px_h. A transparent UI
/// composites with alpha where the platform needs a separate path for it
/// (Windows: Dawn's HWND swapchains are opaque); if that is unavailable the
/// view falls back to its surface, with opaque transparent areas.
fn configurePresent(hv: *View, ui: *ui_mod.Ui, n: Native) void {
    const device = dawn_ctx.?.device;
    if (hv.present_path == .undecided) {
        hv.present_path = if (ui.transparent and n.composition != null) .composition else .surface;
    }
    if (hv.present_path == .composition) {
        if (n.composition.?.configure(hv.view, device, hv.px_w, hv.px_h)) return;
        std.log.warn("ebui: no DirectComposition for a transparent view; drawing it opaque", .{});
        n.composition.?.release(hv.view);
        hv.present_path = .surface;
    }
    dawn_api.?.surfaceConfigure(hv.surface, &.{ .device = device, .format = wgpu.TextureFormat.bgra8_unorm, .width = hv.px_w, .height = hv.px_h, .alpha_mode = hv.alpha_mode });
}

fn render(hv: *View, ui: *ui_mod.Ui) !bool {
    if (hv.presenter) |p| {
        try p.draw(ui, hv.px_w, hv.px_h, hv.scale);
        return true;
    }
    const api = dawn_api.?;
    try hv.renderer.render(&ui.dl, hv.px_w, hv.px_h, hv.scale);
    if (hv.present_path == .composition) return renderComposited(hv);
    var st = wgpu.SurfaceTexture{};
    api.surfaceGetCurrentTexture(hv.surface, &st);
    defer if (st.texture) |texture| api.textureRelease(texture);
    if (st.status != wgpu.surface_status_optimal and st.status != wgpu.surface_status_suboptimal) {
        if (st.status != wgpu.surface_status_timeout) hv.configured = false;
        return false;
    }
    const tex = st.texture orelse return false;
    const view = api.textureCreateView(tex, null) orelse return false;
    defer api.textureViewRelease(view);
    try hv.renderer.present(view);
    if (hv.renderer.ctx.presentSurface(hv.surface) != wgpu.status_success) {
        hv.configured = false;
        return false;
    }
    return true;
}

fn renderComposited(hv: *View) !bool {
    const api = dawn_api.?;
    const comp = native.?.composition.?;
    // a failed bridge is retired by the wrapper; configure it again next frame
    const tex = comp.acquire(hv.view) orelse {
        hv.configured = false;
        return false;
    };
    defer api.textureRelease(tex);
    const view = api.textureCreateView(tex, null) orelse return false;
    defer api.textureViewRelease(view);
    try hv.renderer.present(view);
    if (!comp.present(hv.view)) {
        hv.configured = false;
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Test hooks
// ---------------------------------------------------------------------------

export fn ebui_host_frames(ui_id: u32) u64 {
    capi.lock();
    defer capi.unlock();
    const hv = viewFor(ui_id) orelse return 0;
    return hv.frames;
}

/// Force a present without a GPU readback. Frame synchronization and synthetic
/// input use this path; only callers actually inspecting pixels need a capture.
export fn ebui_request_frame(ui_id: u32) void {
    capi.lock();
    defer capi.unlock();
    const hv = viewFor(ui_id) orelse return;
    hv.force = true;
    if (native) |n| hv.request(n);
}

/// Ask the next frame to read back its pixels (see ebui_capture_pixel).
export fn ebui_request_capture(ui_id: u32) void {
    capi.lock();
    defer capi.unlock();
    const hv = viewFor(ui_id) orelse return;
    if (hv.capture) |c| gpa.free(c);
    hv.capture = null;
    hv.capture_requested = true;
    if (native) |n| hv.request(n);
}

export fn ebui_capture_ready(ui_id: u32) bool {
    capi.lock();
    defer capi.unlock();
    const hv = viewFor(ui_id) orelse return false;
    return hv.capture != null;
}

/// RGBA (premultiplied) of the captured frame at a point in CSS px.
export fn ebui_capture_pixel(ui_id: u32, x: f32, y: f32, out: *[4]u8) bool {
    capi.lock();
    defer capi.unlock();
    const hv = viewFor(ui_id) orelse return false;
    const px = hv.capture orelse return false;
    const dx: u32 = @intFromFloat(@max(0, x * hv.scale));
    const dy: u32 = @intFromFloat(@max(0, y * hv.scale));
    if (dx >= hv.capture_w or dy >= hv.capture_h) return false;
    const i = (@as(usize, dy) * hv.capture_w + dx) * 4;
    out.* = px[i..][0..4].*;
    return true;
}

fn setCursor(ctx: ?*anyopaque, c: events.Cursor) void {
    _ = ctx;
    const n = native orelse return;
    var buf: [32]u8 = undefined;
    const name = @tagName(c);
    var len: usize = 0;
    for (name) |ch| {
        if (len + 1 >= buf.len) break;
        buf[len] = if (ch == '_') '-' else ch;
        len += 1;
    }
    buf[len] = 0;
    n.setCursor(@ptrCast(&buf));
}

fn clipboardRead(ctx: ?*anyopaque, a: std.mem.Allocator) ?[]u8 {
    _ = ctx;
    const n = native orelse return null;
    const f = n.clipboardReadText orelse return null;
    // the wrappers return a malloc'd copy owned by the caller. The wrapper's C
    // runtime may not be ours (Windows links it statically), so free it with
    // the wrapper's own free where it exports one.
    const p = f() orelse return null;
    defer if (n.clipboardFreeText) |free| free(p) else if (builtin.os.tag != .windows) std.c.free(@constCast(p));
    return a.dupe(u8, std.mem.span(p)) catch null;
}

fn collectClipboardWrite(ctx: ?*anyopaque, text: []const u8) void {
    const hv = liveView(ctx) orelse return;
    const copy = gpa.dupe(u8, text) catch return;
    if (hv.copy_requested) |previous| gpa.free(previous);
    hv.copy_requested = copy;
}

fn clipboardWrite(ctx: ?*anyopaque, text: []const u8) void {
    _ = ctx;
    const n = native orelse return;
    const f = n.clipboardWriteText orelse return;
    const z = gpa.dupeSentinel(u8, text, 0) catch return;
    defer gpa.free(z);
    f(z.ptr);
}

fn imeRect(ctx: ?*anyopaque, r: geom.Rect) void {
    const hv = liveView(ctx) orelse return;
    if (native) |n| n.setImeRect(hv.view, r.x, r.y, r.w, r.h);
}

fn beginDrag(ctx: ?*anyopaque) bool {
    const hv = liveView(ctx) orelse return false;
    const n = native orelse return false;
    return n.beginWindowDrag(hv.view);
}

const TestCaretHost = struct {
    immediate: usize = 0,
    metric_reads: usize = 0,
    delay: ?u32 = null,
    reject: bool = false,
    extent: f64 = 0,

    fn request(ptr: ?*anyopaque) callconv(.c) void {
        const host: *@This() = @ptrCast(@alignCast(ptr.?));
        host.immediate += 1;
    }
    fn after(ptr: ?*anyopaque, delay: u32) callconv(.c) bool {
        const host: *@This() = @ptrCast(@alignCast(ptr.?));
        std.debug.assert(host.delay == null and delay > 0 and delay <= 500);
        host.delay = delay;
        return !host.reject;
    }
    fn metrics(ptr: ?*anyopaque, w: *f64, h: *f64, scale: *f64) callconv(.c) void {
        const host: *@This() = @ptrCast(@alignCast(ptr.?));
        host.metric_reads += 1;
        w.* = host.extent;
        h.* = host.extent;
        scale.* = 1;
    }
    fn cursor(_: [*:0]const u8) callconv(.c) void {}
    fn ignoreIme(_: ?*anyopaque, _: f64, _: f64, _: f64, _: f64) callconv(.c) void {}
    fn callbacks() Native {
        var n: Native = undefined;
        n.requestFrame = request;
        n.requestFrameAfter = after;
        n.setMotion = null;
        n.runOnMainThread = null;
        n.textDrag = null;
        n.composition = null;
        n.getMetrics = metrics;
        n.setCursor = cursor;
        n.setImeRect = ignoreIme;
        return n;
    }
    fn view(self: *@This(), id: u32) View {
        return .{ .callback_id = next_callback_id, .ui_id = id, .view = self, .renderer = undefined, .surface = undefined, .force = false };
    }
    // Drive the real document and scheduling policy with a deterministic
    // clock. Include the outer unlock, which can itself issue frame requests.
    fn step(self: *@This(), hv: *View, ui: *ui_mod.Ui, time: f64) !void {
        self.immediate = 0;
        self.delay = null;
        capi.lock();
        defer capi.unlock();
        hv.in_frame = true;
        defer hv.in_frame = false;
        ui.tick(time);
        _ = try ui.update();
        if (!hv.input_layout_ready) hv.input_layout_ready = hasInputContent(ui);
        hv.scheduleNext(ui, native.?, false);
    }
};

test "a press before the first frame hits the mounted button without presenting" {
    const t = std.testing;
    const Probe = struct {
        fn click(ctx: ?*anyopaque, _: *events.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
        fn draw(_: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {}
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<body style='margin:0'><button id='go' style='width:120px;height:60px'>Go</button></body>");
    var clicks: usize = 0;
    _ = try ui.ix.addListener(ui.doc.elementById("go"), .click, Probe.click, &clicks);
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h: TestCaretHost = .{};
    var hv = h.view(id);
    hv.start = now();
    hv.presenter = .{ .draw = Probe.draw, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);

    onPointer(ctx, 0, 20, 20, 0, 0, 0);
    try t.expectEqual(0, h.metric_reads);
    onPointer(ctx, 1, 20, 20, 0, 0, 0);
    try t.expect(ui.dl.generation == 0 and hv.frames == 0);
    h.extent = 320;
    onPointer(ctx, 1, 20, 20, 0, 0, 0);
    onPointer(ctx, 2, 20, 20, 0, 0, 0);
    try t.expectEqual(1, clicks);
    try t.expect(h.metric_reads == 2 and hv.force and !hv.configured and hv.frames == 0);
    onFrame(ctx, 0);
    try t.expect(hv.frames == 1 and hv.configured and hv.px_w == 320);
    onPointer(ctx, 1, 20, 20, 0, 0, 0);
    onPointer(ctx, 2, 20, 20, 0, 0, 0);
    try t.expectEqual(2, clicks);
    try t.expectEqual(3, h.metric_reads);
}

test "an empty first frame leaves button hits and editor autofocus pending until mount" {
    const t = std.testing;
    const Probe = struct {
        fn click(ctx: ?*anyopaque, _: *events.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
        fn draw(_: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {}
    };
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    const First = enum { press, text, frame };
    for ([_]First{ .press, .text, .frame }) |first| {
        const id = capi.ebui_create();
        try t.expect(id != 0);
        defer capi.ebui_destroy(id);
        const ui = capi.engine(id).?;
        var h = TestCaretHost{ .extent = 320 };
        var hv = h.view(id);
        hv.start = now();
        hv.presenter = .{ .draw = Probe.draw, .release = undefined };
        _ = try register(&hv, ui, native.?);
        defer _ = retireView(id);
        const ctx = callbackContext(&hv);
        onFrame(ctx, 0);
        try t.expect(hv.configured and hv.frames == 1 and !hv.input_layout_ready);

        try ui.setHtml("<body style='margin:0'><button id='go' style='width:120px;height:60px'>Go</button><input id='field' autofocus></body>");
        const field = ui.doc.elementById("field");
        var clicks: usize = 0;
        _ = try ui.ix.addListener(ui.doc.elementById("go"), .click, Probe.click, &clicks);
        if (first == .frame) onFrame(ctx, 0);
        if (first != .press) {
            onText(ctx, 0, "x", 1);
            try t.expectEqualStrings("x", ui.ix.value(field));
        }
        onPointer(ctx, 1, 20, 20, 0, 0, 0);
        onPointer(ctx, 2, 20, 20, 0, 0, 0);
        try t.expectEqual(1, clicks);
        try t.expect(hv.input_layout_ready and h.metric_reads == 2);
        try t.expectEqual(@as(u64, if (first == .frame) 2 else 1), hv.frames);
    }
}

test "retirement from autofocus during the first mounted frame cancels presentation" {
    const t = std.testing;
    const Probe = struct {
        fn focus(ctx: ?*anyopaque, _: *events.Event) void {
            const hv: *View = @ptrCast(@alignCast(ctx.?));
            _ = retireView(hv.ui_id);
        }
        fn draw(_: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {}
    };
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    var h = TestCaretHost{ .extent = 320 };
    var hv = h.view(id);
    hv.start = now();
    hv.presenter = .{ .draw = Probe.draw, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    onFrame(ctx, 0);
    try ui.setHtml("<input id='field' autofocus>");
    _ = try ui.ix.addListener(ui.doc.elementById("field"), .focus, Probe.focus, &hv);
    h.immediate = 0;
    onFrame(ctx, 0);
    try t.expect(liveView(ctx) == null and hv.frames == 1 and h.immediate == 0);
}

test "first press uses attachment metrics despite a detached layout at a different size" {
    const t = std.testing;
    const Probe = struct {
        fn click(raw: ?*anyopaque, _: *events.Event) void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<body style='margin:0'><button id='go' style='position:absolute;right:0;top:0;width:120px;height:60px'></button></body>");
    const button = ui.doc.elementById("go");
    var clicks: usize = 0;
    _ = try ui.ix.addListener(button, .click, Probe.click, &clicks);
    ui.resize(800, 600, 1);
    _ = try ui.update();
    try t.expect(ui.dl.generation != 0 and ui.ix.hitTest(290, 20) != button);
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 320 };
    var hv = h.view(id);
    hv.start = now();
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    onPointer(ctx, 1, 290, 20, 0, 0, 0);
    onPointer(ctx, 2, 290, 20, 0, 0, 0);
    try t.expectEqual(1, clicks);
    try t.expect(h.metric_reads == 1 and ui.width == 320 and hv.force and hv.frames == 0);
}

test "pre-frame Shift controls an empty scene but respects a newly mounted autofocus editor" {
    const t = std.testing;
    const Probe = struct {
        var edges: usize = 0;
        fn scene(ui: *ui_mod.Ui, _: u32, _: u32, down: u32, _: [*:0]const u8) bool {
            if (down != 0 and ui.ix.edits.contains(ui.doc.focused)) return false;
            edges += 1;
            return true;
        }
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 320 };
    var hv = h.view(id);
    hv.start = now();
    hv.presenter = .{ .scene_key = Probe.scene, .draw = undefined, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    Probe.edges = 0;
    try t.expectEqual(1, onKey(ctx, 56, 1, 1, 0, "", "Shift"));
    try t.expectEqual(1, onKey(ctx, 56, 0, 0, 0, "", "Shift"));
    try t.expect(h.metric_reads == 0 and ui.dl.generation == 0);
    try ui.setHtml("<input id='editor' autofocus>");
    try t.expectEqual(0, onKey(ctx, 56, 3, 1, 0, "", "Shift"));
    try t.expectEqual(0, onKey(ctx, 56, 1, 1, 1, "", "Shift"));
    try t.expectEqual(0, h.metric_reads);
    try t.expectEqual(0, onKey(ctx, 56, 1, 1, 0, "", "Shift"));
    try t.expectEqual(ui.doc.elementById("editor"), ui.doc.focused);
    try t.expect(h.metric_reads == 1 and hv.frames == 0);
    try t.expectEqual(2, Probe.edges);
    try t.expectEqual(1, onKey(ctx, 56, 0, 0, 0, "", "Shift"));
    try t.expectEqual(3, Probe.edges);
}

test "autofocus accepts the first key, text or composition before presentation" {
    const t = std.testing;
    const Probe = struct {
        fn key(ctx: ?*anyopaque, _: *events.Event) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
    };
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    for (0..3) |which| {
        const id = capi.ebui_create();
        try t.expect(id != 0);
        defer capi.ebui_destroy(id);
        const ui = capi.engine(id).?;
        try ui.setHtml("<input id='field' autofocus>");
        const field = ui.doc.elementById("field");
        var keys: usize = 0;
        _ = try ui.ix.addListener(field, .keydown, Probe.key, &keys);
        var h = TestCaretHost{ .extent = 320 };
        var hv = h.view(id);
        hv.start = now();
        _ = try register(&hv, ui, native.?);
        defer _ = retireView(id);
        const ctx = callbackContext(&hv);
        switch (which) {
            0 => {
                try t.expectEqual(1, onKey(ctx, 123, 0, 1, 0, "", "ArrowLeft"));
                try t.expectEqual(1, keys);
            },
            1 => {
                onText(ctx, 0, "x", 1);
                try t.expectEqualStrings("x", ui.ix.value(field));
            },
            else => {
                onText(ctx, 1, "か", 3);
                try t.expect(hv.composition_input.active(&ui.ix));
                onText(ctx, 1, "", 0);
                try t.expect(!hv.composition_input.active(&ui.ix));
                try t.expectEqualStrings("", ui.ix.value(field));
            },
        }
        try t.expectEqual(field, ui.doc.focused);
        try t.expect(h.metric_reads == 1 and hv.frames == 0);
    }
}

test "retirement from autofocus cancels the triggering input and reentrant frame" {
    const t = std.testing;
    const Probe = struct {
        fn focus(raw: ?*anyopaque, _: *events.Event) void {
            const hv: *View = @ptrCast(@alignCast(raw.?));
            onFrame(callbackContext(hv), 0);
            _ = retireView(hv.ui_id);
        }
        fn draw(_: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {}
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<input id='field' autofocus>");
    const field = ui.doc.elementById("field");
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 320 };
    var hv = h.view(id);
    hv.presenter = .{ .draw = Probe.draw, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    _ = try ui.ix.addListener(field, .focus, Probe.focus, &hv);
    const ctx = callbackContext(&hv);
    onText(ctx, 0, "x", 1);
    try t.expect(liveView(ctx) == null and hv.frames == 0);
    try t.expectEqualStrings("", ui.ix.value(field));
}

test "retirement during pointer dispatch leaves the host detached and requests no more frames" {
    const t = std.testing;
    const Probe = struct {
        id: u32,
        host: *TestCaretHost,
        requests: ?usize = null,

        fn retire(self: *@This()) void {
            _ = retireView(self.id);
            self.requests = self.host.immediate;
        }
        fn listener(raw: ?*anyopaque, _: *events.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.retire();
        }
        fn filter(raw: *anyopaque, _: capi.NativeInput.Event) capi.NativeInput.Result {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.retire();
            return .handled;
        }
    };
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    for ([_]?events.EventType{ .pointerdown, .click, .wheel, null }) |event| {
        const id = capi.ebui_create();
        try t.expect(id != 0);
        defer capi.ebui_destroy(id);
        const ui = capi.engine(id).?;
        try ui.setHtml("<body style='margin:0'><button id='go' style='width:120px;height:60px'>Go</button></body>");
        var h = TestCaretHost{ .extent = 320 };
        var hv = h.view(id);
        hv.start = now();
        _ = try register(&hv, ui, native.?);
        defer _ = retireView(id);
        var probe = Probe{ .id = id, .host = &h };
        const inst = capi.instance(id).?;
        defer inst.native_input = null;
        if (event) |kind| _ = try ui.ix.addListener(ui.doc.elementById("go"), kind, Probe.listener, &probe);
        // A filter also makes pointer-down install the deferred drag hook.
        if (event == null or event == .pointerdown) inst.native_input = .{ .context = &probe, .send = Probe.filter };
        const ctx = callbackContext(&hv);
        if (event == .pointerdown or event == .click) {
            onPointer(ctx, 1, 20, 20, 0, 0, 0);
            if (event == .click) onPointer(ctx, 2, 20, 20, 0, 0, 0);
        } else {
            onPointer(ctx, 3, 20, 20, 0, 1, 0);
        }
        try t.expect(liveView(ctx) == null and ui.ix.host.begin_window_drag == null);
        try t.expectEqual(probe.requests.?, h.immediate);
    }
}

test "Dawn attachments release their own resources on failure, retry and detach" {
    const Probe = @import("../render/gpu_test_device.zig");
    const t = std.testing;
    const first = capi.ebui_create();
    defer capi.ebui_destroy(first);
    const second = capi.ebui_create();
    defer capi.ebui_destroy(second);
    try t.expect(first != 0 and second != 0);

    const old_api = dawn_api;
    const old_instance = dawn_instance;
    const old_ctx = dawn_ctx;
    defer {
        dawn_ctx = old_ctx;
        dawn_instance = old_instance;
        dawn_api = old_api;
    }
    var probe = Probe{};
    var api = Probe.api();
    dawn_api = &api;
    dawn_ctx = probe.context(&api);
    dawn_instance = dawn_ctx.?.instance;
    const n = TestCaretHost.callbacks();
    var a = TestCaretHost{};
    var b = TestCaretHost{};
    const handles = SurfaceHandles{ .handle = &probe, .display = &probe };
    defer if (retireView(first)) |hv| releaseView(hv);
    defer if (retireView(second)) |hv| releaseView(hv);

    const live = try attachLocked(first, &a, null, n, handles);
    const count = probe.live;
    try t.expect(count > 1);
    const attempts = probe.attempts;
    try t.expectError(error.AlreadyAttached, attachLocked(first, &a, null, n, handles));
    try t.expectError(error.AlreadyAttached, attachLocked(first, &b, null, n, handles));
    try t.expectError(error.AlreadyAttached, attachLocked(second, &a, null, n, handles));
    try t.expectError(error.AlreadyAttached, attachPresenterLocked(second, &a, n, .{ .draw = undefined, .release = undefined }));
    try t.expectEqual(attempts, probe.attempts);
    const ui = capi.engine(second).?;
    const token = next_callback_id;
    probe.fail_at = probe.attempts;
    try t.expectError(error.NoSurface, attachLocked(second, &b, null, n, handles));
    // A surface was acquired but renderer creation failed.
    probe.fail_at = probe.attempts + 1;
    try t.expectError(error.Shader, attachLocked(second, &b, null, n, handles));
    try t.expect(!ui.host_ticks_caret and viewFor(second) == null);
    try t.expect(viewFor(first) == live and capi.engine(first).?.host_ticks_caret);
    try t.expectEqual(token, next_callback_id);
    try t.expectEqual(count, probe.live);

    probe.fail_at = null;
    const attached = try attachLocked(second, &b, null, n, handles);
    try t.expectEqual(count * 2, probe.live);
    const stale = callbackContext(attached);
    releaseView(retireView(second).?);
    try t.expect(!ui.host_ticks_caret and retireView(second) == null);
    try t.expectEqual(count, probe.live);
    _ = try attachLocked(second, &b, null, n, handles);
    try t.expect(liveView(stale) == null and ui.host_ticks_caret);
    releaseView(retireView(first).?);
    try t.expectEqual(count, probe.live);
    releaseView(retireView(second).?);
    try t.expectEqual(0, probe.live);
}

test "Dawn host retries an unchanged frame once and stops on persistent draw failure" {
    const Driver = struct {
        var calls: usize = 0;
        var generation: u64 = 0;
        var same_frame = false;

        fn draw(document: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {
            calls += 1;
            switch (calls) {
                1 => {
                    generation = document.dl.generation;
                    return error.Buffer;
                },
                2 => same_frame = document.dl.generation == generation,
                3, 4 => return error.BindGroup,
                else => {},
            }
        }
    };
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<div style='width:20px;height:20px;background:black'></div>");
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 128 };
    var hv = h.view(id);
    hv.presenter = .{ .draw = Driver.draw, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);

    onFrame(ctx, 0);
    try t.expect(!ui.doc.needs_paint and hv.frames == 0 and h.immediate == 1);
    h.immediate = 0;
    onFrame(ctx, 0);
    try t.expect(Driver.same_frame and hv.frames == 1 and h.immediate == 0);
    ebui_request_frame(id);
    h.immediate = 0;
    onFrame(ctx, 0);
    try t.expect(h.immediate == 1 and hv.frames == 1);
    h.immediate = 0;
    onFrame(ctx, 0);
    capi.lock();
    capi.unlock();
    try t.expect(Driver.calls == 4 and h.immediate == 0 and hv.frames == 1);
    // A later native exposure can still draw the outstanding frame.
    onFrame(ctx, 0);
    try t.expect(hv.frames == 2 and h.immediate == 0);
}

test "Dawn host keeps captures pending across failed draws, acquisition and presentation" {
    const Probe = @import("../render/gpu_test_device.zig");
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<input id='field'>");
    ui.ix.focus(ui.doc.elementById("field"), true);
    const saved = native;
    const old_api = dawn_api;
    const old_instance = dawn_instance;
    const old_ctx = dawn_ctx;
    defer {
        native = saved;
        dawn_ctx = old_ctx;
        dawn_instance = old_instance;
        dawn_api = old_api;
    }
    var probe = Probe{};
    var api = Probe.api();
    dawn_api = &api;
    dawn_ctx = probe.context(&api);
    dawn_instance = dawn_ctx.?.instance;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 128 };
    const hv = try attachLocked(id, &h, null, native.?, .{ .handle = &probe, .display = &probe });
    defer if (retireView(id)) |view| releaseView(view);
    const ctx = callbackContext(hv);
    onFrame(ctx, 0);
    try t.expect(hv.frames == 1 and h.delay != null);
    const live = probe.live;

    // A previous render target exists. Its pixels must not satisfy the
    // new capture when the command encoder cannot be created.
    ebui_request_capture(id);
    h.delay = null;
    h.immediate = 0;
    probe.fail_at = probe.attempts;
    onFrame(ctx, 0);
    try t.expect(hv.capture_requested and probe.readbacks == 0 and hv.frames == 1);
    try t.expect(h.immediate == 1 and h.delay == null);
    h.immediate = 0;
    probe.fail_at = null;
    probe.surface_status = wgpu.surface_status_timeout;
    onFrame(ctx, 0);
    try t.expect(hv.capture_requested and probe.live == live and probe.readbacks == 0);
    try t.expect(h.immediate == 0 and h.delay != null);
    h.delay = null;
    probe.surface_status = wgpu.surface_status_optimal;
    probe.present_status = 0;
    onFrame(ctx, 0);
    try t.expect(hv.capture_requested and probe.readbacks == 0 and hv.frames == 1);
    try t.expect(h.immediate == 0 and h.delay != null);
    h.delay = null;
    probe.present_status = wgpu.status_success;
    onFrame(ctx, 0);
    try t.expect(!hv.capture_requested and probe.readbacks == 1 and hv.frames == 2);
    try t.expect(probe.live == live and h.immediate == 0 and h.delay != null);
}

test "zero-sized UI views retain dirty input without requeuing at every unlock" {
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<input id='field'>");
    try ui.addCss("@keyframes pulse { from { opacity: 0 } to { opacity: 1 } } #field { animation: pulse 2s linear infinite }");
    const field = ui.doc.elementById("field");
    ui.ix.focus(field, true);
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{ .extent = 320 };
    var hv = h.view(id);
    hv.start = now();
    hv.presenter = .{ .draw = struct {
        fn draw(_: *ui_mod.Ui, _: u32, _: u32, _: f32) anyerror!void {}
    }.draw, .release = undefined };
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    onFrame(ctx, 0);
    try t.expect(ui.animator.active() and hv.frames == 1 and h.immediate > 0);

    h.extent = 0;
    h.immediate = 0;
    ui.doc.needs_paint = true;
    onFrame(ctx, 0);
    try t.expect(h.immediate == 0 and ui.doc.needs_paint);
    onText(ctx, 0, "x", 1);
    try t.expect(h.immediate > 0);
    h.immediate = 0;
    onFrame(ctx, 0);
    capi.lock();
    capi.unlock();
    try t.expect(h.immediate == 0 and h.delay == null and hv.frames == 1);
    try t.expect(ui.doc.needs_paint and ui.animator.active());

    // Native resize wakes the view even when it returns to its old size.
    h.extent = 320;
    onFrame(ctx, 0);
    try t.expect(hv.frames == 2 and h.immediate > 0);
    try t.expectEqualStrings("x", ui.ix.value(field));
    h.immediate = 0;
    capi.lock();
    capi.unlock();
    try t.expect(h.immediate > 0);
}

test "Dawn caret uses deadlines, yields to input and animation, and survives a rejected timer" {
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<input id='field'>");
    ui.resize(400, 160, 1);
    _ = try ui.update();
    const field = ui.doc.elementById("field");
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h: TestCaretHost = .{};
    var hv = h.view(id);
    _ = try register(&hv, ui, native.?);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    try h.step(&hv, ui, 0);
    try t.expect(h.delay == null and h.immediate == 0);
    onA11yAction(ctx, field, @backingInt(a11y.Action.focus), "");
    try t.expect(h.immediate > 0);
    try h.step(&hv, ui, 1);
    try t.expect(h.delay == 500 and h.immediate == 0);
    try h.step(&hv, ui, 1.125);
    try t.expect(h.delay == 375 and h.immediate == 0);
    h.reject = true;
    try h.step(&hv, ui, 1.25);
    try t.expect(h.delay == 250 and h.immediate == 1);
    h.reject = false;
    try h.step(&hv, ui, 1.5);
    try t.expect(!ui.paint_hooks.caret_visible and h.delay == 500 and h.immediate == 0);
    onText(ctx, 1, "x", 1);
    try t.expect(h.immediate > 0);
    h.immediate = 0;
    onText(ctx, 0, "x", 1);
    try t.expect(h.immediate > 0);
    try h.step(&hv, ui, 20);
    try t.expect(ui.paint_hooks.caret_visible and h.delay == 500 and h.immediate == 0);
    try t.expect(ui.ix.setSelectionRange(field, 0, 1));
    try h.step(&hv, ui, 21);
    try t.expect(h.delay == null and h.immediate == 0);
    try t.expect(ui.ix.setSelectionRange(field, 1, 1));
    try ui.addCss("@keyframes pulse { from { opacity: 0 } to { opacity: 1 } } #field { animation: pulse 2s linear infinite }");
    try h.step(&hv, ui, 22);
    try t.expect(ui.animator.active() and h.delay == null and h.immediate > 0);
    h.immediate = 0;
    onFrame(ctx, 0); // zero-size view
    try t.expect(h.delay == null and h.immediate == 0);
}

test "Dawn caret ownership ends on detach and excludes presenters and old wrappers" {
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml("<input id='field'>");
    ui.resize(320, 160, 1);
    _ = try ui.update();
    ui.ix.focus(ui.doc.elementById("field"), true);
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h: TestCaretHost = .{};
    var hv = h.view(id);
    defer _ = retireView(id);
    for ([_]bool{ false, true }) |previous| {
        ui.host_ticks_caret = previous;
        hv = h.view(id);
        _ = try register(&hv, ui, native.?);
        try t.expect(ui.host_ticks_caret);
        const stale = callbackContext(&hv);
        try t.expect(retireView(id) == &hv);
        try t.expect(ui.host_ticks_caret == previous);
        onFrame(stale, 0);
        try t.expect(h.delay == null and h.immediate == 0);
    }
    ui.host_ticks_caret = false;
    hv = h.view(id);
    hv.presenter = .{ .draw = undefined, .release = undefined };
    _ = try register(&hv, ui, native.?);
    try t.expect(!ui.host_ticks_caret);
    try t.expect(retireView(id) == &hv);
    native.?.requestFrameAfter = null;
    hv = h.view(id);
    _ = try register(&hv, ui, native.?);
    try h.step(&hv, ui, 0);
    try t.expect(!ui.host_ticks_caret and h.delay == null and h.immediate > 0);
}

test "scene requests coalesce without forcing UI redraw and expire on presenter replacement" {
    const t = std.testing;
    const saved = native;
    defer native = saved;
    native = TestCaretHost.callbacks();
    var h = TestCaretHost{};
    var hv = h.view(std.math.maxInt(u32));
    var first = frame_profile.FrameQueue{};
    var second = frame_profile.FrameQueue{};
    hv.presenter = .{ .queue = &first, .draw = undefined, .release = undefined };
    try views.append(gpa, &hv);
    defer _ = views.pop();
    try t.expect(!requestSceneFrame(hv.ui_id, &second));
    try t.expect(requestSceneFrame(hv.ui_id, &first));
    try t.expect(requestSceneFrame(hv.ui_id, &first));
    try t.expect(h.immediate == 1 and !hv.force and !hv.capture_requested);
    hv.presenter.?.queue = &second;
    first.received();
    try t.expect(!requestSceneFrame(hv.ui_id, &first));
    try t.expect(requestSceneFrame(hv.ui_id, &second));
    hv.presenter = null;
    try t.expect(!requestSceneFrame(hv.ui_id, &second));
    try t.expect(h.immediate == 2 and !hv.force);
}

test "requesting a host frame preserves captures and does not schedule a readback" {
    const Harness = struct {
        requested: usize = 0,
        fn request(view: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            self.requested += 1;
        }
    };
    var h: Harness = .{};
    const saved_native = native;
    defer native = saved_native;
    var fixture: Native = undefined;
    fixture.requestFrame = Harness.request;
    native = fixture;
    const pixels = try gpa.dupe(u8, &.{ 10, 20, 30, 255 });
    var hv = View{ .callback_id = std.math.maxInt(usize) - 6, .ui_id = std.math.maxInt(u32), .view = &h, .surface = undefined, .renderer = undefined, .capture = pixels, .frames = 7 };
    try views.append(gpa, &hv);
    defer {
        _ = views.pop();
        if (hv.capture) |capture| gpa.free(capture);
    }

    hv.force = false;
    ebui_request_frame(hv.ui_id);
    try std.testing.expect(hv.force);
    try std.testing.expect(!hv.capture_requested);
    try std.testing.expect(hv.capture.?.ptr == pixels.ptr);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, hv.capture.?);
    try std.testing.expectEqual(@as(u64, 7), ebui_host_frames(hv.ui_id));
    try std.testing.expectEqual(@as(usize, 1), h.requested);

    // Pixel callers still explicitly invalidate and request their next capture.
    ebui_request_capture(hv.ui_id);
    try std.testing.expect(hv.capture_requested);
    try std.testing.expect(hv.capture == null);
    try std.testing.expectEqual(@as(usize, 2), h.requested);
}

test "Linux Dawn surfaces prefer the presentation display and support older wrappers" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Harness = struct {
        var presentation: u8 = 0;
        fn handle(view: ?*anyopaque) callconv(.c) ?*anyopaque {
            return view;
        }
        fn display(_: ?*anyopaque) callconv(.c) ?*anyopaque {
            return &presentation;
        }
    };
    var owner: u8 = 0;
    var fixture: Native = undefined;
    fixture.getNativeHandle = Harness.handle;
    fixture.getNativeDisplay = Harness.handle;
    fixture.getPresentationDisplay = Harness.display;
    try std.testing.expectEqual(@as(?*anyopaque, &Harness.presentation), SurfaceHandles.resolve(fixture, &owner).?.display);
    fixture.getPresentationDisplay = null;
    try std.testing.expectEqual(@as(?*anyopaque, &owner), SurfaceHandles.resolve(fixture, &owner).?.display);
}

test "host attach resolves native handles without holding the UI lock" {
    const Harness = struct {
        var dispatching = false;
        callback_done: std.atomic.Value(bool) = .init(false),
        completed_during_lookup: bool = false,
        worker: ?std.Thread = null,

        fn dispatch(callback_fn: capi.ThreadCallback, ctx: ?*anyopaque) callconv(.c) void {
            std.debug.assert(!dispatching);
            dispatching = true;
            defer dispatching = false;
            callback_fn(ctx);
        }

        fn setDestroy(_: ?*anyopaque, _: ?*anyopaque, _: ?DestroyCb) callconv(.c) void {
            @panic("missing UI must not register native handlers");
        }

        fn callback(h: *@This()) void {
            // Models another UI's frame callback already running on main
            // when the app requests the new view's native surface handle.
            capi.lock();
            capi.unlock();
            h.callback_done.store(true, .release);
        }

        fn getHandle(view: ?*anyopaque) callconv(.c) ?*anyopaque {
            std.debug.assert(dispatching);
            const h: *@This() = @ptrCast(@alignCast(view.?));
            h.worker = std.Thread.spawn(.{}, callback, .{h}) catch @panic("cannot start attach test callback");
            const start = std.Io.Clock.awake.now(std.testing.io);
            // A synchronous AppKit lookup waits behind the frame callback.
            // Bound the wait so regressions fail without hanging the runner.
            while (!h.callback_done.load(.acquire) and start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 5_000) {
                std.Thread.yield() catch {};
            }
            h.completed_during_lookup = h.callback_done.load(.acquire);
            return view;
        }

        fn getDisplay(view: ?*anyopaque) callconv(.c) ?*anyopaque {
            return view;
        }
    };
    var h: Harness = .{};
    const saved_native = native;
    defer native = saved_native;
    var fixture: Native = undefined;
    fixture.runOnMainThread = Harness.dispatch;
    fixture.setUIDestroyHandler = Harness.setDestroy;
    fixture.getNativeHandle = Harness.getHandle;
    fixture.getPresentationDisplay = null;
    fixture.getNativeDisplay = Harness.getDisplay;
    native = fixture;
    // Exercise the exported attach entrypoint. A missing UI ID stops it after
    // handle resolution, before Dawn initialization, so no GPU is necessary.
    const attached = ebui_attach_wgpu_view(std.math.maxInt(u32), &h, null);
    if (h.worker) |worker| worker.join();
    try std.testing.expect(!attached);
    try std.testing.expect(h.completed_during_lookup);
}

test "host detach retires callbacks before native unregister without holding the UI lock" {
    const Harness = struct {
        var current: *@This() = undefined;
        ctx: ?*anyopaque = null,
        dispatch_done: std.atomic.Value(bool) = .init(false),
        dispatched_without_lock: bool = false,
        dispatches: usize = 0,
        dispatching: bool = false,
        callback_done: std.atomic.Value(bool) = .init(false),
        callback_saw_retired: bool = false,
        completed_during_unregister: bool = false,
        released: bool = false,
        destroy_cleared: bool = false,
        a11y_cleared: bool = false,
        composition_released: bool = false,
        dispatch_worker: ?std.Thread = null,
        worker: ?std.Thread = null,

        fn dispatchProbe(h: *@This()) void {
            capi.lock();
            capi.unlock();
            h.dispatch_done.store(true, .release);
        }

        fn dispatch(callback_fn: capi.ThreadCallback, ctx: ?*anyopaque) callconv(.c) void {
            const h = current;
            std.debug.assert(!h.dispatching);
            h.dispatches += 1;
            h.dispatch_worker = std.Thread.spawn(.{}, dispatchProbe, .{h}) catch @panic("cannot start dispatch lock probe");
            const start = std.Io.Clock.awake.now(std.testing.io);
            while (!h.dispatch_done.load(.acquire) and start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 5_000) {
                std.Thread.yield() catch {};
            }
            h.dispatched_without_lock = h.dispatch_done.load(.acquire);
            h.dispatching = true;
            defer h.dispatching = false;
            callback_fn(ctx);
        }

        fn unregisterDestroy(view: ?*anyopaque, ctx: ?*anyopaque, handler: ?DestroyCb) callconv(.c) void {
            const h: *@This() = @ptrCast(@alignCast(view.?));
            std.debug.assert(h.dispatching and ctx == null and handler == null);
            h.destroy_cleared = true;
        }

        fn callback(h: *@This()) void {
            capi.lock();
            h.callback_saw_retired = liveView(h.ctx) == null;
            capi.unlock();
            // Real stale callbacks must return without reading the renderer or
            // engine. This fixture deliberately has neither GPU resource.
            onFrame(h.ctx, 0);
            onPointer(h.ctx, 0, 10, 10, 0, 0, 0);
            h.callback_done.store(true, .release);
        }

        fn unregister(view: ?*anyopaque, ctx: ?*anyopaque, pointer: ?PointerCb, key: ?KeyCb, text: ?TextCb, frame: ?FrameCb) callconv(.c) void {
            std.debug.assert(ctx == null and pointer == null and key == null and text == null and frame == null);
            const h: *@This() = @ptrCast(@alignCast(view.?));
            std.debug.assert(h.dispatching and h.destroy_cleared);
            h.worker = std.Thread.spawn(.{}, callback, .{h}) catch @panic("cannot start lifecycle test callback");
            const start = std.Io.Clock.awake.now(std.testing.io);
            // Models unregister dispatch_sync waiting for an in-flight native
            // callback. Bound this so the old lock inversion fails rather than
            // hanging the test runner; join only after detach releases its lock.
            while (!h.callback_done.load(.acquire) and start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 5_000) {
                std.Thread.yield() catch {};
            }
            h.completed_during_unregister = h.callback_done.load(.acquire);
            std.debug.assert(!h.released);
        }

        fn unregisterA11y(view: ?*anyopaque, ctx: ?*anyopaque, request: ?A11yRequestCb, action: ?A11yActionCb) callconv(.c) void {
            const h: *@This() = @ptrCast(@alignCast(view.?));
            std.debug.assert(h.dispatching);
            h.a11y_cleared = ctx == null and request == null and action == null;
        }

        fn releaseComposition(view: ?*anyopaque) callconv(.c) void {
            const h: *@This() = @ptrCast(@alignCast(view.?));
            std.debug.assert(h.dispatching and h.destroy_cleared and h.a11y_cleared);
            h.composition_released = true;
        }

        fn release(hv: *View) void {
            const h: *@This() = @ptrCast(@alignCast(hv.view));
            std.debug.assert(h.dispatching and h.composition_released);
            h.released = true;
        }
    };
    var h: Harness = .{};
    Harness.current = &h;
    var hv = View{ .callback_id = std.math.maxInt(usize) - 2, .ui_id = std.math.maxInt(u32), .view = &h, .surface = undefined, .renderer = undefined, .present_path = .composition };
    h.ctx = callbackContext(&hv);
    const saved_native = native;
    defer native = saved_native;
    // Only these native methods participate in detach. No GPU or OS window is
    // needed to exercise its real registry, synchronization and release order.
    var fixture: Native = undefined;
    fixture.runOnMainThread = Harness.dispatch;
    fixture.setUIDestroyHandler = Harness.unregisterDestroy;
    fixture.setUIHandlers = Harness.unregister;
    fixture.setA11yHandlers = Harness.unregisterA11y;
    var composition: Composition = undefined;
    composition.release = Harness.releaseComposition;
    fixture.composition = composition;
    native = fixture;
    try views.append(gpa, &hv);
    detachView(hv.ui_id, Harness.release);
    h.dispatch_worker.?.join();
    h.worker.?.join();
    try std.testing.expect(h.dispatched_without_lock);
    try std.testing.expectEqual(@as(usize, 1), h.dispatches);
    try std.testing.expect(h.completed_during_unregister);
    try std.testing.expect(h.callback_saw_retired);
    try std.testing.expect(h.a11y_cleared);
    try std.testing.expect(h.released);

    // Reuse exactly the same View address for another attachment. A delayed
    // native callback carrying the previous token must still be ignored.
    hv.callback_id += 1;
    try views.append(gpa, &hv);
    defer _ = retireView(hv.ui_id);
    try std.testing.expect(liveView(h.ctx) == null);
    try std.testing.expect(liveView(callbackContext(&hv)) == &hv);
    onFrame(h.ctx, 0);
}

test "native motion preference wakes an idle presenter and ignores retired attachments" {
    const Harness = struct {
        var notify: ?MotionCb = null;
        var token: ?*anyopaque = null;
        fn dispatch(callback: capi.ThreadCallback, ctx: ?*anyopaque) callconv(.c) void {
            callback(ctx);
        }
        fn handlers(_: ?*anyopaque, ctx: ?*anyopaque, _: ?PointerCb, _: ?KeyCb, _: ?TextCb, _: ?FrameCb) callconv(.c) void {
            token = ctx;
            notify = null;
        }
        fn install(_: ?*anyopaque, ctx: ?*anyopaque, callback: MotionCb) callconv(.c) void {
            std.debug.assert(ctx != null and ctx == token);
            notify = callback;
            callback(ctx, true);
        }
        fn sample(host: *TestCaretHost, ui_id: u32, time: f64, width: f32, animating: bool) !void {
            const engine = capi.engine(ui_id).?;
            try host.step(viewFor(ui_id).?, engine, time);
            const node = engine.doc.node(engine.doc.elementById("t"));
            const box = @import("../layout.zig").boxOfNode(node).?;
            try std.testing.expectApproxEqAbs(width, box.w, 0.5);
            try std.testing.expectEqual(animating, engine.wantsFrames());
            try std.testing.expectEqual(animating, host.immediate > 0);
            try std.testing.expect(host.delay == null);
        }
        fn destroy(_: ?*anyopaque, _: ?*anyopaque, _: ?DestroyCb) callconv(.c) void {}
        fn release() void {}
    };
    const t = std.testing;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml(
        \\<style>#t { width: 100px; height: 20px; transition: width 1.2s linear }
        \\ #t.wide { width: 300px }</style><div id="t"></div>
    );
    const element = ui.doc.elementById("t");
    const saved = native;
    defer native = saved;
    var n = TestCaretHost.callbacks();
    n.runOnMainThread = Harness.dispatch;
    n.setUIHandlers = Harness.handlers;
    n.setUIDestroyHandler = Harness.destroy;
    n.fileDrop = null;
    n.setImeHandlers = null;
    n.setA11yHandlers = null;
    n.setMotion = Harness.install;
    native = n;
    var target = TestCaretHost{};
    const presenter = Presenter{ .draw = undefined, .release = Harness.release };
    defer ebui_detach_view(id);

    try t.expect(attachPresenter(id, &target, presenter));
    const callback = Harness.notify.?;
    const old = Harness.token;
    try t.expect(ui.reduced_motion);
    try Harness.sample(&target, id, 0, 100, false);
    target.immediate = 0;
    callback(old, true);
    try t.expectEqual(0, target.immediate);
    // The Kitchen transition snaps in both directions under reduced motion.
    try ui.doc.setAttribute(element, "class", "wide");
    try Harness.sample(&target, id, 1, 300, false);
    try ui.doc.setAttribute(element, "class", "");
    try Harness.sample(&target, id, 2, 100, false);
    callback(old, false);
    try t.expect(!ui.reduced_motion);
    try t.expectEqual(1, target.immediate);
    _ = try ui.update();
    try t.expect(!ui.doc.needs_paint and !ui.wantsFrames());

    // With motion restored, a fresh change after idle starts at this tick.
    try ui.doc.setAttribute(element, "class", "wide");
    try Harness.sample(&target, id, 100, 100, true);
    try Harness.sample(&target, id, 100.2, 133.333, true);
    try Harness.sample(&target, id, 101.25, 300, false);

    ebui_detach_view(id);
    try t.expect(Harness.notify == null);
    try t.expect(attachPresenter(id, &target, presenter));
    try t.expect(ui.reduced_motion and old != Harness.token);
    _ = try ui.update();
    target.immediate = 0;
    callback(old, false);
    try t.expect(ui.reduced_motion and !ui.doc.needs_paint);
    try t.expectEqual(0, target.immediate);
    try ui.doc.setAttribute(element, "class", "");
    try Harness.sample(&target, id, 102, 100, false);
}

test "native view accepts one UI owner until its destroy callback retires it" {
    const Harness = struct {
        var input_ctx: ?*anyopaque = null;
        var destroy_ctx: ?*anyopaque = null;
        var destroy: ?DestroyCb = null;
        var writes: usize = 0;
        var releases: usize = 0;

        fn dispatch(callback_fn: capi.ThreadCallback, ctx: ?*anyopaque) callconv(.c) void {
            callback_fn(ctx);
        }
        fn setHandlers(_: ?*anyopaque, ctx: ?*anyopaque, _: ?PointerCb, _: ?KeyCb, _: ?TextCb, _: ?FrameCb) callconv(.c) void {
            input_ctx = ctx;
            writes += 1;
        }
        fn setDestroy(_: ?*anyopaque, ctx: ?*anyopaque, handler: ?DestroyCb) callconv(.c) void {
            destroy_ctx = ctx;
            destroy = handler;
            writes += 1;
        }
        fn release() void {
            releases += 1;
        }
    };
    const t = std.testing;
    const first = capi.ebui_create();
    defer capi.ebui_destroy(first);
    const second = capi.ebui_create();
    defer capi.ebui_destroy(second);
    try t.expect(first != 0 and second != 0 and first != second);

    const saved = native;
    defer native = saved;
    var n = TestCaretHost.callbacks();
    n.runOnMainThread = Harness.dispatch;
    n.setUIHandlers = Harness.setHandlers;
    n.setUIDestroyHandler = Harness.setDestroy;
    n.fileDrop = null;
    n.setImeHandlers = null;
    n.setA11yHandlers = null;
    native = n;
    var target = TestCaretHost{};
    const presenter = Presenter{ .draw = undefined, .release = Harness.release };
    defer ebui_detach_view(first);
    defer ebui_detach_view(second);

    try t.expect(attachPresenter(first, &target, presenter));
    const owner = callbackContext(viewFor(first).?);
    const close = Harness.destroy.?;
    try t.expect(!attachPresenter(second, &target, presenter));
    ebui_detach_view(second);
    try t.expect(viewFor(second) == null and liveView(owner).?.ui_id == first);
    try t.expectEqual(2, Harness.writes);
    try t.expect(Harness.input_ctx == owner and Harness.destroy_ctx == owner and Harness.destroy == close);
    try t.expectEqual(0, Harness.releases);

    close(owner);
    try t.expect(viewFor(first) == null and liveView(owner) == null);
    try t.expect(Harness.input_ctx == null and Harness.destroy == null);
    try t.expectEqual(4, Harness.writes);
    try t.expectEqual(1, Harness.releases);

    // A new native view can reuse the address. Late destruction or detach
    // from the old owner must not clear the replacement's callbacks.
    try t.expect(attachPresenter(second, &target, presenter));
    const replacement = callbackContext(viewFor(second).?);
    close(owner);
    ebui_detach_view(first);
    try t.expect(Harness.destroy_ctx == replacement and Harness.input_ctx == replacement);
    try t.expectEqual(6, Harness.writes);
    try t.expectEqual(1, Harness.releases);
    Harness.destroy.?(replacement);
    try t.expectEqual(2, Harness.releases);
}

test "native view destruction retires UI before free and makes later detach harmless" {
    const Harness = struct {
        var current: *@This() = undefined;
        native_alive: bool = true,
        on_event_thread: bool = false,
        dispatches: usize = 0,
        unregisters: usize = 0,
        releases: usize = 0,
        destroy_cleared: bool = false,
        input_cleared: bool = false,
        a11y_cleared: bool = false,

        fn dispatch(callback_fn: capi.ThreadCallback, ctx: ?*anyopaque) callconv(.c) void {
            const h = current;
            std.debug.assert(!h.on_event_thread);
            h.dispatches += 1;
            h.on_event_thread = true;
            defer h.on_event_thread = false;
            callback_fn(ctx);
        }

        fn nativeCall(view: ?*anyopaque) *@This() {
            const h: *@This() = @ptrCast(@alignCast(view.?));
            // Any call after the wrapper frees the view is a use-after-free.
            // A sentinel keeps that violation deterministic without dereferencing
            // a deliberately freed allocation in the test process.
            std.debug.assert(h.native_alive and h.on_event_thread);
            h.unregisters += 1;
            return h;
        }

        fn unregisterDestroy(view: ?*anyopaque, ctx: ?*anyopaque, handler: ?DestroyCb) callconv(.c) void {
            std.debug.assert(ctx == null and handler == null);
            nativeCall(view).destroy_cleared = true;
        }

        fn unregister(view: ?*anyopaque, ctx: ?*anyopaque, pointer: ?PointerCb, key: ?KeyCb, text: ?TextCb, frame: ?FrameCb) callconv(.c) void {
            std.debug.assert(ctx == null and pointer == null and key == null and text == null and frame == null);
            nativeCall(view).input_cleared = true;
        }

        fn unregisterA11y(view: ?*anyopaque, ctx: ?*anyopaque, request: ?A11yRequestCb, action: ?A11yActionCb) callconv(.c) void {
            std.debug.assert(ctx == null and request == null and action == null);
            nativeCall(view).a11y_cleared = true;
        }

        fn release(hv: *View) void {
            const h: *@This() = @ptrCast(@alignCast(hv.view));
            std.debug.assert(h.native_alive and h.on_event_thread);
            std.debug.assert(h.destroy_cleared and h.input_cleared and h.a11y_cleared);
            std.debug.assert(liveView(callbackContext(hv)) == null);
            h.releases += 1;
        }

        fn destroyNative(ctx: ?*anyopaque) void {
            const h = current;
            h.on_event_thread = true;
            nativeViewDestroyed(ctx, release);
            h.on_event_thread = false;
            h.native_alive = false;
        }
    };
    var h: Harness = .{};
    Harness.current = &h;
    var hv = View{ .callback_id = std.math.maxInt(usize) - 4, .ui_id = std.math.maxInt(u32), .view = &h, .surface = undefined, .renderer = undefined };
    const old_ctx = callbackContext(&hv);
    const saved_native = native;
    defer native = saved_native;
    var fixture: Native = undefined;
    fixture.runOnMainThread = Harness.dispatch;
    fixture.setUIDestroyHandler = Harness.unregisterDestroy;
    fixture.setUIHandlers = Harness.unregister;
    fixture.setA11yHandlers = Harness.unregisterA11y;
    fixture.composition = null;
    native = fixture;
    try views.append(gpa, &hv);
    defer _ = retireView(hv.ui_id);

    Harness.destroyNative(old_ctx);
    try std.testing.expect(viewFor(hv.ui_id) == null);
    try std.testing.expectEqual(@as(usize, 1), h.releases);
    try std.testing.expectEqual(@as(usize, 0), h.dispatches);
    const unregisters_before = h.unregisters;

    // Bun's queued close listener can arrive after the OS destroys the view.
    // Repeated detach and late callbacks must never touch the dead native view.
    detachView(hv.ui_id, Harness.release);
    detachView(hv.ui_id, Harness.release);
    onFrame(old_ctx, 0);
    onPointer(old_ctx, 0, 10, 10, 0, 0, 0);
    try std.testing.expectEqual(unregisters_before, h.unregisters);
    try std.testing.expectEqual(@as(usize, 1), h.releases);

    // Reuse the exact attachment address: the old destroy token must not retire
    // the replacement UI, even though the OS could reuse its window address too.
    hv.callback_id += 1;
    h.native_alive = true;
    h.destroy_cleared = false;
    h.input_cleared = false;
    h.a11y_cleared = false;
    try views.append(gpa, &hv);
    nativeViewDestroyed(old_ctx, Harness.release);
    try std.testing.expect(viewFor(hv.ui_id) == &hv);
    try std.testing.expectEqual(unregisters_before, h.unregisters);
    Harness.destroyNative(callbackContext(&hv));
    try std.testing.expectEqual(@as(usize, 2), h.releases);
    try std.testing.expect(viewFor(hv.ui_id) == null);
}

test "native file drops require a live opt-in receiver and absolute UTF-8 paths" {
    const t = std.testing;
    const Harness = struct {
        probes: usize = 0,
        paths: usize = 0,
        fn send(_: *anyopaque, _: capi.NativeInput.Event) capi.NativeInput.Result {
            return .pass;
        }
        fn drop(context: *anyopaque, x: f32, y: f32, path: []const u8) bool {
            const h: *@This() = @ptrCast(@alignCast(context));
            if (x != 15.5 or y != 23) return false;
            if (path.len == 0) h.probes += 1 else h.paths += 1;
            return true;
        }
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const saved = native;
    defer native = saved;
    native = null;
    var h = Harness{};
    var hv = View{ .callback_id = std.math.maxInt(usize) - 17, .ui_id = id, .view = &h, .renderer = undefined, .surface = undefined };
    try views.append(gpa, &hv);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    try t.expect(!onFileDrop(ctx, 15.5, 23, null));
    const inst = capi.instance(id).?;
    inst.native_input = .{ .context = &h, .send = Harness.send, .file_drop = Harness.drop };
    try t.expect(onFileDrop(ctx, 15.5, 23, null));
    try t.expect(!onFileDrop(ctx, 15.5, 23, "relative.png"));
    try t.expect(!onFileDrop(ctx, 15.5, 23, "/invalid-\xff.png"));
    const file = if (builtin.os.tag == .windows) "C:\\images\\café.png" else "/images/café.png";
    try t.expect(!onFileDrop(ctx, 17, 23, file));
    try t.expect(onFileDrop(ctx, 15.5, 23, file));
    hv.callback_id -= 1;
    try t.expect(!onFileDrop(ctx, 15.5, 23, file));
    try t.expectEqual(1, h.probes);
    try t.expectEqual(1, h.paths);
}

test "native text drag hands off once outside the view and invalidates canceled and retired sessions" {
    const t = std.testing;
    const Harness = struct {
        started: usize = 0,
        cleared: usize = 0,
        dropped: usize = 0,
        token: usize = 0,
        fn request(_: ?*anyopaque) callconv(.c) void {}
        fn transfer(v: ?*anyopaque, data: ?[*]const u8, len: usize, move: bool, token: usize, cb: TextDragCb) callconv(.c) bool {
            const h: *@This() = @ptrCast(@alignCast(v.?));
            if (data) |p| {
                std.debug.assert(move and std.mem.eql(u8, p[0..len], "/example"));
                std.debug.assert(cb(token, 3, 0, 0, 0));
                h.started += 1;
                h.token = token;
            } else {
                std.debug.assert(h.token == token);
                h.cleared += 1;
            }
            return true;
        }
        fn listener(ctx: ?*anyopaque, event: *events.Event) void {
            const h: *@This() = @ptrCast(@alignCast(ctx.?));
            event.preventDefault();
            if (event.type == .drop) h.dropped += 1;
        }
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    try ui.setHtml(
        \\<body style='margin:0'><div draggable='true' data-drag-out='text/plain' style='width:80px;height:50px'></div>
        \\<div id='zone' style='width:90px;height:50px'></div></body>
    );
    ui.resize(160, 100, 1);
    _ = try ui.update();
    var h: Harness = .{};
    const zone = ui.doc.elementById("zone");
    _ = try ui.ix.addListener(zone, .dragover, Harness.listener, &h);
    _ = try ui.ix.addListener(zone, .drop, Harness.listener, &h);
    const saved = native;
    defer native = saved;
    var fixture: Native = undefined;
    fixture.requestFrame = Harness.request;
    fixture.textDrag = Harness.transfer;
    native = fixture;
    var hv = View{ .callback_id = std.math.maxInt(usize) - 7, .ui_id = id, .view = &h, .renderer = undefined, .surface = undefined };
    hv.input_layout_ready = true; // The harness laid out its 160 × 100 viewport above.
    try views.append(gpa, &hv);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    ui.ix.host = .{ .ctx = ctx, .drag_text = stageTextDrag };
    var previous: usize = 0;
    for (0..4) |i| {
        onPointer(ctx, 1, 5, 5, 0, 0, 0);
        try t.expect(!ui.ix.offerDragText("/example", "copyMove"));
        onPointer(ctx, 0, 10, 5, 0, 0, 0);
        try t.expect(!ui.ix.offerDragText("", "copy"));
        try t.expect(!ui.ix.offerDragText("/example", "move"));
        try t.expect(!ui.ix.offerDragText("/example\x00secret", "copy"));
        try t.expect(ui.ix.offerDragText("/example", "copyMove"));
        onPointer(ctx, 0, 120, 10, 0, 0, 0);
        try t.expectEqual(i, h.started);
        onPointer(ctx, 5, 160, 10, 0, 0, 0);
        onPointer(ctx, 0, 170, 10, 0, 0, 0);
        onPointer(ctx, 0, 180, 10, 0, 0, 0);
        try t.expectEqual(i + 1, h.started);
        try t.expect(!onTextDrag(previous, 3, 0, 0, 0));
        try t.expect(!onTextDrag(previous, 1, 20, 70, 0));
        try t.expect(onTextDrag(h.token, 3, 0, 0, 0));
        previous = h.token;
        onPointer(ctx, 2, 20, 70, 0, 0, 0);
        try t.expect(ui.ix.dragging());
        switch (i) {
            0 => _ = onTextDrag(h.token, 2, 0, 0, 0),
            1 => ui.ix.keyDown("Escape", .{}),
            2 => {
                try t.expect(onTextDrag(h.token, 0, 20, 70, 0));
                try t.expect(onTextDrag(h.token, 1, 20, 70, 0));
            },
            else => {
                try t.expect(retireView(id) == &hv);
                try views.append(gpa, &hv);
            },
        }
        try t.expect(!ui.ix.dragging());
        try t.expect(!onTextDrag(h.token, 3, 0, 0, 0));
        try t.expect(!onTextDrag(h.token, 1, 20, 70, 0));
    }
    try t.expectEqual(1, h.dropped);
    try t.expectEqual(2, h.cleared);
}

test "standalone Shift reaches only scene controls and can release during composition" {
    const t = std.testing;
    const Probe = struct {
        var edges: u32 = 0;
        fn scene(_: *ui_mod.Ui, _: u32, _: u32, down: u32, _: [*:0]const u8) bool {
            edges += 1;
            return down != 0;
        }
        fn filter(_: *anyopaque, _: capi.NativeInput.Event) capi.NativeInput.Result {
            @panic("Shift leaked into a UI input filter");
        }
    };
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    const saved = native;
    defer native = saved;
    native = null;
    Probe.edges = 0;
    var token: u8 = 0;
    const instance = capi.instance(id).?;
    instance.native_input = .{ .context = &token, .send = Probe.filter };
    defer instance.native_input = null;
    var hv = View{ .callback_id = std.math.maxInt(usize) - 11, .ui_id = id, .view = &token, .renderer = undefined, .surface = undefined };
    try views.append(gpa, &hv);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    try t.expectEqual(0, onKey(ctx, 0, 1, 1, 0, "", "Shift"));
    hv.presenter = .{ .scene_key = Probe.scene, .draw = undefined, .release = undefined };
    defer hv.presenter = null;
    try t.expectEqual(0, onKey(ctx, 0, 3, 1, 0, "", "Shift"));
    try t.expectEqual(0, onKey(ctx, 0, 1, 1, 1, "", "Shift"));
    try t.expectEqual(1, onKey(ctx, 56, 1, 1, 0, "", "Shift"));
    try t.expectEqual(1, Probe.edges);
    try ui.setHtml("<input id='editor'>");
    ui.resize(300, 100, 1);
    _ = try ui.update();
    ui.ix.focus(ui.doc.elementById("editor"), false);
    onText(ctx, 1, "か", 3);
    try t.expect(hv.composition_input.active(&ui.ix));
    try t.expectEqual(0, onKey(ctx, 0, 1, 1, 0, "", "Shift"));
    try t.expectEqual(0, onKey(ctx, 0, 2, 0, 0, "", "Shift"));
    try t.expectEqual(2, Probe.edges);
    try t.expect(hv.composition_input.active(&ui.ix));
    onText(ctx, 1, "", 0);
}

test "native IME callbacks track UTF16 selection, replacements and one commit per field or terminal" {
    const t = std.testing;
    const Harness = struct {
        out: [96]u8 = undefined,
        n: usize = 0,
        keys: usize = 0,
        commits: usize = 0,
        terminal: bool = false,

        fn send(ptr: *anyopaque, event: capi.NativeInput.Event) capi.NativeInput.Result {
            const h: *@This() = @ptrCast(@alignCast(ptr));
            switch (event) {
                .text => |bytes| if (h.terminal) {
                    @memcpy(h.out[h.n..][0..bytes.len], bytes);
                    h.n += bytes.len;
                    h.commits += 1;
                    return .handled;
                },
                .key => h.keys += 1,
                else => {},
            }
            return .pass;
        }
    };
    const ui_id = capi.ebui_create();
    try t.expect(ui_id != 0);
    defer capi.ebui_destroy(ui_id);
    const ui = capi.engine(ui_id).?;
    try ui.setHtml(
        \\<input id='plain' value='a🐇éZ'><input id='private' type='password' value='local'>
        \\<textarea id='code' data-code-editor></textarea>
        \\<textarea id='term' data-gpu-terminal='true' readonly></textarea>
        \\<textarea id='readonly' readonly>fixed</textarea>
    );
    ui.resize(500, 400, 1);
    _ = try ui.update();
    var h: Harness = .{};
    const instance = capi.instance(ui_id).?;
    instance.native_input = .{ .context = &h, .send = Harness.send };
    defer instance.native_input = null;
    const saved = native;
    defer native = saved;
    native = null;
    var hv = View{ .callback_id = std.math.maxInt(usize) - 8, .ui_id = ui_id, .view = &h, .renderer = undefined, .surface = undefined };
    try views.append(gpa, &hv);
    defer _ = retireView(ui_id);
    const ctx = callbackContext(&hv);
    const ix = &ui.ix;
    const none = std.math.maxInt(isize);
    const primary = events.Modifiers{ .ctrl = true, .meta = true };
    const plain = ui.doc.elementById("plain");
    ix.focus(plain, false);
    var ranges: [4]usize = undefined;
    try t.expect(ix.setSelectionRange(plain, 7, 1));
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 1, 3, none, 0 }, ranges);
    onImeEdit(ctx, 1, "日🐇月", 1, 2, none, 0);
    try t.expectEqualStrings("a日🐇月Z", ix.value(plain));
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 2, 2, 1, 4 }, ranges);
    onImeEdit(ctx, 1, "🐇月", 1, 0, 1, 4); // split surrogate clamps before the pair
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 1, 0, 1, 3 }, ranges);
    onImeEdit(ctx, 1, "", 0, 0, none, 0);
    try t.expectEqualStrings("a🐇éZ", ix.value(plain));
    const e = try ix.editState(plain);
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });
    onImeEdit(ctx, 0, "!", 0, 0, 2, 1); // a non-boundary replacement is stale
    try t.expectEqualStrings("a🐇éZ", ix.value(plain));
    onImeEdit(ctx, 0, "漢", 0, 0, 3, 1);
    try t.expectEqualStrings("a🐇漢Z", ix.value(plain));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("a🐇éZ", ix.value(plain));
    try t.expectEqual([2]u32{ 7, 1 }, [2]u32{ e.anchor, e.caret });

    const code = ui.doc.elementById("code");
    ix.focus(code, false);
    onText(ctx, 0, "o", 0);
    onText(ctx, 1, "か", 3);
    _ = onKey(ctx, 36, 0, 1, 0, "", "Enter");
    _ = onKey(ctx, 36, 0, 0, 0, "", "Enter");
    try t.expectEqual(0, h.keys);
    onText(ctx, 0, "蚊", 1);
    onText(ctx, 2, "", 0);
    onText(ctx, 1, "", 0);
    try t.expectEqualStrings("o蚊", ix.value(code));
    ix.keyDown("z", primary);
    try t.expectEqualStrings("o", ix.value(code));
    onText(ctx, 1, "日", 3);
    onText(ctx, 2, "", 0);
    onText(ctx, 2, "", 0);
    try t.expectEqualStrings("o日", ix.value(code));

    const password = ui.doc.elementById("private");
    ix.focus(password, false);
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 0, 0, none, 0 }, ranges);
    onText(ctx, 1, "🐇", 4);
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 2, 0, 0, 2 }, ranges);
    ix.focus(code, false);
    onText(ctx, 0, "late", 0);
    try t.expectEqualStrings("local", ix.value(password));
    try t.expectEqualStrings("o日", ix.value(code));

    const term = ui.doc.elementById("term");
    h.terminal = true;
    ix.focus(term, false);
    try ix.setViewport(term, "current output", &.{});
    try t.expect(ix.setSelectionRange(term, 7, 0));
    onText(ctx, 1, "ka", 2);
    try ix.setViewportWithCursor(term, "current output", &.{}, 9);
    onImeEdit(ctx, 1, "かな", 1, 1, none, 0);
    try t.expect(onImeRanges(ctx, &ranges));
    try t.expectEqual([4]usize{ 1, 1, 0, 2 }, ranges);
    _ = onKey(ctx, 36, 0, 1, 0, "", "Enter");
    try t.expectEqual(0, h.keys);
    try t.expectEqual(0, h.n);
    onText(ctx, 2, "", 0);
    onText(ctx, 2, "", 0);
    try t.expectEqualStrings("かな", h.out[0..h.n]);
    try t.expectEqual(1, h.commits);
    try t.expectEqualStrings("current output", ix.value(term));
    try t.expectEqual([2]u32{ 0, 7 }, (try ix.editState(term)).selection());
    onText(ctx, 1, "old", 0);
    const oversized = try t.allocator.allocSentinel(u8, 65537, 0);
    defer t.allocator.free(oversized);
    @memset(oversized, 'a');
    onText(ctx, 1, oversized, 0);
    onText(ctx, 2, "", 0);
    try t.expectEqual(1, h.commits);
    onText(ctx, 1, "取消", 0);
    onText(ctx, 1, "", 0);
    onText(ctx, 2, "", 0);
    try t.expectEqual(1, h.commits);
    onText(ctx, 1, "x", 1);
    onText(ctx, 0, "雪", 1);
    onText(ctx, 2, "", 0);
    try t.expectEqualStrings("かな雪", h.out[0..h.n]);
    try t.expectEqual(2, h.commits);

    h.terminal = false;
    const readonly = ui.doc.elementById("readonly");
    ix.focus(readonly, false);
    onText(ctx, 1, "q", 1);
    onText(ctx, 0, "q", 1);
    try t.expectEqualStrings("fixed", ix.value(readonly));
}

test "accessibility host always answers requests and skips unchanged automatic packets" {
    const Harness = struct {
        pushes: usize = 0,
        nodes: u32 = 0,
        fn request(_: ?*anyopaque) callconv(.c) void {}
        fn receive(view: ?*anyopaque, bytes: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            std.debug.assert(len >= 4);
            self.pushes += 1;
            self.nodes = std.mem.readInt(u32, bytes[0..4], .little);
        }
    };
    const t = std.testing;
    const saved_native = native;
    defer native = saved_native;
    var fixture = TestCaretHost.callbacks();
    fixture.requestFrame = Harness.request;
    fixture.requestFrameAfter = null;
    fixture.setA11yTree = Harness.receive;
    native = fixture;
    const id = capi.ebui_create();
    try t.expect(id != 0);
    defer capi.ebui_destroy(id);
    const ui = capi.engine(id).?;
    var h: Harness = .{};
    var hv = View{ .callback_id = next_callback_id, .ui_id = id, .view = &h, .surface = undefined, .renderer = undefined };
    defer hv.semantic.deinit(gpa);
    _ = try register(&hv, ui, fixture);
    defer _ = retireView(id);
    const ctx = callbackContext(&hv);
    try ui.setHtml("<button id='b'>Run</button>");
    onA11yRequest(ctx);
    try t.expectEqual(@as(usize, 1), h.pushes);
    try t.expectEqual(@as(u32, 1), h.nodes);
    const b = ui.doc.elementById("b");
    ui.doc.setState(b, .{ .hover = true });
    pushA11y(&hv, ui, false);
    try t.expectEqual(@as(usize, 1), h.pushes);
    onA11yRequest(ctx);
    try t.expectEqual(@as(usize, 2), h.pushes);
    try ui.doc.setAttribute(b, "aria-hidden", "true");
    pushA11y(&hv, ui, false);
    try t.expectEqual(@as(usize, 3), h.pushes);
    try t.expectEqual(@as(u32, 0), h.nodes);
    try t.expect(retireView(id) == &hv);
    onA11yRequest(ctx);
    try t.expectEqual(@as(usize, 3), h.pushes);
}
