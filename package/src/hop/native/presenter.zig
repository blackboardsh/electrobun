// Each attached UI document has an independent Thunder presenter.
const std = @import("std");
const ui = @import("electrobun_ui");
const alloc = std.heap.c_allocator;
extern fn thunderUISoftware(u32) bool;
extern fn thunderUIInit(u32, *anyopaque, bool) bool;
extern fn thunderAtlas(u32, u32, u32, u32, u32, u32, [*]const u8) void;
extern fn thunderUIRender(u32, u32, u32, f32, [*]const u8, usize, bool) bool;
extern fn thunderUIMetalRender(u32, u32, u32, f32, [*]const u8, usize, [*]const [6]usize, usize, [*]const [2]u32, usize) bool;
extern fn thunderUIRelease(u32) void;
const Slot = struct {
    live: bool = false,
    owner: i32 = 0,
    renderer: ?ui.gpu.Renderer = null,
    surface: ui.damage.Surface = .init(alloc),
};
var slots: [33]Slot = @splat(.{});

// Bind a fixed slot to each callback without global "current view" state.
fn Callbacks(comptime slot: u32) type {
    return struct {
        fn upload(kind: u32, x: u32, y: u32, w: u32, h: u32, bytes: [*]const u8) callconv(.c) void {
            thunderAtlas(slot, kind, x, y, w, h, bytes);
        }
        fn paint(engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
            return draw(slot, engine, w, h, scale);
        }
        fn pointer(engine: *ui.Ui, kind: u32, x: f32, y: f32, a: f64, b: f64) void {
            scenePointer(slot, engine, kind, x, y, a, b);
        }
        fn key(engine: *ui.Ui, code: u32, mods: u32, down: u32, raw: [*:0]const u8) bool {
            return sceneKey(slot, engine, code, mods, down, raw);
        }
        fn frame(time: f64, w: f64, h: f64, scale: f64) bool {
            return thunderOverlayFrame(slot, time, w, h, scale);
        }
        fn dispose() void {
            release(slot);
        }
    };
}
const callbacks = blk: {
    var list: [slots.len]ui.host_electrobun.Presenter = undefined;
    for (0..slots.len) |i| list[i] = .{ .draw = Callbacks(i).paint, .release = Callbacks(i).dispose, .scene_pointer = Callbacks(i).pointer, .scene_key = Callbacks(i).key, .scene_frame = if (@import("builtin").os.tag == .macos) null else Callbacks(i).frame };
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
    slots[slot] = .{ .live = true, .owner = handle };
    var api = callbacks[slot];
    if (!passes) {
        api.scene_pointer = null;
        api.scene_key = null;
        api.scene_frame = null;
    }
    if (ui.host_electrobun.attachPresenter(id, view, api)) return true;
    release(slot);
    return false;
}
fn release(slot: u32) void {
    if (slots[slot].renderer) |*r| r.deinitSinglePass();
    slots[slot].surface.reset();
    slots[slot] = .{};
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
    if (slots[slot].surface.renderer != null) slots[slot].surface.reset();
}

fn drawRaster(slot: u32, engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    const surface = &slots[slot].surface;
    const image = try surface.draw(engine, w, h, scale);
    // Spark's native bridge expects a complete frame, including on forced
    // repaints where the document and all retained pixels are unchanged.
    if (!thunderUIRender(slot, w, h, scale, image.px.ptr, image.px.len, true)) {
        surface.invalidate();
        return error.RasterPresent;
    }
}
