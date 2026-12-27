#include "wgpu_cube.h"

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <memory>
#include <new>
#include <utility>

#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::cube {

// Only the cube needs this complete set. Leave the library optional for
// applications using other renderers and resolve no symbols during a frame.
#define CUBE_PROCS(X) \
    X(CreateInstance) X(InstanceCreateSurface) X(InstanceRequestAdapter) X(InstanceRelease) \
    X(AdapterRequestDevice) X(AdapterRelease) X(DeviceGetQueue) X(DeviceRelease) \
    X(SurfaceGetCapabilities) X(SurfaceCapabilitiesFreeMembers) X(SurfaceConfigure) \
    X(SurfaceGetCurrentTexture) X(SurfacePresent) X(SurfaceUnconfigure) X(SurfaceRelease) \
    X(DeviceCreateShaderModule) X(ShaderModuleRelease) X(DeviceCreateRenderPipeline) X(RenderPipelineRelease) \
    X(DeviceCreateBuffer) X(BufferRelease) X(QueueWriteBuffer) X(QueueSubmit) X(QueueRelease) \
    X(TextureCreateView) X(TextureViewRelease) X(TextureRelease) \
    X(DeviceCreateCommandEncoder) X(CommandEncoderBeginRenderPass) X(CommandEncoderFinish) \
    X(CommandEncoderRelease) X(CommandBufferRelease) X(RenderPassEncoderSetPipeline) \
    X(RenderPassEncoderSetVertexBuffer) X(RenderPassEncoderDraw) X(RenderPassEncoderEnd) X(RenderPassEncoderRelease)

struct Procs {
#define DECLARE(name) WGPUProc##name name = nullptr;
    CUBE_PROCS(DECLARE)
#undef DECLARE

    bool load(Lookup lookup) {
#define RESOLVE(name) \
        name = reinterpret_cast<WGPUProc##name>(lookup("wgpu" #name)); \
        if (!name) return false;
        CUBE_PROCS(RESOLVE)
#undef RESOLVE
        return true;
    }
};
#undef CUBE_PROCS

// A spontaneous completion can arrive inline, on another thread, or after
// the corresponding window has gone away. Only the UI thread sees Session.
// The callback and the UI each leave once. The last one disposes of any
// handle the UI did not take, including an unexpected handle on failure.
template<typename Handle>
struct Request {
    using Release = void (*)(Handle);
    explicit Request(Release fn) : release(fn) {}

    const Release release;
    std::atomic<bool> ready{false};
    std::atomic<unsigned> owners{2};
    bool success = false;
    Handle handle = nullptr;

    void leave() {
        if (owners.fetch_sub(1, std::memory_order_acq_rel) == 1) {
            if (handle) release(handle);
            delete this;
        }
    }

    void complete(bool ok, Handle result) {
        handle = result;
        success = ok;
        ready.store(true, std::memory_order_release);
        leave();
    }

    static Handle consume(Request*& pending) {
        Request* request = std::exchange(pending, nullptr);
        Handle result = request->success ? std::exchange(request->handle, nullptr) : nullptr;
        request->leave();
        return result;
    }
};

using AdapterRequest = Request<WGPUAdapter>;
using DeviceRequest = Request<WGPUDevice>;
using Clock = std::chrono::steady_clock;

struct Session {
    Procs api;
    WGPUInstance instance = nullptr;
    WGPUSurface surface = nullptr;
    WGPUAdapter adapter = nullptr;
    WGPUDevice device = nullptr;
    WGPUQueue queue = nullptr;
    WGPURenderPipeline primary = nullptr;
    WGPURenderPipeline alternate = nullptr;
    WGPUBuffer vertices = nullptr;
    AdapterRequest* pendingAdapter = nullptr;
    DeviceRequest* pendingDevice = nullptr;
    Clock::time_point deadline;
    WGPUTextureFormat format = WGPUTextureFormat_Undefined;
    uint32_t width = 0, height = 0;
    unsigned misses = 0;
    float angle = 0.0f;
    bool preferOpaque = false;
    bool useAlternate = false;

