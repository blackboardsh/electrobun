//! Shared primitive submission and retained bitmap fallback for Spark windows
//! and SDK components. A target borrows all frame data synchronously. It owns
//! the device and the presentation surface, never the UI engine.
const std = @import("std");
const eb = @import("electrobun_ui");
const alloc = std.heap.c_allocator;
const os = @import("builtin").os.tag;
const Counters = eb.frame_profile.Counters;

pub const Device = opaque {
    pub fn create(index: u32, view: *anyopaque) ?*Device {
        return deviceCreate(index, view);
    }

    pub fn destroy(self: *Device) void {
        deviceDestroy(self);
    }

    pub fn software(self: *Device) bool {
        return deviceSoftware(self);
    }

    pub fn atlas(self: *Device, kind: u32, x: u32, y: u32, w: u32, h: u32, pixels: [*]const u8) void {
        deviceAtlas(self, kind, x, y, w, h, pixels);
    }

    pub fn render(self: *Device, w: u32, h: u32, scale: f32, bytes: []const u8, gpu: *eb.gpu.Renderer) bool {
        const images = gpu.image_draws.items;
        const layers = gpu.layer_commands.items;
        return deviceRender(self, w, h, scale, bytes.ptr, bytes.len, false, images.ptr, images.len, layers.ptr, layers.len);
    }

    pub fn bitmap(self: *Device, w: u32, h: u32, scale: f32, pixels: []const u8, regions: []const [4]u32) usize {
        if (self.software()) return deviceRasterRegions(self, w, h, pixels.ptr, pixels.len, regions.ptr, regions.len);
        // Unsupported commands can require a full bitmap for just this frame.
        if (deviceRender(self, w, h, scale, pixels.ptr, pixels.len, true, null, 0, null, 0)) return pixels.len;
        return 0;
    }

    pub fn repaint(self: *Device, state: *const State) void {
        if (os == .windows) {
            if (state.surface.image) |img| componentNativeRepaint(self, img.w, img.h, img.px.ptr, img.px.len);
        }
    }
};

const prefix = if (hardware == .metal) "componentMetal" else "componentNative";
const deviceCreate = @extern(*const fn (u32, *anyopaque) callconv(.c) ?*Device, .{ .name = prefix ++ "Create" });
const deviceDestroy = @extern(*const fn (*Device) callconv(.c) void, .{ .name = prefix ++ "Destroy" });
const deviceSoftware = @extern(*const fn (*Device) callconv(.c) bool, .{ .name = prefix ++ "Software" });
const deviceAtlas = @extern(*const fn (*Device, u32, u32, u32, u32, u32, [*]const u8) callconv(.c) void, .{ .name = prefix ++ "Atlas" });
const deviceRender = @extern(*const fn (*Device, u32, u32, f32, [*]const u8, usize, bool, ?[*]const [6]usize, usize, ?[*]const [2]u32, usize) callconv(.c) bool, .{ .name = prefix ++ "Render" });

// Report how primitives were drawn, even if a software frame is ultimately
// uploaded to a native GPU surface for presentation.
pub const Backend = enum { pending, metal, cpu, d3d12, opengl };
const hardware: Backend = switch (os) {
    .macos, .ios, .maccatalyst => .metal,
    .windows => .d3d12,
    .linux => .opengl,
    else => @compileError("unsupported native UI target"),
};
const deviceRasterRegions = @extern(*const fn (*Device, u32, u32, [*]const u8, usize, [*]const [4]u32, usize) callconv(.c) usize, .{ .name = prefix ++ "RasterRegions" });
extern fn componentNativeRepaint(*Device, u32, u32, [*]const u8, usize) void;

pub const Frame = struct {
    backend: Backend,
    reason: []const u8,
    bytes: usize,

    pub fn record(self: Frame, counters: ?*Counters) void {
        const p = counters orelse return;
        p.frame_bytes += self.bytes;
        if (self.backend == .cpu) {
            p.cpu += 1;
        } else {
            p.gpu += 1;
            if (self.backend == .metal) p.metal += 1;
        }
    }
};

pub const State = struct {
    gpu: ?eb.gpu.Renderer = null,
    gpu_target: ?struct { w: u32, h: u32, scale: f32 } = null,
    surface: eb.damage.Surface = .init(alloc),
    bitmap_software: ?bool = null,

    pub fn deinit(self: *State) void {
        if (self.gpu) |*r| r.deinitSinglePass();
        self.surface.reset();
        self.* = .{};
    }

    // SDK components handle exposures separately. Spark's frame callback can
    // itself mean an exposure, in which case even a clean image must be sent.
    pub const Clean = enum { skip, repaint };

    pub fn draw(self: *State, target: anytype, engine: *eb.Ui, w: u32, h: u32, scale: f32, upload: @FieldType(eb.gpu.Renderer, "atlas_upload"), counters: ?*Counters, clean: Clean) !?Frame {
        const previous = self.gpu_target;
        self.gpu_target = null;
        if (target.software()) return self.raster(target, engine, w, h, scale, "forced or unavailable", counters, clean);
        if (self.gpu == null) {
            self.gpu = eb.gpu.Renderer.initBrowser(alloc, engine.fonts);
            self.gpu.?.atlas_upload = upload;
        }
        const gpu = &self.gpu.?;
        gpu.configureNativeFrame(&engine.images, w, h);
        const reuse = if (previous) |last| engine.composite_only and last.w == w and last.h == h and last.scale == scale else false;
        const patched = if (reuse) gpu.recomposeGradients(&engine.dl) else null;
        const bytes = patched orelse gpu.browserFrame(&engine.dl, w, h, scale) catch |err| switch (err) {
            error.RequiresCPU => return self.raster(target, engine, w, h, scale, "unsupported frame", counters, clean),
            else => return err,
        };
        if (!target.render(w, h, scale, bytes, gpu))
            return self.raster(target, engine, w, h, scale, "GPU presentation failed", counters, clean);
        self.gpu_target = .{ .w = w, .h = h, .scale = scale };
        // The old CPU snapshot no longer describes the displayed pixels, even
        // if the last CPU attempt failed before updating the backend counter.
        if (self.surface.renderer != null) self.surface.reset();
        self.bitmap_software = null;
        return .{ .backend = hardware, .reason = "native", .bytes = bytes.len };
    }

    fn raster(self: *State, target: anytype, engine: *eb.Ui, w: u32, h: u32, scale: f32, reason: []const u8, counters: ?*Counters, clean: Clean) !?Frame {
        const image = try self.surface.draw(engine, w, h, scale);
        const regions = self.surface.damage.rects();
        // A bitmap uploaded for a single unsupported GPU frame does not seed
        // the software destination created on device loss. Transfer every pixel
        // once, even on a clean frame, without repainting the retained raster.
        const software = self.gpu == null or target.software();
        const switched = if (self.bitmap_software) |old| old != software else false;
        if (!switched and regions.len == 0 and clean == .skip) return null;
        const full = [_][4]u32{.{ 0, 0, w, h }};
        const bytes = target.bitmap(w, h, scale, image.px, if (switched) &full else regions);
        if (bytes == 0) {
            self.surface.invalidate();
            return error.RasterPresent;
        }
        // A failed upload can itself fall back to software during bitmap().
        self.bitmap_software = software or target.software();
        if (counters) |p| {
            for (regions) |rect| p.dirty_pixels += @as(u64, rect[2]) * rect[3];
        }
        return .{ .backend = .cpu, .reason = reason, .bytes = bytes };
    }
};
