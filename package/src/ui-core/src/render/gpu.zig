//! WebGPU renderer for display lists. Every primitive is an instanced quad
//! whose fragment shader evaluates the same signed-distance math as the CPU
//! renderer (render/sdf.zig). Text uses a glyph atlas, gradients a LUT
//! texture, and opacity/filter groups render into offscreen layers. Frames are
//! drawn into a persistent offscreen target and then blitted to the surface.
const web = @import("builtin").target.cpu.arch == .wasm32;
extern "surface" fn upload(kind: u32, x: u32, y: u32, w: u32, h: u32, p: [*]const u8) void;
const std = @import("std");
const wgpu = @import("wgpu.zig");
const geom = @import("../geom.zig");
const paint = @import("../paint.zig");
const backdrop_mod = @import("backdrop.zig");
const font = @import("../text/font.zig");
const platform_glyph = @import("../text/platform_glyph.zig");
const style_mod = @import("../style.zig");
const sdf = @import("sdf.zig");
const images_mod = @import("../images.zig");

const Allocator = std.mem.Allocator;
const Rect = geom.Rect;
const Color = geom.Color;
const Corners = geom.Corners;
const Transform = geom.Transform;

pub const shader_source = @embedFile("ui.wgsl");

const Kind = enum(u32) { rect = 0, border = 1, shadow = 2, gradient = 3, glyph = 4, color_glyph = 5, image = 6, layer = 7 };

const Prim = extern struct {
    bounds: [4]f32,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    radii: [4]f32 = .{ 0, 0, 0, 0 },
    color: [4]f32 = .{ 0, 0, 0, 0 },
    c1: [4]f32 = .{ 0, 0, 0, 0 },
    c2: [4]f32 = .{ 0, 0, 0, 0 },
    c3: [4]f32 = .{ 0, 0, 0, 0 },
    params: [4]f32 = .{ 0, 0, 0, 0 },
    xf0: [4]f32 = .{ 1, 0, 0, 1 },
    xf1: [4]f32 = .{ 0, 0, 0, 0 }, // e, f, kind, flags
    clip: [4]f32 = .{ -1e9, -1e9, 1e9, 1e9 }, // device-space x0,y0,x1,y1
    clip_rect: [4]f32 = .{ 0, 0, 0, 0 }, // local-space rounded clip
    clip_radii: [4]f32 = .{ 0, 0, 0, 0 },
    uv: [4]f32 = .{ 0, 0, 0, 0 },
};

const Uniforms = extern struct {
    viewport: [4]f32, // w, h (device px), scale, 0
};

const AtlasGlyph = struct { x: u16, y: u16, w: u16, h: u16, left: i32, top: i32, color: bool, empty: bool };

const Atlas = struct {
    tex: wgpu.Texture,
    view: wgpu.TextureView,
    size: u32,
    shelf_x: u32 = 0,
    shelf_y: u32 = 0,
    shelf_h: u32 = 0,
    format_bpp: u32,

    fn release(a: Atlas, api: *const wgpu.Api) void {
        api.textureViewRelease(a.view);
        api.textureRelease(a.tex);
    }

    fn alloc(a: *Atlas, w: u32, h: u32) ?[2]u32 {
        if (w + 2 > a.size or h + 2 > a.size) return null;
        if (a.shelf_x + w + 1 > a.size) {
            a.shelf_y += a.shelf_h + 1;
            a.shelf_x = 0;
            a.shelf_h = 0;
        }
        if (a.shelf_y + h + 1 > a.size) return null;
        const pos = [2]u32{ a.shelf_x + 1, a.shelf_y + 1 };
        a.shelf_x += w + 1;
        a.shelf_h = @max(a.shelf_h, h + 1);
        return pos;
    }
    fn reset(a: *Atlas) void {
        a.shelf_x = 0;
        a.shelf_y = 0;
        a.shelf_h = 0;
    }
};

const ImageTex = struct {
    tex: wgpu.Texture,
    view: wgpu.TextureView,
    bind: wgpu.BindGroup,
    w: u32,
    h: u32,
};

const Target = struct {
    tex: wgpu.Texture,
    view: wgpu.TextureView,
    bind: wgpu.BindGroup, // as a group-1 texture
    w: u32,
    h: u32,
};

/// A recorded GPU operation.
const Op = union(enum) {
    /// draw prims [first, first+count) into target `target` with group-1 binding
    draw: struct { target: u32, first: u32, count: u32, bind: ?wgpu.BindGroup, clear: bool },
    /// blur `src` into `dst` along one axis
    blur: struct { src: u32, dst: u32, sigma: f32, horizontal: bool, clear: bool },
    copy: struct { src: u32, dst: u32 },
};