    ~Session() {
        if (pendingDevice) pendingDevice->leave();
        if (pendingAdapter) pendingAdapter->leave();
        if (format != WGPUTextureFormat_Undefined) api.SurfaceUnconfigure(surface);
        if (vertices) api.BufferRelease(vertices);
        if (alternate) api.RenderPipelineRelease(alternate);
        if (primary) api.RenderPipelineRelease(primary);
        if (queue) api.QueueRelease(queue);
        if (surface) api.SurfaceRelease(surface);
        if (device) api.DeviceRelease(device);
        if (adapter) api.AdapterRelease(adapter);
        if (instance) api.InstanceRelease(instance);
    }

    bool requestDevice();
    bool configure(uint32_t w, uint32_t h);
    WGPURenderPipeline pipeline(const char* source, WGPUTextureFormat target);
    bool draw(const Frame& frame);
};

Session* start(Lookup lookup, const WGPUSurfaceDescriptor& descriptor, bool preferOpaque) {
    std::unique_ptr<Session> session(new (std::nothrow) Session);
    if (!session || !lookup || !session->api.load(lookup)) return nullptr;
    session->preferOpaque = preferOpaque;
    session->instance = session->api.CreateInstance(nullptr);
    if (!session->instance) return nullptr;
    session->surface = session->api.InstanceCreateSurface(session->instance, &descriptor);
    if (!session->surface) return nullptr;

    session->pendingAdapter = new (std::nothrow) AdapterRequest(session->api.AdapterRelease);
    if (!session->pendingAdapter) return nullptr;
    WGPURequestAdapterOptions options{};
    options.compatibleSurface = session->surface;
    WGPURequestAdapterCallbackInfo callback{};
    callback.mode = WGPUCallbackMode_AllowSpontaneous;
    callback.userdata1 = session->pendingAdapter;
    callback.callback = [](WGPURequestAdapterStatus status, WGPUAdapter result, WGPUStringView,
                           void* request, void*) {
        static_cast<AdapterRequest*>(request)->complete(status == WGPURequestAdapterStatus_Success, result);
    };
    session->deadline = Clock::now() + std::chrono::seconds(30);
    session->api.InstanceRequestAdapter(session->instance, &options, callback);
    return session.release();
}

bool Session::requestDevice() {
    pendingDevice = new (std::nothrow) DeviceRequest(api.DeviceRelease);
    if (!pendingDevice) return false;
    WGPUDeviceDescriptor descriptor{};
    descriptor.label = {"Electrobun WGPU Device", WGPU_STRLEN};
    descriptor.uncapturedErrorCallbackInfo.callback = [](WGPUDevice const*, WGPUErrorType type,
                                                         WGPUStringView message, void*, void*) {
        if (!message.data) return;
        const int length = message.length > 2048 ? 2048 : static_cast<int>(message.length);
        std::fprintf(stderr, "WGPU cube error %u: %.*s\n", static_cast<unsigned>(type), length, message.data);
    };
    WGPURequestDeviceCallbackInfo callback{};
    callback.mode = WGPUCallbackMode_AllowSpontaneous;
    callback.userdata1 = pendingDevice;
    callback.callback = [](WGPURequestDeviceStatus status, WGPUDevice result, WGPUStringView,
                           void* request, void*) {
        static_cast<DeviceRequest*>(request)->complete(status == WGPURequestDeviceStatus_Success, result);
    };
    deadline = Clock::now() + std::chrono::seconds(30);
    api.AdapterRequestDevice(adapter, &descriptor, callback);
    return true;
}

