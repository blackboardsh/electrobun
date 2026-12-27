#pragma once

// Include in exactly one translation unit of a test Dawn library. The host
// resolves these symbols through its normal dynamic loader, including the
// platform ABI and the pinned Dawn header's signatures.
#if defined(_WIN32)
// The fake defines a subset of Dawn with dllexport. MSVC rejects redeclaring
// the undecorated function prototypes. Keep every WGPUProc typedef for type
// checking, and suppress just the direct declarations in the test DLL.
#define WGPU_SKIP_DECLARATIONS
#endif
#include "wgpu_cube_fake.h"
#if defined(_WIN32)
#undef WGPU_SKIP_DECLARATIONS
#endif

#if defined(_WIN32)
#define EB_CUBE_FAKE_EXPORT extern "C" __declspec(dllexport)
#else
#define EB_CUBE_FAKE_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace electrobun::cube::fake {
namespace {
template<class Proc> Proc resolve(const char* name) {
    WGPUProc raw = lookup(name);
    assert(raw);
    Proc typed;
    static_assert(sizeof(typed) == sizeof(raw));
    std::memcpy(&typed, &raw, sizeof(typed));
    return typed;
}
} // namespace
} // namespace electrobun::cube::fake

#define EB_CUBE_FORWARD(Name, Result, Params, Args) \
    EB_CUBE_FAKE_EXPORT Result wgpu##Name Params { \
        return electrobun::cube::fake::resolve<WGPUProc##Name>("wgpu" #Name) Args; \
    }
#define EB_CUBE_RELEASE(Type) EB_CUBE_FORWARD(Type##Release, void, (WGPU##Type value), (value))

EB_CUBE_FORWARD(CreateInstance, WGPUInstance, (const WGPUInstanceDescriptor* desc), (desc))
EB_CUBE_FORWARD(InstanceCreateSurface, WGPUSurface,
                (WGPUInstance instance, const WGPUSurfaceDescriptor* desc), (instance, desc))
EB_CUBE_FORWARD(InstanceRequestAdapter, WGPUFuture,
                (WGPUInstance instance, const WGPURequestAdapterOptions* options,
                 WGPURequestAdapterCallbackInfo callback), (instance, options, callback))
EB_CUBE_FORWARD(AdapterRequestDevice, WGPUFuture,
                (WGPUAdapter adapter, const WGPUDeviceDescriptor* desc, WGPURequestDeviceCallbackInfo callback),
                (adapter, desc, callback))
EB_CUBE_FORWARD(DeviceGetQueue, WGPUQueue, (WGPUDevice device), (device))
EB_CUBE_FORWARD(SurfaceGetCapabilities, WGPUStatus,
                (WGPUSurface surface, WGPUAdapter adapter, WGPUSurfaceCapabilities* caps), (surface, adapter, caps))
EB_CUBE_FORWARD(SurfaceCapabilitiesFreeMembers, void, (WGPUSurfaceCapabilities caps), (caps))
EB_CUBE_FORWARD(SurfaceConfigure, void,
                (WGPUSurface surface, const WGPUSurfaceConfiguration* config), (surface, config))
EB_CUBE_FORWARD(SurfaceGetCurrentTexture, void,
                (WGPUSurface surface, WGPUSurfaceTexture* texture), (surface, texture))
EB_CUBE_FORWARD(SurfacePresent, WGPUStatus, (WGPUSurface surface), (surface))
EB_CUBE_FORWARD(SurfaceUnconfigure, void, (WGPUSurface surface), (surface))
EB_CUBE_FORWARD(DeviceCreateShaderModule, WGPUShaderModule,
                (WGPUDevice device, const WGPUShaderModuleDescriptor* desc), (device, desc))
EB_CUBE_FORWARD(DeviceCreateRenderPipeline, WGPURenderPipeline,
                (WGPUDevice device, const WGPURenderPipelineDescriptor* desc), (device, desc))
EB_CUBE_FORWARD(DeviceCreateBuffer, WGPUBuffer,
                (WGPUDevice device, const WGPUBufferDescriptor* desc), (device, desc))
EB_CUBE_FORWARD(QueueWriteBuffer, void,
                (WGPUQueue queue, WGPUBuffer buffer, uint64_t offset, const void* data, size_t size),
                (queue, buffer, offset, data, size))
EB_CUBE_FORWARD(QueueSubmit, void,
                (WGPUQueue queue, size_t count, const WGPUCommandBuffer* commands), (queue, count, commands))
EB_CUBE_FORWARD(TextureCreateView, WGPUTextureView,
                (WGPUTexture texture, const WGPUTextureViewDescriptor* desc), (texture, desc))
EB_CUBE_FORWARD(DeviceCreateCommandEncoder, WGPUCommandEncoder,
                (WGPUDevice device, const WGPUCommandEncoderDescriptor* desc), (device, desc))
EB_CUBE_FORWARD(CommandEncoderBeginRenderPass, WGPURenderPassEncoder,
                (WGPUCommandEncoder encoder, const WGPURenderPassDescriptor* desc), (encoder, desc))
EB_CUBE_FORWARD(CommandEncoderFinish, WGPUCommandBuffer,
                (WGPUCommandEncoder encoder, const WGPUCommandBufferDescriptor* desc), (encoder, desc))
EB_CUBE_FORWARD(RenderPassEncoderSetPipeline, void,
                (WGPURenderPassEncoder pass, WGPURenderPipeline pipeline), (pass, pipeline))
EB_CUBE_FORWARD(RenderPassEncoderSetVertexBuffer, void,
                (WGPURenderPassEncoder pass, uint32_t slot, WGPUBuffer buffer, uint64_t offset, uint64_t size),
                (pass, slot, buffer, offset, size))
EB_CUBE_FORWARD(RenderPassEncoderDraw, void,
                (WGPURenderPassEncoder pass, uint32_t count, uint32_t instances, uint32_t first, uint32_t start),
                (pass, count, instances, first, start))
EB_CUBE_FORWARD(RenderPassEncoderEnd, void, (WGPURenderPassEncoder pass), (pass))

EB_CUBE_RELEASE(Instance)
EB_CUBE_RELEASE(Surface)
EB_CUBE_RELEASE(Adapter)
EB_CUBE_RELEASE(Device)
EB_CUBE_RELEASE(Queue)
EB_CUBE_RELEASE(ShaderModule)
EB_CUBE_RELEASE(RenderPipeline)
EB_CUBE_RELEASE(Buffer)
EB_CUBE_RELEASE(Texture)
EB_CUBE_RELEASE(TextureView)
EB_CUBE_RELEASE(CommandEncoder)
EB_CUBE_RELEASE(RenderPassEncoder)
EB_CUBE_RELEASE(CommandBuffer)

#undef EB_CUBE_RELEASE
#undef EB_CUBE_FORWARD