pub const Renderer = struct {
    atlas_upload: ?*const fn (u32, u32, u32, u32, u32, [*]const u8) callconv(.c) void = null,

    gpa: Allocator,
    api: *const wgpu.Api,
    ctx: wgpu.Context,
    fonts: font.Backend,
    format: u32,

    pipeline: wgpu.RenderPipeline,
    blur_pipeline: wgpu.RenderPipeline,
    blit_pipeline: wgpu.RenderPipeline,
    bgl0: wgpu.BindGroupLayout,
    bgl1: wgpu.BindGroupLayout,
    blur_bgl: wgpu.BindGroupLayout,
    sampler: wgpu.Sampler,
    nearest: wgpu.Sampler,
    uniforms: wgpu.Buffer,
    prims_buf: ?wgpu.Buffer = null,
    prims_cap: usize = 0,
    bind0: ?wgpu.BindGroup = null,
    blur_uniforms: wgpu.Buffer,

    atlas: Atlas,
    color_atlas: Atlas,
    glyphs: std.AutoHashMapUnmanaged(font.RasterKey, AtlasGlyph) = .empty,
    lut: wgpu.Texture,
    lut_view: wgpu.TextureView,
    lut_rows: u32 = 0,
    lut_data: std.ArrayList(u8) = .empty,
    dummy: ImageTex,
    store: ?*const images_mod.Store = null,
    textures: std.AutoHashMapUnmanaged(u32, struct { tex: ImageTex, version: u32 }) = .empty,

    /// target 0 = main offscreen; others are layer textures
    targets: std.ArrayList(Target) = .empty,
    free_layers: std.ArrayList(u32) = .empty,

    // Valid only after a successful external frame. The UI owns the
    // generation and advances it on every change except gradient movement.
    gradient_source: ?*const paint.DisplayList = null,
    gradient_generation: u64 = 0,
    gradient_commands: usize = 0,
    gradient_indices: [paint.DisplayList.max_animation_slots]u32 = undefined,

    // External presenter ABI, one record per image. Words are 32-bit in
    // browsers and pointer-sized natively to avoid truncation. First instance,
    // document-local id, version, width, height, RGBA8 pointer.
    image_draws: std.ArrayList([6]if (web) u32 else usize) = .empty,
    image_limit: u32 = 0,
    // [primitive offset, push=1/pop=0]. Pops point at a layer composite.
    layer_commands: std.ArrayList([2]u32) = .empty,
    layer_limit: u32 = 0,
    full_canvas: bool = false,
    // Geometry stays in DisplayList.surfaces. Like the CPU renderer, native
    // presenters paint no pixels for the anchor itself.
    allow_surface_anchors: bool = false,
    // Opt-in extension: [offset, 2], [left, top], [right, bottom], then
    // Kernel.emit records. Uses one scratch target at depth zero.
    allow_backdrop: bool = false,
    simple_backdrop: ?backdrop_mod.Plan = null,
    prims: std.ArrayList(Prim) = .empty,
    ops: std.ArrayList(Op) = .empty,
    blur_params: std.ArrayList([4]f32) = .empty,
    width: u32 = 0,
    height: u32 = 0,
    scale: f32 = 1,
    frame_count: u64 = 0,

    fn sendAtlas(r: *Renderer, kind: u32, x: u32, y: u32, w: u32, h: u32, data: [*]const u8) void {
        if (web) upload(kind, x, y, w, h, data) else r.atlas_upload.?(kind, x, y, w, h, data);
    }

    pub fn deinitSinglePass(r: *Renderer) void {
        r.image_draws.deinit(r.gpa);
        r.layer_commands.deinit(r.gpa);
        r.glyphs.deinit(r.gpa);
        r.prims.deinit(r.gpa);
        r.ops.deinit(r.gpa);
        r.blur_params.deinit(r.gpa);
        r.lut_data.deinit(r.gpa);
    }

    /// WebGPU lives in the browser. Only the frame builder and font atlases
    /// are used here. Native Dawn handles are never accessed by this path.
    pub fn initBrowser(gpa: Allocator, fonts: font.Backend) Renderer {
        const atlas = Atlas{ .tex = undefined, .view = undefined, .size = 1024, .format_bpp = 1 };
        return .{ .gpa = gpa, .fonts = fonts, .atlas = atlas, .color_atlas = .{ .tex = undefined, .view = undefined, .size = 1024, .format_bpp = 4 }, .api = undefined, .ctx = undefined, .format = 0, .pipeline = undefined, .blur_pipeline = undefined, .blit_pipeline = undefined, .bgl0 = undefined, .bgl1 = undefined, .blur_bgl = undefined, .sampler = undefined, .nearest = undefined, .uniforms = undefined, .blur_uniforms = undefined, .lut = undefined, .lut_view = undefined, .dummy = undefined };
    }

    /// Native presenters consume the same image records and layer commands.
    /// Recompute the nesting budget on resize. Each layer is a full RGBA8 target.
    pub fn configureNativeFrame(r: *Renderer, store: *const images_mod.Store, w: u32, h: u32) void {
        r.store = store;
        r.image_limit = 8192;
        r.allow_surface_anchors = true;
        r.allow_backdrop = true;
        const pixels = @as(u64, w) * h;
        r.layer_limit = if (pixels == 0) 0 else @intCast(@min(8, (128 * 1024 * 1024 / 4) / pixels));
    }

    /// Caller has already checked that the same backend/target is in use.
    /// Keep geometry, clips, atlas rows and glyphs. A linear gradient's
    /// position changes only its center, even under a parent transform.
    pub fn recomposeGradients(r: *Renderer, dl: *const paint.DisplayList) ?[]const u8 {
        if (!dl.gradient_only or r.gradient_source != dl or r.gradient_generation != dl.generation or r.gradient_commands != dl.cmds.items.len) return null;
        for (r.image_draws.items) |draw| {
            const img = (r.store orelse return null).get(@intCast(draw[1])) orelse return null;
            if (img.version != draw[2] or img.w != draw[3] or img.h != draw[4] or @intFromPtr(img.px.ptr) != draw[5]) return null;
        }
        var updated = false;
        for (dl.animation_slots.items, 0..) |slot, i| {
            if (slot.prop != .background_position) continue;
            const index = r.gradient_indices[i];
            if (index >= r.prims.items.len) return null;
            const primitive = &r.prims.items[index];
            if (primitive.xf1[2] != kindBits(.gradient)) return null;
            const rect = dl.cmds.items[slot.index].gradient.rect;
            primitive.c1[0] = rect.x + rect.w / 2;
            primitive.c1[1] = rect.y + rect.h / 2;
            updated = true;
        }
        if (!updated) return null;
        return std.mem.sliceAsBytes(r.prims.items);
    }

    pub fn browserFrame(r: *Renderer, dl: *const paint.DisplayList, w: u32, h: u32, scale: f32) ![]const u8 {
        r.gradient_source = null;
        // Hosts must opt into image records and layer commands.
        defer r.simple_backdrop = null;
        for (dl.cmds.items) |cmd| switch (cmd) {
            .surface => if (!r.allow_surface_anchors) return error.RequiresCPU,
            .push_layer => |l| {
                if (r.layer_limit == 0) return error.RequiresCPU;
                if (l.backdrop.len != 0) {
                    if (!r.allow_backdrop) return error.RequiresCPU;
                    r.simple_backdrop = backdrop_mod.plan(dl.cmds.items, w, h, scale) orelse return error.RequiresCPU;
                }
                for (l.filters) |filter| if (filter == .blur) return error.RequiresCPU;
            },
            .image => if (r.image_limit == 0) return error.RequiresCPU,
            else => {},
        };
        r.width = w;
        r.height = h;
        r.scale = scale;
        try r.buildFrame(dl, true);
        if (dl.animation_slots.items.len != 0 and !dl.animation_overflow) {
            r.gradient_source = dl;
            r.gradient_generation = dl.generation;
            r.gradient_commands = dl.cmds.items.len;
        }
        if (r.lut_rows > 0) r.sendAtlas(2, 0, 0, 256, r.lut_rows, r.lut_data.items.ptr);
        return std.mem.sliceAsBytes(r.prims.items);
    }

    pub fn init(gpa: Allocator, api: *const wgpu.Api, ctx: wgpu.Context, fonts: font.Backend, format: u32) !*Renderer {
        const r = try gpa.create(Renderer);
        errdefer gpa.destroy(r);
        const dev = ctx.device;
        // shader
        var wgsl = wgpu.ShaderSourceWGSL{ .code = wgpu.StringView.from(shader_source) };
        const smd = wgpu.ShaderModuleDescriptor{ .next = &wgsl.chain };
        const module = api.deviceCreateShaderModule(dev, &smd) orelse return error.Shader;
        defer api.shaderModuleRelease(module);

        // group 0: uniforms, prims, glyph atlas, color atlas, lut, sampler
        const e0 = [_]wgpu.BindGroupLayoutEntry{
            .{ .binding = 0, .visibility = wgpu.shader_stage_vertex | wgpu.shader_stage_fragment, .buffer = .{ .type = wgpu.buffer_binding_uniform } },
            .{ .binding = 1, .visibility = wgpu.shader_stage_vertex | wgpu.shader_stage_fragment, .buffer = .{ .type = wgpu.buffer_binding_read_only_storage } },
            .{ .binding = 2, .visibility = wgpu.shader_stage_fragment, .texture = .{ .sample_type = wgpu.texture_sample_float, .view_dimension = wgpu.view_dimension_2d } },
            .{ .binding = 3, .visibility = wgpu.shader_stage_fragment, .texture = .{ .sample_type = wgpu.texture_sample_float, .view_dimension = wgpu.view_dimension_2d } },
            .{ .binding = 4, .visibility = wgpu.shader_stage_fragment, .texture = .{ .sample_type = wgpu.texture_sample_float, .view_dimension = wgpu.view_dimension_2d } },
            .{ .binding = 5, .visibility = wgpu.shader_stage_fragment, .sampler = .{ .type = wgpu.sampler_binding_filtering } },
        };
        const bgl0 = api.deviceCreateBindGroupLayout(dev, &.{ .entry_count = e0.len, .entries = &e0 }) orelse return error.Layout;
        errdefer api.bindGroupLayoutRelease(bgl0);
        // group 1: one texture (image / layer)
        const e1 = [_]wgpu.BindGroupLayoutEntry{
            .{ .binding = 0, .visibility = wgpu.shader_stage_fragment, .texture = .{ .sample_type = wgpu.texture_sample_float, .view_dimension = wgpu.view_dimension_2d } },
        };
        const bgl1 = api.deviceCreateBindGroupLayout(dev, &.{ .entry_count = e1.len, .entries = &e1 }) orelse return error.Layout;
        errdefer api.bindGroupLayoutRelease(bgl1);
        const layouts = [_]wgpu.BindGroupLayout{ bgl0, bgl1 };
        const pl = api.deviceCreatePipelineLayout(dev, &.{ .bind_group_layout_count = 2, .bind_group_layouts = &layouts }) orelse return error.Layout;
        defer api.pipelineLayoutRelease(pl);
        const blend = wgpu.BlendState{};
        const target_state = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat.bgra8_unorm, .blend = &blend }};
        const frag = wgpu.FragmentState{ .module = module, .entry_point = wgpu.StringView.from("fs_main"), .target_count = 1, .targets = &target_state };
        const pipeline = api.deviceCreateRenderPipeline(dev, &.{
            .layout = pl,
            .vertex = .{ .module = module, .entry_point = wgpu.StringView.from("vs_main") },
            .primitive = .{ .topology = wgpu.topology_triangle_strip },
            .fragment = &frag,
        }) orelse return error.Pipeline;
        errdefer api.renderPipelineRelease(pipeline);

        // blur: uniforms + source texture + sampler
        const eb = [_]wgpu.BindGroupLayoutEntry{
            .{ .binding = 0, .visibility = wgpu.shader_stage_fragment, .buffer = .{ .type = wgpu.buffer_binding_uniform, .has_dynamic_offset = 1, .min_binding_size = 16 } },
            .{ .binding = 1, .visibility = wgpu.shader_stage_fragment, .texture = .{ .sample_type = wgpu.texture_sample_float, .view_dimension = wgpu.view_dimension_2d } },
            .{ .binding = 2, .visibility = wgpu.shader_stage_fragment, .sampler = .{ .type = wgpu.sampler_binding_filtering } },
        };
        const blur_bgl = api.deviceCreateBindGroupLayout(dev, &.{ .entry_count = eb.len, .entries = &eb }) orelse return error.Layout;
        errdefer api.bindGroupLayoutRelease(blur_bgl);
        const blur_layouts = [_]wgpu.BindGroupLayout{blur_bgl};
        const blur_pl = api.deviceCreatePipelineLayout(dev, &.{ .bind_group_layout_count = 1, .bind_group_layouts = &blur_layouts }) orelse return error.Layout;
        defer api.pipelineLayoutRelease(blur_pl);
        const no_blend_target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat.bgra8_unorm, .blend = null }};
        const blur_frag = wgpu.FragmentState{ .module = module, .entry_point = wgpu.StringView.from("fs_blur"), .target_count = 1, .targets = &no_blend_target };
        const blur_pipeline = api.deviceCreateRenderPipeline(dev, &.{
            .layout = blur_pl,
            .vertex = .{ .module = module, .entry_point = wgpu.StringView.from("vs_fullscreen") },
            .primitive = .{ .topology = wgpu.topology_triangle_list },
            .fragment = &blur_frag,
        }) orelse return error.Pipeline;
        errdefer api.renderPipelineRelease(blur_pipeline);
        const blit_target = [_]wgpu.ColorTargetState{.{ .format = format, .blend = null }};
        const blit_frag = wgpu.FragmentState{ .module = module, .entry_point = wgpu.StringView.from("fs_blit"), .target_count = 1, .targets = &blit_target };
        const blit_pipeline = api.deviceCreateRenderPipeline(dev, &.{
            .layout = blur_pl,
            .vertex = .{ .module = module, .entry_point = wgpu.StringView.from("vs_fullscreen") },
            .primitive = .{ .topology = wgpu.topology_triangle_list },
            .fragment = &blit_frag,
        }) orelse return error.Pipeline;
        errdefer api.renderPipelineRelease(blit_pipeline);

        const sampler = api.deviceCreateSampler(dev, &.{}) orelse return error.Sampler;
        errdefer api.samplerRelease(sampler);
        const nearest = api.deviceCreateSampler(dev, &.{ .mag_filter = wgpu.filter_nearest, .min_filter = wgpu.filter_nearest }) orelse return error.Sampler;
        errdefer api.samplerRelease(nearest);
        const uniforms = api.deviceCreateBuffer(dev, &.{ .usage = wgpu.buffer_usage_uniform | wgpu.buffer_usage_copy_dst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer api.bufferRelease(uniforms);
        const blur_uniforms = api.deviceCreateBuffer(dev, &.{ .usage = wgpu.buffer_usage_uniform | wgpu.buffer_usage_copy_dst, .size = 256 * 64 }) orelse return error.Buffer;
        errdefer api.bufferRelease(blur_uniforms);

        r.* = .{
            .gpa = gpa,
            .api = api,
            .ctx = ctx,
            .fonts = fonts,
            .format = format,
            .pipeline = pipeline,
            .blur_pipeline = blur_pipeline,
            .blit_pipeline = blit_pipeline,
            .bgl0 = bgl0,
            .bgl1 = bgl1,
            .blur_bgl = blur_bgl,
            .sampler = sampler,
            .nearest = nearest,
            .uniforms = uniforms,
            .blur_uniforms = blur_uniforms,
            .atlas = undefined,
            .color_atlas = undefined,
            .lut = undefined,
            .lut_view = undefined,
            .dummy = undefined,
        };
        r.atlas = try r.makeAtlas(2048, wgpu.TextureFormat.r8_unorm, 1);
        errdefer r.atlas.release(api);
        r.color_atlas = try r.makeAtlas(1024, wgpu.TextureFormat.rgba8_unorm, 4);
        errdefer r.color_atlas.release(api);
        r.lut = api.deviceCreateTexture(dev, &.{ .usage = wgpu.texture_usage_texture_binding | wgpu.texture_usage_copy_dst, .size = .{ .width = 256, .height = 512 }, .format = wgpu.TextureFormat.rgba8_unorm }) orelse return error.Texture;
        errdefer api.textureRelease(r.lut);
        r.lut_view = api.textureCreateView(r.lut, null) orelse return error.Texture;
        errdefer api.textureViewRelease(r.lut_view);
        const white = [4]u8{ 255, 255, 255, 255 };
        r.dummy = try r.createImageTex(1, 1, &white);
        return r;
    }

    fn makeAtlas(r: *Renderer, size: u32, format: u32, bpp: u32) !Atlas {
        const tex = r.api.deviceCreateTexture(r.ctx.device, &.{ .usage = wgpu.texture_usage_texture_binding | wgpu.texture_usage_copy_dst, .size = .{ .width = size, .height = size }, .format = format }) orelse return error.Texture;
        errdefer r.api.textureRelease(tex);
        const view = r.api.textureCreateView(tex, null) orelse return error.Texture;
        return .{ .tex = tex, .view = view, .size = size, .format_bpp = bpp };
    }

    pub fn deinit(r: *Renderer) void {
        const api = r.api;
        for (r.targets.items) |t| releaseTarget(api, t);
        r.targets.deinit(r.gpa);
        r.free_layers.deinit(r.gpa);
        var tit = r.textures.valueIterator();
        while (tit.next()) |t| releaseImage(api, t.tex);
        r.textures.deinit(r.gpa);
        releaseImage(api, r.dummy);
        r.glyphs.deinit(r.gpa);
        r.prims.deinit(r.gpa);
        r.ops.deinit(r.gpa);
        r.blur_params.deinit(r.gpa);
        r.lut_data.deinit(r.gpa);
        if (r.bind0) |b| api.bindGroupRelease(b);
        if (r.prims_buf) |b| api.bufferRelease(b);
        api.bufferRelease(r.uniforms);
        api.bufferRelease(r.blur_uniforms);
        r.atlas.release(api);
        r.color_atlas.release(api);
        api.textureViewRelease(r.lut_view);
        api.textureRelease(r.lut);
        api.samplerRelease(r.sampler);
        api.samplerRelease(r.nearest);
        api.renderPipelineRelease(r.pipeline);
        api.renderPipelineRelease(r.blur_pipeline);
        api.renderPipelineRelease(r.blit_pipeline);
        api.bindGroupLayoutRelease(r.bgl0);
        api.bindGroupLayoutRelease(r.bgl1);
        api.bindGroupLayoutRelease(r.blur_bgl);
        r.gpa.destroy(r);
    }

    fn releaseImage(api: *const wgpu.Api, img: ImageTex) void {
        api.bindGroupRelease(img.bind);
        api.textureViewRelease(img.view);
        api.textureRelease(img.tex);
    }

    fn releaseTarget(api: *const wgpu.Api, t: Target) void {
        api.bindGroupRelease(t.bind);
        api.textureViewRelease(t.view);
        api.textureDestroy(t.tex);
        api.textureRelease(t.tex);
    }

    fn createImageTex(r: *Renderer, w: u32, h: u32, rgba_premul: []const u8) !ImageTex {
        const api = r.api;
        const tex = api.deviceCreateTexture(r.ctx.device, &.{ .usage = wgpu.texture_usage_texture_binding | wgpu.texture_usage_copy_dst, .size = .{ .width = w, .height = h }, .format = wgpu.TextureFormat.rgba8_unorm }) orelse return error.Texture;
        errdefer api.textureRelease(tex);
        const view = api.textureCreateView(tex, null) orelse return error.Texture;
        errdefer api.textureViewRelease(view);
        api.queueWriteTexture(r.ctx.queue, &.{ .texture = tex }, rgba_premul.ptr, rgba_premul.len, &.{ .bytes_per_row = w * 4, .rows_per_image = h }, &.{ .width = w, .height = h });
        const entries = [_]wgpu.BindGroupEntry{.{ .binding = 0, .texture_view = view }};
        const bind = api.deviceCreateBindGroup(r.ctx.device, &.{ .layout = r.bgl1, .entry_count = 1, .entries = &entries }) orelse return error.BindGroup;
        return .{ .tex = tex, .view = view, .bind = bind, .w = w, .h = h };
    }

    /// GPU texture for a store image, uploading on first use or change.
    fn textureFor(r: *Renderer, id: u32) ?ImageTex {
        const store = r.store orelse return null;
        const img = store.get(id) orelse return null;
        if (r.textures.getPtr(id)) |t| {
            if (t.version == img.version) return t.tex;
            const replacement = r.createImageTex(img.w, img.h, img.px) catch return null;
            releaseImage(r.api, t.tex);
            t.* = .{ .tex = replacement, .version = img.version };
            return replacement;
        }
        r.textures.ensureUnusedCapacity(r.gpa, 1) catch return null;
        const tex = r.createImageTex(img.w, img.h, img.px) catch return null;
        r.textures.putAssumeCapacity(id, .{ .tex = tex, .version = img.version });
        return tex;
    }

    fn ensureTargets(r: *Renderer, w: u32, h: u32) !void {
        if (r.width == w and r.height == h and r.targets.items.len > 0) return;
        for (r.targets.items) |t| releaseTarget(r.api, t);
        r.targets.clearRetainingCapacity();
        r.free_layers.clearRetainingCapacity();
        r.width = w;
        r.height = h;
        _ = try r.newTarget();
    }

    fn newTarget(r: *Renderer) !u32 {
        try r.targets.ensureUnusedCapacity(r.gpa, 1);
        const api = r.api;
        const tex = api.deviceCreateTexture(r.ctx.device, &.{
            .usage = wgpu.texture_usage_render_attachment | wgpu.texture_usage_texture_binding | wgpu.texture_usage_copy_src | wgpu.texture_usage_copy_dst,
            .size = .{ .width = r.width, .height = r.height },
            .format = wgpu.TextureFormat.bgra8_unorm,
        }) orelse return error.Texture;
        errdefer api.textureRelease(tex);
        const view = api.textureCreateView(tex, null) orelse return error.Texture;
        errdefer api.textureViewRelease(view);
        const entries = [_]wgpu.BindGroupEntry{.{ .binding = 0, .texture_view = view }};
        const bind = api.deviceCreateBindGroup(r.ctx.device, &.{ .layout = r.bgl1, .entry_count = 1, .entries = &entries }) orelse return error.BindGroup;
        r.targets.appendAssumeCapacity(.{ .tex = tex, .view = view, .bind = bind, .w = r.width, .h = r.height });
        return @intCast(r.targets.items.len - 1);
    }

    fn acquireLayer(r: *Renderer) !u32 {
        if (r.free_layers.pop()) |i| return i;
        return r.newTarget();
    }

    // ------------------------------------------------------------------
    // Glyphs
    // ------------------------------------------------------------------

    fn glyph(r: *Renderer, fid: font.FontId, id: u32, scale: f32, subpx: f32) error{AtlasFull}!?AtlasGlyph {
        const key = font.RasterKey.init(fid, id, scale, subpx);
        if (r.glyphs.get(key)) |g| return if (g.empty) null else g;
        // Also cap empty glyph records, which consume no atlas pixels.
        if (r.glyphs.count() >= 32768) return error.AtlasFull;
        const bm = r.fonts.rasterize(fid, id, scale, key.offset()) orelse {
            r.glyphs.put(r.gpa, key, .{ .x = 0, .y = 0, .w = 0, .h = 0, .left = 0, .top = 0, .color = false, .empty = true }) catch {};
            return null;
        };
        const color = bm.channels == 4;
        const atlas = if (color) &r.color_atlas else &r.atlas;
        const pos = atlas.alloc(bm.width, bm.height) orelse return error.AtlasFull;
        if (color) {
            // BGRA premultiplied -> RGBA premultiplied
            const n = @as(usize, bm.width) * bm.height;
            const buf = r.gpa.alloc(u8, n * 4) catch return null;
            defer r.gpa.free(buf);
            for (0..n) |i| {
                buf[i * 4 + 0] = bm.pixels[i * 4 + 2];
                buf[i * 4 + 1] = bm.pixels[i * 4 + 1];
                buf[i * 4 + 2] = bm.pixels[i * 4 + 0];
                buf[i * 4 + 3] = bm.pixels[i * 4 + 3];
            }
            if (web or r.atlas_upload != null) r.sendAtlas(1, pos[0], pos[1], bm.width, bm.height, buf.ptr) else r.api.queueWriteTexture(r.ctx.queue, &.{ .texture = atlas.tex, .origin = .{ .x = pos[0], .y = pos[1] } }, buf.ptr, buf.len, &.{ .bytes_per_row = bm.width * 4, .rows_per_image = bm.height }, &.{ .width = bm.width, .height = bm.height });
        } else {
            if (web or r.atlas_upload != null) r.sendAtlas(0, pos[0], pos[1], bm.width, bm.height, bm.pixels.ptr) else r.api.queueWriteTexture(r.ctx.queue, &.{ .texture = atlas.tex, .origin = .{ .x = pos[0], .y = pos[1] } }, bm.pixels.ptr, @as(usize, bm.width) * bm.height, &.{ .bytes_per_row = bm.width, .rows_per_image = bm.height }, &.{ .width = bm.width, .height = bm.height });
        }
        const g = AtlasGlyph{ .x = @intCast(pos[0]), .y = @intCast(pos[1]), .w = @intCast(bm.width), .h = @intCast(bm.height), .left = bm.left, .top = bm.top, .color = color, .empty = false };
        r.glyphs.put(r.gpa, key, g) catch {};
        return g;
    }

    fn resetGlyphs(r: *Renderer) void {
        r.glyphs.clearRetainingCapacity();
        r.atlas.reset();
        r.color_atlas.reset();
    }

    // ------------------------------------------------------------------
    // Frame building
    // ------------------------------------------------------------------

    // Each entry is the state of the entire stack at this depth. A long
    // glyph run can reuse it without walking the same clips per quad.
    const ClipEntry = struct {
        bounds: Rect = .{ .x = -1e9, .y = -1e9, .w = 2e9, .h = 2e9 },
        rounded: ?struct { rect: Rect, radii: Corners, xf: Transform } = null,
    };

    const Builder = struct {
        r: *Renderer,
        transform: Transform = Transform.identity,
        transforms: std.ArrayList(Transform) = .empty,
        clips: std.ArrayList(ClipEntry) = .empty,
        layer_stack: std.ArrayList(struct { target: u32, opacity: f32, filters: []const style_mod.Filter, bounds: Rect, saved_clips: usize }) = .empty,
        target: u32 = 0,
        pending_first: u32 = 0,
        pending_bind: ?wgpu.BindGroup = null,
        first_draw_of_target: bool = true,
        clear_next: bool = true,

        fn deinit(b: *Builder) void {
            const gpa = b.r.gpa;
            b.transforms.deinit(gpa);
            b.clips.deinit(gpa);
            b.layer_stack.deinit(gpa);
        }

        fn xf(b: *Builder) Transform {
            return b.transform;
        }

        /// flush pending prims as a draw op
        fn flush(b: *Builder) !void {
            const r = b.r;
            const n: u32 = @intCast(r.prims.items.len);
            if (n > b.pending_first or b.clear_next) {
                try r.ops.append(r.gpa, .{ .draw = .{ .target = b.target, .first = b.pending_first, .count = n - b.pending_first, .bind = b.pending_bind, .clear = b.clear_next } });
                b.clear_next = false;
            }
            b.pending_first = n;
        }

        fn setBind(b: *Builder, bind: ?wgpu.BindGroup) !void {
            if (bind == b.pending_bind) return;
            if (b.r.prims.items.len > b.pending_first) try b.flush();
            b.pending_bind = bind;
        }

        // A fill of the same opaque color cannot change pixels strictly
        // inside the previous solid quad. Never reason across layer changes.
        fn alreadyFilled(b: *Builder, rect: Rect, color: Color) bool {
            const r = b.r;
            if (color.a != 255 or r.layer_commands.items.len != 0 or !b.xf().isIdentity()) return false;
            const p = &r.prims.items[r.prims.items.len - 1];
            if (p.xf1[2] != kindBits(.rect) or !std.meta.eql(p.color, premulF(color))) return false;
            // The initial background always spans the entire target.
            if (r.prims.items.len == 1) return r.scale >= 1;
            if (!std.meta.eql(p.radii, [4]f32{ 0, 0, 0, 0 }) or !std.meta.eql(p.xf0, [4]f32{ 1, 0, 0, 1 }) or
                p.xf1[0] != 0 or p.xf1[1] != 0 or p.xf1[3] != 0) return false;
            const outer = rect.outset(2 / r.scale);
            return outer.x >= p.rect[0] and outer.y >= p.rect[1] and outer.right() <= p.rect[0] + p.rect[2] and outer.bottom() <= p.rect[1] + p.rect[3] and
                outer.x * r.scale >= p.clip[0] and outer.y * r.scale >= p.clip[1] and outer.right() * r.scale <= p.clip[2] and outer.bottom() * r.scale <= p.clip[3];
        }

        fn emit(b: *Builder, p0: Prim) !void {
            var p = p0;
            const t = b.xf();
            p.xf0 = .{ t.a, t.b, t.c, t.d };
            p.xf1[0] = t.e;
            p.xf1[1] = t.f;
            const clip = b.clips.getLastOrNull() orelse ClipEntry{};
            const dev = clip.bounds;
            if (dev.isEmpty()) return;
            const s = b.r.scale;
            p.clip = .{ dev.x * s, dev.y * s, dev.right() * s, dev.bottom() * s };
            // Apply the innermost rounded clip only in its own space.
            if (clip.rounded) |c| {
                if (std.meta.eql(c.xf, t)) {
                    p.clip_rect = rectArr(c.rect);
                    p.clip_radii = radiiArr(c.radii);
                    p.xf1[3] = 1;
                }
            }
            try b.r.prims.append(b.r.gpa, p);
        }
    };

    fn premulF(c: Color) [4]f32 {
        const a = @as(f32, @floatFromInt(c.a)) / 255;
        return .{ @as(f32, @floatFromInt(c.r)) / 255 * a, @as(f32, @floatFromInt(c.g)) / 255 * a, @as(f32, @floatFromInt(c.b)) / 255 * a, a };
    }

    fn rectArr(r: Rect) [4]f32 {
        return .{ r.x, r.y, r.w, r.h };
    }
    fn radiiArr(c: Corners) [4]f32 {
        return .{ c.tl, c.tr, c.br, c.bl };
    }

    fn kindBits(k: Kind) f32 {
        return @floatFromInt(@backingInt(k));
    }

    fn lutRow(r: *Renderer, g: style_mod.Gradient, rect: Rect) !u32 {
        if (r.lut_rows >= 512) return 511;
        var lut: [256][4]f32 = undefined;
        sdf.gradientLut(g, rect, &lut);
        const row = r.lut_rows;
        r.lut_rows += 1;
        try r.lut_data.ensureTotalCapacity(r.gpa, (row + 1) * 256 * 4);
        for (lut) |c| {
            for (0..4) |k| r.lut_data.appendAssumeCapacity(@intFromFloat(std.math.clamp(c[k] * 255 + 0.5, 0, 255)));
        }
        return row;
    }

    fn buildFrame(r: *Renderer, dl: *const paint.DisplayList, comptime external: bool) !void {
        r.gradient_source = null;
        // Earlier quads still reference the current atlas. If it fills,
        // discard the entire pending frame before reusing any coordinates.
        // Start from an empty atlas at most once, then use CPU for the frame.
        var retry = r.glyphs.count() != 0;
        while (true) {
            if (!external) {
                r.free_layers.clearRetainingCapacity();
                var ti: u32 = 1;
                while (ti < r.targets.items.len) : (ti += 1) try r.free_layers.append(r.gpa, ti);
                std.mem.reverse(u32, r.free_layers.items);
            }
            r.buildFrameOnce(dl, external) catch |err| switch (err) {
                error.AtlasFull => {
                    r.resetGlyphs();
                    if (!retry) return error.RequiresCPU;
                    retry = false;
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    // An empty group or one solid or textured quad needs no canvas-sized intermediate.
    // Preserve groups with child overlap, other effects or nested commands.
    fn foldOpacity(r: *Renderer, opacity: f32, allow_rect: bool) bool {
        const push = r.layer_commands.getLast();
        if (push[1] != 1) return false;
        const first = push[0];
        if (first != r.prims.items.len) {
            if (first + 1 != r.prims.items.len) return false;
            const prim = &r.prims.items[first];
            // Older hosts use the attenuated premultiplied color or image
            // alpha directly. The current shader also has the original value
            // to reproduce the layer's UNORM conversion before opacity.
            if (prim.xf1[2] == kindBits(.image)) {
                prim.params[2] = prim.params[0];
                prim.params[0] *= opacity;
            } else if (allow_rect and prim.xf1[2] == kindBits(.rect) and opacity > 0 and opacity <= 1) {
                prim.c1 = prim.color;
                for (&prim.color) |*channel| channel.* *= opacity;
            } else return false;
            prim.params[3] = opacity;
        }
        _ = r.layer_commands.pop();
        return true;
    }

    fn buildFrameOnce(r: *Renderer, dl: *const paint.DisplayList, comptime external: bool) !void {
        r.image_draws.clearRetainingCapacity();
        if (external) @memset(r.gradient_indices[0..dl.animation_slots.items.len], std.math.maxInt(u32));
        r.layer_commands.clearRetainingCapacity();
        var layer_stack: [8]struct { opacity: f32, filters: []const style_mod.Filter } = undefined;
        var depth: usize = 0;
        r.prims.clearRetainingCapacity();
        r.ops.clearRetainingCapacity();
        r.blur_params.clearRetainingCapacity();
        r.lut_rows = 0;
        r.lut_data.clearRetainingCapacity();
        var b = Builder{ .r = r };
        defer b.deinit();
        // background
        try b.emit(.{ .bounds = .{ 0, 0, @as(f32, @floatFromInt(r.width)) / r.scale, @as(f32, @floatFromInt(r.height)) / r.scale }, .rect = .{ -1, -1, 1e6, 1e6 }, .color = premulF(dl.background), .xf1 = .{ 0, 0, kindBits(.rect), 0 } });
        const aa = 1.0 / r.scale;
        for (dl.cmds.items, 0..) |cmd, index| switch (cmd) {
            .rect => |c| {
                if (c.color.a == 0) continue;
                if (r.full_canvas and b.alreadyFilled(c.rect, c.color)) continue;
                try b.setBind(null);
                try b.emit(.{ .bounds = rectArr(c.rect.outset(aa)), .rect = rectArr(c.rect), .radii = radiiArr(c.radii), .color = premulF(c.color), .xf1 = .{ 0, 0, kindBits(.rect), 0 } });
            },
            .border => |c| {
                try b.setBind(null);
                const s = c.sides;
                const style_code = struct {
                    fn f(st: @import("../css/properties.zig").BorderStyle) f32 {
                        return switch (st) {
                            .dashed => 1,
                            .dotted => 2,
                            else => 0,
                        };
                    }
                }.f;
                try b.emit(.{
                    .bounds = rectArr(c.rect.outset(aa)),
                    .rect = rectArr(c.rect),
                    .radii = radiiArr(c.radii),
                    .color = premulF(s[0].color),
                    .c1 = premulF(s[1].color),
                    .c2 = premulF(s[2].color),
                    .c3 = premulF(s[3].color),
                    .params = .{ s[0].width, s[1].width, s[2].width, s[3].width },
                    .uv = .{ style_code(s[0].style), style_code(s[1].style), style_code(s[2].style), style_code(s[3].style) },
                    .xf1 = .{ 0, 0, kindBits(.border), 0 },
                });
            },
            .shadow => |c| {
                try b.setBind(null);
                const sigma = c.blur / 2;
                const sp = if (c.inset) -c.spread else c.spread;
                const shape = Rect{ .x = c.box.x + c.offset_x - sp, .y = c.box.y + c.offset_y - sp, .w = c.box.w + 2 * sp, .h = c.box.h + 2 * sp };
                const shape_r = if (c.inset) c.radii.shrink(c.spread) else growRadii(c.radii, c.spread);
                const extent = if (c.inset) c.box else shape.outset(sigma * 3 + 1);
                try b.emit(.{
                    .bounds = rectArr(extent.outset(aa)),
                    .rect = rectArr(shape),
                    .radii = radiiArr(shape_r),
                    .color = premulF(c.color),
                    .c1 = rectArr(c.box),
                    .c2 = radiiArr(c.radii),
                    .params = .{ sigma, if (c.inset) 1 else 0, 0, 0 },
                    .xf1 = .{ 0, 0, kindBits(.shadow), 0 },
                });
            },
            .gradient => |c| {
                try b.setBind(null);
                const first = r.prims.items.len;
                const row = try r.lutRow(c.gradient, c.rect);
                const gg = sdf.gradientGeom(c.gradient, c.rect);
                var range = [2]f32{ 0, 1 };
                if (c.gradient.repeating) {
                    var pos: [64]f32 = undefined;
                    const n = sdf.resolveStops(c.gradient, c.rect, &pos);
                    if (n > 0) range = .{ pos[0], pos[n - 1] };
                }
                const kind: f32 = switch (c.gradient.kind) {
                    .linear => 0,
                    .radial => 1,
                    .conic => 2,
                };
                try b.emit(.{
                    .bounds = rectArr(c.clip.outset(aa)),
                    .rect = rectArr(c.clip),
                    .radii = radiiArr(c.radii),
                    .c1 = .{ gg.cx, gg.cy, gg.dx, gg.dy },
                    .c2 = .{ gg.len, gg.rx, gg.ry, kind },
                    .c3 = .{ (@as(f32, @floatFromInt(row)) + 0.5) / 512.0, range[0], range[1], if (c.gradient.repeating) 1 else 0 },
                    .params = .{ c.gradient.angle, 0, 0, 0 },
                    .xf1 = .{ 0, 0, kindBits(.gradient), 0 },
                });
                if (external and c.gradient.kind == .linear and r.prims.items.len > first) {
                    for (dl.animation_slots.items, 0..) |slot, i| {
                        if (slot.index == index and slot.prop == .background_position) r.gradient_indices[i] = @intCast(first);
                    }
                }
            },
            .glyphs => |c| {
                try b.setBind(null);
                const t = b.xf();
                const sc = @sqrt(@abs(t.a * t.d - t.b * t.c)) * r.scale;
                const axis = t.b == 0 and t.c == 0;
                const ox: f32 = if (c.shadow) |sh| sh.x else 0;
                const oy: f32 = if (c.shadow) |sh| sh.y else 0;
                const col = premulF(if (c.shadow) |sh| sh.color else c.color);
                // Atlas quads are already in device space. Shear only the
                // ink, about the run baseline, reusing the regular atlas.
                const ink_transform: Transform = if (c.italic and c.glyphs.len != 0) blk: {
                    const origin = c.glyphs[0];
                    const base = t.apply(.{ .x = origin.x + ox, .y = origin.y + oy }).y;
                    break :blk .{ .c = -0.2, .e = base * 0.2 };
                } else Transform.identity;
                for (c.glyphs) |gi| {
                    // device-space pen position
                    const dp = t.apply(.{ .x = gi.x + ox, .y = gi.y + oy });
                    const dx = dp.x * r.scale;
                    const dy = dp.y * r.scale;
                    const fx = @floor(dx);
                    const sub = if (axis) dx - fx else 0;
                    const ink_x = if (c.italic) dx + ink_transform.c * dy + ink_transform.e * r.scale else dx;
                    if (platform_glyph.outside(gi.id, ink_x, dy, .{ .w = @floatFromInt(r.width), .h = @floatFromInt(r.height) }, c.italic)) continue;
                    const g = try r.glyph(gi.font, gi.id, sc, sub) orelse continue;
                    const gx = fx + @as(f32, @floatFromInt(g.left));
                    const gy = @round(dy) - @as(f32, @floatFromInt(g.top));
                    const atlas_size: f32 = @floatFromInt(if (g.color) r.color_atlas.size else r.atlas.size);
                    var p = Prim{
                        .bounds = .{ gx / r.scale, gy / r.scale, @as(f32, @floatFromInt(g.w)) / r.scale, @as(f32, @floatFromInt(g.h)) / r.scale },
                        .color = if (g.color) .{ 1, 1, 1, @as(f32, @floatFromInt(c.color.a)) / 255 } else col,
                        .uv = .{ @as(f32, @floatFromInt(g.x)) / atlas_size, @as(f32, @floatFromInt(g.y)) / atlas_size, @as(f32, @floatFromInt(g.w)) / atlas_size, @as(f32, @floatFromInt(g.h)) / atlas_size },
                        .xf1 = .{ 0, 0, kindBits(if (g.color) .color_glyph else .glyph), 0 },
                    };
                    const saved = b.transform;
                    b.transform = ink_transform;
                    p.rect = p.bounds;
                    try b.emit(p);
                    b.transform = saved;
                }
            },
            .image => |c| {
                const img = if (external) (r.store orelse return error.RequiresCPU).get(c.image) orelse return error.RequiresCPU else r.textureFor(c.image) orelse continue;
                if (external) {
                    if (img.w > r.image_limit or img.h > r.image_limit) return error.RequiresCPU;
                } else try b.setBind(img.bind);
                const first = r.prims.items.len;
                const iw: f32 = @floatFromInt(img.w);
                const ih: f32 = @floatFromInt(img.h);
                try b.emit(.{
                    .bounds = rectArr(c.rect),
                    .rect = rectArr(c.rect),
                    .radii = radiiArr(c.radii),
                    .uv = .{ c.src.x / iw, c.src.y / ih, c.src.w / iw, c.src.h / ih },
                    .params = .{ c.opacity, if (c.pixelated) 1 else 0, 0, 0 },
                    .xf1 = .{ 0, 0, kindBits(.image), 0 },
                });
                if (external and r.prims.items.len > first) try r.image_draws.append(r.gpa, .{ @intCast(first), c.image, img.version, img.w, img.h, @intFromPtr(img.px.ptr) });
            },
            .surface => {},
            .push_clip => |c| {
                const t = b.xf();
                var clip = b.clips.getLastOrNull() orelse ClipEntry{};
                clip.bounds = clip.bounds.intersect(t.boundsOf(c.rect));
                if (!c.radii.isZero()) clip.rounded = .{ .rect = c.rect, .radii = c.radii, .xf = t };
                try b.clips.append(r.gpa, clip);
            },
            .pop_clip => _ = b.clips.pop(),
            .push_transform => |t| {
                try b.transforms.append(r.gpa, b.transform);
                b.transform = t.then(b.transform);
            },
            .pop_transform => b.transform = b.transforms.pop() orelse Transform.identity,
            .push_layer => |l| {
                if (external) {
                    if (l.backdrop.len != 0) {
                        const info = r.simple_backdrop orelse return error.RequiresCPU;
                        const box = info.bounds;
                        try r.layer_commands.appendSlice(r.gpa, &.{
                            .{ @intCast(r.prims.items.len), 2 },
                            .{ box[0], box[1] },
                            .{ box[2], box[3] },
                        });
                        const kernel = backdrop_mod.Kernel.init(info.sigma);
                        try kernel.emit(r.gpa, &r.layer_commands);
                        continue;
                    }
                    if (depth >= @min(layer_stack.len, r.layer_limit)) return error.RequiresCPU;
                    layer_stack[depth] = .{ .opacity = l.opacity, .filters = l.filters };
                    depth += 1;
                    try r.layer_commands.append(r.gpa, .{ @intCast(r.prims.items.len), 1 });
                    continue;
                }
                if (l.backdrop.len > 0) try r.backdrop(&b, l.bounds, l.radii, l.backdrop);
                try b.flush();
                const layer = try r.acquireLayer();
                try b.layer_stack.append(r.gpa, .{ .target = b.target, .opacity = l.opacity, .filters = l.filters, .bounds = b.xf().boundsOf(l.bounds), .saved_clips = b.clips.items.len });
                b.target = layer;
                b.clear_next = true;
                b.pending_bind = null;
            },
            .pop_layer => {
                if (external) {
                    if (r.simple_backdrop) |info| if (index + 1 == info.end) continue;
                    if (depth == 0) return error.RequiresCPU;
                    depth -= 1;
                    const layer = layer_stack[depth];
                    var opacity = layer.opacity;
                    var matrix: ?[12]f32 = null;
                    var opacity_only = true;
                    for (layer.filters) |f| switch (f) {
                        .blur => return error.RequiresCPU,
                        .opacity => |o| opacity *= o,
                        .drop_shadow => opacity_only = false, // Preserve the group.
                        else => {
                            opacity_only = false;
                            matrix = composeMatrix(matrix, f);
                        },
                    };
                    // A backdrop has a variable-length payload, not a tail push/pop.
                    // CSS opacity() filters multiply the same final group alpha.
                    if (depth == 0 and r.simple_backdrop == null and opacity_only and r.foldOpacity(opacity, layer.filters.len == 0)) continue;
                    try r.layer_commands.append(r.gpa, .{ @intCast(r.prims.items.len), 0 });
                    // The children already carry the transform and rounded clips.
                    // Composite in device space once, including overflowing children.
                    const m = matrix orelse identityMatrix();
                    const viewport = r.prims.items[0].bounds;
                    try r.prims.append(r.gpa, .{
                        .bounds = viewport,
                        .rect = viewport,
                        .color = .{ m[0], m[1], m[2], m[3] },
                        .c1 = .{ m[4], m[5], m[6], m[7] },
                        .c2 = .{ m[8], m[9], m[10], m[11] },
                        .params = .{ opacity, if (matrix != null) 1 else 0, 0, 0 },
                        .xf1 = .{ 0, 0, kindBits(.layer), 0 },
                    });
                    continue;
                }
                try b.flush();
                const top = b.layer_stack.pop() orelse continue;
                const layer = b.target;
                b.target = top.target;
                b.pending_bind = null;
                var src = layer;
                var opacity = top.opacity;
                var matrix: ?[12]f32 = null;
                for (top.filters) |f| switch (f) {
                    .blur => |radius| {
                        const tmp = try r.acquireLayer();
                        const sigma = radius * r.scale;
                        try r.ops.append(r.gpa, .{ .blur = .{ .src = src, .dst = tmp, .sigma = sigma, .horizontal = true, .clear = true } });
                        try r.ops.append(r.gpa, .{ .blur = .{ .src = tmp, .dst = src, .sigma = sigma, .horizontal = false, .clear = true } });
                        try r.free_layers.append(r.gpa, tmp);
                    },
                    .opacity => |o| opacity *= o,
                    .drop_shadow => {},
                    else => matrix = composeMatrix(matrix, f),
                };
                _ = &src;
                // composite the layer onto its parent
                try b.setBind(r.targets.items[layer].bind);
                const full = Rect{ .w = @as(f32, @floatFromInt(r.width)) / r.scale, .h = @as(f32, @floatFromInt(r.height)) / r.scale };
                const m = matrix orelse identityMatrix();
                const saved = b.transform;
                b.transform = Transform.identity;
                // layers are composited in device space, unclipped by the clips pushed inside
                const saved_clip_len = b.clips.items.len;
                b.clips.shrinkRetainingCapacity(@min(saved_clip_len, top.saved_clips));
                try b.emit(.{
                    .bounds = rectArr(if (top.filters.len > 0) full else top.bounds.outset(2).intersect(full)),
                    .rect = rectArr(full),
                    .color = .{ m[0], m[1], m[2], m[3] },
                    .c1 = .{ m[4], m[5], m[6], m[7] },
                    .c2 = .{ m[8], m[9], m[10], m[11] },
                    .params = .{ opacity, if (matrix != null) 1 else 0, 0, 0 },
                    .uv = .{ 0, 0, 1, 1 },
                    .xf1 = .{ 0, 0, kindBits(.layer), 0 },
                });
                b.transform = saved;
                try b.setBind(null);
                try r.free_layers.append(r.gpa, layer);
            },
        };
        if (external and depth != 0) return error.RequiresCPU;
        try b.flush();
    }

    fn backdrop(r: *Renderer, b: *Builder, bounds: Rect, radii: Corners, filters: []const style_mod.Filter) !void {
        try b.flush();
        const copy = try r.acquireLayer();
        try r.ops.append(r.gpa, .{ .copy = .{ .src = b.target, .dst = copy } });
        var matrix: ?[12]f32 = null;
        for (filters) |f| switch (f) {
            .blur => |radius| {
                const tmp = try r.acquireLayer();
                const sigma = radius * r.scale;
                try r.ops.append(r.gpa, .{ .blur = .{ .src = copy, .dst = tmp, .sigma = sigma, .horizontal = true, .clear = true } });
                try r.ops.append(r.gpa, .{ .blur = .{ .src = tmp, .dst = copy, .sigma = sigma, .horizontal = false, .clear = true } });
                try r.free_layers.append(r.gpa, tmp);
            },
            .opacity, .drop_shadow => {},
            else => matrix = composeMatrix(matrix, f),
        };
        b.pending_first = @intCast(r.prims.items.len);
        try b.setBind(r.targets.items[copy].bind);
        const full = Rect{ .w = @as(f32, @floatFromInt(r.width)) / r.scale, .h = @as(f32, @floatFromInt(r.height)) / r.scale };
        const m = matrix orelse identityMatrix();
        // draw the filtered backdrop clipped to the element's rounded box: the
        // layer kind samples in device space; the rounded box is the shape
        try b.emit(.{
            .bounds = rectArr(bounds.outset(1 / r.scale)),
            .rect = rectArr(full),
            .radii = .{ 0, 0, 0, 0 },
            .color = .{ m[0], m[1], m[2], m[3] },
            .c1 = .{ m[4], m[5], m[6], m[7] },
            .c2 = .{ m[8], m[9], m[10], m[11] },
            .c3 = rectArr(bounds),
            .params = .{ 1, if (matrix != null) 1 else 0, 1, 0 },
            .clip_radii = radiiArr(radii),
            .uv = .{ 0, 0, 1, 1 },
            .xf1 = .{ 0, 0, kindBits(.layer), 0 },
        });
        try b.setBind(null);
        try r.free_layers.append(r.gpa, copy);
    }

    // ------------------------------------------------------------------
    // Submission
    // ------------------------------------------------------------------

    // Standalone Dawn hosts present from this persistent BGRA texture.
    // The browser and component presenters handle RequiresCPU themselves.
    fn rasterFrame(r: *Renderer, dl: *const paint.DisplayList, w: u32, h: u32, scale: f32) !void {
        const cpu = @import("cpu.zig");
        var renderer = cpu.Renderer.init(r.gpa, r.fonts);
        defer renderer.deinit();
        renderer.store = r.store;
        var image = try cpu.Image.initUninitialized(r.gpa, w, h);
        defer image.deinit(r.gpa);
        try renderer.render(dl, &image, scale);
        var i: usize = 0;
        while (i < image.px.len) : (i += 4) std.mem.swap(u8, &image.px[i], &image.px[i + 2]);
        r.api.queueWriteTexture(r.ctx.queue, &.{ .texture = r.targets.items[0].tex }, image.px.ptr, image.px.len, &.{ .bytes_per_row = w * 4, .rows_per_image = h }, &.{ .width = w, .height = h });
    }

    fn ensurePrimBindings(r: *Renderer, need: usize) !void {
        const api = r.api;
        if (r.prims_buf == null or r.prims_cap < need) {
            // A failed growth must leave no stale buffer or bind group for
            // the next frame or renderer teardown to reuse.
            if (r.bind0) |bg| api.bindGroupRelease(bg);
            r.bind0 = null;
            if (r.prims_buf) |pb| {
                api.bufferDestroy(pb);
                api.bufferRelease(pb);
            }
            r.prims_buf = null;
            r.prims_cap = 0;
            const cap = std.math.ceilPowerOfTwo(usize, need) catch need;
            r.prims_buf = api.deviceCreateBuffer(r.ctx.device, &.{ .usage = wgpu.buffer_usage_storage | wgpu.buffer_usage_copy_dst, .size = cap }) orelse return error.Buffer;
            r.prims_cap = cap;
        }
        if (r.bind0 == null) {
            const entries = [_]wgpu.BindGroupEntry{
                .{ .binding = 0, .buffer = r.uniforms, .size = @sizeOf(Uniforms) },
                .{ .binding = 1, .buffer = r.prims_buf.? },
                .{ .binding = 2, .texture_view = r.atlas.view },
                .{ .binding = 3, .texture_view = r.color_atlas.view },
                .{ .binding = 4, .texture_view = r.lut_view },
                .{ .binding = 5, .sampler = r.sampler },
            };
            r.bind0 = api.deviceCreateBindGroup(r.ctx.device, &.{ .layout = r.bgl0, .entry_count = entries.len, .entries = &entries }) orelse return error.BindGroup;
        }
    }

    /// Render a display list into the internal target. Call `present` (or
    /// `readPixels`) afterwards.
    pub fn render(r: *Renderer, dl: *const paint.DisplayList, w: u32, h: u32, scale: f32) !void {
        r.scale = scale;
        try r.ensureTargets(w, h);
        if (r.store) |store| {
            var it = r.textures.iterator();
            while (it.next()) |entry| {
                // A reused slot may now draw only a different mip level.
                if (store.get(entry.key_ptr.*)) |img| if (img.version == entry.value_ptr.version) continue;
                releaseImage(r.api, entry.value_ptr.tex);
                r.textures.removeByPtr(entry.key_ptr);
            }
        }
        r.buildFrame(dl, false) catch |err| switch (err) {
            error.RequiresCPU => return r.rasterFrame(dl, w, h, scale),
            else => return err,
        };
        const api = r.api;
        const q = r.ctx.queue;
        const u = Uniforms{ .viewport = .{ @floatFromInt(w), @floatFromInt(h), scale, 0 } };
        api.queueWriteBuffer(q, r.uniforms, 0, &u, @sizeOf(Uniforms));
        if (r.lut_rows > 0) api.queueWriteTexture(q, &.{ .texture = r.lut }, r.lut_data.items.ptr, r.lut_data.items.len, &.{ .bytes_per_row = 256 * 4, .rows_per_image = r.lut_rows }, &.{ .width = 256, .height = r.lut_rows });
        try r.ensurePrimBindings(@max(1, r.prims.items.len) * @sizeOf(Prim));
        if (r.prims.items.len > 0) api.queueWriteBuffer(q, r.prims_buf.?, 0, r.prims.items.ptr, r.prims.items.len * @sizeOf(Prim));

        // blur parameter slots (256-byte aligned dynamic offsets)
        var blur_slots: std.ArrayList(u8) = .empty;
        defer blur_slots.deinit(r.gpa);
        for (r.ops.items) |op| if (op == .blur) {
            var slot: [256]u8 = @splat(0);
            const params = [4]f32{ op.blur.sigma, if (op.blur.horizontal) 1 else 0, @floatFromInt(w), @floatFromInt(h) };
            @memcpy(slot[0..16], std.mem.asBytes(&params));
            try blur_slots.appendSlice(r.gpa, &slot);
        };
        if (blur_slots.items.len > 0) api.queueWriteBuffer(q, r.blur_uniforms, 0, blur_slots.items.ptr, @min(blur_slots.items.len, 256 * 64));

        const enc = api.deviceCreateCommandEncoder(r.ctx.device, null) orelse return error.Encoder;
        defer api.commandEncoderRelease(enc);
        var blur_index: u32 = 0;
        for (r.ops.items) |op| switch (op) {
            .draw => |d| {
                const t = r.targets.items[d.target];
                const att = [_]wgpu.RenderPassColorAttachment{.{ .view = t.view, .load_op = if (d.clear) wgpu.load_op_clear else wgpu.load_op_load, .clear_value = .{} }};
                const pass = api.commandEncoderBeginRenderPass(enc, &.{ .color_attachment_count = 1, .color_attachments = &att }) orelse return error.Pass;
                if (d.count > 0) {
                    api.renderPassSetPipeline(pass, r.pipeline);
                    api.renderPassSetBindGroup(pass, 0, r.bind0, 0, null);
                    api.renderPassSetBindGroup(pass, 1, d.bind orelse r.dummy.bind, 0, null);
                    api.renderPassDraw(pass, 4, d.count, 0, d.first);
                }
                api.renderPassEnd(pass);
                api.renderPassRelease(pass);
            },
            .blur => |bl| {
                if (blur_index >= 64) continue;
                const src = r.targets.items[bl.src];
                const dst = r.targets.items[bl.dst];
                const entries = [_]wgpu.BindGroupEntry{
                    .{ .binding = 0, .buffer = r.blur_uniforms, .size = 16 },
                    .{ .binding = 1, .texture_view = src.view },
                    .{ .binding = 2, .sampler = r.sampler },
                };
                const bg = api.deviceCreateBindGroup(r.ctx.device, &.{ .layout = r.blur_bgl, .entry_count = entries.len, .entries = &entries }) orelse return error.BindGroup;
                defer api.bindGroupRelease(bg);
                const att = [_]wgpu.RenderPassColorAttachment{.{ .view = dst.view, .load_op = wgpu.load_op_clear }};
                const pass = api.commandEncoderBeginRenderPass(enc, &.{ .color_attachment_count = 1, .color_attachments = &att }) orelse return error.Pass;
                api.renderPassSetPipeline(pass, r.blur_pipeline);
                const off = [_]u32{blur_index * 256};
                api.renderPassSetBindGroup(pass, 0, bg, 1, &off);
                api.renderPassDraw(pass, 3, 1, 0, 0);
                api.renderPassEnd(pass);
                api.renderPassRelease(pass);
                blur_index += 1;
            },
            .copy => |c| {
                const src = r.targets.items[c.src];
                const dst = r.targets.items[c.dst];
                api.commandEncoderCopyTextureToTexture(enc, &.{ .texture = src.tex }, &.{ .texture = dst.tex }, &.{ .width = w, .height = h });
            },
        };
        const cmd = api.commandEncoderFinish(enc, null) orelse return error.Encoder;
        defer api.commandBufferRelease(cmd);
        const cmds = [_]wgpu.CommandBuffer{cmd};
        api.queueSubmit(q, 1, &cmds);
        r.frame_count += 1;
    }

    /// Blit the rendered frame to a surface texture view.
    pub fn present(r: *Renderer, view: wgpu.TextureView) !void {
        if (r.targets.items.len == 0) return error.NoTarget;
        const api = r.api;
        const t = r.targets.items[0];
        const entries = [_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = r.blur_uniforms, .size = 16 },
            .{ .binding = 1, .texture_view = t.view },
            .{ .binding = 2, .sampler = r.nearest },
        };
        const bg = api.deviceCreateBindGroup(r.ctx.device, &.{ .layout = r.blur_bgl, .entry_count = entries.len, .entries = &entries }) orelse return error.BindGroup;
        defer api.bindGroupRelease(bg);
        const enc = api.deviceCreateCommandEncoder(r.ctx.device, null) orelse return error.Encoder;
        defer api.commandEncoderRelease(enc);
        const att = [_]wgpu.RenderPassColorAttachment{.{ .view = view, .load_op = wgpu.load_op_clear }};
        const pass = api.commandEncoderBeginRenderPass(enc, &.{ .color_attachment_count = 1, .color_attachments = &att }) orelse return error.Pass;
        api.renderPassSetPipeline(pass, r.blit_pipeline);
        const off = [_]u32{0};
        api.renderPassSetBindGroup(pass, 0, bg, 1, &off);
        api.renderPassDraw(pass, 3, 1, 0, 0);
        api.renderPassEnd(pass);
        api.renderPassRelease(pass);
        const cmd = api.commandEncoderFinish(enc, null) orelse return error.Encoder;
        defer api.commandBufferRelease(cmd);
        const cmds = [_]wgpu.CommandBuffer{cmd};
        api.queueSubmit(r.ctx.queue, 1, &cmds);
    }

    /// Read the main target back as premultiplied RGBA (tests, screenshots).
    pub fn readPixels(r: *Renderer, gpa: Allocator) ![]u8 {
        if (r.targets.items.len == 0) return error.NoTarget;
        const api = r.api;
        const w = r.width;
        const h = r.height;
        const row = std.mem.alignForward(u32, w * 4, 256);
        const size: u64 = @as(u64, row) * h;
        const buf = api.deviceCreateBuffer(r.ctx.device, &.{ .usage = wgpu.buffer_usage_map_read | wgpu.buffer_usage_copy_dst, .size = size }) orelse return error.Buffer;
        defer {
            api.bufferDestroy(buf);
            api.bufferRelease(buf);
        }
        const enc = api.deviceCreateCommandEncoder(r.ctx.device, null) orelse return error.Encoder;
        defer api.commandEncoderRelease(enc);
        api.commandEncoderCopyTextureToBuffer(enc, &.{ .texture = r.targets.items[0].tex }, &.{ .layout = .{ .bytes_per_row = row, .rows_per_image = h }, .buffer = buf }, &.{ .width = w, .height = h });
        const cmd = api.commandEncoderFinish(enc, null) orelse return error.Encoder;
        defer api.commandBufferRelease(cmd);
        const cmds = [_]wgpu.CommandBuffer{cmd};
        api.queueSubmit(r.ctx.queue, 1, &cmds);
        try r.ctx.mapRead(buf, @intCast(size));
        defer api.bufferUnmap(buf);
        const ptr = api.bufferGetConstMappedRange(buf, 0, @intCast(size)) orelse return error.Map;
        const src: [*]const u8 = @ptrCast(ptr);
        const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
        for (0..h) |y| {
            for (0..w) |x| {
                const s = src[y * row + x * 4 ..][0..4];
                const d = out[(y * w + x) * 4 ..][0..4];
                // BGRA -> RGBA
                d[0] = s[2];
                d[1] = s[1];
                d[2] = s[0];
                d[3] = s[3];
            }
        }
        return out;
    }
};

fn growRadii(r: Corners, d: f32) Corners {
    return .{ .tl = if (r.tl > 0) r.tl + d else 0, .tr = if (r.tr > 0) r.tr + d else 0, .br = if (r.br > 0) r.br + d else 0, .bl = if (r.bl > 0) r.bl + d else 0 };
}

fn identityMatrix() [12]f32 {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 };
}

/// Compose an affine color filter (3x4 row-major: rgb rows with offset) after `prev`.
fn composeMatrix(prev: ?[12]f32, f: style_mod.Filter) [12]f32 {
    var m: [12]f32 = identityMatrix();
    switch (f) {
        .grayscale => |a| {
            const l = [3]f32{ 0.2126, 0.7152, 0.0722 };
            for (0..3) |row| for (0..3) |col| {
                const id: f32 = if (row == col) 1 else 0;
                m[row * 4 + col] = id + (l[col] - id) * a;
            };
        },
        .sepia => |a| {
            const s = [9]f32{ 0.393, 0.769, 0.189, 0.349, 0.686, 0.168, 0.272, 0.534, 0.131 };
            for (0..3) |row| for (0..3) |col| {
                const id: f32 = if (row == col) 1 else 0;
                m[row * 4 + col] = id + (s[row * 3 + col] - id) * a;
            };
        },
        .saturate => |a| {
            const l = [3]f32{ 0.2126, 0.7152, 0.0722 };
            for (0..3) |row| for (0..3) |col| {
                const id: f32 = if (row == col) 1 else 0;
                m[row * 4 + col] = l[col] + (id - l[col]) * a;
            };
        },
        .brightness => |a| {
            m[0] = a;
            m[5] = a;
            m[10] = a;
        },
        .contrast => |a| {
            m[0] = a;
            m[5] = a;
            m[10] = a;
            m[3] = 0.5 * (1 - a);
            m[7] = 0.5 * (1 - a);
            m[11] = 0.5 * (1 - a);
        },
        .invert => |a| {
            m[0] = 1 - 2 * a;
            m[5] = 1 - 2 * a;
            m[10] = 1 - 2 * a;
            m[3] = a;
            m[7] = a;
            m[11] = a;
        },
        .hue_rotate => |ang| {
            const c = @cos(ang);
            const s = @sin(ang);
            const h = [9]f32{
                0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928,
                0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283,
                0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072,
            };
            for (0..3) |row| for (0..3) |col| {
                m[row * 4 + col] = h[row * 3 + col];
            };
        },
        else => {},
    }
    const p = prev orelse return m;
    // result = m * p (apply p first)
    var out: [12]f32 = undefined;
    for (0..3) |row| {
        for (0..3) |col| {
            out[row * 4 + col] = m[row * 4 + 0] * p[0 * 4 + col] + m[row * 4 + 1] * p[1 * 4 + col] + m[row * 4 + 2] * p[2 * 4 + col];
        }
        out[row * 4 + 3] = m[row * 4 + 0] * p[3] + m[row * 4 + 1] * p[7] + m[row * 4 + 2] * p[11] + m[row * 4 + 3];
    }
    return out;
}

test "Dawn renderer releases every handle after success or any failed creation" {
    const Probe = @import("gpu_test_device.zig");
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    const api = Probe.api();
    var probe = Probe{};
    const ctx = probe.context(&api);
    const r = try Renderer.init(t.allocator, &api, ctx, fonts, wgpu.TextureFormat.bgra8_unorm);
    const count = probe.attempts;
    // The shader module and both pipeline layouts are temporary.
    try t.expectEqual(count - 3, probe.live);
    r.deinit();
    try t.expectEqual(0, probe.live);
    for (0..count) |i| {
        probe = .{ .fail_at = i };
        if (Renderer.init(t.allocator, &api, ctx, fonts, wgpu.TextureFormat.bgra8_unorm)) |unexpected| {
            unexpected.deinit();
            return error.ExpectedCreationFailure;
        } else |_| {}
        try t.expectEqual(i + 1, probe.attempts);
        try t.expectEqual(0, probe.live);
    }
}

test "Dawn renderer retries failed targets and buffer growth without stale bindings" {
    const Probe = @import("gpu_test_device.zig");
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    const api = Probe.api();
    var probe = Probe{};
    const r = try Renderer.init(t.allocator, &api, probe.context(&api), fonts, wgpu.TextureFormat.bgra8_unorm);
    const count = probe.live;
    for ([_]anyerror{ error.Texture, error.Texture, error.BindGroup }, 0..) |err, index| {
        probe.fail_at = probe.attempts + index;
        try t.expectError(err, r.ensureTargets(24, 24));
        try t.expectEqual(count, probe.live);
        try t.expectError(error.NoTarget, r.readPixels(t.allocator));
        try t.expectError(error.NoTarget, r.present(@ptrCast(&probe)));
    }
    probe.fail_at = null;
    try r.ensureTargets(24, 24);
    const with_target = probe.live;
    try r.ensureTargets(48, 24);
    try t.expectEqual(with_target, probe.live);
    try r.ensurePrimBindings(64);
    try t.expectEqual(with_target + 2, probe.live);

    probe.fail_at = probe.attempts;
    try t.expectError(error.Buffer, r.ensurePrimBindings(128));
    try t.expect(r.prims_buf == null and r.bind0 == null);
    try t.expectEqual(with_target, probe.live);
    probe.fail_at = probe.attempts + 1;
    try t.expectError(error.BindGroup, r.ensurePrimBindings(128));
    const buffer = r.prims_buf.?;
    probe.fail_at = null;
    try r.ensurePrimBindings(128);
    try t.expectEqual(buffer, r.prims_buf.?);
    try t.expectEqual(with_target + 2, probe.live);
    r.deinit();
    try t.expectEqual(0, probe.live);
}

test "Dawn and external plain frames reuse storage and restore nested transforms" {
    const Probe = @import("gpu_test_device.zig");
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    var dl = paint.DisplayList.init(t.allocator);
    defer dl.deinit();
    const box = paint.Cmd{ .rect = .{ .rect = .{ .w = 4, .h = 5 }, .radii = .{}, .color = .black } };
    try dl.push(box);
    var tracked = t.FailingAllocator.init(t.allocator, .{});
    const api = Probe.api();
    var probe = Probe{};
    const native = try Renderer.init(tracked.allocator(), &api, probe.context(&api), fonts, wgpu.TextureFormat.bgra8_unorm);
    defer native.deinit();
    var external = Renderer.initBrowser(tracked.allocator(), fonts);
    defer external.deinitSinglePass();
    try native.render(&dl, 64, 64, 1);
    _ = try external.browserFrame(&dl, 64, 64, 1);
    const allocations = tracked.allocations;
    for (0..3) |_| {
        try native.render(&dl, 64, 64, 1);
        _ = try external.browserFrame(&dl, 64, 64, 1);
    }
    try t.expectEqual(4, native.frame_count);
    try t.expectEqual(allocations, tracked.allocations);

    try dl.push(.{ .push_transform = Transform.translation(4, 7) });
    try dl.push(.{ .push_transform = Transform.scaling(2, 3) });
    try dl.push(box);
    try dl.push(.pop_transform);
    try dl.push(box);
    try dl.push(.pop_transform);
    try dl.push(box);
    try native.render(&dl, 64, 64, 1);
    _ = try external.browserFrame(&dl, 64, 64, 1);
    for ([_]*Renderer{ native, &external }) |renderer| {
        const p = renderer.prims.items;
        try t.expectEqual(5, p.len);
        try t.expectEqual([4]f32{ 2, 0, 0, 3 }, p[2].xf0);
        try t.expectEqual([2]f32{ 4, 7 }, p[2].xf1[0..2].*);
        try t.expectEqual(p[1].xf0, p[3].xf0);
        try t.expectEqual(p[2].xf1, p[3].xf1);
        try t.expectEqual(p[1], p[4]);
    }
}

test "native external presenter preserves wide pixel addresses and nested opacity batches" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var store = images_mod.Store.init(gpa);
    defer store.deinit();
    const image = try store.addPixels(1, 1, &.{ 5, 10, 15, 255 });
    var renderer = Renderer.initBrowser(gpa, fonts);
    defer renderer.deinitSinglePass();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const rect = Rect{ .w = 5, .h = 5 };
    for (0..2) |_| try dl.push(.{ .push_layer = .{ .opacity = 0.75, .bounds = rect } });
    try dl.push(.{ .image = .{ .rect = rect, .src = .{ .w = 1, .h = 1 }, .radii = .{}, .image = image } });
    for (0..2) |_| try dl.push(.pop_layer);
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 32, 32, 1));
    renderer.store = &store;
    renderer.image_limit = 1024;
    renderer.layer_limit = 1;
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 32, 32, 1));
    renderer.configureNativeFrame(&store, 8192, 8192);
    try std.testing.expectEqual(0, renderer.layer_limit);
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 32, 32, 1));
    renderer.configureNativeFrame(&store, 4096, 4096);
    try std.testing.expectEqual(2, renderer.layer_limit);
    renderer.configureNativeFrame(&store, 32, 32);
    try std.testing.expectEqual(8, renderer.layer_limit);
    const bytes = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqual(4 * @sizeOf(Prim), bytes.len);
    try std.testing.expectEqual(1, renderer.image_draws.items.len);
    try std.testing.expectEqual(1, renderer.image_draws.items[0][0]);
    try std.testing.expectEqual(@intFromPtr(store.get(image).?.px.ptr), renderer.image_draws.items[0][5]);
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 1, 1 }, .{ 2, 0 }, .{ 3, 0 } }, renderer.layer_commands.items);
    dl.cmds.items[0].push_layer.filters = &.{ .{ .brightness = 0.5 }, .{ .opacity = 0.5 } };
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    const outer = renderer.prims.items[3];
    try std.testing.expectEqual(@as(f32, 0.5), outer.color[0]);
    try std.testing.expectEqual([4]f32{ 0.375, 1, 0, 0 }, outer.params);
    dl.cmds.items[0].push_layer.filters = &.{.{ .blur = 2 }};
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 32, 32, 1));
}

