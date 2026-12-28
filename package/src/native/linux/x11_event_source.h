#pragma once

#include <X11/Xlib.h>
#include <glib.h>

namespace electrobun {

// One source per independently opened CEF parent connection. GDK drains its
// own connection and must never compete with this source for the same events.
class X11EventSource {
    struct Source {
        GSource base;
        Display* display;
        gpointer tag;
        unsigned remaining;
    };
    GSource* source = nullptr;

    // A synchronous Xlib operation may have moved input off the socket.
    // Check both before GLib sleeps and after other sources' prepare hooks.
    static gboolean prepare(GSource* base, gint* timeout) {
        auto* display = reinterpret_cast<Source*>(base)->display;
        *timeout = -1;
        XFlush(display);
        return XEventsQueued(display, QueuedAlready) > 0;
    }

    static gboolean check(GSource* base) {
        auto* self = reinterpret_cast<Source*>(base);
        return g_source_query_unix_fd(base, self->tag) != 0 ||
            XEventsQueued(self->display, QueuedAlready) > 0;
    }

    static gboolean dispatch(GSource* base, GSourceFunc callback, gpointer data) {
        auto* self = reinterpret_cast<Source*>(base);
        if (g_source_query_unix_fd(base, self->tag) & (G_IO_ERR | G_IO_HUP | G_IO_NVAL))
            return G_SOURCE_REMOVE;
        self->remaining = batchLimit;
        if (!callback(data) || g_source_is_destroyed(base)) return G_SOURCE_REMOVE;

        // A permanently ready default-priority source excludes g_idle_add
        // (including worker-to-UI calls). Give every saturated continuation
        // idle priority. A final empty turn restores normal input priority
        // when the last batch happened to fill the budget exactly.
        if (!self->remaining) {
            g_source_set_priority(base, G_PRIORITY_DEFAULT_IDLE);
            g_source_set_ready_time(base, 0);
        } else if (g_source_get_priority(base) == G_PRIORITY_DEFAULT_IDLE) {
            g_source_set_ready_time(base, -1);
            g_source_set_priority(base, G_PRIORITY_DEFAULT);
        }
        return G_SOURCE_CONTINUE;
    }

public:
    // Yield between batches so another ready display or renderer gets a turn.
    static constexpr unsigned batchLimit = 256;

    X11EventSource() = default;
    X11EventSource(const X11EventSource&) = delete;
    ~X11EventSource() { stop(); }

    void attach(Display* display, GSourceFunc callback, gpointer data, GDestroyNotify destroy) {
        static GSourceFuncs functions{prepare, check, dispatch, nullptr, nullptr, nullptr};
        stop();
        source = g_source_new(&functions, sizeof(Source));
        auto* self = reinterpret_cast<Source*>(source);
        self->display = display;
        self->tag = g_source_add_unix_fd(source, ConnectionNumber(display), G_IO_IN);
        g_source_set_name(source, "Electrobun CEF parent X11");
        g_source_set_callback(source, callback, data, destroy);
        g_source_attach(source, nullptr);
    }

    bool current() const { return source && source == g_main_current_source(); }

    bool next(XEvent& event) {
        if (!current()) return false;
        auto* self = reinterpret_cast<Source*>(source);
        if (!self->remaining || !XPending(self->display)) return false;
        --self->remaining;
        XNextEvent(self->display, &event);
        return true;
    }

    void stop() {
        if (!source) return;
        g_source_destroy(source);
        g_source_unref(source);
        source = nullptr;
    }
};

// OSR can perform a round trip on another thread while GLib is blocked.
// Wake only for input that Xlib has already pulled out of the kernel.
struct WakeBufferedX11Input {
    Display* display;
    ~WakeBufferedX11Input() {
        if (!g_main_context_is_owner(g_main_context_default()) &&
            XEventsQueued(display, QueuedAlready) > 0)
            g_main_context_wakeup(nullptr);
    }
};

} // namespace electrobun
