// Each attached UI document has an independent Thunder presenter.
const std = @import("std");
const ui = @import("electrobun_ui");
const host = ui.host_electrobun;
const profile = host.frame_profile;
const Alarm = @import("timers.zig").Alarm(wake);
const submission = @import("component_device.zig");
const os = @import("builtin").os.tag;
const component_ui = @import("hop_options").component_ui;
extern fn thunderComponentPresented(slot: u32, software: bool) void;
extern fn thunderUISoftware(u32) bool;
extern fn thunderUIInit(u32, *anyopaque, bool) bool;
extern fn thunderAtlas(u32, u32, u32, u32, u32, u32, [*]const u8) void;
extern fn thunderUIRender(u32, u32, u32, f32, [*]const u8, usize, bool) bool;
extern fn thunderUIBitmapRegions(u32, u32, u32, [*]const u8, usize, [*]const [4]u32, usize) usize;
extern fn thunderUIMetalRender(u32, u32, u32, f32, [*]const u8, usize, [*]const [6]usize, usize, [*]const [2]u32, usize) bool;
extern fn thunderUIRelease(u32) void;
const Slot = struct {
    live: bool = false,
    owner: i32 = 0,
    id: u32 = 0,
    overlay_scene: bool = false,
    previous_caret: ?bool = null,
    deadlines: profile.Deadlines = .{},
    queue: profile.FrameQueue = .{},
    counters: profile.Counters = .{},
    device: ?*submission.Device = null,
    state: submission.State = .{},
};
var slots: [33]Slot = @splat(.{});

// One event-thread alarm for all windows, independent of the bounded
// general-purpose Win32 job queue. Recompute after closure or a stale wake.
var armed: ?f64 = null;
fn rearm() void {
    var next: ?f64 = null;
    for (&slots) |*s| {
        const deadline = s.deadlines.next() orelse continue;
        next = @min(deadline, next orelse deadline);
    }
    if (next == armed) return;
    armed = next;
    Alarm.arm(if (next) |t| @intFromFloat(@max(1, @ceil((t - host.profileNow()) * 1000))) else null);
}

fn wake() void {
    // Copy aggregate counters before releasing the lock for stderr I/O.
    var reports: [slots.len]struct { counters: profile.Counters, id: u32, elapsed: f64 } = undefined;
    var count: usize = 0;
    ui.capi.lock();
    armed = null;
    const now = host.profileNow();
    for (&slots) |*s| {
        if (!s.live) continue;
        if (s.deadlines.takeCaret(now)) {
            if (s.queue.counters) |p| p.carets += 1;
            host.pollCaret(s.id);
            if (ui.capi.engine(s.id)) |engine| {
                _ = s.deadlines.schedule(now, engine.caretBlinkDelay(), s.queue.counters != null);
            }
        }
        if (s.deadlines.takeInterval(now, s.counters.active())) |elapsed| {
            reports[count] = .{ .counters = s.counters, .id = s.id, .elapsed = elapsed };
            count += 1;
            s.counters = .{};
        }
    }
    rearm();
    ui.capi.unlock();
    for (reports[0..count]) |r| r.counters.report(r.id, r.elapsed);
}

