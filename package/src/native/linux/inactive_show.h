#pragma once
#include <gtk/gtk.h>
#include <X11/Xlib.h>
#include <X11/Xatom.h>

namespace electrobun {
inline void showGtkInactive(GtkWindow* window) {
    // GTK otherwise asks for focus on the first map, even without present().
    const gboolean previous = gtk_window_get_focus_on_map(window);
    gtk_window_set_focus_on_map(window, FALSE);
    gtk_widget_show_all(GTK_WIDGET(window));
    gtk_window_set_focus_on_map(window, previous);
}

inline void mapX11Window(Display* display, Window window, bool activate) {
    // EWMH specifies zero as an explicit request to map without focus.
    // Use a native long for format 32, as required by XChangeProperty.
    const Atom userTime = XInternAtom(display, "_NET_WM_USER_TIME", False);
    if (activate) {
        XDeleteProperty(display, window, userTime);
    } else {
        const unsigned long zero = 0;
        XChangeProperty(display, window, userTime, XA_CARDINAL, 32, PropModeReplace,
                        reinterpret_cast<const unsigned char*>(&zero), 1);
    }
    XMapWindow(display, window);
}
} // namespace electrobun
