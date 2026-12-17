// The Hop host has one root UI and an independent app GPU surface.
const std = @import("std");
const ui = @import("electrobun_ui");
const alloc = std.heap.c_allocator;
extern fn thunderUISoftware() bool;
extern fn thunderUIInit(*anyopaque) bool;
extern fn thunderAtlas(u32, u32, u32, u32, u32, [*]const u8) void;
extern fn thunderUIRender(u32, u32, f32, [*]const u8, usize, bool) bool;
extern fn thunderUIRelease() void;
var renderer: ?ui.gpu.Renderer = null;

pub var overlay = false;
extern fn thunderOverlayPointer(u32, f64, f64, f64, f64) void;
extern fn thunderOverlayKey(u32, u32, u32, [*:0]const u8) bool;

fn scenePointer(engine: *ui.Ui, kind: u32, x: f32, y: f32, a: f64, b: f64) void {
    const hit = engine.ix.hitTest(x, y);
    if (kind != 0 and kind != 2 and (hit == ui.dom.null_id or !std.mem.eql(u8, engine.doc.tagName(hit), "gpuview"))) return;
    thunderOverlayPointer(kind, x, y, a, b);
}
fn sceneKey(engine: *ui.Ui, code: u32, mods: u32, down: u32, raw: [*:0]const u8) bool {
    if (down != 0 and (mods & 14 != 0 or engine.ix.edits.contains(engine.doc.focused))) return false;
    return thunderOverlayKey(code, mods, down, raw);
}

extern fn thunderOverlayFrame(f64, f64, f64, f64) bool;

fn sceneFrame(time: f64, w: f64, h: f64, scale: f64) bool {
    return thunderOverlayFrame(time, w, h, scale);
}

pub fn attach(id: u32, view: *anyopaque) bool {
    if (!thunderUIInit(view)) return false;
    if (ui.host_electrobun.attachPresenter(id, view, .{ .draw = draw, .release = release, .scene_pointer = if (overlay) scenePointer else null, .scene_key = if (overlay) sceneKey else null, .scene_frame = if (@import("builtin").os.tag != .macos and overlay) sceneFrame else null })) return true;
    release();
    return false;
}

fn release() void {
    if (renderer) |*r| r.deinitSinglePass();
    renderer = null;
    thunderUIRelease();
}

fn draw(engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    if (@import("builtin").os.tag != .macos or thunderUISoftware()) return drawRaster(engine, w, h, scale);
    if (renderer == null) {
        renderer = ui.gpu.Renderer.initBrowser(alloc, engine.fonts);
        renderer.?.atlas_upload = thunderAtlas;
    }
    const bytes = renderer.?.browserFrame(&engine.dl, w, h, scale) catch |err| switch (err) {
        error.RequiresCPU => {
            return drawRaster(engine, w, h, scale);
        },
        else => return err,
    };
    if (!thunderUIRender(w, h, scale, bytes.ptr, bytes.len, false)) return drawRaster(engine, w, h, scale);
}

fn drawRaster(engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    var raster = ui.cpu.Renderer.init(alloc, engine.fonts);
    defer raster.deinit();
    raster.store = &engine.images;
    var image = try ui.cpu.Image.init(alloc, w, h);
    defer image.deinit(alloc);
    try raster.render(&engine.dl, &image, scale);
    if (!thunderUIRender(w, h, scale, image.px.ptr, image.px.len, true)) return error.RasterPresent;
}
