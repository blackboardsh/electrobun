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

        // Both calls are queued while the old view is still valid. Replace
        // its registration before either queued operation runs.
        start(first);
        toggle(first);
        replacement = view(711, parent);
        assert(!KillTimer(drawable, current.wParam));
        checkHandles(true);
        retiredCount = gpu.objects.size();
    });
    onUI([&] {
        assert(gpu.objects.size() == retiredCount);
        drawable = native(replacement);
        gpu.delayAdapter = true;
        start(replacement);
    });
    onUI([&] {
        assert(gpu.adapter.callback);
        remove(replacement);
        assert(!IsWindow(drawable));
        const auto before = releases();
        deliverAdapter();
        awaitRelease(before + 1);
        gpu.delayAdapter = false;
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
        start(closing);
    });
    onUI([&] {
        drawOnce(takeTimer(drawable));
        start(closing);
        toggle(closing);
        assert(DestroyWindow(parent));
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
