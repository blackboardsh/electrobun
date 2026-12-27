//! A fake Dawn device for testing handle ownership. Every successful create
//! returns a unique pointer so a double release cannot hide a leak.
const std = @import("std");
const wgpu = @import("wgpu.zig");
const Probe = @This();
const Handle = struct {
    probe: *Probe,
    live: bool = true,
    destroyed: bool = false,
};

handles: [96]Handle = undefined,
fail_at: ?usize = null,
attempts: usize = 0,
live: usize = 0,

fn acquire(self: *Probe, comptime T: type) ?T {
    const index = self.attempts;
    self.attempts += 1;
    if (self.fail_at == index) return null;
    self.handles[index] = .{ .probe = self };
    self.live += 1;
    return @ptrCast(&self.handles[index]);
}

fn release(comptime T: type) *const fn (T) callconv(.c) void {
    return struct {
        fn drop(ptr: T) callconv(.c) void {
            const handle: *Handle = @ptrCast(@alignCast(ptr));
            std.debug.assert(handle.live);
            handle.live = false;
            handle.probe.live -= 1;
        }
    }.drop;
}

fn destroy(comptime T: type) *const fn (T) callconv(.c) void {
    return struct {
        fn mark(ptr: T) callconv(.c) void {
            const handle: *Handle = @ptrCast(@alignCast(ptr));
            std.debug.assert(handle.live and !handle.destroyed);
            handle.destroyed = true;
        }
    }.mark;
}

fn create(comptime T: type, comptime Desc: type) *const fn (wgpu.Device, Desc) callconv(.c) ?T {
    return struct {
        fn make(dev: wgpu.Device, _: Desc) callconv(.c) ?T {
            const probe: *Probe = @ptrCast(@alignCast(dev));
            return probe.acquire(T);
        }
    }.make;
}

fn createView(tex: wgpu.Texture, _: ?*const anyopaque) callconv(.c) ?wgpu.TextureView {
    const handle: *Handle = @ptrCast(@alignCast(tex));
    std.debug.assert(handle.live);
    return handle.probe.acquire(wgpu.TextureView);
}

fn createSurface(instance: wgpu.Instance, _: *const wgpu.SurfaceDescriptor) callconv(.c) ?wgpu.Surface {
    const probe: *Probe = @ptrCast(@alignCast(instance));
    return probe.acquire(wgpu.Surface);
}

fn noCapabilities(_: wgpu.Surface, _: wgpu.Adapter, _: *wgpu.SurfaceCapabilities) callconv(.c) u32 {
    return 0;
}

fn writeTexture(_: wgpu.Queue, _: *const wgpu.TexelCopyTextureInfo, _: *const anyopaque, _: usize, _: *const wgpu.TexelCopyBufferLayout, _: *const wgpu.Extent3D) callconv(.c) void {}

pub fn api() wgpu.Api {
    var a: wgpu.Api = undefined;
    a.instanceCreateSurface = createSurface;
    a.surfaceRelease = release(wgpu.Surface);
    a.surfaceGetCapabilities = noCapabilities;
    a.deviceCreateShaderModule = create(wgpu.ShaderModule, *const wgpu.ShaderModuleDescriptor);
    a.shaderModuleRelease = release(wgpu.ShaderModule);
    a.deviceCreateBindGroupLayout = create(wgpu.BindGroupLayout, *const wgpu.BindGroupLayoutDescriptor);
    a.bindGroupLayoutRelease = release(wgpu.BindGroupLayout);
    a.deviceCreatePipelineLayout = create(wgpu.PipelineLayout, *const wgpu.PipelineLayoutDescriptor);
    a.pipelineLayoutRelease = release(wgpu.PipelineLayout);
    a.deviceCreateRenderPipeline = create(wgpu.RenderPipeline, *const wgpu.RenderPipelineDescriptor);
    a.renderPipelineRelease = release(wgpu.RenderPipeline);
    a.deviceCreateSampler = create(wgpu.Sampler, ?*const wgpu.SamplerDescriptor);
    a.samplerRelease = release(wgpu.Sampler);
    a.deviceCreateBuffer = create(wgpu.Buffer, *const wgpu.BufferDescriptor);
    a.bufferDestroy = destroy(wgpu.Buffer);
    a.bufferRelease = release(wgpu.Buffer);
    a.deviceCreateTexture = create(wgpu.Texture, *const wgpu.TextureDescriptor);
    a.textureDestroy = destroy(wgpu.Texture);
    a.textureRelease = release(wgpu.Texture);
    a.textureCreateView = createView;
    a.textureViewRelease = release(wgpu.TextureView);
    a.deviceCreateBindGroup = create(wgpu.BindGroup, *const wgpu.BindGroupDescriptor);
    a.bindGroupRelease = release(wgpu.BindGroup);
    a.queueWriteTexture = writeTexture;
    return a;
}

pub fn context(self: *Probe, a: *const wgpu.Api) wgpu.Context {
    return .{ .api = a, .instance = @ptrCast(self), .adapter = @ptrCast(self), .device = @ptrCast(self), .queue = @ptrCast(self) };
}
