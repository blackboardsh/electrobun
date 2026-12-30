#pragma once
#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif
#include <cstring>

namespace electrobun {
inline bool preferWayland(bool cef, const char* webkitOnly, const char* socket) {
#ifdef GDK_WINDOWING_WAYLAND
    return !cef && webkitOnly && !std::strcmp(webkitOnly, "1") && socket && *socket;
#else
    return false;
#endif
}

// GTK thread only. The compositor can decline the request even after GTK
// accepts the token. Never store a token for a later, unrelated show().
inline bool presentGtkWithToken(GtkWindow* window, const char* token) {
    if (!window || !token || !*token || strnlen(token, 4097) > 4096 ||
        !g_utf8_validate(token, -1, nullptr)) return false;
    for (const char* p = token; *p; p = g_utf8_next_char(p)) {
        const auto c = g_utf8_get_char(p);
        if (g_unichar_iscntrl(c) || g_unichar_isspace(c)) return false;
    }

    auto* widget = GTK_WIDGET(window);
    auto* display = gtk_widget_get_display(widget);
    if (GDK_IS_X11_DISPLAY(display)) {
        gtk_window_set_startup_id(window, token);
#ifdef GDK_WINDOWING_WAYLAND
    } else if (GDK_IS_WAYLAND_DISPLAY(display)) {
        gdk_wayland_display_set_startup_notification_id(display, token);
#endif
    } else {
        return false;
    }
    gtk_window_deiconify(window);
    gtk_widget_show_all(widget);
    gtk_window_present(window);
    return true;
}
} // namespace electrobun
