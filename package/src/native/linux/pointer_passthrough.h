#pragma once
#include <gtk/gtk.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/shape.h>

namespace electrobun {
inline bool enableGtkPointerPassthrough(GtkWidget* widget) {
    if (!gdk_display_supports_input_shapes(gtk_widget_get_display(widget))) return false;
    gtk_window_set_accept_focus(GTK_WINDOW(widget), FALSE);
    gtk_window_set_focus_on_map(GTK_WINDOW(widget), FALSE);
    // Store an empty input region on the widget so it survives remapping.
    cairo_region_t* empty = cairo_region_create();
    const bool ok = cairo_region_status(empty) == CAIRO_STATUS_SUCCESS;
    if (ok) gtk_widget_input_shape_combine_region(widget, empty);
    cairo_region_destroy(empty);
    return ok;
}

inline bool enableX11PointerPassthrough(Display* display, Window window) {
    int major = 0, minor = 0;
    if (!display || !window || !XShapeQueryVersion(display, &major, &minor) ||
        major < 1 || (major == 1 && minor < 1)) return false;
    XWMHints fallback{};
    XWMHints* existing = XGetWMHints(display, window);
    XWMHints* hints = existing ? existing : &fallback;
    hints->flags |= InputHint;
    hints->input = False;
    XSetWMHints(display, window, hints);
    if (existing) XFree(existing);
    XShapeCombineRectangles(display, window, ShapeInput, 0, 0, nullptr, 0, ShapeSet, Unsorted);
    XFlush(display);
    return true;
}
} // namespace electrobun
