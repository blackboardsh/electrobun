// A private libwebgpu_dawn.so for the staged CEF wrapper test. Drive the
// actual host timer and surface lifecycle without requiring an Xvfb GPU.
#include "../../shared/wgpu_cube_fake_exports.h"
#include <X11/Xlib.h>
#include <glib.h>
#include <utility>

struct AbstractView;
extern "C" {
void wgpuRunGPUTest(void*);
void wgpuToggleGPUTestShader(void*);
void* wgpuViewGetNativeHandle(AbstractView*);
void* wgpuViewGetNativeDisplay(AbstractView*);
}

using namespace electrobun::cube::fake;

namespace {
template<class Predicate>
void until(Predicate done) {
    const auto deadline = g_get_monotonic_time() + 2000000;
    while (!done()) {
        assert(g_get_monotonic_time() < deadline);
        if (!g_main_context_iteration(nullptr, FALSE)) g_usleep(200);
    }
}

void nextFrame() {
    const int previous = gpu.presentations;
    until([&] { return gpu.presentations > previous; });
    assert(gpu.alpha == WGPUCompositeAlphaMode_Opaque && !gpu.pipeline.empty());
    checkHandles();
}

// Use the sibling's independent connection to observe the child even if
// teardown has already (incorrectly) closed its own display.
Display* observer;
Window guarded;
void expectReleaseBeforeDestroy(AbstractView* view, Display* sibling) {
    observer = sibling;
    guarded = reinterpret_cast<Window>(wgpuViewGetNativeHandle(view));
    assert(guarded && !gpu.beforeSurfaceRelease);
    gpu.beforeSurfaceRelease = [] {
        XWindowAttributes attrs{};
        assert(XGetWindowAttributes(observer, guarded, &attrs));
        guarded = 0;
        gpu.beforeSurfaceRelease = nullptr;
    };
}

AbstractView* replacement;
} // namespace

EB_CUBE_FAKE_EXPORT void checkCubeReplacement(AbstractView* child, AbstractView* sibling) {
    auto* display = static_cast<Display*>(wgpuViewGetNativeDisplay(sibling));
    gpu.delayDevice = true;
    wgpuRunGPUTest(child);
    until([] { return gpu.device.callback != nullptr; });
    auto delayed = std::exchange(gpu.device, {});
    gpu.delayDevice = false;
    wgpuRunGPUTest(sibling);
    nextFrame();
    const auto normal = gpu.pipeline;
    gpu.device = delayed;
    std::thread(deliverDevice).join();

    // Neither a late device completion nor a toggle from the previous owner
    // may change the replacement's pipeline.
    wgpuToggleGPUTestShader(child);
    nextFrame();
    assert(gpu.pipeline == normal);
    wgpuToggleGPUTestShader(sibling);
    nextFrame();
    assert(gpu.pipeline != normal);

    // Replace from inside a tick. The old callback must finish safely and
    // leave the new GLib source running.
    replacement = child;
    gpu.beforePresent = [] {
        gpu.beforePresent = nullptr;
        wgpuRunGPUTest(std::exchange(replacement, nullptr));
    };
    until([&] { return !replacement && gpu.pipeline == normal; });
    expectReleaseBeforeDestroy(child, display);
    // This is the test's private Xvfb server. Move to a known position
    // relative to the 48 x 32 drawing window, behind its input sibling.
    XWarpPointer(display, None, guarded, 0, 0, 0, 0, 12, 24);
    XSync(display, False);
    nextFrame();
    assert(gpu.width == 48 && gpu.height == 32);
    assert(gpu.vertices[3] == 0.25f && gpu.vertices[4] == 0.75f && gpu.vertices[5] == 0);
}

EB_CUBE_FAKE_EXPORT void startParentCube(AbstractView* view, Display* sibling) {
    wgpuRunGPUTest(view);
    until([] { return gpu.width == 64 && gpu.height == 32; });
    nextFrame();
    expectReleaseBeforeDestroy(view, sibling);
}

EB_CUBE_FAKE_EXPORT void checkCubeStopped() {
    assert(!guarded && !gpu.beforeSurfaceRelease);
    checkHandles(true);
    gpu = {};
}
