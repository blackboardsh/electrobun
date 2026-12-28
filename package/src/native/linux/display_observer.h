#pragma once

#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <glib-unix.h>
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
            screen_ = gdk_display_get_default_screen(display_);
            if (GDK_IS_X11_DISPLAY(display_) && !watchWorkArea()) {
                stop();
                return 1;
            }
            g_signal_connect(display_, "monitor-added", G_CALLBACK(topology), this);
            g_signal_connect(display_, "monitor-removed", G_CALLBACK(topology), this);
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
        if (workSource_) g_source_remove(workSource_);
        workSource_ = 0;
        if (workDisplay_) XCloseDisplay(workDisplay_);
        workDisplay_ = nullptr;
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

    // GTK 3 queries the work area lazily on X11. It need not emit monitor
    // notifications when a panel changes size or the workspace switches.
    // Subscribe only while needed, on a private connection so teardown cannot
    // overwrite the GDK/CEF connection's shared root event mask.
    Display* workDisplay_ = nullptr;
    guint workSource_ = 0;
    Atom desktop_ = None, workArea_ = None, gtkArea_ = None;

    void updateDesktop() {
        const auto desktop = gdk_x11_screen_get_current_desktop(screen_);
        const auto name = "_GTK_WORKAREAS_D" + std::to_string(desktop);
        gtkArea_ = gdk_x11_get_xatom_by_name_for_display(display_, name.c_str());
    }

    bool watchWorkArea() {
        if (!screen_) return false;
        workDisplay_ = XOpenDisplay(gdk_display_get_name(display_));
        if (!workDisplay_) return false;
        desktop_ = gdk_x11_get_xatom_by_name_for_display(display_, "_NET_CURRENT_DESKTOP");
        workArea_ = gdk_x11_get_xatom_by_name_for_display(display_, "_NET_WORKAREA");
        const Window root = GDK_WINDOW_XID(gdk_screen_get_root_window(screen_));
        XSelectInput(workDisplay_, root, PropertyChangeMask);
        XSync(workDisplay_, False);
        updateDesktop();
        // XSync may have buffered events before installing the fd source.
        consumeProperties();
        workSource_ = g_unix_fd_add(ConnectionNumber(workDisplay_), G_IO_IN, onProperty, this);
        return workSource_ != 0;
    }

    void consumeProperties() {
        while (XPending(workDisplay_)) {
            XEvent event;
            XNextEvent(workDisplay_, &event);
            if (event.type != PropertyNotify) continue;
            const auto atom = event.xproperty.atom;
            if (atom == desktop_) updateDesktop();
            if (atom == desktop_ || atom == workArea_ || atom == gtkArea_) schedule();
        }
    }

    static gboolean onProperty(gint, GIOCondition condition, gpointer data) {
        auto& self = *static_cast<Observer*>(data);
        if (condition & (G_IO_ERR | G_IO_HUP | G_IO_NVAL)) {
            self.workSource_ = 0;
            return G_SOURCE_REMOVE;
        }
        self.consumeProperties();
        return G_SOURCE_CONTINUE;
    }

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
