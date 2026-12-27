// A private libwebgpu_dawn.so for the staged CEF wrapper test. Drive the
// actual host timer and surface lifecycle without requiring an Xvfb GPU.
#include "../../shared/wgpu_cube_fake_exports.h"
#include <X11/Xlib.h>
#include <glib.h>
#include <cstdlib>
#include <utility>

struct AbstractView;
extern "C" {
void wgpuRunGPUTest(void*);
void wgpuViewRemove(AbstractView*);
void closeWindow(void*);
void stopEventLoop();
void wgpuToggleGPUTestShader(void*);
void* wgpuViewGetNativeHandle(AbstractView*);
void* wgpuViewGetNativeDisplay(AbstractView*);
void* wgpuViewGetPresentationDisplay(AbstractView*);
void* wgpuCreateSurfaceForView(void*, AbstractView*);
}

// The SDK resolves these along with InstanceCreateSurface. This fixture
// only creates and releases surfaces through that API.
EB_CUBE_FAKE_EXPORT WGPUFuture wgpuQueueOnSubmittedWorkDone(WGPUQueue, WGPUQueueWorkDoneCallbackInfo) {
    std::abort();
}
EB_CUBE_FAKE_EXPORT WGPUFuture wgpuBufferMapAsync(WGPUBuffer, WGPUMapMode, size_t, size_t, WGPUBufferMapCallbackInfo) {
    std::abort();
}
EB_CUBE_FAKE_EXPORT WGPUWaitStatus wgpuInstanceWaitAny(WGPUInstance, size_t, WGPUFutureWaitInfo*, uint64_t) {
    std::abort();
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

// Record the actual Xlib connection borrowed by the fake driver, which
// may still need it on a later tick after wgpuSurfaceRelease.
Display* borrowed;
Window expectedWindow;
void captureSurface(const WGPUSurfaceDescriptor* desc) {
    assert(desc->nextInChain && desc->nextInChain->sType == WGPUSType_SurfaceSourceXlibWindow);
    auto* xlib = reinterpret_cast<const WGPUSurfaceSourceXlibWindow*>(desc->nextInChain);
    assert(xlib->window == expectedWindow && xlib->display && !borrowed);
    borrowed = static_cast<Display*>(xlib->display);
}

AbstractView* replacement;
AbstractView* removing;
void* closing;
} // namespace

EB_CUBE_FAKE_EXPORT void checkCubeReplacement(AbstractView* child, AbstractView* sibling) {
    auto* display = static_cast<Display*>(wgpuViewGetNativeDisplay(sibling));
    // UI-core dispatches the presentation lookup to the native event loop.
    std::thread([child] { assert(!wgpuViewGetPresentationDisplay(child)); }).join();
    gpu.delayDevice = true;
    wgpuRunGPUTest(child);
    until([] { return gpu.device.callback != nullptr; });
    auto delayed = std::exchange(gpu.device, {});
    gpu.delayDevice = false;
    wgpuRunGPUTest(sibling);
    nextFrame();
    const auto normal = gpu.pipeline;
    gpu.device = delayed;
    const auto before = releases();
    std::thread(deliverDevice).join();
    awaitRelease(before + 1);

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

EB_CUBE_FAKE_EXPORT Display* startParentCube(AbstractView* view, Display* sibling) {
    expectedWindow = reinterpret_cast<Window>(wgpuViewGetNativeHandle(view));
    gpu.beforeSurfaceCreate = captureSurface;
    auto instance = wgpuCreateInstance(nullptr);
    auto surface = static_cast<WGPUSurface>(wgpuCreateSurfaceForView(instance, view));
    assert(surface && borrowed && borrowed == wgpuViewGetPresentationDisplay(view));
    wgpuSurfaceRelease(surface);
    wgpuInstanceRelease(instance);
    auto* sdkDisplay = std::exchange(borrowed, nullptr);

    wgpuRunGPUTest(view);
    gpu.beforeSurfaceCreate = nullptr;
    assert(borrowed == sdkDisplay);
    until([] { return gpu.width == 64 && gpu.height == 32; });
    nextFrame();
    expectReleaseBeforeDestroy(view, sibling);
    return std::exchange(borrowed, nullptr);
}

EB_CUBE_FAKE_EXPORT void checkCubeStopped() {
    assert(!guarded && !gpu.beforeSurfaceRelease);
    checkHandles(true);
    gpu = {};
}

// Detach while the host's GLib callback still holds a frame. SDK identity
// must disappear immediately, but the old native XID must outlive Dawn.
EB_CUBE_FAKE_EXPORT void removeCubeDuringPresent(AbstractView* view, Display* sibling, void* parent) {
    wgpuRunGPUTest(view);
    nextFrame();
    expectReleaseBeforeDestroy(view, sibling);
    removing = view;
    closing = parent;
    gpu.beforePresent = [] {
        gpu.beforePresent = nullptr;
        if (closing) closeWindow(std::exchange(closing, nullptr));
        else wgpuViewRemove(removing);
        assert(!wgpuViewGetNativeHandle(removing) && !wgpuViewGetNativeDisplay(removing));
        XWindowAttributes attrs{};
        assert(guarded && XGetWindowAttributes(observer, guarded, &attrs));
        removing = nullptr;
    };
    until([] { return !removing && !guarded; });
    checkCubeStopped();
}

EB_CUBE_FAKE_EXPORT void destroyCubeExternally(AbstractView* view, Display* sibling) {
    wgpuRunGPUTest(view);
    nextFrame();
    XDestroyWindow(sibling, reinterpret_cast<Window>(wgpuViewGetNativeHandle(view)));
    XSync(sibling, False);
    until([&] { return wgpuViewGetNativeHandle(view) == nullptr; });
    checkCubeStopped();
}

// The caller enters gtk_main after arming this callback.
EB_CUBE_FAKE_EXPORT void shutdownOnNextPresent(AbstractView* view, Display* sibling) {
    wgpuRunGPUTest(view);
    expectReleaseBeforeDestroy(view, sibling);
    removing = view;
    gpu.beforePresent = [] {
        gpu.beforePresent = nullptr;
        stopEventLoop();
        assert(!wgpuViewGetNativeHandle(removing) && guarded);
        removing = nullptr;
    };
}