test "native surface anchors preserve image and opacity batches without changing browser fallback" {
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    const ui = try @import("../ui.zig").Ui.create(t.allocator, .{ .fonts = fonts });
    defer ui.destroy();
    try ui.setHtml(
        \\<style>body{margin:0}img,electrobun-webview{display:block;width:12px;height:12px}</style>
        \\<div style="opacity:.5"><img src="slot:a"><electrobun-webview></electrobun-webview><img src="slot:a"></div>
    );
    try ui.images.setPixels("slot:a", 1, 1, &.{ 40, 60, 80, 128 });
    ui.resize(64, 64, 1);
    _ = try ui.update();
    try t.expectEqual(1, ui.dl.surfaces.items.len);
    const anchor = ui.dl.surfaces.items[0];

    // Preserve layout and clips. Remove just the anchor from the reference.
    var reference = paint.DisplayList.init(t.allocator);
    defer reference.deinit();
    reference.background = ui.dl.background;
    for (ui.dl.cmds.items) |cmd| if (cmd != .surface) try reference.push(cmd);
    var browser = Renderer.initBrowser(t.allocator, fonts);
    defer browser.deinitSinglePass();
    browser.store = &ui.images;
    browser.image_limit = 8192;
    browser.layer_limit = 8;
    browser.allow_backdrop = true;
    try t.expectError(error.RequiresCPU, browser.browserFrame(&ui.dl, 64, 64, 1));
    const expected = try browser.browserFrame(&reference, 64, 64, 1);

    var native = Renderer.initBrowser(t.allocator, fonts);
    defer native.deinitSinglePass();
    native.configureNativeFrame(&ui.images, 64, 64);
    const actual = try native.browserFrame(&ui.dl, 64, 64, 1);
    try t.expectEqualSlices(u8, expected, actual);
    try t.expectEqual(2, native.image_draws.items.len);
    try t.expectEqual(2, native.layer_commands.items.len);
    try t.expectEqualSlices([6]usize, browser.image_draws.items, native.image_draws.items);
    try t.expectEqualSlices([2]u32, browser.layer_commands.items, native.layer_commands.items);
    try t.expectEqual(anchor, ui.dl.surfaces.items[0]);

    // Sampling a backdrop across an embedded surface is still unsupported.
    try ui.dl.push(.{ .push_layer = .{ .opacity = 1, .bounds = anchor.rect, .backdrop = &.{.{ .blur = 2 }} } });
    try ui.dl.push(.pop_layer);
    try t.expectError(error.RequiresCPU, native.browserFrame(&ui.dl, 64, 64, 1));
}

