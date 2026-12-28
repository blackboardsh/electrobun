// Built as webgpu_dawn.dll beside the disposable session harness. The real
// wrapper owns the views, queue and Win32 timers. Only the driver is a fake.
#include <Windows.h>
#include <functional>
#include "callbacks.h"
#include "wgpu_cube_fake_exports.h"

using namespace electrobun;
using namespace electrobun::cube::fake;

namespace {

template<class T> T symbol(HMODULE module, const char* name) {
    auto result = reinterpret_cast<T>(GetProcAddress(module, name));
    assert(result);
    return result;
}

// Keep a real WM_TIMER across replacement. KillTimer cannot retract one
// already retrieved by the event loop.
MSG takeTimer(HWND child, UINT_PTR retired = 0) {
    const auto deadline = GetTickCount64() + 3000;
    MSG msg{};
    while (GetTickCount64() < deadline) {
        if (PeekMessageW(&msg, child, WM_TIMER, WM_TIMER, PM_REMOVE)) {
            if (msg.lParam && msg.wParam != retired) return msg;
        } else {
            Sleep(1);
        }
    }
    assert(false && "No cube timer on the WGPU child");
    return {};
}

void invokeTimer(const MSG& msg) {
    // Call the saved TIMERPROC directly even if USER32 would now filter it.
    reinterpret_cast<TIMERPROC>(msg.lParam)(msg.hwnd, WM_TIMER, msg.wParam, msg.time);
}

void drawOnce(const MSG& msg) {
    const int before = gpu.presentations;
    DispatchMessageW(&msg);
    assert(gpu.presentations == before + 1);
    assert(gpu.alpha == WGPUCompositeAlphaMode_Premultiplied);
    RECT rc{};
    assert(GetClientRect(msg.hwnd, &rc));
    assert(gpu.width == uint32_t(rc.right) && gpu.height == uint32_t(rc.bottom));
    checkHandles();
}

HWND drawable = nullptr;
HWND shutdownWindow = nullptr;
MSG stale{}, shutdownTimer{};

struct Lifetime {
    void* view = nullptr;
    HWND child = nullptr;
    void (*remove)(void*) = nullptr;
    HWND (*native)(void*) = nullptr;
    unsigned destroyed = 0;
    bool busy = false, armed = false;

    static void destroy(void* ctx) {
        auto& probe = *static_cast<Lifetime*>(ctx);
        assert(std::this_thread::get_id() == ui && !probe.busy);
        assert(IsWindow(probe.child) && !probe.native(probe.view));
        ++probe.destroyed;
        assert(probe.destroyed == 1);
        probe.remove(probe.view); // A destroy listener can request removal too.
    }

    void removeDuringFrame() {
        busy = true;
        remove(view);
        assert(!native(view) && IsWindow(child) && !destroyed);
        busy = false;
    }

    static void frame(void* ctx, double) {
        auto& probe = *static_cast<Lifetime*>(ctx);
        if (!probe.armed) return;
        probe.armed = false;
        probe.removeDuringFrame();
    }
};

Lifetime* presenting = nullptr;
} // namespace

