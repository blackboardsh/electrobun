// NativeWrapper owns the event loop and both native child windows.
// The renderer owns one swapchain per view, with one frame in flight.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "indexed.h"
#include "scene_input.h"
using Task = void (*)(void *);
struct Job {
    Task callback;
    void *context;
};

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
static HMODULE probeLib;
extern "C" int probeRoInitialize(){
  probeLib=LoadLibraryW(L"combase.dll");
  if(!probeLib)return -1;
  auto fn=(HRESULT(WINAPI*)(int))GetProcAddress(probeLib,"RoInitialize");
  return fn?fn(0):-1;
}
extern "C" void probeRoUninitialize(){
  if(probeLib) ((void(WINAPI*)())GetProcAddress(probeLib,"RoUninitialize"))();
}
static void *symbol(const char *name) {
    return (void *)GetProcAddress(GetModuleHandleW(L"libNativeWrapper.dll"), name);
}
#include "windows_dispatch.h"
extern "C" bool hopScheduleApproval(Task fn) {
    return spark_dispatch::schedule(0, nullptr, fn, true);
}
extern "C" bool hopCanPostFromWorker() {
    return spark_dispatch::canPostFromWorker();
}
extern "C" bool hopSchedule(uint32_t ms, void *ctx, Task fn) {
    return spark_dispatch::schedule(ms, ctx, fn);
}
#include "d3d12_backend.h"
#else
#include <dlfcn.h>
static void *symbol(const char *name) {
    static void *wrapper = dlopen("libNativeWrapper.so", RTLD_LAZY | RTLD_NOLOAD);
    return dlsym(wrapper ? wrapper : RTLD_DEFAULT, name);
}
static int runJob(void *ctx) {
    Job job = *(Job *)ctx;
    free(ctx);
    job.callback(job.context);
    return 0;
}
extern "C" bool hopSchedule(uint32_t ms, void *ctx, Task fn) {
    using Add = unsigned (*)(unsigned, int (*)(void *), void *);
    static void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW);
    static Add add = glib ? (Add)dlsym(glib, "g_timeout_add") : nullptr;
    if (!add)
        return false;
    auto job = (Job *)malloc(sizeof(Job));
    if (!job)
        return false;
    *job = {fn, ctx};
    if (add(ms, runJob, job))
        return true;
    free(job);
    return false;
}
#include "vulkan_backend.h"
extern "C" void ebui_request_frame(uint32_t);
extern "C" bool hopRepaintAfterResize(uint32_t id) {
    // NativeWrapper drains resize requests at GLib idle priority. A regular
    // frame timer can run first, while X11 still clips to the old shape.
    using Idle = unsigned (*)(int (*)(void *), void *);
    static void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW);
    static Idle idle = glib ? (Idle)dlsym(glib, "g_idle_add") : nullptr;
    return idle && idle([](void *ctx) {
        ebui_request_frame((uint32_t)(uintptr_t)ctx);
        return 0;
    }, (void *)(uintptr_t)id);
}
#endif

using Pointer = void (*)(void *, uint32_t, double, double, double, double, uint32_t);
#include "pointer_passthrough.h"
using SetHandlers = void (*)(void *, void *, Pointer, SceneKey, void *, void (*)(void *, double));
using Handle = void *(*)(void *);
#ifdef _WIN32
#include "managed_updates_windows.h"
#else
#include "managed_updates_linux.h"
#endif
static void (*requestFrame)(void *);
static void (*metrics)(void *, double *, double *, double *);
#include "software.h"
#include "bitmap.h"
#ifdef _WIN32
#include "pass_d3d12.h"
#else
#include "pass_vulkan.h"
#endif

extern "C" void thunderPrepareSoftwareUI() {
#ifndef _WIN32
    // The root presenter is attached before the first webview. WebKitGTK
    // can block in EGL initialization on a machine without a GPU driver.
    setenv("LIBGL_ALWAYS_SOFTWARE", "1", 0);
    setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 0);
    setenv("WEBKIT_DISABLE_COMPOSITING_MODE", "1", 0);
#endif
}

struct Presenter {
    Surface gpu;
    SoftwareScene scene;
    void *window, *display;
    bool geometry, software, reported;

    void fallback() {
        gpu.close();
        software = true;
        if (!geometry) thunderPrepareSoftwareUI();
    }

    bool init(void *win, void *dpy, bool mesh) {
        window = win;
        display = dpy;
        geometry = mesh;
        if (forceSoftware() || !gpu.init(win, dpy, mesh))
            fallback();
        return true;
    }

