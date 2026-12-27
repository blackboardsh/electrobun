//! Minimal WebGPU (Dawn webgpu.h) bindings: the structs and entry points the
//! UI renderer uses, loaded at runtime from libwebgpu_dawn so the core has
//! no link-time GPU dependency. Layouts mirror vendor/webgpu/webgpu.h.
const std = @import("std");
const builtin = @import("builtin");
const dynlib = @import("../platform/dynlib.zig");

pub const Instance = *opaque {};
pub const Adapter = *opaque {};
pub const Device = *opaque {};
pub const Queue = *opaque {};
pub const Surface = *opaque {};
pub const ShaderModule = *opaque {};
pub const Buffer = *opaque {};
pub const Texture = *opaque {};
pub const TextureView = *opaque {};
pub const Sampler = *opaque {};
pub const BindGroupLayout = *opaque {};
pub const BindGroup = *opaque {};
pub const PipelineLayout = *opaque {};
pub const RenderPipeline = *opaque {};
pub const CommandEncoder = *opaque {};
pub const CommandBuffer = *opaque {};
pub const RenderPassEncoder = *opaque {};

pub const Bool = u32;
pub const Flags = u64;

pub const StringView = extern struct {
    data: ?[*]const u8 = null,
    length: usize = std.math.maxInt(usize),

    pub fn from(s: []const u8) StringView {
        return .{ .data = s.ptr, .length = s.len };
    }
};

pub const ChainedStruct = extern struct {
    next: ?*const ChainedStruct = null,
    s_type: u32,
};

// sType
pub const stype_shader_source_wgsl: u32 = 0x02;
pub const stype_surface_source_metal_layer: u32 = 0x04;
pub const stype_surface_source_windows_hwnd: u32 = 0x05;
pub const stype_surface_source_xlib_window: u32 = 0x06;
pub const stype_surface_source_wayland_surface: u32 = 0x07;

// enums
pub const TextureFormat = struct {
    pub const r8_unorm: u32 = 0x01;
    pub const rgba8_unorm: u32 = 0x16;
    pub const bgra8_unorm: u32 = 0x1B;
    pub const bgra8_unorm_srgb: u32 = 0x1C;
};
pub const callback_mode_allow_process_events: u32 = 0x02;
pub const callback_mode_allow_spontaneous: u32 = 0x03;
pub const load_op_load: u32 = 0x01;
pub const load_op_clear: u32 = 0x02;
pub const store_op_store: u32 = 0x01;
pub const topology_triangle_list: u32 = 0x04;
pub const topology_triangle_strip: u32 = 0x05;
pub const blend_factor_one: u32 = 0x02;
pub const blend_factor_one_minus_src_alpha: u32 = 0x06;
pub const blend_op_add: u32 = 0x01;
pub const address_clamp: u32 = 0x01;
pub const filter_nearest: u32 = 0x01;
pub const filter_linear: u32 = 0x02;
pub const mipmap_nearest: u32 = 0x01;
pub const buffer_binding_uniform: u32 = 0x02;
pub const buffer_binding_read_only_storage: u32 = 0x04;
pub const sampler_binding_filtering: u32 = 0x02;
pub const texture_sample_float: u32 = 0x02;
pub const view_dimension_2d: u32 = 0x02;
pub const texture_dimension_2d: u32 = 0x02;
pub const texture_aspect_all: u32 = 0x01;
pub const alpha_mode_auto: u32 = 0x00;
pub const alpha_mode_opaque: u32 = 0x01;
pub const alpha_mode_premultiplied: u32 = 0x02;
pub const present_mode_fifo: u32 = 0x01;
pub const surface_status_optimal: u32 = 0x01;
pub const surface_status_suboptimal: u32 = 0x02;
pub const surface_status_timeout: u32 = 0x03;
pub const request_status_success: u32 = 0x01;
const request_status_cancelled: u32 = 0x02;
pub const status_success: u32 = 0x01;
pub const feature_level_core: u32 = 0x02;
/// Dawn: import DXGI shared textures and fences (Windows composition, see
/// windows_composition_features)
pub const feature_shared_texture_memory_dxgi_shared_handle: u32 = 0x00050022;
pub const feature_shared_fence_dxgi_shared_handle: u32 = 0x00050029;
/// What the Windows host needs to composite through DirectComposition with
/// alpha (the native wrapper's shared-texture bridge).
pub const windows_composition_features = [_]u32{ feature_shared_texture_memory_dxgi_shared_handle, feature_shared_fence_dxgi_shared_handle };
pub const power_low: u32 = 0x01;
pub const power_high: u32 = 0x02;
pub const front_face_ccw: u32 = 0x01;
pub const cull_none: u32 = 0x01;
pub const map_status_success: u32 = 0x01;
pub const optional_bool_undefined: u32 = 0x02;

// flags
pub const buffer_usage_map_read: Flags = 0x1;
pub const buffer_usage_copy_src: Flags = 0x4;
pub const buffer_usage_copy_dst: Flags = 0x8;
pub const buffer_usage_vertex: Flags = 0x20;
pub const buffer_usage_uniform: Flags = 0x40;
pub const buffer_usage_storage: Flags = 0x80;
pub const texture_usage_copy_src: Flags = 0x1;
pub const texture_usage_copy_dst: Flags = 0x2;
pub const texture_usage_texture_binding: Flags = 0x4;
pub const texture_usage_render_attachment: Flags = 0x10;
pub const shader_stage_vertex: Flags = 0x1;
pub const shader_stage_fragment: Flags = 0x2;
pub const color_write_all: Flags = 0xF;
pub const map_mode_read: Flags = 0x1;

pub const Future = extern struct { id: u64 };
pub const FutureWaitInfo = extern struct { future: Future, completed: Bool = 0 };

pub const InstanceLimits = extern struct {
    next: ?*const ChainedStruct = null,
    timed_wait_any_max_count: usize = 0,
};

