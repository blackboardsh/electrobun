#pragma once

// Deliberately local to each fixture, including when loaded as a test library.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "wgpu_cube.h"
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>
#include <string>
#include <thread>

namespace electrobun::cube::fake {
namespace {
constexpr Frame frame{640, 480, 0.25f, 0.75f, 1.0f};
constexpr size_t vertexCount = 36, stride = 7;
constexpr size_t vertexBytes = vertexCount * stride * sizeof(float);
constexpr auto optimal = WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal;
const auto ui = std::this_thread::get_id();
thread_local bool inCallback = false;
std::atomic<unsigned> releaseCount{0};

unsigned releases() {
    return releaseCount.load(std::memory_order_acquire);
}

// A late result may be retired on a different thread. This fixture also
// runs in a separate DLL, so it cannot inspect the wrapper's cleanup queue.
void awaitRelease(unsigned expected) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (releases() < expected && std::chrono::steady_clock::now() < deadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    assert(releases() == expected);
}

// Keep dead handles addressable so a second release or use after retirement
// fails deterministically, even if the next session creates the same object.
struct Object {
    bool live, transient;
    std::string shader;
};

struct Fake {
    void (*beforeSurfaceCreate)(const WGPUSurfaceDescriptor*) = nullptr;
    void (*beforeAdapterRequest)() = nullptr;
    void (*beforePresent)() = nullptr;
    void (*beforeSurfaceRelease)() = nullptr;
    std::deque<Object> objects;
    std::string reject, missing;
    int rejectAt = 1;
    bool rejectHit = false;
    bool delayAdapter = false, delayDevice = false;
    bool badAdapter = false, badDevice = false, badCaps = false, emptyCaps = false, badPresent = false;
    WGPUTextureFormat format = WGPUTextureFormat_RGBA8Unorm;
    WGPURequestAdapterCallbackInfo adapter{};
    WGPURequestDeviceCallbackInfo device{};
    WGPUSurfaceGetCurrentTextureStatus acquisition = optimal;
    int capabilities = 0, configurations = 0, draws = 0, submissions = 0, presentations = 0;
    bool configured = false;
    uint32_t width = 0, height = 0;
    WGPUCompositeAlphaMode alpha{};
    std::string pipeline;
    float vertices[vertexCount * stride]{};
} gpu;

template<class T> T create(const char* name, bool transient = false) {
    if (gpu.reject == name && --gpu.rejectAt == 0) {
        gpu.rejectHit = true;
        return nullptr;
    }
    gpu.objects.push_back({true, transient, {}});
    return reinterpret_cast<T>(&gpu.objects.back());
}

Object& live(void* value) {
    auto* object = static_cast<Object*>(value);
    assert(object && object->live);
    return *object;
}

void checkHandles(bool stopped = false) {
    assert(gpu.capabilities == 0);
    for (const auto& object : gpu.objects)
        if (stopped || object.transient) assert(!object.live);
    if (stopped) assert(!gpu.configured);
}

void deliverAdapter() {
    const auto callback = gpu.adapter;
    gpu.adapter = {};
    auto adapter = create<WGPUAdapter>("adapter");
    assert(callback.callback && !inCallback);
    inCallback = true;
    callback.callback(adapter && !gpu.badAdapter ? WGPURequestAdapterStatus_Success : WGPURequestAdapterStatus_Error,
                      adapter, {}, callback.userdata1, callback.userdata2);
    inCallback = false;
}

void deliverDevice() {
    const auto callback = gpu.device;
    gpu.device = {};
    auto device = create<WGPUDevice>("device");
    assert(callback.callback && !inCallback);
    inCallback = true;
    callback.callback(device && !gpu.badDevice ? WGPURequestDeviceStatus_Success : WGPURequestDeviceStatus_Error,
                      device, {}, callback.userdata1, callback.userdata2);
    inCallback = false;
}

// Checking the callback types against the installed header catches signature
// mismatches before routing them through the same dynamic lookup as the app.
template<class T> WGPUProc proc(T typed) {
    WGPUProc result;
    static_assert(sizeof(result) == sizeof(typed));
    std::memcpy(&result, &typed, sizeof(result));
    return result;
}

WGPUProc lookup(const char* name) {
    if (gpu.missing == name) return nullptr;
#define API(fn, ...) if (!std::strcmp(name, "wgpu" #fn)) return proc<WGPUProc##fn>(__VA_ARGS__)
#define RELEASE(type) API(type##Release, [](WGPU##type value) { \
    assert(!inCallback); \
    live(value).live = false; \
    releaseCount.fetch_add(1, std::memory_order_release); \
})
    RELEASE(Instance);
    API(SurfaceRelease, [](WGPUSurface surface) {
        assert(!inCallback);
        if (gpu.beforeSurfaceRelease) gpu.beforeSurfaceRelease();
        live(surface).live = false;
        releaseCount.fetch_add(1, std::memory_order_release);
    });
    RELEASE(Adapter);
    RELEASE(Device);
    RELEASE(Queue);
    RELEASE(ShaderModule);
    RELEASE(RenderPipeline);
    RELEASE(Buffer);
    RELEASE(Texture);
    RELEASE(TextureView);
    RELEASE(CommandEncoder);
    RELEASE(RenderPassEncoder);
    RELEASE(CommandBuffer);
#undef RELEASE

