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
const os = @import("builtin").os.tag;
const native_wrapper_names: []const [:0]const u8 = switch (os) {
    .windows => &.{"libNativeWrapper.dll"},
    .macos => &.{},
    .linux => &.{ "libNativeWrapper.so", "libNativeWrapper_cef.so" },
    else => @compileError("unsupported native UI target"),
};

const submission = @import("component_device.zig");
const Device = submission.Device;
pub const Backend = submission.Backend;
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

    state: submission.State = .{},

    // Multiple frames can arrive before the native one-shot timer fires.
    // Only the engine knows which carets it paints, including secondary ones.
    fn armCaret(self: *Slot, engine: *const eb.Ui) ?u32 {
        if (self.caret_pending) return null;
        const delay = engine.caretBlinkDelay() orelse return null;
        self.caret_pending = true;
        return delay;
    }

    // One sample per active second and one idle sample, then sleep. The
    // timer never requests a frame and stale tickets die with their slot.
    fn startInterval(self: *Slot, time: f64) void {
        if (self.interval != null) return;
        self.interval = time;
        componentWakeAfter(1000, self.ticket, report);
    }

    fn presented(self: *Slot, frame: submission.Frame) void {
        frame.record(self.queue.counters);
        self.frames += 1;
        if (self.backend != frame.backend) {
            self.backend = frame.backend;
            std.log.info("Thunder UI {d}: {s} ({s}), frame {d}", .{ self.id, @tagName(frame.backend), frame.reason, self.frames });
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
            s.state.surface.invalidate();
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
    if (s.armCaret(engine)) |delay| componentWakeAfter(delay, s.ticket, blink);
}

// The event host's presenter ABI has no context pointer. Bind the slot
// statically, just as for the Spark native application presenter.
fn Callbacks(comptime index: usize) type {
    return struct {
        fn upload(kind: u32, x: u32, y: u32, w: u32, h: u32, bytes: [*]const u8) callconv(.c) void {
            const s = &slots[index].?;
            if (s.queue.counters) |p| p.atlas_bytes += @as(u64, w) * h * (if (kind == 0) @as(u64, 1) else 4);
            s.device.atlas(kind, x, y, w, h, bytes);
        }
        fn paint(engine: *eb.Ui, w: u32, h: u32, scale: f32) !void {
            const s = &slots[index].?;
            const profile = s.queue.counters;
            const start = if (profile != null) host.profileNow() else 0;
            const cpu = if (profile != null) host.frame_profile.threadTime() else null;
            defer if (profile) |p| {
                const elapsed = host.profileNow() - start;
                const end = host.frame_profile.threadTime();
                p.draw(elapsed, if (cpu != null and end != null) end.? - cpu.? else null);
            };
            errdefer if (profile) |p| {
                p.failed += 1;
            };
            if (try s.state.draw(s.device, engine, w, h, scale, upload, profile, .skip)) |result| s.presented(result);
        }
        fn frame(time: f64, w: f64, h: f64, scale: f64) bool {
            const s = &slots[index].?;
            const engine = eb.capi.engine(s.id) orelse return false;
            if (s.queue.counters != null) s.startInterval(time);
            scheduleCaret(s, engine);
            // WM_PAINT can expose a GDI surface even when the document
            // has not changed. Borrow the retained pixels for this callback.
            if (os == .windows and s.backend == .cpu) {
                s.device.repaint(&s.state);
            }
            return if (s.frame) |f| f(s.context, time, w, h, scale) else false;
        }
        fn release() void {
            const s = &slots[index].?;
            if (eb.capi.engine(s.id)) |ui| ui.host_ticks_caret = s.previous_caret;
            s.state.deinit();
            s.device.destroy();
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
    const device = Device.create(@intCast(index), view) orelse return error.NoNativeLayer;
    const ticket = next_ticket;
    next_ticket += 1;
    eb.capi.lock();
    const engine = eb.capi.engine(id) orelse {
        eb.capi.unlock();
        device.destroy();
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

test "a component arms at most one timer and sleeps when there is no blinking insertion point" {
    const t = std.testing;
    var s: Slot = .{ .id = 1, .ticket = 1, .device = undefined };
    const engine = try eb.Ui.create(std.heap.c_allocator, .{});
    defer engine.destroy();
    try engine.setHtml("<textarea readonly id='term'></textarea><textarea id='edit'></textarea>");
    engine.resize(320, 240, 1);
    const term = engine.doc.elementById("term");
    const edit = engine.doc.elementById("edit");
    engine.ix.focus(term, true);
    try engine.ix.setViewportWithCursor(term, "ready", &.{}, 5);
    _ = try engine.update();
    try t.expect(s.armCaret(engine) == null);

    engine.ix.focus(edit, true);
    engine.ix.textInput("abc");
    engine.tick(1);
    _ = try engine.update();
    try t.expectEqual(500, s.armCaret(engine).?);
    try t.expect(s.armCaret(engine) == null);
    try t.expect(engine.ix.setSelectionRange(edit, 0, 2));
    // The previously armed timer may fire once, but must not rearm itself.
    s.caret_pending = false;
    engine.tick(1.5);
    _ = try engine.update();
    try t.expect(s.armCaret(engine) == null);
    try t.expect(!s.caret_pending);
    const state = try engine.ix.editState(edit);
    try state.secondary.append(engine.ix.gpa, .{ .anchor = 3, .caret = 3 });
    try t.expectEqual(engine.caretBlinkDelay().?, s.armCaret(engine).?);
}

test "presented frames belong to one live component mount" {
    const m: Mounted = .{ .slot = 0, .id = 17, .ticket = 2 };
    try std.testing.expectEqual(null, m.presentedFramesLocked());
    slots[0] = .{ .device = undefined, .id = m.id, .ticket = m.ticket };
    defer slots[0] = null;
    try std.testing.expectEqual(@as(u64, 0), m.presentedFramesLocked().?);
    slots[0].?.backend = .cpu;
    slots[0].?.presented(.{ .backend = .cpu, .reason = "test", .bytes = 4 });
    try std.testing.expectEqual(@as(u64, 1), m.presentedFramesLocked().?);
    slots[0].?.ticket += 1;
    try std.testing.expectEqual(null, m.presentedFramesLocked());
}