pub const InstanceDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    required_feature_count: usize = 0,
    required_features: ?[*]const u32 = null,
    required_limits: ?*const InstanceLimits = null,
};

pub const RequestAdapterOptions = extern struct {
    next: ?*const ChainedStruct = null,
    feature_level: u32 = feature_level_core,
    power_preference: u32 = 0,
    force_fallback_adapter: Bool = 0,
    backend_type: u32 = 0,
    compatible_surface: ?Surface = null,
};

pub const RequestAdapterCallback = *const fn (status: u32, adapter: ?Adapter, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void;
pub const RequestDeviceCallback = *const fn (status: u32, device: ?Device, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void;
pub const DeviceLostCallback = *const fn (device: *const ?Device, reason: u32, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void;
pub const UncapturedErrorCallback = *const fn (device: *const ?Device, kind: u32, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void;
pub const BufferMapCallback = *const fn (status: u32, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void;

pub const RequestAdapterCallbackInfo = extern struct {
    next: ?*const ChainedStruct = null,
    mode: u32 = callback_mode_allow_process_events,
    callback: ?RequestAdapterCallback = null,
    userdata1: ?*anyopaque = null,
    userdata2: ?*anyopaque = null,
};

pub const RequestDeviceCallbackInfo = extern struct {
    next: ?*const ChainedStruct = null,
    mode: u32 = callback_mode_allow_process_events,
    callback: ?RequestDeviceCallback = null,
    userdata1: ?*anyopaque = null,
    userdata2: ?*anyopaque = null,
};

pub const QueueDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
};

pub const DeviceLostCallbackInfo = extern struct {
    next: ?*const ChainedStruct = null,
    mode: u32 = callback_mode_allow_spontaneous,
    callback: ?DeviceLostCallback = null,
    userdata1: ?*anyopaque = null,
    userdata2: ?*anyopaque = null,
};

pub const UncapturedErrorCallbackInfo = extern struct {
    next: ?*const ChainedStruct = null,
    callback: ?UncapturedErrorCallback = null,
    userdata1: ?*anyopaque = null,
    userdata2: ?*anyopaque = null,
};

pub const DeviceDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    required_feature_count: usize = 0,
    required_features: ?[*]const u32 = null,
    required_limits: ?*const anyopaque = null,
    default_queue: QueueDescriptor = .{},
    device_lost: DeviceLostCallbackInfo = .{},
    uncaptured_error: UncapturedErrorCallbackInfo = .{},
};

pub const SurfaceDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
};

pub const SurfaceSourceMetalLayer = extern struct {
    chain: ChainedStruct = .{ .s_type = stype_surface_source_metal_layer },
    layer: *anyopaque,
};

/// X11 window (Xlib); `window` is the XID.
pub const SurfaceSourceXlibWindow = extern struct {
    chain: ChainedStruct = .{ .s_type = stype_surface_source_xlib_window },
    display: *anyopaque,
    window: u64,
};

pub const SurfaceSourceWindowsHWND = extern struct {
    chain: ChainedStruct = .{ .s_type = stype_surface_source_windows_hwnd },
    hinstance: ?*anyopaque,
    hwnd: *anyopaque,
};

pub const SurfaceConfiguration = extern struct {
    next: ?*const ChainedStruct = null,
    device: Device,
    format: u32,
    usage: Flags = texture_usage_render_attachment,
    width: u32,
    height: u32,
    view_format_count: usize = 0,
    view_formats: ?[*]const u32 = null,
    alpha_mode: u32 = alpha_mode_auto,
    present_mode: u32 = present_mode_fifo,
};

pub const SurfaceTexture = extern struct {
    next: ?*const ChainedStruct = null,
    texture: ?Texture = null,
    status: u32 = 0,
};

pub const AdapterInfo = extern struct {
    next: ?*const ChainedStruct = null,
    vendor: StringView = .{},
    architecture: StringView = .{},
    device: StringView = .{},
    description: StringView = .{},
    backend_type: u32 = 0,
    adapter_type: u32 = 0,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    subgroup_min_size: u32 = 0,
    subgroup_max_size: u32 = 0,
};

pub const SurfaceCapabilities = extern struct {
    next: ?*const ChainedStruct = null,
    usages: Flags = 0,
    format_count: usize = 0,
    formats: ?[*]const u32 = null,
    present_mode_count: usize = 0,
    present_modes: ?[*]const u32 = null,
    alpha_mode_count: usize = 0,
    alpha_modes: ?[*]const u32 = null,
};

pub const ShaderSourceWGSL = extern struct {
    chain: ChainedStruct = .{ .s_type = stype_shader_source_wgsl },
    code: StringView,
};

pub const ShaderModuleDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
};

pub const BufferDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    usage: Flags,
    size: u64,
    mapped_at_creation: Bool = 0,
};

pub const Extent3D = extern struct {
    width: u32,
    height: u32 = 1,
    depth_or_array_layers: u32 = 1,
};

pub const Origin3D = extern struct { x: u32 = 0, y: u32 = 0, z: u32 = 0 };

pub const TextureDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    usage: Flags,
    dimension: u32 = texture_dimension_2d,
    size: Extent3D,
    format: u32,
    mip_level_count: u32 = 1,
    sample_count: u32 = 1,
    view_format_count: usize = 0,
    view_formats: ?[*]const u32 = null,
};

pub const SamplerDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    address_u: u32 = address_clamp,
    address_v: u32 = address_clamp,
    address_w: u32 = address_clamp,
    mag_filter: u32 = filter_linear,
    min_filter: u32 = filter_linear,
    mipmap_filter: u32 = mipmap_nearest,
    lod_min_clamp: f32 = 0,
    lod_max_clamp: f32 = 32,
    compare: u32 = 0,
    max_anisotropy: u16 = 1,
};