static const float kCubeVertices[] = {
    -0.5f,-0.5f, 0.5f,  0.5f,-0.5f, 0.5f,  0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f, 0.5f,  0.5f, 0.5f, 0.5f, -0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f, 0.5f,-0.5f,  0.5f, 0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f, 0.5f,-0.5f,  0.5f,-0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f,-0.5f, 0.5f, -0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f, 0.5f, 0.5f, -0.5f, 0.5f,-0.5f,
     0.5f,-0.5f,-0.5f,  0.5f, 0.5f,-0.5f,  0.5f, 0.5f, 0.5f,
     0.5f,-0.5f,-0.5f,  0.5f, 0.5f, 0.5f,  0.5f,-0.5f, 0.5f,
    -0.5f, 0.5f,-0.5f, -0.5f, 0.5f, 0.5f,  0.5f, 0.5f, 0.5f,
    -0.5f, 0.5f,-0.5f,  0.5f, 0.5f, 0.5f,  0.5f, 0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f,-0.5f,-0.5f,  0.5f,-0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f,-0.5f, 0.5f, -0.5f,-0.5f, 0.5f,
};

constexpr uint32_t vertexCount = sizeof(kCubeVertices) / (3 * sizeof(float));
constexpr size_t stride = 7;
using VertexData = float[vertexCount * stride];

// Project directly into the interleaved upload. Interaction and time stay
// per-vertex so the original shaders need no extra bind group or uniform.
static void project(float angle, const Frame& frame, VertexData& data) {
    const float sinY = std::sin(angle), cosY = std::cos(angle);
    const float sinX = std::sin(angle * 0.7f), cosX = std::cos(angle * 0.7f);
    for (uint32_t i = 0; i < vertexCount; ++i) {
        const float* src = kCubeVertices + i * 3;
        const float x = src[0] * cosY + src[2] * sinY;
        const float z = -src[0] * sinY + src[2] * cosY;
        const float y = src[1] * cosX - z * sinX;
        const float depth = src[1] * sinX + z * cosX + 2.5f;
        const float scale = 1.2f / depth;
        float* dst = data + i * stride;
        dst[0] = x * scale;
        dst[1] = y * scale;
        dst[2] = 0.0f;
        dst[3] = frame.mouseX;
        dst[4] = frame.mouseY;
        dst[5] = frame.mouseDown;
        dst[6] = angle * 1.5f;
    }
}

constexpr char shaderA[] = R"WGSL(
struct VSOut {
  @builtin(position) position : vec4<f32>,
};

@vertex
fn vs_main(@location(0) position: vec3<f32>) -> VSOut {
  var out: VSOut;
  out.position = vec4<f32>(position, 1.0);
  return out;
}

@fragment
fn fs_main() -> @location(0) vec4<f32> {
  return vec4<f32>(0.1, 0.9, 0.4, 1.0);
}
)WGSL";

constexpr char shaderB[] = R"WGSL(
struct VSOut {
  @builtin(position) position : vec4<f32>,
  @location(0) local_pos : vec3<f32>,
  @location(1) mouse_state : vec4<f32>,
};

@vertex
fn vs_main(
  @location(0) position: vec3<f32>,
  @location(1) mouse_state: vec4<f32>
) -> VSOut {
  var out: VSOut;
  out.position = vec4<f32>(position, 1.0);
  out.local_pos = position;
  out.mouse_state = mouse_state;
  return out;
}

@fragment
fn fs_main(
  @location(0) local_pos: vec3<f32>,
  @location(1) mouse_state: vec4<f32>
) -> @location(0) vec4<f32> {
  let cursor = vec2<f32>(mouse_state.x * 2.0 - 1.0, (1.0 - mouse_state.y) * 2.0 - 1.0);
  let dist = distance(local_pos.xy, cursor);
  let wave = 0.5 + 0.5 * sin(mouse_state.w * 3.0 - dist * 14.0);
  let pulse = select(wave, 1.0 - wave, mouse_state.z > 0.5);
  let base = vec3<f32>(0.25 + cursor.x * 0.35, 0.35 + cursor.y * 0.25, 0.75);
  let highlight = vec3<f32>(1.0, 0.45, 0.15);
  let color = max(mix(base, highlight, pulse), vec3<f32>(0.05));
  let alpha = 0.7 + 0.3 * pulse;
  return vec4<f32>(color, alpha);
}
)WGSL";