test "an atlas reset rebuilds the entire frame once before falling back to CPU" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.initBrowser(gpa, fonts);
    defer renderer.deinitSinglePass();
    renderer.atlas_upload = struct {
        fn write(_: u32, _: u32, _: u32, _: u32, _: u32, _: [*]const u8) callconv(.c) void {}
    }.write;
    // Exactly two 6x11 mock glyphs fit, including their atlas padding.
    renderer.atlas.size = 20;
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    var ink = [_]paint.GlyphInstance{
        .{ .id = 'A', .font = 0, .x = 0, .y = 20 },
        .{ .id = 'B', .font = 0, .x = 16, .y = 20 },
        .{ .id = 'C', .font = 0, .x = 32, .y = 20 },
    };
    try dl.push(.{ .glyphs = .{ .glyphs = ink[0..2], .color = .black, .size = 16 } });
    _ = try renderer.browserFrame(&dl, 60, 30, 1);
    ink[1].id = 'D';
    const bytes = try renderer.browserFrame(&dl, 60, 30, 1);
    try std.testing.expectEqual(3 * @sizeOf(Prim), bytes.len);
    try std.testing.expectEqual(2, renderer.glyphs.count());
    const a = renderer.glyphs.get(.{ .font = 0, .id = 'A', .sub = 0, .scale = 100 }).?;
    const d = renderer.glyphs.get(.{ .font = 0, .id = 'D', .sub = 0, .scale = 100 }).?;
    try std.testing.expect(a.x != d.x);

    dl.cmds.items[0].glyphs.glyphs = &ink;
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 60, 30, 1));
    try std.testing.expectEqual(0, renderer.glyphs.count());
    dl.cmds.items[0].glyphs.glyphs = ink[1..];
    _ = try renderer.browserFrame(&dl, 60, 30, 1);
    try std.testing.expectEqual(2, renderer.glyphs.count());
}

