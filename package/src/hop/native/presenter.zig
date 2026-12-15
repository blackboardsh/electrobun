// The Hop host has one root UI and an independent app GPU surface.
const std = @import("std");
const ui = @import("electrobun_ui");
const alloc = std.heap.c_allocator;
extern fn thunderUIInit(*anyopaque) bool;
extern fn thunderAtlas(u32, u32, u32, u32, u32, [*]const u8) void;
extern fn thunderUIRender(u32, u32, f32, [*]const u8, usize, bool) bool;
extern fn thunderUIRelease() void;
var renderer: ?ui.gpu.Renderer = null;

pub fn attach(id: u32, view: *anyopaque) bool {
    if (!thunderUIInit(view)) return false;
    if (ui.host_electrobun.attachPresenter(id, view, .{ .draw = draw, .release = release })) return true;
    release();
    return false;
}

fn release() void {
    if (renderer) |*r| r.deinitSinglePass();
    renderer = null;
    thunderUIRelease();
}

fn draw(engine: *ui.Ui, w: u32, h: u32, scale: f32) !void {
    // First Vulkan and D3D12 pass uses the UI CPU twin for the root window.
    // The app's independent gpuview always submits its own geometry to the GPU.
    if (@import("builtin").os.tag != .macos) return drawRaster(engine, w, h, scale);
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
    if (!thunderUIRender(w, h, scale, bytes.ptr, bytes.len, false)) return error.GPUPresent;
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