    bool draw(unsigned w, unsigned h, const void *data, unsigned n) {
        if (!w || !h || w > 16384 || h > 16384)
            return false;
        if (!software) {
            if (gpu.draw(w, h, data, n))
                return true;
#ifndef _WIN32
            if (gpu.transient)
                return false;
#endif
            fallback();
        }
        if (geometry) {
            const bool ok = retainedScene().active ? retainedScene().render(scene, w, h) :
                scene.render(w, h, (const float *)data, n);
            if (!ok) return false;
            data = scene.rgba;
        }
        if (!presentBitmap(window, display, w, h, data))
            return false;
        if (!reported) {
            fprintf(stderr, "Thunder CPU %s\n", geometry ? "scene" : "UI");
            reported = true;
        }
        return true;
    }
    void close() {
        if (!software)
            gpu.close();
        scene.close();
        *this = {};
    }
};
static Presenter uiSurfaces[sceneSlots];
static unsigned uiFrames;
// A standalone UI can still have a separate GPU scene. Its readiness test
// requires a successful root UI submission as well as two scene frames.
extern "C" void thunderComponentPresented(unsigned slot, bool software) {
    if (slot >= sceneSlots) return;
    if (!slot && ++uiFrames == 1 && !software) {
        // Identify the presenter only. A GPU API can run on a software adapter
        // or upload a rasterized frame. Silence from older kits is inconclusive.
        const char *diagnostics = getenv("ELECTROBUN_SPARK_RENDERER_DIAGNOSTICS");
        if (diagnostics && !strcmp(diagnostics, "1")) {
#ifdef _WIN32
            fprintf(stderr, "[spark-ui] backend=d3d12\n");
#else
            fprintf(stderr, "[spark-ui] backend=opengl\n");
#endif
        }
    }
    if (software && !uiSurfaces[slot].reported) {
        fprintf(stderr, "Thunder CPU UI\n");
        uiSurfaces[slot].reported = true;
    }
}
struct NativeScene {
    Presenter scene;
    unsigned frames, count;
    float *vertices;
    double lastX, lastY, dx, dy, lastTime;
    bool pressed;
    passgpu::Renderer passRenderer;
    uint8_t *overlayUI, *composite;
    unsigned overlayW, overlayH;
    unsigned dirtyLeft, dirtyTop, dirtyRight, dirtyBottom;
    unsigned sceneW, sceneH;
    bool overlayActive, overlayDirty, hasFrame, readbackChanged, retrySubmission;
};
static NativeScene scenes[sceneSlots];
static NativeScene &target() { return scenes[currentSlot]; }
static void freeGPUResource(unsigned slot) {
    for (auto &window : scenes)
        if (!window.scene.software) window.scene.gpu.releaseResource(slot);
}
static void release(void *);
extern "C" bool thunderFrame(unsigned,float, float, float, float, int32_t);
#include "pass_presenter.h"
static bool init(Presenter &surface, void *view, bool geometry) {
    auto handle = (Handle)symbol("wgpuViewGetNativeHandle");
    auto display = (Handle)symbol("wgpuViewGetNativeDisplay");
    if (!handle || !handle(view))
        return false;
    return surface.init(handle(view), display ? display(view) : nullptr, geometry);
}
extern "C" bool thunderUIInit(unsigned slot, void *view, bool passes) {
    SceneScope scope(slot);
    if (!init(uiSurfaces[slot], view, false))
        return false;
    // A missing programmable backend must not prevent the UI from launching.
    target().overlayActive = passes && overlayInit();
    return true;
}
extern "C" bool thunderUIRender(unsigned slot, unsigned w, unsigned h, float, const void *pixels, size_t len,
                                bool raster) {
    SceneScope scope(slot);
    if (!raster || !w || !h || len != size_t(w) * h * 4 ||
        !(target().overlayActive ? overlayUpdate(w, h, pixels) : uiSurfaces[slot].draw(w, h, pixels, 0)))
        return false;
    if (slot == 0) uiFrames++;
    return true;
}
extern "C" size_t thunderUIBitmapRegions(unsigned slot, unsigned w, unsigned h, const uint8_t *pixels,
                                          size_t len, const uint32_t (*regions)[4], size_t count) {
    if (slot >= sceneSlots || !w || !h || w > 16384 || h > 16384 || !pixels || len != size_t(w)*h*4)
        return 0;
    SceneScope scope(slot);
    // A requested pass can fall back to a plain UI when the GPU is unavailable.
    if (!target().overlayActive)
        return thunderUIRender(slot, w, h, 1, pixels, len, true) ? len : 0;
    const auto bytes = overlayUpdateRegions(w, h, pixels, regions, count);
    if (bytes && !slot) uiFrames++;
    return bytes;
}
extern "C" void thunderUIRelease(unsigned slot) {
    SceneScope scope(slot);
    if (sceneViews[slot]) release(sceneViews[slot]);
    if (target().overlayActive) overlayClose();
    scenes[slot] = {};
    sceneInput() = {};
    uiSurfaces[slot].close();
    if (slot == 0) uiFrames = 0;
}
extern "C" bool thunderUpload(const void *data, uint32_t n) {
    if (n > 49152 || n % 3)
        return false;
    auto &state = target();
    if (n > state.count) {
        auto next = (float *)realloc(state.vertices, n * 28);
        if (!next)
            return false;
        state.vertices = next;
    }
    if (n)
        memcpy(state.vertices, data, n * 28);
    state.count = n;
    return true;
}
static void pointer(void *view, uint32_t kind, double x, double y, double button, double scroll, uint32_t) {
    SceneScope scope(view ? slotForView(view) : currentSlot);
    if (currentSlot >= sceneSlots) return;
    if (kind == 3) sceneInput().wheel -= scroll;
    if ((kind == 1 || kind == 2) && button == 1) sceneInput().secondary = kind == 1;
    auto &state = target();
    if (kind == 1 && button == 0) {
        if (view) sceneInput().press(x, y);
        state.pressed = true;
    }
    if (kind == 0 && state.pressed) {
        state.dx += x - state.lastX;
        state.dy += y - state.lastY;
    }
    if (kind == 2)
        state.pressed = false;
    state.lastX = x;
    state.lastY = y;
    sceneInput().x = x;
    sceneInput().y = y;
    sceneInput().moved = true;
}
extern "C" void thunderOverlayPointer(unsigned slot,uint32_t kind,double x,double y,double button,double scroll) {
    if (!thunderOverlayRequestFrame(slot)) return;
    SceneScope scope(slot);
    pointer(nullptr, kind,x,y,button,scroll,0);
}
// Sample against the child surface even when the cursor is over another
// window. Keep drag deltas and button state scoped to actual view events.
static void sampleCursor(double scale) {
    auto &state = target();
    if (!state.scene.window) return;
#ifdef _WIN32
    POINT point;
    if (!GetCursorPos(&point) || !ScreenToClient((HWND)state.scene.window, &point)) return;
    sceneInput().x = point.x / scale;
    sceneInput().y = point.y / scale;
#else
    using Query = int (*)(Display *, Window, Window *, Window *, int *, int *, int *, int *, unsigned *);
    static void *lib = dlopen("libX11.so.6", RTLD_NOW);
    static auto query = lib ? (Query)dlsym(lib, "XQueryPointer") : nullptr;
    Window root, child;
    int rx, ry, x, y;
    unsigned mask;
    if (!query || !state.scene.display || !query((Display *)state.scene.display, (Window)state.scene.window,
            &root, &child, &rx, &ry, &x, &y, &mask)) return;
    sceneInput().x = x / scale;
    sceneInput().y = y / scale;
#endif
    sceneInput().moved = true;
}
static void draw(void *view, double now) {
    SceneScope scope(slotForView(view));
    if (currentSlot >= sceneSlots) return;
    double w, h, scale;
    metrics(view, &w, &h, &scale);
    if (w >= 1 && h >= 1 && scale > 0) {
        sampleCursor(scale);
        sceneInput().width = w;
        sceneInput().height = h;
        sceneInput().pixelWidth = round(w * scale);
        sceneInput().pixelHeight = round(h * scale);
        FrameScope frameScope;
        auto &state = target();
        if (!thunderFrame(currentSlot,fmin(.05, fmax(0., now - state.lastTime)), w / h, state.dx, state.dy,
                          sceneInput().sampleButton(state.pressed)))
            return;
        sceneInput().clearPresses();
        sceneInput().wheel = 0;
        state.lastTime = now;
        state.dx = state.dy = 0;
        if (state.scene.draw(lround(w * scale), lround(h * scale), state.vertices, state.count) && (retainedScene().active || state.count))
            state.frames++;
    }
    requestFrame(view);
}
static void release(void *view) {
    SceneScope scope(slotForView(view));
    if (currentSlot >= sceneSlots) return;
    sceneViews[currentSlot] = nullptr;
    sceneInput() = {};
    retainedScene().close();
    auto &state = target();
    state.pressed = false;
    state.dx = state.dy = 0;
    state.scene.close();
    free(state.vertices);
    state.vertices = nullptr;
    state.count = 0;
}
extern "C" bool hopThunder(void *view, void *, unsigned slot) {
    SceneScope scope(slot);
    if (sceneViews[slot]) release(sceneViews[slot]);
    auto handlers = (SetHandlers)symbol("wgpuViewSetUIHandlers");
    auto destroy = (void (*)(void *, void *, Task))symbol("wgpuViewSetUIDestroyHandler");
    metrics = (void (*)(void *, double *, double *, double *))symbol("wgpuViewGetMetrics");
    requestFrame = (Task)symbol("wgpuViewRequestFrame");
    if (!handlers || !destroy || !metrics || !requestFrame || !init(target().scene, view, true))
        return false;
    sceneViews[slot] = view;
    handlers(view, view, pointer, sceneKey, nullptr, draw);
    destroy(view, view, release);
    requestFrame(view);
    return true;
}
extern "C" bool hopThunderReady() { return uiFrames > 0 && target().frames > 1; }
extern "C" bool hopThunderTest() {
    pointer(nullptr, 1, 40, 40, 0, 0, 0);
    pointer(nullptr, 0, 75, 60, 0, 0, 0);
    pointer(nullptr, 2, 75, 60, 0, 0, 0);
    auto &state = target();
    fprintf(stderr, "Thunder presented %u UI frames, %u scene frames\n", uiFrames, state.frames);
    return hopThunderReady() && state.dx > 0 && !state.pressed;
}

#include "applications.h"
#include "ray/bvh.cpp"