test "backdrop is opt-in, clipped to device pixels and never changes the old layer protocol" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.initBrowser(gpa, fonts);
    defer renderer.deinitSinglePass();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const rect = Rect{ .x = 1, .y = 4, .w = 30, .h = 20 };
    const effect = paint.Cmd{ .push_layer = .{ .opacity = 1, .bounds = rect, .backdrop = &.{.{ .blur = 2 }} } };
    try dl.push(effect);
    try dl.push(.{ .rect = .{ .rect = rect, .radii = .{}, .color = .black } });
    try dl.push(.pop_layer);
    renderer.layer_limit = 1;
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 60, 60, 2));
    renderer.allow_backdrop = true;
    const bytes = try renderer.browserFrame(&dl, 60, 60, 2);
    try std.testing.expectEqual(2 * @sizeOf(Prim), bytes.len);
    const records = renderer.layer_commands.items;
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 1, 2 }, .{ 2, 8 }, .{ 60, 48 } }, records[0..3]);
    try std.testing.expectEqual(records.len, 4 + records[3][1]);
    var sum: f32 = @bitCast(records[3][0]);
    for (records[4..]) |pair| sum += 2 * @as(f32, @bitCast(pair[1]));
    try std.testing.expectEqual(@as(f32, 1), sum);
    renderer.layer_limit = 0;
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 60, 60, 2));
    renderer.layer_limit = 1;
    dl.cmds.items[0].push_layer.opacity = 0.75;
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 60, 60, 2));
    dl.cmds.items[0] = effect;
    try dl.push(effect);
    try dl.push(.pop_layer);
    try std.testing.expectError(error.RequiresCPU, renderer.browserFrame(&dl, 60, 60, 2));
}