pub const BufferBindingLayout = extern struct {
    next: ?*const ChainedStruct = null,
    type: u32 = 0,
    has_dynamic_offset: Bool = 0,
    min_binding_size: u64 = 0,
};
pub const SamplerBindingLayout = extern struct {
    next: ?*const ChainedStruct = null,
    type: u32 = 0,
};
pub const TextureBindingLayout = extern struct {
    next: ?*const ChainedStruct = null,
    sample_type: u32 = 0,
    view_dimension: u32 = 0,
    multisampled: Bool = 0,
};
pub const StorageTextureBindingLayout = extern struct {
    next: ?*const ChainedStruct = null,
    access: u32 = 0,
    format: u32 = 0,
    view_dimension: u32 = 0,
};

pub const BindGroupLayoutEntry = extern struct {
    next: ?*const ChainedStruct = null,
    binding: u32,
    visibility: Flags,
    binding_array_size: u32 = 0,
    buffer: BufferBindingLayout = .{},
    sampler: SamplerBindingLayout = .{},
    texture: TextureBindingLayout = .{},
    storage_texture: StorageTextureBindingLayout = .{},
};

pub const BindGroupLayoutDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    entry_count: usize,
    entries: [*]const BindGroupLayoutEntry,
};

pub const BindGroupEntry = extern struct {
    next: ?*const ChainedStruct = null,
    binding: u32,
    buffer: ?Buffer = null,
    offset: u64 = 0,
    size: u64 = std.math.maxInt(u64),
    sampler: ?Sampler = null,
    texture_view: ?TextureView = null,
};

pub const BindGroupDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    layout: BindGroupLayout,
    entry_count: usize,
    entries: [*]const BindGroupEntry,
};

pub const PipelineLayoutDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    bind_group_layout_count: usize,
    bind_group_layouts: [*]const BindGroupLayout,
    immediate_size: u32 = 0,
};

pub const ConstantEntry = extern struct {
    next: ?*const ChainedStruct = null,
    key: StringView,
    value: f64,
};

pub const VertexAttribute = extern struct {
    next: ?*const ChainedStruct = null,
    format: u32,
    offset: u64,
    shader_location: u32,
};

pub const VertexBufferLayout = extern struct {
    next: ?*const ChainedStruct = null,
    step_mode: u32,
    array_stride: u64,
    attribute_count: usize,
    attributes: [*]const VertexAttribute,
};

pub const VertexState = extern struct {
    next: ?*const ChainedStruct = null,
    module: ShaderModule,
    entry_point: StringView,
    constant_count: usize = 0,
    constants: ?[*]const ConstantEntry = null,
    buffer_count: usize = 0,
    buffers: ?[*]const VertexBufferLayout = null,
};

pub const PrimitiveState = extern struct {
    next: ?*const ChainedStruct = null,
    topology: u32 = topology_triangle_list,
    strip_index_format: u32 = 0,
    front_face: u32 = front_face_ccw,
    cull_mode: u32 = cull_none,
    unclipped_depth: Bool = 0,
};

pub const MultisampleState = extern struct {
    next: ?*const ChainedStruct = null,
    count: u32 = 1,
    mask: u32 = 0xffffffff,
    alpha_to_coverage_enabled: Bool = 0,
};

pub const BlendComponent = extern struct {
    operation: u32 = blend_op_add,
    src_factor: u32 = blend_factor_one,
    dst_factor: u32 = blend_factor_one_minus_src_alpha,
};

pub const BlendState = extern struct {
    color: BlendComponent = .{},
    alpha: BlendComponent = .{},
};

pub const ColorTargetState = extern struct {
    next: ?*const ChainedStruct = null,
    format: u32,
    blend: ?*const BlendState = null,
    write_mask: Flags = color_write_all,
};

pub const FragmentState = extern struct {
    next: ?*const ChainedStruct = null,
    module: ShaderModule,
    entry_point: StringView,
    constant_count: usize = 0,
    constants: ?[*]const ConstantEntry = null,
    target_count: usize,
    targets: [*]const ColorTargetState,
};

pub const RenderPipelineDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    layout: ?PipelineLayout,
    vertex: VertexState,
    primitive: PrimitiveState = .{},
    depth_stencil: ?*const anyopaque = null,
    multisample: MultisampleState = .{},
    fragment: ?*const FragmentState,
};

pub const Color = extern struct { r: f64 = 0, g: f64 = 0, b: f64 = 0, a: f64 = 0 };

pub const RenderPassColorAttachment = extern struct {
    next: ?*const ChainedStruct = null,
    view: ?TextureView,
    depth_slice: u32 = std.math.maxInt(u32),
    resolve_target: ?TextureView = null,
    load_op: u32,
    store_op: u32 = store_op_store,
    clear_value: Color = .{},
};

pub const RenderPassDescriptor = extern struct {
    next: ?*const ChainedStruct = null,
    label: StringView = .{},
    color_attachment_count: usize,
    color_attachments: [*]const RenderPassColorAttachment,
    depth_stencil_attachment: ?*const anyopaque = null,
    occlusion_query_set: ?*anyopaque = null,
    timestamp_writes: ?*const anyopaque = null,
};

pub const TexelCopyTextureInfo = extern struct {
    texture: Texture,
    mip_level: u32 = 0,
    origin: Origin3D = .{},
    aspect: u32 = texture_aspect_all,
};

pub const TexelCopyBufferLayout = extern struct {
    offset: u64 = 0,
    bytes_per_row: u32,
    rows_per_image: u32,
};

pub const TexelCopyBufferInfo = extern struct {
    layout: TexelCopyBufferLayout,
    buffer: Buffer,
};

pub const BufferMapCallbackInfo = extern struct {
    next: ?*const ChainedStruct = null,
    mode: u32 = callback_mode_allow_process_events,
    callback: ?BufferMapCallback = null,
    userdata1: ?*anyopaque = null,
    userdata2: ?*anyopaque = null,
};

