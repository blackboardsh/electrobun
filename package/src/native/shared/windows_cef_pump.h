#pragma once

#include <windows.h>
#include <cstdint>
#include <mutex>

namespace electrobun {

// OnScheduleMessagePumpWork may run on any thread. Only the pump window's
// owner arms or cancels timers. No CEF callback runs under the posting lock.
class WindowsCefPump {
    std::mutex mutex_;
    HWND window_ = nullptr;
    DWORD owner_ = 0;
    UINT_PTR next_ = 4; // 2 and 3 belong to the baseline and shutdown timers
    UINT_PTR posted_ = 0;
    UINT_PTR armed_ = 0;
    ULONGLONG deadline_ = 0;

    // Owner-thread state. A modal dialog can dispatch pump messages while
    // CEF is still on the stack, including the repeating baseline timer.
    bool active_ = false;
    bool deferred_ = false;
    UINT_PTR followUp_ = 0;

    UINT_PTR ticket() {
        const auto id = next_++;
        if (next_ < 4) next_ = 4;
        return id;
    }

    void cancel() {
        if (armed_) KillTimer(window_, armed_);
        armed_ = 0;
    }

    // Fresh IDs distinguish a stale WM_TIMER already retrieved before
    // KillTimer from the replacement. On failure the baseline still runs.
    bool arm(UINT_PTR id, UINT delay) {
        cancel();
        if (!SetTimer(window_, id, delay, nullptr)) return false;
        armed_ = id;
        return true;
    }

public:
    static constexpr UINT message = WM_USER + 100;

    void attach(HWND window) {
        std::lock_guard<std::mutex> lock(mutex_);
        window_ = window;
        owner_ = GetCurrentThreadId();
    }

    // Owner thread, before DestroyWindow. Serialize with the actual
    // PostMessage, not just the read of the HWND, to avoid posting to reuse.
    void detach(HWND window) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (window != window_) return;
        cancel();
        posted_ = followUp_ = 0;
        deferred_ = false;
        owner_ = 0;
        window_ = nullptr;
    }

    HWND window() {
        std::lock_guard<std::mutex> lock(mutex_);
        return window_;
    }

    bool schedule(int64_t delayMs) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!window_) return false;
        const bool immediate = delayMs <= 0;
        const auto delay = delayMs > USER_TIMER_MAXIMUM ? USER_TIMER_MAXIMUM : delayMs;
        if (!immediate && GetCurrentThreadId() == owner_) {
            posted_ = 0; // supersede pending immediate or worker work
            return arm(ticket(), static_cast<UINT>(delay));
        }
        // One posted wake per burst. Switching between immediate work and
        // a worker deadline invalidates even an already-retrieved message.
        if (!posted_ || immediate != (deadline_ == 0)) {
            const auto id = ticket();
            if (!PostMessageW(window_, message, id, 0)) return false;
            posted_ = id;
        }
        deadline_ = immediate ? 0 : GetTickCount64() + delay;
        return true;
    }

    // All entry points, including startup and shutdown drain, run on the
    // window owner. Never spin or repeatedly post into a nested modal loop.
    template<typename Work>
    void run(Work work) {
        if (GetCurrentThreadId() != owner_) return;
        if (active_) {
            deferred_ = true;
            return;
        }
        followUp_ = 0; // this call also services any outstanding follow-up
        active_ = true;
        work();
        active_ = false;
        if (!deferred_) return;
        deferred_ = false;
        std::lock_guard<std::mutex> lock(mutex_);
        if (!window_ || (posted_ && !deadline_)) return;
        // Do not replace a future CEF deadline with this internal wake.
        const auto id = ticket();
        if (PostMessageW(window_, message, id, 0)) followUp_ = id;
    }

    // Return true only when work is due. Disarm before entering CEF because
    // CefDoMessageLoopWork can synchronously request the next delay.
    bool take(HWND window, UINT msg, WPARAM id) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!window_ || window != window_ || !id) return false;
        if (msg == WM_TIMER) {
            if (id != armed_) return false;
            cancel();
            return !posted_;
        }
        if (msg != message) return false;
        if (id == followUp_) {
            followUp_ = 0;
            return !posted_ || deadline_ != 0; // a pending immediate wake suffices
        }
        if (id != posted_) return false;
        posted_ = 0;
        const auto now = GetTickCount64();
        if (now >= deadline_) {
            cancel();
            return true;
        }
        arm(id, static_cast<UINT>(deadline_ - now));
        return false;
    }
};

} // namespace electrobun
