#pragma once

#include "windows_cef_pump.h"
#include <cstdio>
#include <stdexcept>
#include <thread>

namespace electrobun {

// Real Win32 delivery on a message-only window. No CEF binaries or visible
// desktop are required to test cancellation and reentrant pump behavior.
inline void testWindowsCefPump() {
    auto check = [](bool ok, const char* why) {
        if (!ok) throw std::runtime_error(why);
    };
    HWND window = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                                  nullptr, GetModuleHandleW(nullptr), nullptr);
    check(window != nullptr, "Create CEF pump probe window");
    WindowsCefPump pump;
    pump.attach(window);
    auto read = [&](UINT message) {
        MSG event{};
        const auto limit = GetTickCount64() + 2000;
        while (!PeekMessageW(&event, window, message, message, PM_REMOVE)) {
            check(GetTickCount64() < limit, "Timed out waiting for CEF pump message");
            Sleep(1);
        }
        return event;
    };
    auto receive = [&](UINT message) { return read(message).wParam; };
    auto quiet = [&] {
        Sleep(55);
        MSG event{};
        check(!PeekMessageW(&event, window, WM_TIMER, WM_TIMER, PM_REMOVE), "CEF timer repeated");
    };
    constexpr UINT work = WindowsCefPump::message;
    auto fromWorker = [&](auto schedule) {
        bool ok = false;
        std::thread worker([&] { ok = schedule(); });
        worker.join();
        check(ok, "Schedule CEF worker update");
        return receive(work);
    };

    // A timer retrieved before replacement must not cancel its successor.
    check(pump.schedule(10), "Schedule initial CEF wake");
    const auto stale = receive(WM_TIMER);
    check(pump.schedule(10), "Replace CEF wake");
    check(!pump.take(window, WM_TIMER, stale), "Reject stale CEF timer");
    const auto first = receive(WM_TIMER);
    check(first != stale && first > 3 && pump.take(window, WM_TIMER, first), "Claim replacement");
    // Simulate CEF requesting another deadline inside CefDoMessageLoopWork.
    check(pump.schedule(10), "Rearm inside CEF work");
    check(!pump.take(window, WM_TIMER, first), "Reject consumed CEF timer");
    check(pump.take(window, WM_TIMER, receive(WM_TIMER)), "Claim reentrant CEF timer");
    quiet();

    // A posted worker update supersedes a retrieved timer immediately.
    check(pump.schedule(10), "Arm timer before worker replacement");
    const auto previous = receive(WM_TIMER);
    const auto posted = fromWorker([&] { return pump.schedule(60000) && pump.schedule(10); });
    check(!pump.take(window, WM_TIMER, previous), "Reject worker-superseded timer");
    Sleep(40); // The latest deadline already expired while queued.
    check(pump.take(window, work, posted), "Service expired worker deadline");
    check(!pump.take(window, work, posted), "Reject duplicate worker notification");
    quiet();

    const auto pending = fromWorker([&] { return pump.schedule(40); });
    if (!pump.take(window, work, pending))
        check(pump.take(window, WM_TIMER, receive(WM_TIMER)), "Deliver future worker deadline");
    const auto obsolete = fromWorker([&] { return pump.schedule(60000); });
    check(pump.schedule(10), "Replace pending worker notification");
    check(!pump.take(window, work, obsolete), "Ignore replaced worker notification");
    check(pump.take(window, WM_TIMER, receive(WM_TIMER)), "Preserve owner's deadline");

    check(pump.schedule(0), "Post immediate work");
    const auto replaced = receive(work);
    check(pump.schedule(60000), "Replace immediate work with a delay");
    check(!pump.take(window, work, replaced), "Reject replaced immediate wake");

    const auto burst = fromWorker([&] {
        for (int i = 0; i < 256; ++i)
            if (!pump.schedule(i % 2 ? 0 : -1)) return false;
        return true;
    });
    MSG extra{};
    check(!PeekMessageW(&extra, window, work, work, PM_REMOVE), "Coalesce immediate work");
    check(burst != replaced && pump.take(window, work, burst), "Deliver one fresh wake");
    check(!pump.take(window, work, burst), "Consume immediate work only once");

