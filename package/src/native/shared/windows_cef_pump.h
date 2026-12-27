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
    UINT_PTR immediate_ = 0;
    UINT_PTR posted_ = 0;
    UINT_PTR armed_ = 0;
    ULONGLONG deadline_ = 0;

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
        immediate_ = ticket();
    }

    // Owner thread, before DestroyWindow. Serialize with the actual
    // PostMessage, not just the read of the HWND, to avoid posting to reuse.
    void detach(HWND window) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (window != window_) return;
        cancel();
        posted_ = 0;
        window_ = nullptr;
    }

    HWND window() {
        std::lock_guard<std::mutex> lock(mutex_);
        return window_;
    }

    bool schedule(int64_t delayMs) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!window_) return false;
        if (delayMs <= 0) return PostMessageW(window_, message, immediate_, 0) != FALSE;
        const UINT delay = delayMs > USER_TIMER_MAXIMUM ? USER_TIMER_MAXIMUM : static_cast<UINT>(delayMs);
        if (GetCurrentThreadId() == owner_) {
            posted_ = 0; // supersede an earlier worker request
            return arm(ticket(), delay);
        }
        // Coalesce worker updates. Time spent queued counts toward the delay.
        if (!posted_) {
            const auto id = ticket();
            if (!PostMessageW(window_, message, id, 0)) return false;
            posted_ = id;
        }
        deadline_ = GetTickCount64() + delay;
        return true;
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
        if (id == immediate_) return true;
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