test "nested clipping keeps transformed intersections and only the nearest rounded ancestor" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var renderer = Renderer.initBrowser(gpa, fonts);
    defer renderer.deinitSinglePass();
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();

    const outer = Rect{ .x = 1.25, .y = 2.5, .w = 42, .h = 30 };
    const inner = Rect{ .x = 20, .w = 4, .h = 20 };
    const ink = paint.Cmd{ .rect = .{ .rect = outer, .radii = .{}, .color = .black } };
    try dl.push(.{ .push_clip = .{ .rect = outer, .radii = .all(3) } });
    try dl.push(.{ .push_transform = Transform.translation(5, -1) });
    try dl.push(.{ .push_clip = .{ .rect = .{ .x = 3, .y = 4, .w = 20, .h = 10 }, .radii = .{} } });
    try dl.push(ink);
    try dl.push(.pop_transform);
    try dl.push(ink);
    try dl.push(.{ .push_clip = .{ .rect = inner, .radii = .all(1) } });
    try dl.push(ink);
    try dl.push(.{ .push_clip = .{ .rect = .{ .x = 90, .w = 4, .h = 4 }, .radii = .{} } });
    try dl.push(ink); // Empty intersection emits nothing.
    try dl.push(.pop_clip);
    try dl.push(.pop_clip);
    try dl.push(ink);
    try dl.push(.pop_clip);
    try dl.push(ink);
    try dl.push(.pop_clip);
    try dl.push(ink);

    _ = try renderer.browserFrame(&dl, 100, 80, 2);
    const p = renderer.prims.items;
    try std.testing.expectEqual(7, p.len);
    try std.testing.expectEqual([4]f32{ 16, 6, 56, 26 }, p[1].clip);
    try std.testing.expectEqual(0, p[1].xf1[3]); // Different transform from outer.
    try std.testing.expectEqual(p[1].clip, p[2].clip);
    try std.testing.expectEqual(1, p[2].xf1[3]);
    try std.testing.expectEqual(Renderer.rectArr(outer), p[2].clip_rect);
    try std.testing.expectEqual([4]f32{ 40, 6, 48, 26 }, p[3].clip);
    try std.testing.expectEqual(Renderer.rectArr(inner), p[3].clip_rect);
    try std.testing.expectEqual(p[2], p[4]);
    try std.testing.expectEqual([4]f32{ 2.5, 5, 86.5, 65 }, p[5].clip);
    try std.testing.expectEqual(p[0].clip, p[6].clip);
    try std.testing.expectEqual(0, p[6].xf1[3]);
}