/// Entry points resolved from the Dawn shared library.
pub const Api = struct {
    lib: dynlib.DynLib,
    createInstance: *const fn (?*const InstanceDescriptor) callconv(.c) ?Instance,
    instanceCreateSurface: *const fn (Instance, *const SurfaceDescriptor) callconv(.c) ?Surface,
    instanceRequestAdapter: *const fn (Instance, ?*const RequestAdapterOptions, RequestAdapterCallbackInfo) callconv(.c) Future,
    instanceProcessEvents: *const fn (Instance) callconv(.c) void,
    adapterRequestDevice: *const fn (Adapter, ?*const DeviceDescriptor, RequestDeviceCallbackInfo) callconv(.c) Future,
    deviceGetQueue: *const fn (Device) callconv(.c) Queue,
    surfaceConfigure: *const fn (Surface, *const SurfaceConfiguration) callconv(.c) void,
    surfaceGetCapabilities: *const fn (Surface, Adapter, *SurfaceCapabilities) callconv(.c) u32,
    surfaceCapabilitiesFreeMembers: *const fn (SurfaceCapabilities) callconv(.c) void,
    surfaceGetCurrentTexture: *const fn (Surface, *SurfaceTexture) callconv(.c) void,
    surfacePresent: *const fn (Surface) callconv(.c) u32,
    surfaceRelease: *const fn (Surface) callconv(.c) void,
    deviceCreateShaderModule: *const fn (Device, *const ShaderModuleDescriptor) callconv(.c) ?ShaderModule,
    deviceCreateBuffer: *const fn (Device, *const BufferDescriptor) callconv(.c) ?Buffer,
    deviceCreateTexture: *const fn (Device, *const TextureDescriptor) callconv(.c) ?Texture,
    textureCreateView: *const fn (Texture, ?*const anyopaque) callconv(.c) ?TextureView,
    deviceCreateSampler: *const fn (Device, ?*const SamplerDescriptor) callconv(.c) ?Sampler,
    deviceCreateBindGroupLayout: *const fn (Device, *const BindGroupLayoutDescriptor) callconv(.c) ?BindGroupLayout,
    deviceCreateBindGroup: *const fn (Device, *const BindGroupDescriptor) callconv(.c) ?BindGroup,
    deviceCreatePipelineLayout: *const fn (Device, *const PipelineLayoutDescriptor) callconv(.c) ?PipelineLayout,
    deviceCreateRenderPipeline: *const fn (Device, *const RenderPipelineDescriptor) callconv(.c) ?RenderPipeline,
    deviceCreateCommandEncoder: *const fn (Device, ?*const anyopaque) callconv(.c) ?CommandEncoder,
    commandEncoderBeginRenderPass: *const fn (CommandEncoder, *const RenderPassDescriptor) callconv(.c) ?RenderPassEncoder,
    renderPassSetPipeline: *const fn (RenderPassEncoder, RenderPipeline) callconv(.c) void,
    renderPassSetBindGroup: *const fn (RenderPassEncoder, u32, ?BindGroup, usize, ?[*]const u32) callconv(.c) void,
    renderPassSetScissorRect: *const fn (RenderPassEncoder, u32, u32, u32, u32) callconv(.c) void,
    renderPassDraw: *const fn (RenderPassEncoder, u32, u32, u32, u32) callconv(.c) void,
    renderPassEnd: *const fn (RenderPassEncoder) callconv(.c) void,
    renderPassRelease: *const fn (RenderPassEncoder) callconv(.c) void,
    commandEncoderFinish: *const fn (CommandEncoder, ?*const anyopaque) callconv(.c) ?CommandBuffer,
    commandEncoderCopyTextureToBuffer: *const fn (CommandEncoder, *const TexelCopyTextureInfo, *const TexelCopyBufferInfo, *const Extent3D) callconv(.c) void,
    commandEncoderCopyTextureToTexture: *const fn (CommandEncoder, *const TexelCopyTextureInfo, *const TexelCopyTextureInfo, *const Extent3D) callconv(.c) void,
    commandEncoderRelease: *const fn (CommandEncoder) callconv(.c) void,
    commandBufferRelease: *const fn (CommandBuffer) callconv(.c) void,
    queueSubmit: *const fn (Queue, usize, [*]const CommandBuffer) callconv(.c) void,
    queueWriteBuffer: *const fn (Queue, Buffer, u64, *const anyopaque, usize) callconv(.c) void,
    queueWriteTexture: *const fn (Queue, *const TexelCopyTextureInfo, *const anyopaque, usize, *const TexelCopyBufferLayout, *const Extent3D) callconv(.c) void,
    bufferMapAsync: *const fn (Buffer, Flags, usize, usize, BufferMapCallbackInfo) callconv(.c) Future,
    bufferGetConstMappedRange: *const fn (Buffer, usize, usize) callconv(.c) ?*const anyopaque,
    bufferUnmap: *const fn (Buffer) callconv(.c) void,
    bufferRelease: *const fn (Buffer) callconv(.c) void,
    bufferDestroy: *const fn (Buffer) callconv(.c) void,
    textureRelease: *const fn (Texture) callconv(.c) void,
    textureDestroy: *const fn (Texture) callconv(.c) void,
    textureViewRelease: *const fn (TextureView) callconv(.c) void,
    bindGroupRelease: *const fn (BindGroup) callconv(.c) void,
    bindGroupLayoutRelease: *const fn (BindGroupLayout) callconv(.c) void,
    pipelineLayoutRelease: *const fn (PipelineLayout) callconv(.c) void,
    renderPipelineRelease: *const fn (RenderPipeline) callconv(.c) void,
    samplerRelease: *const fn (Sampler) callconv(.c) void,
    shaderModuleRelease: *const fn (ShaderModule) callconv(.c) void,
    deviceRelease: *const fn (Device) callconv(.c) void,
    adapterRelease: *const fn (Adapter) callconv(.c) void,
    adapterGetInfo: *const fn (Adapter, *AdapterInfo) callconv(.c) u32,
    adapterHasFeature: *const fn (Adapter, u32) callconv(.c) u32,
    adapterInfoFreeMembers: *const fn (AdapterInfo) callconv(.c) void,
    instanceRelease: *const fn (Instance) callconv(.c) void,
    queueRelease: *const fn (Queue) callconv(.c) void,

    pub fn load(path: []const u8) !Api {
        var lib = try dynlib.DynLib.open(path);
        errdefer lib.close();
        var api: Api = undefined;
        api.lib = lib;
        const names = .{
            .{ "createInstance", "wgpuCreateInstance" },
            .{ "instanceCreateSurface", "wgpuInstanceCreateSurface" },
            .{ "instanceRequestAdapter", "wgpuInstanceRequestAdapter" },
            .{ "instanceProcessEvents", "wgpuInstanceProcessEvents" },
            .{ "adapterRequestDevice", "wgpuAdapterRequestDevice" },
            .{ "deviceGetQueue", "wgpuDeviceGetQueue" },
            .{ "surfaceConfigure", "wgpuSurfaceConfigure" },
            .{ "surfaceGetCapabilities", "wgpuSurfaceGetCapabilities" },
            .{ "surfaceCapabilitiesFreeMembers", "wgpuSurfaceCapabilitiesFreeMembers" },
            .{ "surfaceGetCurrentTexture", "wgpuSurfaceGetCurrentTexture" },
            .{ "surfacePresent", "wgpuSurfacePresent" },
            .{ "surfaceRelease", "wgpuSurfaceRelease" },
            .{ "deviceCreateShaderModule", "wgpuDeviceCreateShaderModule" },
            .{ "deviceCreateBuffer", "wgpuDeviceCreateBuffer" },
            .{ "deviceCreateTexture", "wgpuDeviceCreateTexture" },
            .{ "textureCreateView", "wgpuTextureCreateView" },
            .{ "deviceCreateSampler", "wgpuDeviceCreateSampler" },
            .{ "deviceCreateBindGroupLayout", "wgpuDeviceCreateBindGroupLayout" },
            .{ "deviceCreateBindGroup", "wgpuDeviceCreateBindGroup" },
            .{ "deviceCreatePipelineLayout", "wgpuDeviceCreatePipelineLayout" },
            .{ "deviceCreateRenderPipeline", "wgpuDeviceCreateRenderPipeline" },
            .{ "deviceCreateCommandEncoder", "wgpuDeviceCreateCommandEncoder" },
            .{ "commandEncoderBeginRenderPass", "wgpuCommandEncoderBeginRenderPass" },
            .{ "renderPassSetPipeline", "wgpuRenderPassEncoderSetPipeline" },
            .{ "renderPassSetBindGroup", "wgpuRenderPassEncoderSetBindGroup" },
            .{ "renderPassSetScissorRect", "wgpuRenderPassEncoderSetScissorRect" },
            .{ "renderPassDraw", "wgpuRenderPassEncoderDraw" },
            .{ "renderPassEnd", "wgpuRenderPassEncoderEnd" },
            .{ "renderPassRelease", "wgpuRenderPassEncoderRelease" },
            .{ "commandEncoderFinish", "wgpuCommandEncoderFinish" },
            .{ "commandEncoderCopyTextureToBuffer", "wgpuCommandEncoderCopyTextureToBuffer" },
            .{ "commandEncoderCopyTextureToTexture", "wgpuCommandEncoderCopyTextureToTexture" },
            .{ "commandEncoderRelease", "wgpuCommandEncoderRelease" },
            .{ "commandBufferRelease", "wgpuCommandBufferRelease" },
            .{ "queueSubmit", "wgpuQueueSubmit" },
            .{ "queueWriteBuffer", "wgpuQueueWriteBuffer" },
            .{ "queueWriteTexture", "wgpuQueueWriteTexture" },
            .{ "bufferMapAsync", "wgpuBufferMapAsync" },
            .{ "bufferGetConstMappedRange", "wgpuBufferGetConstMappedRange" },
            .{ "bufferUnmap", "wgpuBufferUnmap" },
            .{ "bufferRelease", "wgpuBufferRelease" },
            .{ "bufferDestroy", "wgpuBufferDestroy" },
            .{ "textureRelease", "wgpuTextureRelease" },
            .{ "textureDestroy", "wgpuTextureDestroy" },
            .{ "textureViewRelease", "wgpuTextureViewRelease" },
            .{ "bindGroupRelease", "wgpuBindGroupRelease" },
            .{ "bindGroupLayoutRelease", "wgpuBindGroupLayoutRelease" },
            .{ "pipelineLayoutRelease", "wgpuPipelineLayoutRelease" },
            .{ "renderPipelineRelease", "wgpuRenderPipelineRelease" },
            .{ "samplerRelease", "wgpuSamplerRelease" },
            .{ "shaderModuleRelease", "wgpuShaderModuleRelease" },
            .{ "deviceRelease", "wgpuDeviceRelease" },
            .{ "adapterRelease", "wgpuAdapterRelease" },
            .{ "adapterGetInfo", "wgpuAdapterGetInfo" },
            .{ "adapterHasFeature", "wgpuAdapterHasFeature" },
            .{ "adapterInfoFreeMembers", "wgpuAdapterInfoFreeMembers" },
            .{ "instanceRelease", "wgpuInstanceRelease" },
            .{ "queueRelease", "wgpuQueueRelease" },
        };
        inline for (names) |n| {
            @field(api, n[0]) = api.lib.lookup(@FieldType(Api, n[0]), n[1]) orelse {
                std.log.err("webgpu: missing symbol {s}", .{n[1]});
                return error.MissingSymbol;
            };
        }
        return api;
    }
};

