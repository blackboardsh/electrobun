// A CPU-only Dawn double. Link the cube and request objects against the
// staged Dawn headers. No driver, window or dynamic library is required.
#include "wgpu_cube_fake.h"
#include "wgpu_cleanup.h"

namespace {
using namespace electrobun::cube;
using namespace electrobun::cube::fake;

void draw(Session* session, Frame input = frame) {
    const int expected = gpu.presentations + 1;
    assert(tick(session, input));
    assert(gpu.presentations == expected && gpu.submissions == expected && gpu.draws == expected);
    assert(gpu.width == input.width && gpu.height == input.height && !gpu.pipeline.empty());
    for (size_t i = 0; i < vertexCount * stride; i += stride) {
        const float* v = &gpu.vertices[i];
        assert(std::isfinite(v[0]) && std::isfinite(v[1]) && v[2] == 0);
        assert(v[3] == input.mouseX && v[4] == input.mouseY && v[5] == input.mouseDown);
        assert(std::isfinite(v[6]) && v[6] > 0);
    }
    checkHandles();
}

void rendering(bool preferOpaque) {
    gpu = {};
    Session* session = start(lookup, {}, preferOpaque);
    assert(session && tick(session, {}) && gpu.presentations == 0);
    draw(session);
    assert(gpu.alpha == (preferOpaque ? WGPUCompositeAlphaMode_Opaque : WGPUCompositeAlphaMode_Premultiplied));
    const auto normal = gpu.pipeline;
    const float x = gpu.vertices[0], time = gpu.vertices[6];
    const auto configs = gpu.configurations;
    toggle(session);
    draw(session);
    assert(gpu.pipeline != normal && gpu.vertices[0] != x && gpu.vertices[6] > time);
    assert(gpu.configurations == configs);
    toggle(session);
    gpu.format = WGPUTextureFormat_BGRA8Unorm;
    draw(session, {960, 720, 1, 0, 0});
    assert(gpu.pipeline == normal && gpu.configurations > configs);
    for (int i = 0; i < 32; ++i) draw(session);

    for (const auto status : {WGPUSurfaceGetCurrentTextureStatus_Timeout,
                              WGPUSurfaceGetCurrentTextureStatus_Outdated,
                              WGPUSurfaceGetCurrentTextureStatus_Lost}) {
        gpu.acquisition = status;
        const int before = gpu.presentations;
        assert(tick(session, frame) && gpu.presentations == before);
        checkHandles();
        gpu.acquisition = optimal;
        draw(session);
    }
    gpu.acquisition = WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal;
    draw(session);
    gpu.acquisition = optimal;
    gpu.badPresent = true;
    const int previous = gpu.configurations;
    assert(tick(session, frame));
    checkHandles();
    gpu.badPresent = false;
    draw(session);
    assert(gpu.configurations > previous);
    stop(session);
    checkHandles(true);
}

void failures() {
    gpu = {};
    gpu.missing = "wgpuRenderPassEncoderRelease";
    assert(!start(lookup, {}, true));
    checkHandles(true);

    // An unavailable surface gets a retry window. It must not keep the
    // native frame timer alive indefinitely, or retain failed acquisitions.
    gpu = {};
    gpu.acquisition = WGPUSurfaceGetCurrentTextureStatus_Timeout;
    Session* unavailable = start(lookup, {}, true);
    assert(unavailable);
    bool retry = true;
    for (int i = 0; i < 512 && retry; ++i) {
        retry = tick(unavailable, frame);
        checkHandles();
    }
    assert(!retry && !gpu.submissions);
    stop(unavailable);
    checkHandles(true);

    // Fail with a non-null adapter/device or partially populated capabilities.
    for (auto field : {&Fake::badAdapter, &Fake::badDevice, &Fake::badCaps, &Fake::emptyCaps}) {
        gpu = {};
        gpu.*field = true;
        Session* session = start(lookup, {}, false);
        assert(session && !tick(session, frame));
        assert(!gpu.configured && !gpu.submissions);
        stop(session);
        checkHandles(true);
    }

    // If the second shader or pipeline fails, the first one still needs
    // cleanup. A frame allocation failure must never present partial work.
    for (const char* name : {"instance", "surface", "adapter", "device", "queue", "shader",
                            "pipeline", "buffer", "texture", "view", "encoder", "pass", "command"}) {
        const int attempts = !std::strcmp(name, "shader") || !std::strcmp(name, "pipeline") ? 2 : 1;
        for (int at = 1; at <= attempts; ++at) {
            gpu = {};
            gpu.reject = name;
            gpu.rejectAt = at;
            if (Session* session = start(lookup, {}, false)) {
                assert(!tick(session, frame));
                assert(gpu.presentations == 0 && gpu.submissions == 0);
                checkHandles();
                stop(session);
            }
            assert(gpu.rejectHit);
            checkHandles(true);
        }
    }
}

void deferred() {
    gpu = {};
    gpu.delayAdapter = gpu.delayDevice = true;
    Session* session = start(lookup, {}, false);
    assert(session && tick(session, frame) && !gpu.configured && !gpu.device.callback);
    std::thread(deliverAdapter).join();
    assert(tick(session, frame) && !gpu.configured);
    std::thread(deliverDevice).join();
    draw(session);
    stop(session);
    checkHandles(true);
}

void replacement(bool awaitingDevice, bool completeBeforeStop) {
    gpu = {};
    gpu.delayDevice = awaitingDevice;
    gpu.delayAdapter = !awaitingDevice;
    Session* retired = start(lookup, {}, true);
    assert(retired && tick(retired, frame) && !gpu.configured);
    const auto complete = awaitingDevice ? deliverDevice : deliverAdapter;
    if (completeBeforeStop) {
        // The result is ready but the UI never consumes it.
        std::thread(complete).join();
        stop(retired);
        checkHandles(true);
        return;
    }
    auto adapter = gpu.adapter;
    auto device = gpu.device;
    gpu.adapter = {};
    gpu.device = {};
    stop(retired);

    gpu.delayDevice = gpu.delayAdapter = false;
    Session* next = start(lookup, {}, false);
    assert(next);
    draw(next);
    const auto previous = gpu.pipeline;
    gpu.adapter = adapter;
    gpu.device = device;
    std::thread(complete).join();
    // The retired session's callback hands off release on another stack.
    // Drain it before touching the non-atomic fake objects again.
    assert(electrobun::wgpu::waitForCleanup());
    draw(next);
    assert(gpu.pipeline == previous);
    stop(next);
    checkHandles(true);
}
} // namespace

int main() {
    rendering(false);
    rendering(true);
    failures();
    deferred();
    for (bool awaitingDevice : {false, true}) {
        replacement(awaitingDevice, true);
        replacement(awaitingDevice, false);
    }
    std::puts("PASS WebGPU cube rendering, handle balance and delayed completion");
}