// Bind a fixed slot to each callback without global "current view" state.
fn Callbacks(comptime slot: u32) type {
    return struct {
        fn upload(kind: u32, x: u32, y: u32, w: u32, h: u32, bytes: [*]const u8) callconv(.c) void {
            if (slots[slot].queue.counters) |p| p.atlas_bytes += @as(u64, w) * h * (if (kind == 0) @as(u64, 1) else 4);
            if (component_ui) {
                if (slots[slot].device) |device| device.atlas(kind, x, y, w, h, bytes);
            }
            if (os == .macos) thunderAtlas(slot, kind, x, y, w, h, bytes);
        }
        fn paint(engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
            const p = slots[slot].queue.counters orelse return draw(slot, engine, w, h, scale);
            const start = host.profileNow();
            const cpu = profile.threadTime();
            defer {
                const elapsed = host.profileNow() - start;
                const end = profile.threadTime();
                p.draw(elapsed, if (cpu != null and end != null) end.? - cpu.? else null);
            }
            errdefer p.failed += 1;
            try draw(slot, engine, w, h, scale);
        }
        fn pointer(engine: *ui.Ui, kind: u32, x: f32, y: f32, a: f64, b: f64) void {
            scenePointer(slot, engine, kind, x, y, a, b);
        }
        fn key(engine: *ui.Ui, code: u32, mods: u32, down: u32, raw: [*:0]const u8) bool {
            if (@import("builtin").os.tag == .linux and slot == 0 and linux_update_menu) {
                if (hopLinuxUpdateKey(mods, down, raw)) {
                    // The GTK popup can own the key releases on another X11
                    // connection. Clear held controls before it takes focus.
                    if (down != 0 and slots[slot].overlay_scene and thunderSceneBlur(slot))
                        _ = requestSceneFrame(slots[slot].owner);
                    return true;
                }
                if (!slots[slot].overlay_scene) return false;
            }
            return sceneKey(slot, engine, code, mods, down, raw);
        }
        fn frame(time: f64, w: f64, h: f64, scale: f64) bool {
            const s = &slots[slot];
            const engine = ui.capi.engine(s.id) orelse return false;
            if (s.previous_caret == null) {
                s.previous_caret = engine.host_ticks_caret;
                engine.host_ticks_caret = true;
            }
            if (s.deadlines.schedule(time, engine.caretBlinkDelay(), s.queue.counters != null)) rearm();
            if (os == .macos) return false;
            // WM_PAINT can expose a retained GDI frame without a UI mutation.
            if (component_ui and os == .windows) {
                if (s.device) |device| device.repaint(&s.state);
            }
            return s.overlay_scene and thunderOverlayFrame(slot, time, w, h, scale);
        }
        fn dispose() void {
            release(slot);
        }
    };
}
const callbacks = blk: {
    var list: [slots.len]ui.host_electrobun.Presenter = undefined;
    for (0..slots.len) |i| list[i] = .{ .draw = Callbacks(i).paint, .release = Callbacks(i).dispose, .scene_pointer = Callbacks(i).pointer, .scene_key = Callbacks(i).key, .scene_frame = Callbacks(i).frame };
    break :blk list;
};

// Linux F10 is scoped to the primary Spark surface, after IME processing.
pub var linux_update_menu = false;
extern fn hopLinuxUpdateKey(u32, u32, [*:0]const u8) bool;
extern fn hopLinuxRemoveUpdates() void;

pub var overlay = false;
extern fn thunderOverlayPointer(u32, u32, f64, f64, f64, f64) void;
extern fn thunderOverlayKey(u32, u32, u32, u32, [*:0]const u8) bool;

fn scenePointer(slot: u32, engine: *ui.Ui, kind: u32, x: f32, y: f32, a: f64, b: f64) void {
    const hit = engine.ix.hitTest(x, y);
    if (kind != 0 and kind != 2 and (hit == ui.dom.null_id or !std.mem.eql(u8, engine.doc.tagName(hit), "gpuview"))) return;
    thunderOverlayPointer(slot, kind, x, y, a, b);
}
fn sceneKey(slot: u32, engine: *ui.Ui, code: u32, mods: u32, down: u32, raw: [*:0]const u8) bool {
    if (down != 0 and (mods & 14 != 0 or engine.ix.edits.contains(engine.doc.focused))) return false;
    return thunderOverlayKey(slot, code, mods, down, raw);
}

extern fn thunderOverlayFrame(u32, f64, f64, f64, f64) bool;
extern fn thunderWaitForSceneInput() bool;
extern fn thunderOverlayRequestFrame(u32) bool;
extern fn thunderSceneBlur(u32) bool;

/// Native blur arrives on the event thread and may nest inside a UI callback.
/// Hold the recursive attachment lock through lookup, reset and scheduling.
/// Never retain a slot across unlock or invoke a guest during this callback.
pub fn blurSceneInput(handle: i32) void {
    ui.capi.lock();
    defer ui.capi.unlock();
    for (&slots, 0..) |*s, i| {
        if (!s.live or s.owner != handle) continue;
        if (thunderSceneBlur(@intCast(i))) _ = requestSceneFrame(handle);
        return;
    }
}

pub fn waitForSceneInput() bool {
    return overlay and thunderWaitForSceneInput();
}

/// Resolve the live guest window again on every request. A presenter slot
/// can be recycled as soon as its previous window closes.
pub fn requestSceneFrame(handle: i32) bool {
    if (!overlay) return false;
    for (&slots, 0..) |*s, i| {
        if (!s.live or !s.overlay_scene or s.owner != handle) continue;
        if (!thunderOverlayRequestFrame(@intCast(i))) return false;
        // On Metal the scene has a dedicated view. Other platforms share
        // the UI queue and only need a tick, not a forced UI raster.
        return os == .macos or host.requestSceneFrame(s.id, &s.queue);
    }
    return false;
}