// SwapChainMTL in electrobun-dawn 0.2.7 calls [drawable present] directly. Only
// *scheduled* writes participate in that call, even with asynchronous
// presentation. See #662. Use the Metal interop hook in dawn/native/MetalBackend.h
// instead of waiting for GPU completion on the event thread.
const Metal = struct {
    const supported = builtin.os.tag == .macos and (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64);
    const backend = 0x05; // WGPUBackendType_Metal

    // Exported C++ free function void dawn::native::metal::WaitForCommandsToBeScheduled(WGPUDevice).
    // Both supported Darwin ABIs pass this single opaque pointer as in C.
    const Wait = *const fn (Device) callconv(.c) void;
    const symbol = "_ZN4dawn6native5metal28WaitForCommandsToBeScheduledEP14WGPUDeviceImpl";

    fn isMetal(api: *const Api, adapter: Adapter) bool {
        var info = AdapterInfo{};
        if (api.adapterGetInfo(adapter, &info) != status_success) return false;
        defer api.adapterInfoFreeMembers(info);
        return info.backend_type == backend;
    }

    fn lookup(api: *const Api) ?Wait {
        // dlsym can also search dependencies. Never pass a device from a
        // wrapper or another WebGPU implementation to Dawn's backend cast.
        const wait = api.lib.lookup(Wait, symbol) orelse return null;
        var image: std.c.dl_info = undefined;
        if (std.c.dladdr(@ptrCast(wait), &image) == 0 or
            !std.mem.eql(u8, std.fs.path.basename(std.mem.span(image.fname)), defaultLibraryPath())) return null;
        inline for (.{
            api.createInstance,        api.instanceRequestAdapter,   api.adapterGetInfo,
            api.adapterRequestDevice,  api.deviceGetQueue,           api.queueSubmit,
            api.instanceCreateSurface, api.surfaceGetCurrentTexture, api.surfacePresent,
        }) |entry| {
            var owner: std.c.dl_info = undefined;
            if (std.c.dladdr(@ptrCast(entry), &owner) == 0 or owner.fbase != image.fbase) return null;
        }
        return wait;
    }
};