WGPURenderPipeline Session::pipeline(const char* source, WGPUTextureFormat target) {
    WGPUShaderSourceWGSL wgsl{};
    wgsl.chain.sType = WGPUSType_ShaderSourceWGSL;
    wgsl.code = {source, WGPU_STRLEN};
    WGPUShaderModuleDescriptor descriptor{};
    descriptor.nextInChain = &wgsl.chain;
    WGPUShaderModule shader = api.DeviceCreateShaderModule(device, &descriptor);
    if (!shader) return nullptr;

    WGPUVertexAttribute attributes[2]{};
    attributes[0].format = WGPUVertexFormat_Float32x3;
    attributes[1].format = WGPUVertexFormat_Float32x4;
    attributes[1].offset = 3 * sizeof(float);
    attributes[1].shaderLocation = 1;
    WGPUVertexBufferLayout layout{};
    layout.arrayStride = stride * sizeof(float);
    layout.attributeCount = 2;
    layout.attributes = attributes;
    layout.stepMode = WGPUVertexStepMode_Vertex;

    WGPUColorTargetState color{};
    color.format = target;
    color.writeMask = WGPUColorWriteMask_All;
    WGPUFragmentState fragment{};
    fragment.module = shader;
    fragment.entryPoint = {"fs_main", WGPU_STRLEN};
    fragment.targetCount = 1;
    fragment.targets = &color;

    WGPURenderPipelineDescriptor desc{};
    desc.vertex.module = shader;
    desc.vertex.entryPoint = {"vs_main", WGPU_STRLEN};
    desc.vertex.bufferCount = 1;
    desc.vertex.buffers = &layout;
    desc.primitive.topology = WGPUPrimitiveTopology_TriangleList;
    desc.primitive.frontFace = WGPUFrontFace_CCW;
    desc.primitive.cullMode = WGPUCullMode_None;
    desc.multisample.count = 1;
    desc.multisample.mask = 0xffffffffu;
    desc.fragment = &fragment;
    const auto result = api.DeviceCreateRenderPipeline(device, &desc);
    api.ShaderModuleRelease(shader);
    return result;
}

bool Session::configure(uint32_t w, uint32_t h) {
    WGPUSurfaceCapabilities caps{};
    const auto status = api.SurfaceGetCapabilities(surface, adapter, &caps);
    if (status != WGPUStatus_Success || !caps.formatCount || !caps.formats ||
        !caps.alphaModeCount || !caps.alphaModes) {
        api.SurfaceCapabilitiesFreeMembers(caps);
        return false;
    }
    const auto target = caps.formats[0];
    auto alpha = caps.alphaModes[0];
    if (preferOpaque) {
        for (size_t i = 0; i < caps.alphaModeCount; ++i) {
            if (caps.alphaModes[i] == WGPUCompositeAlphaMode_Opaque) {
                alpha = WGPUCompositeAlphaMode_Opaque;
                break;
            }
        }
    }
    api.SurfaceCapabilitiesFreeMembers(caps);
    if (target == WGPUTextureFormat_Undefined) return false;

    if (!vertices) {
        WGPUBufferDescriptor buffer{};
        buffer.usage = WGPUBufferUsage_Vertex | WGPUBufferUsage_CopyDst;
        buffer.size = sizeof(VertexData);
        vertices = api.DeviceCreateBuffer(device, &buffer);
        if (!vertices) return false;
    }
    if (target != format) {
        auto first = pipeline(shaderA, target);
        if (!first) return false;
        auto second = pipeline(shaderB, target);
        if (!second) {
            api.RenderPipelineRelease(first);
            return false;
        }
        if (primary) api.RenderPipelineRelease(primary);
        if (alternate) api.RenderPipelineRelease(alternate);
        primary = first;
        alternate = second;
    }

    WGPUSurfaceConfiguration config{};
    config.device = device;
    config.format = target;
    config.usage = WGPUTextureUsage_RenderAttachment;
    config.width = w;
    config.height = h;
    config.presentMode = WGPUPresentMode_Fifo;
    config.alphaMode = alpha;
    api.SurfaceConfigure(surface, &config);
    format = target;
    width = w;
    height = h;
    return true;
}

