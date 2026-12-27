#pragma once

#include <gtk/gtk.h>
#include <cstdint>
#include <sstream>
#include <string>
#include <vector>

namespace electrobun::screens {

// GDK uses logical coordinates. IDs are indices in the current snapshot,
// including the primary monitor (which need not be first).
inline std::string json(GdkDisplay* display, bool primaryOnly = false) {
    const int count = display ? gdk_display_get_n_monitors(display) : 0;
    if (!count) return primaryOnly ? "{}" : "[]";
    auto* primary = gdk_display_get_primary_monitor(display);
    if (!primary) primary = gdk_display_get_monitor(display, 0);
    std::ostringstream out;
    if (!primaryOnly) out << '[';
    bool first = true;
    for (int i = 0; i < count; ++i) {
        auto* monitor = gdk_display_get_monitor(display, i);
        if (!monitor || (primaryOnly && monitor != primary)) continue;
        GdkRectangle geometry{}, work{};
        gdk_monitor_get_geometry(monitor, &geometry);
        gdk_monitor_get_workarea(monitor, &work);
        auto rect = [&](GdkRectangle r) {
            out << "{\"x\":" << r.x << ",\"y\":" << r.y
                << ",\"width\":" << r.width << ",\"height\":" << r.height << '}';
        };
        if (!first) out << ',';
        first = false;
        out << "{\"id\":" << i << ",\"bounds\":";
        rect(geometry);
        out << ",\"workArea\":";
        rect(work);
        out << ",\"scaleFactor\":" << gdk_monitor_get_scale_factor(monitor)
            << ",\"isPrimary\":" << (monitor == primary ? "true" : "false") << '}';
    }
    if (!primaryOnly) out << ']';
    if (primaryOnly && first) return "{}";
    return out.str();
}

// Owned entirely by the UI thread. Coalesce the burst of related GDK signals
// into one snapshot after reconfiguration, without a timer or startup work.
class Observer {
public:
    using Wake = void (*)();

    uint32_t set(Wake wake) {
        if (!wake) {
            stop();
            return 0;
        }
        if (!display_) {
            display_ = gdk_display_get_default();
            if (!display_) return 1;
            g_signal_connect(display_, "monitor-added", G_CALLBACK(topology), this);
            g_signal_connect(display_, "monitor-removed", G_CALLBACK(topology), this);
            screen_ = gdk_display_get_default_screen(display_);
            if (screen_) g_signal_connect(screen_, "monitors-changed", G_CALLBACK(layout), this);
            connectMonitors();
            previous_ = json(display_);
        }
        wake_ = wake;
        return 0;
    }

    void stop() {
        wake_ = nullptr;
        if (pending_) g_source_remove(pending_);
        pending_ = 0;
        topologyChanged_ = false;
        disconnectMonitors();
        if (screen_) g_signal_handlers_disconnect_by_data(screen_, this);
        if (display_) g_signal_handlers_disconnect_by_data(display_, this);
        screen_ = nullptr;
        display_ = nullptr;
        previous_.clear();
    }

private:
    Wake wake_ = nullptr;
    GdkDisplay* display_ = nullptr;
    GdkScreen* screen_ = nullptr;
    std::vector<GdkMonitor*> monitors_;
    std::string previous_;
    guint pending_ = 0;
    bool topologyChanged_ = false;

    void connectMonitors() {
        const int count = gdk_display_get_n_monitors(display_);
        for (int i = 0; i < count; ++i) {
            auto* monitor = gdk_display_get_monitor(display_, i);
            if (!monitor) continue;
            g_object_ref(monitor);
            monitors_.push_back(monitor);
            for (auto signal : {"notify::geometry", "notify::workarea", "notify::scale-factor"})
                g_signal_connect(monitor, signal, G_CALLBACK(property), this);
        }
    }

    void disconnectMonitors() {
        for (auto* monitor : monitors_) {
            g_signal_handlers_disconnect_by_data(monitor, this);
            g_object_unref(monitor);
        }
        monitors_.clear();
    }

    static void topology(GdkDisplay*, GdkMonitor*, Observer* self) {
        self->topologyChanged_ = true;
        self->schedule();
    }
    static void layout(GdkScreen*, Observer* self) { self->schedule(); }
    static void property(GObject*, GParamSpec*, Observer* self) { self->schedule(); }

    void schedule() {
        if (!pending_) pending_ = g_idle_add(drain, this);
    }

    static gboolean drain(gpointer data) {
        auto& self = *static_cast<Observer*>(data);
        self.pending_ = 0;
        const bool changed = self.topologyChanged_;
        self.topologyChanged_ = false;
        if (changed) {
            self.disconnectMonitors();
            self.connectMonitors();
        }
        auto snapshot = json(self.display_);
        if (changed || snapshot != self.previous_) {
            self.previous_.swap(snapshot);
            // The callback may detach synchronously.
            if (self.wake_) self.wake_();
        }
        return G_SOURCE_REMOVE;
    }
};

} // namespace electrobun::screens