// AllowProcessEvents callbacks can arrive on another polling thread or at
// instance shutdown, even after our bounded wait returned. The waiter and
// callback own one reference each. A late handle belongs to the last owner.
// Copy just its release function so no callback borrows the Api or Context.
fn Pending(comptime T: type) type {
    return struct {
        const Self = @This();
        const Release = if (T == void) void else *const fn (T) callconv(.c) void;
        const allocator = if (builtin.is_test) std.testing.allocator else std.heap.c_allocator;

        refs: std.atomic.Value(u8) = .init(2),
        done: std.atomic.Value(bool) = .init(false),
        success: bool = false,
        value: ?T = null,
        release: Release,

        fn create(release: Release) !*Self {
            const self = try allocator.create(Self);
            self.* = .{ .release = release };
            return self;
        }

        fn unref(self: *Self) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            if (T != void) {
                if (self.value) |handle| self.release(handle);
            }
            allocator.destroy(self);
        }

        fn finish(self: *Self, status: u32, value: ?T) void {
            self.value = value;
            self.success = status == request_status_success;
            self.done.store(true, .release);
            self.unref();
        }

        fn wait(self: *Self, api: *const Api, instance: Instance, limit: usize) error{Timeout}!?T {
            defer self.unref();
            var polls: usize = 0;
            while (!self.done.load(.acquire) and polls < limit) : (polls += 1) api.instanceProcessEvents(instance);
            if (!self.done.load(.acquire)) return error.Timeout;
            if (!self.success) return null;
            const result = self.value;
            self.value = null;
            return result;
        }
    };
}

/// A device + queue, created synchronously.
pub const Context = struct {
    api: *const Api,
    instance: Instance,
    adapter: Adapter,
    device: Device,
    queue: Queue,
    metal_wait: if (Metal.supported) ?Metal.Wait else void = if (Metal.supported) null else {},

    /// After the last submission writing the drawable, before handing it to
    /// Core Animation. Never wait on an idle frame or an offscreen render.
    pub fn presentSurface(ctx: *const Context, surface: Surface) u32 {
        if (Metal.supported) {
            if (ctx.metal_wait) |wait| wait(ctx.device);
        }
        return ctx.api.surfacePresent(surface);
    }

    fn onAdapter(status: u32, adapter: ?Adapter, message: StringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const req: *Pending(Adapter) = @ptrCast(@alignCast(ud1.?));
        if (status != request_status_success and status != request_status_cancelled) logMessage("adapter request failed", message);
        req.finish(status, adapter);
    }

    fn onDevice(status: u32, device: ?Device, message: StringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const req: *Pending(Device) = @ptrCast(@alignCast(ud1.?));
        if (status != request_status_success and status != request_status_cancelled) logMessage("device request failed", message);
        req.finish(status, device);
    }

    fn onMap(status: u32, _: StringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const req: *Pending(void) = @ptrCast(@alignCast(ud1.?));
        req.finish(status, {});
    }

    /// Unmap after reading. A timeout leaves the asynchronous request alive,
    /// so the caller must unmap or destroy that buffer before reuse.
    pub fn mapRead(ctx: *const Context, buffer: Buffer, size: usize) !void {
        const req = try Pending(void).create({});
        _ = ctx.api.bufferMapAsync(buffer, map_mode_read, 0, size, .{ .callback = onMap, .userdata1 = req });
        const mapped = req.wait(ctx.api, ctx.instance, 1_000_000) catch return error.MapTimeout;
        if (mapped == null) return error.Map;
    }

    fn onError(device: *const ?Device, kind: u32, message: StringView, ud1: ?*anyopaque, ud2: ?*anyopaque) callconv(.c) void {
        _ = device;
        _ = ud1;
        _ = ud2;
        std.log.err("webgpu error {d}", .{kind});
        logMessage("webgpu", message);
    }

    pub fn create(api: *const Api, compatible: ?Surface) !Context {
        const instance = api.createInstance(null) orelse return error.NoInstance;
        errdefer api.instanceRelease(instance);
        return createWithInstance(api, instance, compatible);
    }

    /// Log the adapter and backend Dawn picked (once per process, at info level).
    pub fn logAdapter(ctx: *const Context) void {
        var info = AdapterInfo{};
        if (ctx.api.adapterGetInfo(ctx.adapter, &info) != status_success) return;
        defer ctx.api.adapterInfoFreeMembers(info);
        const backends = [_][]const u8{ "undefined", "null", "webgpu", "d3d11", "d3d12", "metal", "vulkan", "opengl", "opengles" };
        const backend = if (info.backend_type < backends.len) backends[info.backend_type] else "?";
        std.log.info("webgpu adapter: {s} ({s}) backend={s} type={d}", .{ viewString(info.device), viewString(info.description), backend, info.adapter_type });
    }

    /// The caller keeps ownership of the instance that created this surface.
    pub fn createWithInstance(api: *const Api, instance: Instance, surface: ?Surface) !Context {
        const adapter_req = try Pending(Adapter).create(api.adapterRelease);
        const opts = RequestAdapterOptions{ .power_preference = power_low, .compatible_surface = surface };
        _ = api.instanceRequestAdapter(instance, &opts, .{ .callback = onAdapter, .userdata1 = adapter_req });
        const adapter = (adapter_req.wait(api, instance, 100_000) catch null) orelse return error.NoAdapter;
        errdefer api.adapterRelease(adapter);
        // optional features the host uses when the adapter has them
        var features: [windows_composition_features.len]u32 = undefined;
        var feature_count: usize = 0;
        if (@import("builtin").os.tag == .windows) {
            for (windows_composition_features) |f| if (api.adapterHasFeature(adapter, f) != 0) {
                features[feature_count] = f;
                feature_count += 1;
            };
        }
        const desc = DeviceDescriptor{ .uncaptured_error = .{ .callback = onError }, .required_feature_count = feature_count, .required_features = &features };
        const device_req = try Pending(Device).create(api.deviceRelease);
        _ = api.adapterRequestDevice(adapter, &desc, .{ .callback = onDevice, .userdata1 = device_req });
        const device = (device_req.wait(api, instance, 100_000) catch null) orelse return error.NoDevice;
        var ctx = Context{ .api = api, .instance = instance, .adapter = adapter, .device = device, .queue = api.deviceGetQueue(device) };
        if (Metal.supported and surface != null and Metal.isMetal(api, adapter)) ctx.metal_wait = Metal.lookup(api);
        return ctx;
    }
};

