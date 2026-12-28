// cl /std:c++20 /EHsc appearance_observer_test.cpp user32.lib advapi32.lib windowsapp.lib
#define NOMINMAX
#undef NDEBUG
#include "appearance_observer.h"
#include <cassert>
#include <cstdio>

namespace electrobun {

static void testUIMotion() {
    struct Probe {
        unsigned calls = 0;
        UIMotionSubscription subscription;

        static void changed(void* ctx, bool reduced) {
            auto& self = *static_cast<Probe*>(ctx);
            ++self.calls;
            assert(!self.subscription.update(reduced)); // Reentrant broadcast.
            if (reduced) self.subscription = {}; // Detach in a callback.
        }
        void publish(std::optional<bool> sample) {
            if (auto fn = subscription.update(sample)) fn(this, *sample);
        }
    } probe;
    probe.subscription = {Probe::changed};
    probe.publish(std::nullopt);
    assert(probe.calls == 0);
    probe.publish(false);
    probe.publish(std::nullopt);
    probe.publish(false);
    assert(probe.calls == 1);
    probe.publish(true);
    probe.publish(false);
    assert(probe.calls == 2);
    probe.subscription = {Probe::changed};
    probe.publish(true); // Reattachment receives the same initial preference.
    assert(probe.calls == 3);
}

struct AppearanceObserverTest {
    static inline WindowsAppearance sample;
    static inline unsigned calls, reads;
    static inline bool detach;
    static inline DWORD thread;
    static inline AppearanceObserver observer{[] { ++reads; return sample; }};

    static void receive(uint32_t available, uint32_t flags, uint32_t rgba) {
        assert(GetCurrentThreadId() == thread);
        assert(available == sample.available && flags == sample.flags && rgba == sample.rgba);
        ++calls;
        if (detach) assert(observer.set(nullptr, nullptr) == 0);
    }

    static void flush(HWND hwnd) {
        MSG msg;
        assert(PeekMessageW(&msg, hwnd, AppearanceObserver::refresh, AppearanceObserver::refresh, PM_REMOVE));
        DispatchMessageW(&msg);
    }

    static inline unsigned realCalls;
    static void realSample(uint32_t available, uint32_t flags, uint32_t rgba) {
        assert(GetCurrentThreadId() == thread);
        assert(available && !(flags & ~available) && !(flags & WindowsAppearance::accent));
        assert((available & WindowsAppearance::accent) || !rgba);
        ++realCalls;
    }

    static void run() {
        testUIMotion();
        thread = GetCurrentThreadId();
        const auto module = GetModuleHandleW(nullptr);
        assert(WindowsAppearance::pack({0x40, 0x80, 0x04, 0x24}) == 0x80042440);
        const auto actual = WindowsAppearance::read();
        std::printf("available=%u flags=%u rgba=%08x\n", actual.available, actual.flags, actual.rgba);
        assert(actual.available && !(actual.flags & ~actual.available) && !(actual.flags & 2));
        assert((actual.available & 2) || !actual.rgba);
        BOOL animate;
        if (SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animate, 0))
            assert((actual.available & 8) && !!(actual.flags & 8) == !animate);

        // Spark subscribes and immediately reads a snapshot. On Windows ARM64
        // the second UISettings activation used to fail in a fresh apartment.
        // Exercise repeated subscriptions, refreshes and teardown without
        // imposing any COM initialization on the test thread.
        AppearanceObserver live;
        for (unsigned round = 0; round != 4; ++round) {
            const auto before = realCalls;
            assert(live.set(module, realSample) == 0 && realCalls == before + 1);
            const auto next = WindowsAppearance::read();
            assert(next.available && !(next.flags & ~next.available));
            if (actual.available & WindowsAppearance::accent)
                assert(next.available & WindowsAppearance::accent);
            SendMessageW(live.window, WM_SETTINGCHANGE, 0, 0);
            flush(live.window);
            assert(realCalls == before + 2);
            assert(live.set(module, nullptr) == 0 && !live.window);
        }

        assert(observer.set(module, receive) == 1 && !calls && !observer.window);
        sample = {8, 8, 0};
        assert(observer.set(module, receive) == 0 && calls == 1);
        const HWND hwnd = observer.window;
        assert(hwnd && !IsWindowVisible(hwnd) && !GetParent(hwnd));
        sample = {};
        assert(observer.set(module, [](uint32_t, uint32_t, uint32_t) { assert(false); }) == 1);
        assert(calls == 1 && observer.window == hwnd);
        sample = {15, 5, 0x80042440};
        for (UINT event : {WM_SETTINGCHANGE, WM_THEMECHANGED, WM_SYSCOLORCHANGE,
                           WM_DWMCOLORIZATIONCOLORCHANGED}) {
            const auto before = calls;
            SendMessageW(hwnd, event, 0, 0);
            assert(calls == before);
            flush(hwnd);
            assert(calls == before + 1);
        }
        detach = true;
        const auto before = reads;
        SendMessageW(hwnd, WM_SETTINGCHANGE, 0, 0);
        SendMessageW(hwnd, WM_THEMECHANGED, 0, 0);
        flush(hwnd);
        assert(reads == before + 1);
        assert(calls == 6 && !IsWindow(hwnd) && !observer.window);
        assert(observer.set(module, nullptr) == 0 && calls == 6);
        assert(observer.set(module, receive) == 0 && calls == 7 && !observer.window);
        detach = false;
        assert(observer.set(module, receive) == 0 && calls == 8);
        SendMessageW(observer.window, WM_SETTINGCHANGE, 0, 0);
        MSG queued;
        assert(PeekMessageW(&queued, observer.window, AppearanceObserver::refresh, AppearanceObserver::refresh, PM_REMOVE));
        assert(observer.set(module, nullptr) == 0);
        DispatchMessageW(&queued);
        assert(calls == 8);
    }
};

} // namespace electrobun

int main() { electrobun::AppearanceObserverTest::run(); }
