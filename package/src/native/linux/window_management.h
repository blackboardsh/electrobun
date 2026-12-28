#pragma once

#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace electrobun::windows {

struct Limits {
    int minWidth = 0, minHeight = 0, maxWidth = 0, maxHeight = 0;

    static int pixels(double value) {
        return value == 0 ? 0 : std::max(1, static_cast<int>(std::round(value)));
    }

    void constrain(int& width, int& height) const {
        width = std::clamp(width, std::max(1, minWidth), maxWidth ? maxWidth : G_MAXINT);
        height = std::clamp(height, std::max(1, minHeight), maxHeight ? maxHeight : G_MAXINT);
    }

    void apply(GtkWindow* window) const {
        GdkGeometry hints{};
        int flags = 0;
        if (minWidth || minHeight) {
            flags |= GDK_HINT_MIN_SIZE;
            hints.min_width = std::max(1, minWidth);
            hints.min_height = std::max(1, minHeight);
        }
        if (maxWidth || maxHeight) {
            flags |= GDK_HINT_MAX_SIZE;
            hints.max_width = maxWidth ? maxWidth : G_MAXINT;
            hints.max_height = maxHeight ? maxHeight : G_MAXINT;
        }
        gtk_window_set_geometry_hints(window, nullptr, &hints, static_cast<GdkWindowHints>(flags));
        int width, height;
        gtk_window_get_size(window, &width, &height);
        int w = width, h = height;
        constrain(w, h);
        if (w != width || h != height) gtk_window_resize(window, w, h);
    }

    // Preserve positions, gravity and any unrelated hints supplied by the WM.
    // A fixed window can still be resized by the application.
    void apply(Display* display, Window window, bool resizable, int width, int height) const {
        XSizeHints hints{};
        long supplied = 0;
        XGetWMNormalHints(display, window, &hints, &supplied);
        hints.flags &= ~(PMinSize | PMaxSize);
        if (!resizable || minWidth || minHeight) {
            hints.flags |= PMinSize;
            hints.min_width = resizable ? std::max(1, minWidth) : width;
            hints.min_height = resizable ? std::max(1, minHeight) : height;
        }
        if (!resizable || maxWidth || maxHeight) {
            hints.flags |= PMaxSize;
            hints.max_width = resizable ? (maxWidth ? maxWidth : 65535) : width;
            hints.max_height = resizable ? (maxHeight ? maxHeight : 65535) : height;
        }
        XSetWMNormalHints(display, window, &hints);
    }
};

inline void parentDestroyed(GtkWidget*, GtkWindow* child) {
    // GTK automatically drops the transient_for link on parent destruction,
    // but otherwise leaves the surviving child modal.
    gtk_window_set_modal(child, FALSE);
}

inline void setParent(GtkWindow* child, GtkWindow* parent, bool modal) {
    gtk_window_set_modal(child, FALSE);
    if (auto* old = gtk_window_get_transient_for(child)) {
        g_signal_handlers_disconnect_by_func(old, reinterpret_cast<gpointer>(parentDestroyed), child);
        gtk_window_set_transient_for(child, nullptr);
    }
    if (!parent) return;
    // Without a private group a modal GTK child grabs unrelated app windows.
    // GTK puts the transient child in this group until it is detached.
    if (!gtk_window_has_group(parent)) {
        auto* group = gtk_window_group_new();
        gtk_window_group_add_window(group, parent);
        g_object_unref(group);
    }
    gtk_window_set_destroy_with_parent(child, FALSE);
    gtk_window_set_transient_for(child, parent);
    g_signal_connect_object(parent, "destroy", G_CALLBACK(parentDestroyed), child,
                            static_cast<GConnectFlags>(0));
    gtk_window_set_modal(child, modal);
}

inline void closing(GtkWindow* child) {
    auto* parent = gtk_window_get_transient_for(child);
    if (!parent) return;
    const bool focused = gtk_window_is_active(child);
    setParent(child, nullptr, false);
    if (focused && gtk_widget_get_mapped(GTK_WIDGET(parent))) {
        auto* native = gtk_widget_get_window(GTK_WIDGET(parent));
        if (native && !(gdk_window_get_state(native) & GDK_WINDOW_STATE_ICONIFIED))
            gtk_window_present(parent);
    }
}

struct X11Policy {
    Limits limits;
    bool resizable = true;
    Window parent = None;
    bool modal = false;

    void constrain(Display* display, Window window, int& w, int& h) const {
        limits.constrain(w, h);
        if (!resizable) limits.apply(display, window, false, w, h);
    }

    bool apply(Display* display, Window window) const {
        XWindowAttributes attrs{};
        if (!XGetWindowAttributes(display, window, &attrs)) return false;
        int w = attrs.width, h = attrs.height;
        limits.constrain(w, h);
        limits.apply(display, window, resizable, w, h);
        if (w != attrs.width || h != attrs.height) XResizeWindow(display, window, w, h);
        XFlush(display);
        return true;
    }

    uint32_t setParent(Display* display, Window window, Window owner, bool isModal) {
        if (isModal && !gdk_x11_screen_supports_net_wm_hint(
                gdk_screen_get_default(), gdk_atom_intern_static_string("_NET_WM_STATE_MODAL")))
            return 1;
        if (modal != isModal && !setModal(display, window, isModal)) return 4;
        if (owner) XSetTransientForHint(display, window, owner);
        else XDeleteProperty(display, window, XA_WM_TRANSIENT_FOR);
        parent = owner;
        modal = isModal;
        XFlush(display);
        return 0;
    }

private:
    static bool setModal(Display* display, Window window, bool enabled) {
        const Atom state = XInternAtom(display, "_NET_WM_STATE", False);
        const Atom flag = XInternAtom(display, "_NET_WM_STATE_MODAL", False);
        XWindowAttributes attrs{};
        if (!XGetWindowAttributes(display, window, &attrs)) return false;
        if (attrs.map_state != IsUnmapped) {
            XEvent change{};
            change.xclient.type = ClientMessage;
            change.xclient.window = window;
            change.xclient.message_type = state;
            change.xclient.format = 32;
            change.xclient.data.l[0] = enabled ? 1 : 0; // ADD / REMOVE
            change.xclient.data.l[1] = flag;
            change.xclient.data.l[3] = 1; // normal application
            return XSendEvent(display, attrs.root, False,
                              SubstructureRedirectMask | SubstructureNotifyMask, &change) != 0;
        }
        // An unmapped client must set the initial property directly, without
        // dropping unrelated states such as always-on-top.
        Atom type = None;
        int format = 0;
        unsigned long count = 0, remaining = 0;
        unsigned char* bytes = nullptr;
        const auto result = XGetWindowProperty(display, window, state, 0, 1024, False,
                                                XA_ATOM, &type, &format, &count, &remaining, &bytes);
        const bool valid = result == Success && !remaining &&
                           (type == None || (type == XA_ATOM && format == 32));
        std::vector<Atom> states;
        if (valid && count) {
            const auto* atoms = reinterpret_cast<const Atom*>(bytes);
            states.assign(atoms, atoms + count);
        }
        if (bytes) XFree(bytes);
        if (!valid) return false;
        states.erase(std::remove(states.begin(), states.end(), flag), states.end());
        if (enabled) states.push_back(flag);
        XChangeProperty(display, window, state, XA_ATOM, 32, PropModeReplace,
                        reinterpret_cast<const unsigned char*>(states.data()), states.size());
        return true;
    }
};

} // namespace electrobun::windows
