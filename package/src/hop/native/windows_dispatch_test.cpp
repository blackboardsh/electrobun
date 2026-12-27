// cl /std:c++17 windows_dispatch_test.cpp user32.lib
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "windows_dispatch.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>

using namespace spark_dispatch;
static DWORD mainThread;
static uintptr_t calls;

static void record(void *ctx) {
    assert(GetCurrentThreadId() == mainThread);
    assert(++calls == (uintptr_t)ctx);
    if (calls == 2) {
        // The first slot must already be free even if every slot was used.
        assert(schedule(0, (void *)34, record));
        assert(calls == 2);
    }
}

static DWORD WINAPI postWorker(void *) {
    assert(schedule(0, (void *)35, record));
    return 0;
}

static DWORD WINAPI rejectWorkerTimers(void *) {
    assert(!schedule(0, nullptr, record));
    assert(!schedule(10, nullptr, record));
    return 0;
}

static void worker(LPTHREAD_START_ROUTINE fn) {
    HANDLE thread = CreateThread(nullptr, 0, fn, nullptr, 0, nullptr);
    assert(thread && WaitForSingleObject(thread, 5000) == WAIT_OBJECT_0);
    CloseHandle(thread);
}

static unsigned turns;
static bool timerRan;

static void repeat(void *) {
    ++turns;
    if (turns < burstLimit * 2 + 1) assert(schedule(0, nullptr, repeat));
}

static void checkFairness(void *) {
    assert(turns <= burstLimit);
    timerRan = true;
}

static void pumpTimer() {
    MSG msg;
    assert(GetMessageW(&msg, nullptr, WM_TIMER, WM_TIMER) == 1);
    DispatchMessageW(&msg);
}

static void pumpPosted() {
    MSG msg;
    assert(PeekMessageW(&msg, window, wake, wake, PM_REMOVE));
    assert(msg.wParam == 0 && msg.lParam == 0);
    DispatchMessageW(&msg);
}

int main() {
    mainThread = GetCurrentThreadId();
    assert(schedule(0, (void *)1, record));
    assert(!window && !calls && !canPostFromWorker());
    worker(rejectWorkerTimers); // No HWND yet, only the owner may use timers.
    pumpTimer();
    assert(window && calls == 1);
    for (uintptr_t i = 2; i <= 33; ++i) assert(schedule(0, (void *)i, record));
    assert(!schedule(0, (void *)999, record));
    assert(canPostFromWorker()); // Temporary saturation.
    for (uintptr_t i = 2; i <= 34; ++i) {
        assert(calls == i - 1);
        pumpPosted();
    }
    assert(calls == 34);
    worker(postWorker);
    pumpPosted();
    assert(calls == 35);
    assert(schedule(10, (void *)36, record));
    pumpTimer();
    assert(calls == 36);

    // A perpetually posted WM_APP chain would starve even a due timer.
    assert(schedule(1, nullptr, checkFairness));
    assert(schedule(0, nullptr, repeat));
    Sleep(50);
    while (!timerRan || turns < burstLimit * 2 + 1) {
        MSG msg;
        assert(GetMessageW(&msg, nullptr, 0, 0) == 1);
        DispatchMessageW(&msg);
    }
    assert(state == State::idle && !count);

    // Force the registration failure path by retaining the existing class.
    // The fallback accepts owner timers but can never post worker completions.
    assert(DestroyWindow(window));
    window = nullptr;
    initialize();
    assert(!canPostFromWorker());
    worker(rejectWorkerTimers);
    assert(schedule(0, (void *)37, record));
    pumpTimer();
    assert(calls == 37 && !canPostFromWorker());
}
