#pragma once
#include <stdint.h>
#include <stdlib.h>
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
// quit() returns void. An approved deferred relaunch must be able to
// continue even if the guest just filled the ordinary queue. Keep one
// reserved slot in the same FIFO so no worker or polling timer is needed.
static constexpr unsigned capacity = 32;
static constexpr unsigned slots = capacity + 1;
static Work jobs[slots];
static unsigned head, count, approvalIndex = slots;

// Posted messages have priority over input, paint and timers. Coalesce
// notifications and yield to those lower priorities after a sustained burst.
// Only the pump thread arms or cancels the continuation timer.
static constexpr unsigned burstLimit = 64;
static constexpr UINT_PTR continuation = 1;
enum class State { idle, posted, running, yielding };
static State state = State::idle;
static unsigned burst;
static DWORD owner;

static LRESULT CALLBACK receive(HWND hwnd, UINT message, WPARAM w, LPARAM l) {
    const bool resume = message == WM_TIMER && w == continuation;
    if (!resume && message != wake) return DefWindowProcW(hwnd, message, w, l);
    AcquireSRWLockExclusive(&lock);
    if (hwnd != window || state != (resume ? State::yielding : State::posted)) {
        ReleaseSRWLockExclusive(&lock);
        return 0;
    }
    if (resume) KillTimer(hwnd, continuation);
    state = State::running;
    Work job = jobs[head];
    jobs[head] = {};
    if (approvalIndex == head) approvalIndex = slots;
    head = (head + 1) % slots;
    --count;
    ReleaseSRWLockExclusive(&lock);

    // A callback may enqueue more work. Keep it asynchronous even if the
    // callback runs a nested message pump.
    job.call(job.context);

    AcquireSRWLockExclusive(&lock);
    if (!count) {
        state = State::idle;
        burst = 0;
    } else if (++burst < burstLimit && PostMessageW(hwnd, wake, 0, 0)) {
        state = State::posted;
    } else {
        burst = 0;
        if (SetTimer(hwnd, continuation, USER_TIMER_MINIMUM, nullptr))
            state = State::yielding;
        else if (PostMessageW(hwnd, wake, 0, 0))
            state = State::posted;
        else
            abort(); // Both wake paths failed for work we already accepted.
    }
    ReleaseSRWLockExclusive(&lock);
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
static Timer timers[slots];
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

// Without a dispatch window only the event thread can schedule timers.
// Temporary queue saturation does not change this capability.
static bool canPostFromWorker() {
    AcquireSRWLockShared(&lock);
    const bool available = window != nullptr;
    ReleaseSRWLockShared(&lock);
    return available;
}

static bool schedule(uint32_t ms, void *ctx, Callback fn, bool approval = false) {
    AcquireSRWLockExclusive(&lock);
    // The runner posts begin on the UI thread before launching any workers.
    if (!owner) owner = GetCurrentThreadId();
    if (!ms && window) {
        const bool reserved = approvalIndex != slots;
        bool accepted = approval ? !reserved : count < capacity + unsigned(reserved);
        if (accepted && state == State::idle) {
            accepted = PostMessageW(window, wake, 0, 0) != 0;
            if (accepted) state = State::posted;
        }
        if (accepted) {
            const unsigned tail = (head + count) % slots;
            if (approval) approvalIndex = tail;
            jobs[tail] = {fn, ctx};
            ++count;
        }
        ReleaseSRWLockExclusive(&lock);
        if (accepted || !approval || reserved) return accepted;
        // The queue was idle but PostMessage failed. Try the owner timer.
    } else {
        ReleaseSRWLockExclusive(&lock);
    }
    if (owner != GetCurrentThreadId()) return false;
    // Delays, bootstrap and the no-window fallback retain the existing
    // event-thread timer path. SetTimer supplies the actual timer ID.
    const unsigned end = approval ? slots : capacity;
    for (unsigned i = approval ? capacity : 0; i < end; ++i) {
        if (timers[i].id) continue;
        timers[i] = {SetTimer(nullptr, 0, ms, runTimer), {fn, ctx}};
        return timers[i].id != 0;
    }
    return false;
}
} // namespace spark_dispatch