test "opacity skips empty and single-image groups without flattening overlaps or color filters" {
    const gpa = std.testing.allocator;
    const fonts = try font.MockBackend.create(gpa);
    defer fonts.deinit();
    var store = images_mod.Store.init(gpa);
    defer store.deinit();
    const image = try store.addPixels(1, 1, &.{ 5, 10, 15, 255 });
    var renderer = Renderer.initBrowser(gpa, fonts);
    defer renderer.deinitSinglePass();
    renderer.store = &store;
    renderer.image_limit = 1024;
    renderer.layer_limit = 1;
    var dl = paint.DisplayList.init(gpa);
    defer dl.deinit();
    const rect = Rect{ .w = 5, .h = 5 };
    const layer = paint.Cmd{ .push_layer = .{ .opacity = 0.5, .bounds = rect } };
    const quad = paint.Cmd{ .image = .{ .rect = rect, .src = .{ .w = 1, .h = 1 }, .radii = .{}, .image = image, .opacity = 0.75 } };
    try dl.push(layer);
    try dl.push(.pop_layer);
    try dl.push(layer);
    try dl.push(quad);
    try dl.push(.pop_layer);
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqual(0, renderer.layer_commands.items.len);
    try std.testing.expectEqual(2, renderer.prims.items.len);
    try std.testing.expectEqual(1, renderer.image_draws.items[0][0]);
    try std.testing.expectEqual(0.375, renderer.prims.items[1].params[0]);
    try std.testing.expectEqual(0.75, renderer.prims.items[1].params[2]);
    try std.testing.expectEqual(0.5, renderer.prims.items[1].params[3]);

    dl.cmds.items[2].push_layer.filters = &.{ .{ .opacity = 0.5 }, .{ .opacity = 0.25 } };
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqual(0, renderer.layer_commands.items.len);
    try std.testing.expectEqual(2, renderer.prims.items.len);
    try std.testing.expectEqual(1, renderer.image_draws.items[0][0]);
    try std.testing.expectEqual([4]f32{ 0.046875, 0, 0.75, 0.0625 }, renderer.prims.items[1].params);

    dl.cmds.items[2].push_layer.filters = &.{ .{ .opacity = 0.5 }, .{ .brightness = 0.5 } };
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 2, 0 } }, renderer.layer_commands.items);
    try std.testing.expectEqual(0.25, renderer.prims.items[2].params[0]);

    dl.cmds.items[2].push_layer.filters = &.{.{ .brightness = 0.5 }};
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 2, 0 } }, renderer.layer_commands.items);
    try std.testing.expectEqual(0.75, renderer.prims.items[1].params[0]);

    dl.cmds.items[2] = layer;
    dl.cmds.items[4] = quad;
    try dl.push(.pop_layer);
    _ = try renderer.browserFrame(&dl, 32, 32, 1);
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 3, 0 } }, renderer.layer_commands.items);
    try std.testing.expectEqual(2, renderer.image_draws.items[1][0]);
}

