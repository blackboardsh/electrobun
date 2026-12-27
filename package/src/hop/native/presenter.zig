// Each attached UI document has an independent Thunder presenter.
const std = @import("std");
const ui = @import("electrobun_ui");
const host = ui.host_electrobun;
const profile = host.frame_profile;
const Alarm = @import("timers.zig").Alarm(wake);
const alloc = std.heap.c_allocator;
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
    renderer: ?ui.gpu.Renderer = null,
    surface: ui.damage.Surface = .init(alloc),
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
            thunderAtlas(slot, kind, x, y, w, h, bytes);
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
            if (@import("builtin").os.tag == .macos) return false;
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
    if (slots[slot].live or !thunderUIInit(slot, view, passes)) return false;
    const s = &slots[slot];
    s.* = .{ .live = true, .owner = handle, .id = id, .overlay_scene = passes };
    if (std.c.getenv("HOP_UI_PROFILE")) |value| {
        if (std.mem.eql(u8, std.mem.span(value), "1")) s.queue.counters = &s.counters;
    }
    var api = callbacks[slot];
    api.queue = &s.queue;
    if (!passes) {
        api.scene_pointer = null;
        api.scene_key = null;
    }
    if (ui.host_electrobun.attachPresenter(id, view, api)) return true;
    release(slot);
    return false;
}
fn release(slot: u32) void {
    const s = &slots[slot];
    if (s.previous_caret) |old| {
        if (ui.capi.engine(s.id)) |engine| engine.host_ticks_caret = old;
    }
    if (slots[slot].renderer) |*r| r.deinitSinglePass();
    slots[slot].surface.reset();
    slots[slot] = .{};
    rearm();
    thunderUIRelease(slot);
}
fn draw(slot: u32, engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    if (@import("builtin").os.tag != .macos or thunderUISoftware(slot)) return drawRaster(slot, engine, w, h, scale);
    const renderer = &slots[slot].renderer;
    if (renderer.* == null) {
        renderer.* = ui.gpu.Renderer.initBrowser(alloc, engine.fonts);
        const uploads = comptime blk: {
            var list: [slots.len]@FieldType(ui.gpu.Renderer, "atlas_upload") = undefined;
            for (0..slots.len) |i| list[i] = Callbacks(i).upload;
            break :blk list;
        };
        renderer.*.?.atlas_upload = uploads[slot];
    }
    const gpu = &renderer.*.?;
    gpu.configureNativeFrame(&engine.images, w, h);
    const bytes = gpu.browserFrame(&engine.dl, w, h, scale) catch |err| switch (err) {
        error.RequiresCPU => {
            return drawRaster(slot, engine, w, h, scale);
        },
        else => return err,
    };
    // All pointers are borrowed for the synchronous submission only.
    const images = gpu.image_draws.items;
    const layers = gpu.layer_commands.items;
    if (!thunderUIMetalRender(slot, w, h, scale, bytes.ptr, bytes.len, images.ptr, images.len, layers.ptr, layers.len)) return drawRaster(slot, engine, w, h, scale);
    if (slots[slot].queue.counters) |p| {
        p.frame_bytes += bytes.len;
        p.metal += 1;
        p.gpu += 1;
    }
    if (slots[slot].surface.renderer != null) slots[slot].surface.reset();
}

fn drawRaster(slot: u32, engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    const surface = &slots[slot].surface;
    const image = try surface.draw(engine, w, h, scale);
    const regions = surface.damage.rects();
    // Native exposure can force a repaint even with no document change.
    // In that case submit the whole frame to restore the layer contents.
    const transferred = if (@import("builtin").os.tag == .macos and regions.len != 0 and thunderUISoftware(slot))
        thunderUIBitmapRegions(slot, w, h, image.px.ptr, image.px.len, regions.ptr, regions.len)
    else if (thunderUIRender(slot, w, h, scale, image.px.ptr, image.px.len, true))
        image.px.len
    else
        0;
    if (transferred == 0) {
        surface.invalidate();
        return error.RasterPresent;
    }
    if (slots[slot].queue.counters) |p| {
        p.frame_bytes += transferred;
        p.cpu += 1;
        for (regions) |rect| p.dirty_pixels += @as(u64, rect[2]) * rect[3];
    }
}
