#pragma once

#include <atomic>
#include <glib.h>

namespace electrobun {

// One paced callback per attachment. The host mutex also protects cancellation
// from a handler setter running off the event thread. GLib source destruction
// is thread-safe, and no UI callback or Zig context is retained by the timer.
class UIFrameTimer {
    std::atomic<guint64> registration{0};
    GSource* source = nullptr;
    bool immediate = false;
    bool hidden = false;

public:
    UIFrameTimer() = default;
    UIFrameTimer(const UIFrameTimer&) = delete;
    UIFrameTimer& operator=(const UIFrameTimer&) = delete;
    ~UIFrameTimer() { cancel(); }

    void cancel() {
        if (!source) return;
        g_source_destroy(source);
        g_source_unref(source);
        source = nullptr;
    }

    // Worker requests can wait in the main queue through detach/reattach or
    // replacement of the entire native view. Do not enqueue a handler pointer.
    void bind(bool enabled) {
        static std::atomic<guint64> next{1};
        cancel();
        registration.store(enabled ? next.fetch_add(1, std::memory_order_relaxed) : 0,
                           std::memory_order_relaxed);
    }

    guint64 token() const { return registration.load(std::memory_order_relaxed); }

    void setHidden(bool value) {
        hidden = value;
        if (hidden && !immediate) cancel();
    }

    bool request(guint viewId, guint paceMs, guint delayMs, GSourceFunc tick, guint64 queuedFor = 0) {
        if (delayMs > 500 || (queuedFor && queuedFor != token())) return false;
        // Suppress blinks without triggering the caller's immediate fallback.
        // Showing the view requests a fresh paced frame.
        if (delayMs && hidden) return true;
        // An input or animation frame supersedes a caret deadline, never the
        // other way around. Let that frame compute the next blink deadline.
        if (source && immediate) return true;
        cancel();
        immediate = delayMs == 0;
        source = g_timeout_source_new(MAX(paceMs, delayMs));
        g_source_set_callback(source, tick, GUINT_TO_POINTER(viewId), nullptr);
        if (g_source_attach(source, nullptr)) return true;
        cancel();
        return false;
    }

    bool consume() {
        // A detached source may already be dispatching, or its numeric view
        // ID may belong to a replacement view. Never consume that view's tick.
        if (!source || source != g_main_current_source()) return false;
        g_source_unref(source);
        source = nullptr;
        return true;
    }
};

}  // namespace electrobun