    check(pump.schedule(10), "Arm before immediate supersession");
    const auto delayed = receive(WM_TIMER);
    check(pump.schedule(-1), "Post negative delay");
    const auto immediate = receive(work);
    check(!pump.take(window, WM_TIMER, delayed), "Immediate work supersedes delayed timer");
    const auto workerDelay = fromWorker([&] { return pump.schedule(60000); });
    check(!pump.take(window, work, immediate), "Worker delay supersedes immediate work");
    check(pump.schedule(0), "Replace queued worker delay");
    check(!pump.take(window, work, workerDelay), "Reject superseded worker deadline");
    const auto retiring = receive(work);
    for (UINT_PTR id = 1; id <= 3; ++id)
        check(!pump.take(window, WM_TIMER, id), "Ignore reserved timer");
    pump.detach(window);
    check(!pump.schedule(1), "Reject work after teardown");
    pump.attach(window);
    check(!pump.take(window, work, retiring), "Reject stale work on reused HWND");
    // Model IFileDialog::Show dispatching CEF work while the outer pump is
    // on the stack. The shutdown watchdog must not wait for the dialog.
    struct Modal {
        WindowsCefPump& pump;
        unsigned depth = 0, calls = 0, maxDepth = 0, watchdog = 0;

        static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM id, LPARAM data) {
            auto& probe = *reinterpret_cast<Modal*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
            if (msg == WM_TIMER && id == 3) {
                KillTimer(hwnd, 3);
                ++probe.watchdog;
            } else if ((msg == WM_TIMER && id == 2) || probe.pump.take(hwnd, msg, id)) {
                probe.pump.run([&] {
                    ++probe.calls;
                    if (++probe.depth > probe.maxDepth) probe.maxDepth = probe.depth;
                    --probe.depth;
                });
            } else {
                return DefWindowProcW(hwnd, msg, id, data);
            }
            return 0;
        }
    } modal{pump};
    const auto previousData = SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&modal));
    const auto previousProc = SetWindowLongPtrW(window, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(Modal::proc));
    check(previousProc != 0, "Install nested pump probe");
    auto dispatch = [&](UINT message) {
        auto event = read(message);
        DispatchMessageW(&event);
    };
    pump.run([&] {
        modal.depth = modal.maxDepth = modal.calls = 1;
        check(pump.schedule(10), "Schedule nested delayed wake");
        dispatch(WM_TIMER);
        check(pump.schedule(0), "Schedule nested immediate wake");
        dispatch(work);
        check(SetTimer(window, 2, 16, nullptr), "Start nested baseline timer");
        dispatch(WM_TIMER);
        KillTimer(window, 2);
        check(SetTimer(window, 3, 10, nullptr), "Start nested shutdown watchdog");
        dispatch(WM_TIMER);
        check(modal.watchdog == 1, "Service shutdown independently");
        check(!PeekMessageW(&extra, window, work, work, PM_REMOVE), "No modal repost loop");
        check(pump.schedule(50), "Preserve future deadline across deferred work");
        --modal.depth;
    });
    check(modal.maxDepth == 1 && modal.calls == 1, "No reentrant CEF work");
    dispatch(work);
    check(modal.calls == 2 && !PeekMessageW(&extra, window, work, work, PM_REMOVE),
          "One deferred wake after nested timer, immediate and baseline work");
    dispatch(WM_TIMER);
    check(modal.calls == 3, "Deferred work preserved future timer");
    pump.run([&] {
        check(pump.schedule(0), "Post work during modal loop");
        dispatch(work);
        check(pump.schedule(0), "Request immediate work on modal exit");
    });
    dispatch(work);
    check(modal.calls == 4 && !PeekMessageW(&extra, window, work, work, PM_REMOVE),
          "Use existing immediate wake for deferred work");
    SetWindowLongPtrW(window, GWLP_WNDPROC, previousProc);
    SetWindowLongPtrW(window, GWLP_USERDATA, previousData);
    std::puts("PASS: nested Windows CEF dispatch, depth one, one follow-up and independent watchdog");

    check(pump.schedule(10), "Schedule delayed work before teardown");
    pump.detach(window);
    quiet();
    check(DestroyWindow(window) != FALSE, "Destroy CEF pump probe window");
    std::puts("PASS: one-shot Windows CEF scheduling and stale wake rejection");
}

} // namespace electrobun