pub fn owner(slot: u32) ?i32 {
    if (slot >= slots.len or !slots[slot].live) return null;
    return slots[slot].owner;
}
pub fn attach(id: u32, view: *anyopaque) bool {
    return attachSlot(0, id, view, 0, overlay);
}
pub fn attachChild(id: u32, view: *anyopaque, handle: i32, has_gpu: bool) ?u32 {
    for (1..slots.len) |i| if (!slots[i].live) {
        const slot: u32 = @intCast(i);
        return if (attachSlot(slot, id, view, handle, overlay and has_gpu)) slot else null;
    };
    return null;
}
fn attachSlot(slot: u32, id: u32, view: *anyopaque, handle: i32, passes: bool) bool {
    if (slots[slot].live) return false;
    // Programmable overlays own the same swapchain as their scene. Ordinary
    // windows and independent scene children use the SDK component device.
    const device = if (component_ui and !passes) submission.Device.create(slot, view) else null;
    if (device == null and !thunderUIInit(slot, view, passes)) return false;
    const s = &slots[slot];
    s.* = .{ .live = true, .owner = handle, .id = id, .overlay_scene = passes, .device = device };
    if (std.c.getenv("HOP_UI_PROFILE")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) s.queue.counters = &s.counters;
    }
    var api = callbacks[slot];
    api.queue = &s.queue;
    if (!passes) {
        api.scene_pointer = null;
        if (slot != 0 or !linux_update_menu) api.scene_key = null;
    }
    if (ui.host_electrobun.attachPresenter(id, view, api)) return true;
    release(slot);
    return false;
}
fn release(slot: u32) void {
    const s = &slots[slot];
    if (@import("builtin").os.tag == .linux and slot == 0 and linux_update_menu) {
        hopLinuxRemoveUpdates();
        linux_update_menu = false;
    }
    if (s.previous_caret) |old| {
        if (ui.capi.engine(s.id)) |engine| engine.host_ticks_caret = old;
    }
    s.state.deinit();
    if (component_ui) {
        if (s.device) |device| device.destroy();
    }
    slots[slot] = .{};
    rearm();
    thunderUIRelease(slot);
}

// Metal shares its host view with scene layers. On Windows and Linux, the
// original Thunder surface remains responsible for programmable overlays.
const Thunder = struct {
    slot: u32,

    pub fn software(self: Thunder) bool {
        return os != .macos or thunderUISoftware(self.slot);
    }

    pub fn render(self: Thunder, w: u32, h: u32, scale: f32, bytes: []const u8, gpu: *ui.gpu.Renderer) bool {
        if (os != .macos) return false;
        const images = gpu.image_draws.items;
        const layers = gpu.layer_commands.items;
        return thunderUIMetalRender(self.slot, w, h, scale, bytes.ptr, bytes.len, images.ptr, images.len, layers.ptr, layers.len);
    }

    pub fn bitmap(self: Thunder, w: u32, h: u32, scale: f32, pixels: []const u8, regions: []const [4]u32) usize {
        if (regions.len != 0 and self.software() and (os == .macos or slots[self.slot].overlay_scene))
            return thunderUIBitmapRegions(self.slot, w, h, pixels.ptr, pixels.len, regions.ptr, regions.len);
        if (thunderUIRender(self.slot, w, h, scale, pixels.ptr, pixels.len, true)) return pixels.len;
        return 0;
    }
};

const uploads = blk: {
    var list: [slots.len]@FieldType(ui.gpu.Renderer, "atlas_upload") = undefined;
    for (0..slots.len) |i| list[i] = Callbacks(i).upload;
    break :blk list;
};

fn draw(slot: u32, engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    const s = &slots[slot];
    const counters = s.queue.counters;
    if (component_ui) {
        if (s.device) |device| {
            if (w == 0 or h == 0 or w > 16384 or h > 16384) return error.RasterPresent;
            if (try s.state.draw(device, engine, w, h, scale, uploads[slot], counters, .repaint)) |frame| {
                frame.record(counters);
                thunderComponentPresented(slot, device.software());
            }
            return;
        }
    }
    const target = Thunder{ .slot = slot };
    if (try s.state.draw(target, engine, w, h, scale, uploads[slot], counters, .repaint)) |frame| frame.record(counters);
}