    API(CreateInstance, [](const WGPUInstanceDescriptor*) {
        return create<WGPUInstance>("instance");
    });
    API(InstanceCreateSurface, [](WGPUInstance instance, const WGPUSurfaceDescriptor* desc) {
        live(instance);
        assert(desc);
        if (gpu.beforeSurfaceCreate) gpu.beforeSurfaceCreate(desc);
        return create<WGPUSurface>("surface");
    });
    API(InstanceRequestAdapter, [](WGPUInstance instance, const WGPURequestAdapterOptions* options,
                                  WGPURequestAdapterCallbackInfo callback) {
        live(instance);
        live(options->compatibleSurface);
        assert(!gpu.adapter.callback);
        if (gpu.beforeAdapterRequest) gpu.beforeAdapterRequest();
        gpu.adapter = callback;
        if (!gpu.delayAdapter) deliverAdapter();
        return WGPUFuture{1};
    });
    API(AdapterRequestDevice, [](WGPUAdapter adapter, const WGPUDeviceDescriptor*,
                                WGPURequestDeviceCallbackInfo callback) {
        assert(std::this_thread::get_id() == ui);
        live(adapter);
        assert(!gpu.device.callback);
        gpu.device = callback;
        if (!gpu.delayDevice) deliverDevice();
        return WGPUFuture{2};
    });
    API(DeviceGetQueue, [](WGPUDevice device) {
        live(device);
        return create<WGPUQueue>("queue");
    });
    API(SurfaceGetCapabilities, [](WGPUSurface surface, WGPUAdapter adapter, WGPUSurfaceCapabilities* caps) {
        live(surface);
        live(adapter);
        static constexpr WGPUCompositeAlphaMode modes[] = {
            WGPUCompositeAlphaMode_Premultiplied, WGPUCompositeAlphaMode_Opaque,
        };
        caps->formatCount = gpu.emptyCaps ? 0 : 1;
        caps->formats = &gpu.format;
        caps->alphaModeCount = 2;
        caps->alphaModes = modes;
        ++gpu.capabilities;
        return gpu.badCaps ? WGPUStatus_Error : WGPUStatus_Success;
    });
    API(SurfaceCapabilitiesFreeMembers, [](WGPUSurfaceCapabilities caps) {
        assert(caps.formats == &gpu.format && gpu.capabilities > 0);
        --gpu.capabilities;
    });
    API(SurfaceConfigure, [](WGPUSurface surface, const WGPUSurfaceConfiguration* config) {
        assert(std::this_thread::get_id() == ui);
        live(surface);
        live(config->device);
        assert(config->format == gpu.format && config->width && config->height);
        gpu.width = config->width;
        gpu.height = config->height;
        gpu.alpha = config->alphaMode;
        gpu.configured = true;
        ++gpu.configurations;
    });
    API(SurfaceUnconfigure, [](WGPUSurface surface) {
        live(surface);
        gpu.configured = false;
    });
    API(DeviceCreateShaderModule, [](WGPUDevice device, const WGPUShaderModuleDescriptor* desc) {
        live(device);
        assert(desc->nextInChain && desc->nextInChain->sType == WGPUSType_ShaderSourceWGSL);
        auto code = reinterpret_cast<const WGPUShaderSourceWGSL*>(desc->nextInChain)->code;
        auto shader = create<WGPUShaderModule>("shader", true);
        if (shader) live(shader).shader.assign(code.data, code.length == WGPU_STRLEN ? std::strlen(code.data) : code.length);
        return shader;
    });
    API(DeviceCreateRenderPipeline, [](WGPUDevice device, const WGPURenderPipelineDescriptor* desc) {
        live(device);
        assert(desc->vertex.bufferCount == 1);
        const auto& layout = desc->vertex.buffers[0];
        assert(layout.arrayStride == stride * sizeof(float));
        assert(layout.attributeCount == 2 && layout.attributes[1].offset == 3 * sizeof(float));
        assert(desc->fragment && desc->fragment->targetCount == 1 && desc->fragment->targets[0].format == gpu.format);
        live(desc->vertex.module);
        auto& shader = live(desc->fragment->module).shader;
        auto result = create<WGPURenderPipeline>("pipeline");
        if (result) live(result).shader = shader;
        return result;
    });
    API(DeviceCreateBuffer, [](WGPUDevice device, const WGPUBufferDescriptor* desc) {
        live(device);
        assert(desc->size == vertexBytes && (desc->usage & WGPUBufferUsage_Vertex));
        return create<WGPUBuffer>("buffer");
    });
    API(QueueWriteBuffer, [](WGPUQueue queue, WGPUBuffer buffer, uint64_t offset, const void* data, size_t size) {
        live(queue);
        live(buffer);
        assert(offset == 0 && size == vertexBytes);
        std::memcpy(gpu.vertices, data, size);
    });
    API(SurfaceGetCurrentTexture, [](WGPUSurface surface, WGPUSurfaceTexture* result) {
        live(surface);
        assert(gpu.configured);
        result->status = gpu.acquisition;
        // A failed acquisition can still give the caller an owned texture.
        result->texture = create<WGPUTexture>("texture", true);
    });
    API(TextureCreateView, [](WGPUTexture texture, const WGPUTextureViewDescriptor*) {
        live(texture);
        return create<WGPUTextureView>("view", true);
    });
    API(DeviceCreateCommandEncoder, [](WGPUDevice device, const WGPUCommandEncoderDescriptor*) {
        live(device);
        return create<WGPUCommandEncoder>("encoder", true);
    });
    API(CommandEncoderBeginRenderPass, [](WGPUCommandEncoder encoder, const WGPURenderPassDescriptor* desc) {
        live(encoder);
        assert(desc->colorAttachmentCount == 1);
        live(desc->colorAttachments[0].view);
        return create<WGPURenderPassEncoder>("pass", true);
    });
    API(RenderPassEncoderSetPipeline, [](WGPURenderPassEncoder pass, WGPURenderPipeline pipeline) {
        live(pass);
        gpu.pipeline = live(pipeline).shader;
    });
    API(RenderPassEncoderSetVertexBuffer, [](WGPURenderPassEncoder pass, uint32_t slot,
                                           WGPUBuffer buffer, uint64_t offset, uint64_t size) {
        live(pass);
        live(buffer);
        assert(!slot && !offset && size == vertexBytes);
    });
    API(RenderPassEncoderDraw, [](WGPURenderPassEncoder pass, uint32_t count, uint32_t instances,
                                uint32_t first, uint32_t firstInstance) {
        live(pass);
        assert(count == vertexCount && instances == 1 && !first && !firstInstance);
        ++gpu.draws;
    });
    API(RenderPassEncoderEnd, [](WGPURenderPassEncoder pass) { live(pass); });
    API(CommandEncoderFinish, [](WGPUCommandEncoder encoder, const WGPUCommandBufferDescriptor*) {
        live(encoder);
        return create<WGPUCommandBuffer>("command", true);
    });
    API(QueueSubmit, [](WGPUQueue queue, size_t count, const WGPUCommandBuffer* commands) {
        live(queue);
        assert(count == 1);
        live(commands[0]);
        ++gpu.submissions;
    });
    API(SurfacePresent, [](WGPUSurface surface) {
        if (gpu.beforePresent) gpu.beforePresent();
        live(surface);
        assert(gpu.configured && gpu.submissions > gpu.presentations);
        ++gpu.presentations;
        return gpu.badPresent ? WGPUStatus_Error : WGPUStatus_Success;
    });
#undef API
    return nullptr;
}
} // namespace
} // namespace electrobun::cube::fake