// Called from the harness worker. Each synchronous UI dispatch also drains
// starts and toggles posted on the previous turn.
EB_CUBE_FAKE_EXPORT void runWindowsCube(HMODULE wrapper) {
    using CreateWindowFn = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    using Init = void*(*)(uint32_t, void*, double, double, double, double, bool, bool, bool);
    auto createWindow = symbol<CreateWindowFn>(wrapper, "createWindowWithFrameAndStyleFromWorker");
    auto init = symbol<Init>(wrapper, "initWGPUView");
    auto native = symbol<HWND(*)(void*)>(wrapper, "wgpuViewGetNativeHandle");
    auto start = symbol<void(*)(void*)>(wrapper, "wgpuRunGPUTest");
    auto toggle = symbol<void(*)(void*)>(wrapper, "wgpuToggleGPUTestShader");
    auto remove = symbol<void(*)(void*)>(wrapper, "wgpuViewRemove");
    auto resize = symbol<void(*)(void*, double, double, double, double)>(wrapper, "wgpuViewSetFrame");
    auto setDestroy = symbol<void(*)(void*, void*, void(*)(void*))>(wrapper, "wgpuViewSetUIDestroyHandler");
    using Pointer = void(*)(void*, uint32_t, double, double, double, double, uint32_t);
    using Key = uint32_t(*)(void*, uint32_t, uint32_t, uint32_t, uint32_t, const char*, const char*);
    using Text = void(*)(void*, uint32_t, const char*, uint32_t);
    auto setUI = symbol<void(*)(void*, void*, Pointer, Key, Text, void(*)(void*, double))>(
        wrapper, "wgpuViewSetUIHandlers");
    auto watch = [&](Lifetime& probe, void* handle) {
        probe = {handle, native(handle), remove, native};
        assert(IsWindow(probe.child));
        setDestroy(handle, &probe, Lifetime::destroy);
    };
    auto dispatch = symbol<void(*)(void(*)(void*), void*)>(wrapper, "uiRunOnMainThread");
    auto onUI = [&](std::function<void()> test) {
        dispatch([](void* context) {
            assert(std::this_thread::get_id() == ui);
            auto& action = *static_cast<std::function<void()>*>(context);
            action();
            action = nullptr;
        }, &test);
        assert(!test && "UI dispatch failed");
    };
    auto window = [&](uint32_t id) {
        HWND hwnd = createWindow(id, 0, 0, 320, 240, 0, "default", false, 0, 0,
            nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
        assert(hwnd && !IsWindowVisible(hwnd));
        return hwnd;
    };
    auto view = [&](uint32_t id, HWND parent) {
        void* handle = init(id, parent, 0, 0, 96, 72, false, false, false);
        assert(handle && IsChild(parent, native(handle)));
        return handle;
    };

    const HWND parent = window(701);
    void* first = view(711, parent);
    void* replacement = nullptr;
    Lifetime original, replaced, frame, present, parentClose;
    RECT replacementSize{};
    size_t retiredCount = 0;
    std::string primary;
    onUI([&] {
        // A regular HWND surface is still owned by the release shim when
        // the optional DirectComposition entry points are absent.
        auto release = symbol<void(*)(void*)>(wrapper, "wgpuReleaseSurfaceForView");
        WGPUSurface surface = create<WGPUSurface>("surface");
        Object& object = live(surface);
        release(surface);
        assert(!object.live);

        drawable = native(first);
        watch(original, first);
        gpu.beforeSurfaceRelease = [] {
            assert(std::this_thread::get_id() == ui && IsWindow(drawable));
        };
    });
    start(first);
    onUI([&] {
        stale = takeTimer(drawable);
        // A nested message loop inside presentation must not draw recursively.
        gpu.beforePresent = [] {
            gpu.beforePresent = nullptr;
            invokeTimer(stale);
        };
        drawOnce(stale);
        primary = gpu.pipeline;
        assert(!primary.empty());
    });
    toggle(first);
    onUI([&] {
        drawOnce(stale);
        assert(gpu.pipeline != primary);
    });
    start(first);
    onUI([&] {
        const auto current = takeTimer(drawable, stale.wParam);
        assert(!KillTimer(drawable, stale.wParam));
        const int before = gpu.presentations;
        invokeTimer(stale);
        assert(gpu.presentations == before);
        drawOnce(current);
        assert(gpu.pipeline == primary);

        // Retire queued work while the original HWND still exists.
        start(first);
        toggle(first);
        resize(first, 0, 0, 340, 210);
        replacement = view(711, parent);
        assert(original.destroyed == 1 && !IsWindow(drawable) && !native(first));
        watch(replaced, replacement);
        assert(GetClientRect(replaced.child, &replacementSize));
        remove(first);
        assert(native(replacement) == replaced.child && IsWindow(replaced.child));
        assert(!KillTimer(drawable, current.wParam));
        checkHandles(true);
        retiredCount = gpu.objects.size();
    });
    onUI([&] {
        assert(gpu.objects.size() == retiredCount);
        remove(first);
        drawable = native(replacement);
        RECT now{};
        assert(drawable == replaced.child && GetClientRect(drawable, &now));
        assert(EqualRect(&replacementSize, &now) && !replaced.destroyed);
        gpu.delayAdapter = true;
        start(replacement);
    });
    onUI([&] {
        assert(gpu.adapter.callback);
        remove(replacement);
        remove(replacement);
        assert(replaced.destroyed == 1 && !native(replacement) && !IsWindow(drawable));
        const auto before = releases();
        deliverAdapter();
        awaitRelease(before + 1);
        gpu.delayAdapter = false;
        checkHandles(true);
    });

    // The container is iterating its own views during this synchronous resize.
    void* full = init(715, parent, 0, 0, 96, 72, true, false, false);
    onUI([&] {
        watch(frame, full);
        setUI(full, &frame, nullptr, nullptr, nullptr, Lifetime::frame);
    });
    onUI([&] {
        frame.armed = true;
        SendMessageW(GetParent(frame.child), WM_SIZE, SIZE_RESTORED, MAKELPARAM(132, 103));
        assert(!frame.armed && frame.destroyed == 1 && !IsWindow(frame.child));
    });

    // Remove from inside the driver's present call. The surface must be
    // released before destroying its HWND and after presentation returns.
    void* busy = view(716, parent);
    onUI([&] {
        watch(present, busy);
        drawable = present.child;
        start(busy);
    });
    onUI([&] {
        const auto timer = takeTimer(drawable);
        const auto before = gpu.presentations;
        presenting = &present;
        gpu.beforePresent = [] {
            gpu.beforePresent = nullptr;
            presenting->removeDuringFrame();
        };
        DispatchMessageW(&timer);
        presenting = nullptr;
        assert(gpu.presentations == before + 1);
        assert(present.destroyed == 1 && !IsWindow(drawable));
        checkHandles(true);
    });

    void* direct = view(712, parent);
    onUI([&] {
        drawable = native(direct);
        gpu.delayDevice = true;
        start(direct);
    });
    onUI([&] {
        const auto timer = takeTimer(drawable);
        DispatchMessageW(&timer);
        assert(gpu.device.callback);
        assert(DestroyWindow(drawable));
        const auto before = releases();
        deliverDevice();
        awaitRelease(before + 1);
        gpu.delayDevice = false;
        checkHandles(true);
        remove(direct);
    });

    void* closing = view(713, parent);
    onUI([&] {
        drawable = native(closing);
        watch(parentClose, closing);
        start(closing);
    });
    onUI([&] {
        drawOnce(takeTimer(drawable));
        start(closing);
        toggle(closing);
        assert(DestroyWindow(parent));
        assert(parentClose.destroyed == 1 && !IsWindow(drawable) && !native(closing));
        assert(original.destroyed == 1 && replaced.destroyed == 1);
        assert(frame.destroyed == 1 && present.destroyed == 1);
        checkHandles(true);
        retiredCount = gpu.objects.size();
    });
    shutdownWindow = window(702);
    void* last = view(714, shutdownWindow);
    onUI([&] {
        assert(gpu.objects.size() == retiredCount);
        drawable = native(last);
        start(last);
    });
    onUI([&] {
        shutdownTimer = takeTimer(drawable);
        drawOnce(shutdownTimer);
    });
}

// Run on the UI thread after stopEventLoop returns, with the final child
// still alive so automatic HWND cleanup cannot mask a missing cancellation.
EB_CUBE_FAKE_EXPORT void finishWindowsCube() {
    assert(IsWindow(drawable));
    assert(!KillTimer(drawable, shutdownTimer.wParam));
    checkHandles(true);
    assert(DestroyWindow(shutdownWindow));
    std::puts("PASS: Windows cube timers, late completions, view replacement and shutdown");
}