fn viewString(sv: StringView) []const u8 {
    const d = sv.data orelse return "";
    const len = if (sv.length == std.math.maxInt(usize)) std.mem.len(@as([*:0]const u8, @ptrCast(d))) else sv.length;
    return d[0..len];
}

fn logMessage(prefix: []const u8, m: StringView) void {
    if (m.data) |d| {
        const len = if (m.length == std.math.maxInt(usize)) std.mem.len(@as([*:0]const u8, @ptrCast(d))) else m.length;
        std.log.err("{s}: {s}", .{ prefix, d[0..len] });
    } else std.log.err("{s}", .{prefix});
}

pub fn defaultLibraryPath() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "libwebgpu_dawn.dylib",
        .windows => "webgpu_dawn.dll",
        else => "libwebgpu_dawn.so",
    };
}

test "Dawn requests handle shutdown, late completion, borrowed instances and map failures" {
    const Driver = struct {
        var current: *@This() = undefined;
        delay: enum { adapter, device, none } = .adapter,
        pending_adapter: ?RequestAdapterCallbackInfo = null,
        pending_device: ?RequestDeviceCallbackInfo = null,
        pending_map: ?struct { buffer: Buffer, cb: BufferMapCallbackInfo } = null,
        map_status: ?u32 = null,
        instances_released: usize = 0,
        adapters_released: usize = 0,
        devices_released: usize = 0,

        fn instance(_: ?*const InstanceDescriptor) callconv(.c) ?Instance {
            return @ptrCast(current);
        }
        fn shutdown(_: Instance) callconv(.c) void {
            current.instances_released += 1;
            if (current.pending_adapter) |cb| {
                current.pending_adapter = null;
                cb.callback.?(request_status_cancelled, null, .{}, cb.userdata1, cb.userdata2);
            }
        }
        fn requestAdapter(_: Instance, _: ?*const RequestAdapterOptions, cb: RequestAdapterCallbackInfo) callconv(.c) Future {
            if (current.delay == .adapter) {
                current.pending_adapter = cb;
            } else cb.callback.?(request_status_success, @ptrCast(current), .{}, cb.userdata1, cb.userdata2);
            return .{ .id = 1 };
        }
        fn requestDevice(_: Adapter, _: ?*const DeviceDescriptor, cb: RequestDeviceCallbackInfo) callconv(.c) Future {
            if (current.delay == .device) {
                current.pending_device = cb;
            } else cb.callback.?(request_status_success, @ptrCast(current), .{}, cb.userdata1, cb.userdata2);
            return .{ .id = 2 };
        }
        fn map(buffer: Buffer, _: Flags, _: usize, _: usize, cb: BufferMapCallbackInfo) callconv(.c) Future {
            if (current.map_status) |status| {
                // Complete the timed-out request while the new one is
                // pending. Their opposite results must stay independent.
                const old = current.pending_map.?;
                current.pending_map = null;
                std.debug.assert(old.buffer != buffer and old.cb.userdata1 != cb.userdata1);
                const previous_status = if (status == map_status_success) request_status_cancelled else map_status_success;
                old.cb.callback.?(previous_status, .{}, old.cb.userdata1, old.cb.userdata2);
                cb.callback.?(status, .{}, cb.userdata1, cb.userdata2);
            } else current.pending_map = .{ .buffer = buffer, .cb = cb };
            return .{ .id = 3 };
        }
        fn releaseAdapter(_: Adapter) callconv(.c) void {
            current.adapters_released += 1;
        }
        fn releaseDevice(_: Device) callconv(.c) void {
            current.devices_released += 1;
        }
        fn poll(_: Instance) callconv(.c) void {}
        fn hasFeature(_: Adapter, _: u32) callconv(.c) u32 {
            return 0;
        }
        fn queue(_: Device) callconv(.c) Queue {
            return @ptrCast(current);
        }
        fn finishAdapter(cb: RequestAdapterCallbackInfo) void {
            cb.callback.?(request_status_success, @ptrCast(current), .{}, cb.userdata1, cb.userdata2);
        }
    };
    const t = std.testing;
    var h = Driver{};
    Driver.current = &h;
    defer Driver.current = undefined;
    var api: Api = undefined;
    api.createInstance = Driver.instance;
    api.instanceRelease = Driver.shutdown;
    api.instanceRequestAdapter = Driver.requestAdapter;
    api.adapterRequestDevice = Driver.requestDevice;
    api.adapterHasFeature = Driver.hasFeature;
    api.adapterRelease = Driver.releaseAdapter;
    api.deviceRelease = Driver.releaseDevice;
    api.deviceGetQueue = Driver.queue;
    api.instanceProcessEvents = Driver.poll;
    api.bufferMapAsync = Driver.map;

    // On timeout, an owned instance can cancel during release. A borrowed
    // instance can still deliver the result on another thread.
    try t.expectError(error.NoAdapter, Context.create(&api, null));
    try t.expect(h.instances_released == 1 and h.pending_adapter == null);
    const borrowed = api.createInstance(null).?;
    try t.expectError(error.NoAdapter, Context.createWithInstance(&api, borrowed, null));
    const worker = try std.Thread.spawn(.{}, Driver.finishAdapter, .{h.pending_adapter.?});
    worker.join();
    h.pending_adapter = null;
    try t.expectEqual(1, h.adapters_released);
    h.delay = .device;
    try t.expectError(error.NoDevice, Context.createWithInstance(&api, borrowed, null));
    try t.expectEqual(2, h.adapters_released);
    const late = h.pending_device.?;
    late.callback.?(request_status_success, @ptrCast(&h), .{}, late.userdata1, late.userdata2);
    try t.expectEqual(1, h.devices_released);
    h.delay = .none;
    const ctx = try Context.createWithInstance(&api, borrowed, null);
    try t.expect(h.instances_released == 1 and h.adapters_released == 2 and h.devices_released == 1);

    var buffers: [4]u8 = undefined;
    for ([_]u32{ map_status_success, request_status_cancelled }, 0..) |status, i| {
        h.map_status = null;
        try t.expectError(error.MapTimeout, ctx.mapRead(@ptrCast(&buffers[2 * i]), 256));
        h.map_status = status;
        const next: Buffer = @ptrCast(&buffers[2 * i + 1]);
        if (status == map_status_success) {
            try ctx.mapRead(next, 256);
        } else try t.expectError(error.Map, ctx.mapRead(next, 256));
        try t.expect(h.pending_map == null);
    }
}