// These references never survive draw(), including on partial failure.
template<typename Handle>
struct Scoped {
    const Handle value;
    void (*const release)(Handle);
    Scoped(Handle handle, void (*fn)(Handle)) : value(handle), release(fn) {}
    Scoped(const Scoped&) = delete;
    Scoped& operator=(const Scoped&) = delete;
    ~Scoped() { if (value) release(value); }
};

bool Session::draw(const Frame& frame) {
    if (frame.width <= 1 || frame.height <= 1) return true;
    if ((width != frame.width || height != frame.height) && !configure(frame.width, frame.height))
        return false;

    WGPUSurfaceTexture acquired{};
    api.SurfaceGetCurrentTexture(surface, &acquired);
    Scoped texture(acquired.texture, api.TextureRelease);
    switch (acquired.status) {
        case WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal:
        case WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal:
            break;
        case WGPUSurfaceGetCurrentTextureStatus_Lost:
        case WGPUSurfaceGetCurrentTextureStatus_Outdated:
            width = 0; // Reconfigure on a later tick, after releasing the texture.
            [[fallthrough]];
        case WGPUSurfaceGetCurrentTextureStatus_Timeout:
            return ++misses < 120;
        default:
            return false;
    }
    if (!texture.value) return false;
    Scoped view(api.TextureCreateView(texture.value, nullptr), api.TextureViewRelease);
    if (!view.value) return false;

    VertexData upload;
    angle += 0.02f;
    project(angle, frame, upload);
    api.QueueWriteBuffer(queue, vertices, 0, upload, sizeof(upload));

    WGPURenderPassColorAttachment color{};
    color.view = view.value;
    color.depthSlice = WGPU_DEPTH_SLICE_UNDEFINED;
    color.loadOp = WGPULoadOp_Clear;
    color.storeOp = WGPUStoreOp_Store;
    color.clearValue = {0.05, 0.05, 0.1, 1.0};
    WGPURenderPassDescriptor desc{};
    desc.colorAttachmentCount = 1;
    desc.colorAttachments = &color;

    Scoped encoder(api.DeviceCreateCommandEncoder(device, nullptr), api.CommandEncoderRelease);
    if (!encoder.value) return false;
    {
        Scoped pass(api.CommandEncoderBeginRenderPass(encoder.value, &desc), api.RenderPassEncoderRelease);
        if (!pass.value) return false;
        api.RenderPassEncoderSetPipeline(pass.value, useAlternate ? alternate : primary);
        api.RenderPassEncoderSetVertexBuffer(pass.value, 0, vertices, 0, sizeof(upload));
        api.RenderPassEncoderDraw(pass.value, vertexCount, 1, 0, 0);
        api.RenderPassEncoderEnd(pass.value);
    }
    Scoped command(api.CommandEncoderFinish(encoder.value, nullptr), api.CommandBufferRelease);
    if (!command.value) return false;
    api.QueueSubmit(queue, 1, &command.value);
    if (api.SurfacePresent(surface) != WGPUStatus_Success) {
        width = 0;
        return ++misses < 120;
    }
    misses = 0;
    return true;
}

bool tick(Session* session, const Frame& frame) {
    if (!session) return false;
    if (session->pendingAdapter) {
        if (!session->pendingAdapter->ready.load(std::memory_order_acquire))
            return Clock::now() < session->deadline;
        session->adapter = AdapterRequest::consume(session->pendingAdapter);
        if (!session->adapter || !session->requestDevice()) return false;
    }
    if (session->pendingDevice) {
        if (!session->pendingDevice->ready.load(std::memory_order_acquire))
            return Clock::now() < session->deadline;
        session->device = DeviceRequest::consume(session->pendingDevice);
        if (!session->device) return false;
        session->queue = session->api.DeviceGetQueue(session->device);
    }
    return session->queue && session->draw(frame);
}

void toggle(Session* session) {
    if (session) session->useAlternate = !session->useAlternate;
}

void stop(Session* session) {
    delete session;
}

} // namespace electrobun::cube
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