test "full canvas skips equal opaque fills only inside solid coverage" {
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    var renderer = Renderer.initBrowser(t.allocator, fonts);
    defer renderer.deinitSinglePass();
    var dl = paint.DisplayList.init(t.allocator);
    defer dl.deinit();
    const box = Rect{ .w = 320, .h = 260 };
    const inner = box.outset(-8);
    try dl.push(.{ .rect = .{ .rect = box, .radii = .{}, .color = .white } });
    try dl.push(.{ .rect = .{ .rect = box, .radii = .{}, .color = .black } });
    try dl.push(.{ .rect = .{ .rect = inner, .radii = .all(2), .color = .black } });
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    try t.expectEqual(4, renderer.prims.items.len);
    renderer.full_canvas = true;
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    try t.expectEqual(2, renderer.prims.items.len);
    dl.cmds.items[1].rect.radii = .all(22);
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    try t.expectEqual(3, renderer.prims.items.len);
    dl.cmds.items[1].rect.radii = .{};
    dl.cmds.items[2].rect.color = .rgba(0, 0, 0, 120);
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    try t.expectEqual(3, renderer.prims.items.len);
    dl.cmds.clearRetainingCapacity();
    try dl.push(.{ .push_clip = .{ .rect = box.outset(-32), .radii = .{} } });
    try dl.push(.{ .rect = .{ .rect = box, .radii = .{}, .color = .black } });
    try dl.push(.pop_clip);
    try dl.push(.{ .rect = .{ .rect = inner, .radii = .{}, .color = .black } });
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    try t.expectEqual(3, renderer.prims.items.len);
    dl.cmds.clearRetainingCapacity();
    renderer.layer_limit = 1;
    try dl.push(.{ .push_layer = .{ .bounds = box, .opacity = 0.5 } });
    try dl.push(.{ .rect = .{ .rect = box, .radii = .{}, .color = .white } });
    try dl.push(.pop_layer);
    _ = try renderer.browserFrame(&dl, 320, 260, 1);
    // White on white still needs a child in the group before folding.
    try t.expectEqual(2, renderer.prims.items.len);
    try t.expectEqual([4]f32{ 0.5, 0.5, 0.5, 0.5 }, renderer.prims.items[1].color);
}

test "opacity folds a clipped rounded fill but preserves overlapping, nested and filtered groups" {
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    var renderer = Renderer.initBrowser(t.allocator, fonts);
    defer renderer.deinitSinglePass();
    renderer.layer_limit = 2;
    var dl = paint.DisplayList.init(t.allocator);
    defer dl.deinit();
    const box = Rect{ .x = 2.25, .y = 4.5, .w = 48, .h = 24 };
    const color = Color.rgba(198, 37, 78, 183);
    const group = paint.Cmd{ .push_layer = .{ .bounds = box, .opacity = 0.5 } };
    const fill = paint.Cmd{ .rect = .{ .rect = box, .radii = .all(6), .color = color } };
    try dl.push(group);
    try dl.push(.{ .push_clip = .{ .rect = box.outset(-1), .radii = .all(8) } });
    try dl.push(fill);
    try dl.push(.pop_clip);
    try dl.push(.pop_layer);
    _ = try renderer.browserFrame(&dl, 128, 64, 2);
    try t.expectEqual(0, renderer.layer_commands.items.len);
    try t.expectEqual(2, renderer.prims.items.len);
    const folded = renderer.prims.items[1];
    try t.expectEqual(0.5, folded.params[3]);
    try t.expectEqual(Renderer.premulF(color), folded.c1);
    for (folded.c1, folded.color) |orig, direct| try t.expectEqual(orig * 0.5, direct);
    try t.expectEqual(1, folded.xf1[3]);
    try t.expectEqual([4]f32{ 6, 6, 6, 6 }, folded.radii);
    try t.expectEqual([4]f32{ 8, 8, 8, 8 }, folded.clip_radii);
    try t.expectEqual([4]f32{ 6.5, 11, 98.5, 55 }, folded.clip);

    dl.cmds.items[0].push_layer.filters = &.{.{ .brightness = 0.5 }};
    _ = try renderer.browserFrame(&dl, 128, 64, 2);
    try t.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 2, 0 } }, renderer.layer_commands.items);
    try t.expectEqual(0, renderer.prims.items[1].params[3]);
    dl.cmds.items[0] = group;
    dl.cmds.items[1] = group;
    dl.cmds.items[3] = .pop_layer;
    _ = try renderer.browserFrame(&dl, 128, 64, 2);
    try t.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 1, 1 }, .{ 2, 0 }, .{ 3, 0 } }, renderer.layer_commands.items);
    dl.cmds.items[1] = fill;
    _ = dl.cmds.pop();
    _ = try renderer.browserFrame(&dl, 128, 64, 2);
    try t.expectEqualSlices([2]u32, &.{ .{ 1, 1 }, .{ 3, 0 } }, renderer.layer_commands.items);
    for (renderer.prims.items[1..3]) |prim| try t.expectEqual(Renderer.premulF(color), prim.color);
}

test "opacity skeleton pulse avoids viewport composites in native frame assembly" {
    const t = std.testing;
    const fonts = try font.MockBackend.create(t.allocator);
    defer fonts.deinit();
    const ui = try @import("../ui.zig").Ui.create(t.allocator, .{ .fonts = fonts });
    defer ui.destroy();
    try ui.useComponents();
    const bar = "<div class='eb-skeleton' style='width:120px;height:14px'></div>";
    var markup: [12 * bar.len]u8 = undefined;
    for (0..12) |i| @memcpy(markup[i * bar.len ..][0..bar.len], bar);
    try ui.setHtml(&markup);
    ui.resize(1280, 720, 2);
    ui.tick(0);
    _ = try ui.update();
    ui.tick(0.8);
    _ = try ui.update();

    const w = 2560;
    const h = 1440;
    var renderer = Renderer.initBrowser(t.allocator, fonts);
    defer renderer.deinitSinglePass();
    renderer.configureNativeFrame(&ui.images, w, h);
    // Force the original group path for identical geometry and opacity.
    for (ui.dl.cmds.items) |*cmd| {
        if (cmd.* != .push_layer) continue;
        try t.expectEqual(0, cmd.push_layer.filters.len);
        try t.expectApproxEqAbs(@as(f32, 0.45), cmd.push_layer.opacity, 0.01);
        cmd.push_layer.filters = &.{.{ .opacity = 1 }};
    }
    const before = (try renderer.browserFrame(&ui.dl, w, h, 2)).len;
    const groups = renderer.layer_commands.items.len / 2;
    try t.expectEqual(12, groups);
    for (ui.dl.cmds.items) |*cmd| {
        if (cmd.* == .push_layer) cmd.push_layer.filters = &.{};
    }
    const after = (try renderer.browserFrame(&ui.dl, w, h, 2)).len;
    try t.expectEqual(0, renderer.layer_commands.items.len);
    try t.expectEqual(groups * @sizeOf(Prim), before - after);
    // Count logical sampled RGBA8 bytes only. Sibling groups can reuse one
    // target, and actual memory traffic is hardware dependent.
    std.debug.print("skeleton {d}x{d}: removed {d} composites, {d} logical sample bytes, {d} primitive bytes/frame\n", .{ w, h, groups, groups * w * h * 4, before - after });
}