test "Dawn Metal schedules each drawable before present and preserves the ordinary surface path" {
    const Trace = struct {
        calls: u32 = 0,
        fn schedule(device: Device) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(device));
            self.calls = self.calls * 10 + 1;
        }
        fn present(surface: Surface) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(surface));
            self.calls = self.calls * 10 + 2;
            return 17;
        }
    };
    var trace = Trace{};
    var api: Api = undefined;
    api.surfacePresent = Trace.present;
    var ctx = Context{ .api = &api, .device = @ptrCast(&trace), .adapter = undefined, .instance = undefined, .queue = undefined };
    try std.testing.expectEqual(17, ctx.presentSurface(@ptrCast(&trace)));
    try std.testing.expectEqual(2, trace.calls);
    if (Metal.supported) {
        trace.calls = 0;
        ctx.metal_wait = Trace.schedule;
        for (0..2) |_| try std.testing.expectEqual(17, ctx.presentSurface(@ptrCast(&trace)));
        try std.testing.expectEqual(1212, trace.calls);
    }
}

test "Dawn Metal rejects failed adapter queries and non-Metal backends" {
    const Probe = struct {
        backend: u32 = 0,
        status: u32 = status_success,
        var freed: u32 = 0;
        fn info(adapter: Adapter, out: *AdapterInfo) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(adapter));
            out.backend_type = self.backend;
            return self.status;
        }
        fn free(_: AdapterInfo) callconv(.c) void {
            freed += 1;
        }
    };
    var api: Api = undefined;
    api.adapterGetInfo = Probe.info;
    api.adapterInfoFreeMembers = Probe.free;
    var probe = Probe{ .backend = 6 }; // Vulkan
    try std.testing.expect(!Metal.isMetal(&api, @ptrCast(&probe)));
    probe.backend = 5;
    try std.testing.expect(Metal.isMetal(&api, @ptrCast(&probe)));
    probe.status = 2;
    try std.testing.expect(!Metal.isMetal(&api, @ptrCast(&probe)));
    try std.testing.expectEqual(2, Probe.freed);
}

test "Dawn Metal permits libraries without the optional hook" {
    if (!Metal.supported) return error.SkipZigTest;
    var missing: Api = undefined;
    missing.lib = try dynlib.DynLib.open("/usr/lib/libSystem.B.dylib");
    defer missing.lib.close();
    try std.testing.expect(Metal.lookup(&missing) == null);
}

test "Dawn Metal scheduling requires an export from the device's own library" {
    if (!Metal.supported) return error.SkipZigTest;
    const path = std.c.getenv("ELECTROBUN_UI_TEST_DAWN") orelse return error.SkipZigTest;
    var api = try Api.load(std.mem.span(path));
    defer api.lib.close();
    try std.testing.expect(Metal.lookup(&api) != null);
    api.adapterRequestDevice = struct {
        fn other(_: Adapter, _: ?*const DeviceDescriptor, _: RequestDeviceCallbackInfo) callconv(.c) Future {
            unreachable;
        }
    }.other;
    try std.testing.expect(Metal.lookup(&api) == null);
}
