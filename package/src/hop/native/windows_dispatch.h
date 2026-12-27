#pragma once
#include <stdint.h>
#include <windows.h>

// One Spark runner per process. Its first job starts the app and runs only
// once NativeWrapper's event loop is pumping. Keep the bootstrap timer so
// NativeWrapper can establish DPI awareness before we create any HWND.
namespace spark_dispatch {
using Callback = void (*)(void *);
struct Work {
    Callback call;
    void *context;
};

// A zero-interval SetTimer still waits for a system timer tick. Both incoming
// WebView events and outgoing commands must defer out of guest calls, but
// neither should wait for the next tick. Only post a notification, never a
// callback pointer. Keep the same bounded storage policy as the timer pool.
static constexpr UINT wake = WM_APP + 42;
static SRWLOCK lock = SRWLOCK_INIT;
static HWND window;
static Work jobs[32];
static unsigned head, count;
static constexpr unsigned capacity = sizeof(jobs) / sizeof(jobs[0]);

static LRESULT CALLBACK receive(HWND hwnd, UINT message, WPARAM w, LPARAM l) {
    if (message != wake) return DefWindowProcW(hwnd, message, w, l);
    Work job = {};
    AcquireSRWLockExclusive(&lock);
    if (hwnd == window && count) {
        job = jobs[head];
        jobs[head] = {};
        head = (head + 1) % capacity;
        --count;
    }
    ReleaseSRWLockExclusive(&lock);
    // Exactly one callback per message. A nested post gets its own turn.
    if (job.call) job.call(job.context);
    return 0;
}

static void initialize() {
    WNDCLASSW cls = {};
    cls.hInstance = GetModuleHandleW(nullptr);
    cls.lpszClassName = L"Electrobun.Spark.Dispatch";
    cls.lpfnWndProc = receive;
    if (!RegisterClassW(&cls)) return;
    HWND hwnd = CreateWindowExW(0, cls.lpszClassName, nullptr, 0, 0, 0, 0, 0,
                                HWND_MESSAGE, nullptr, cls.hInstance, nullptr);
    AcquireSRWLockExclusive(&lock);
    window = hwnd;
    ReleaseSRWLockExclusive(&lock);
}

struct Timer {
    UINT_PTR id;
    Work job;
};
static Timer timers[32];
static void CALLBACK runTimer(HWND, UINT, UINT_PTR id, DWORD) {
    KillTimer(nullptr, id);
    for (auto &timer : timers)
        if (timer.id == id) {
            auto job = timer.job;
            timer = {};
            static bool started;
            if (!started) {
                started = true;
                initialize();
            }
            job.call(job.context);
            return;
        }
}

static bool schedule(uint32_t ms, void *ctx, Callback fn) {
    if (!ms) {
        AcquireSRWLockExclusive(&lock);
        if (window) {
            bool posted = count < capacity && PostMessageW(window, wake, 0, 0);
            if (posted) {
                jobs[(head + count) % capacity] = {fn, ctx};
                ++count;
            }
            ReleaseSRWLockExclusive(&lock);
            return posted;
        }
        ReleaseSRWLockExclusive(&lock);
    }
    // Delays, bootstrap and the no-window fallback retain the existing
    // event-thread timer path. SetTimer supplies the actual timer ID.
    for (auto &timer : timers)
        if (!timer.id) {
            timer = {SetTimer(nullptr, 0, ms, runTimer), {fn, ctx}};
            return timer.id != 0;
        }
    return false;
}
} // namespace spark_dispatch
