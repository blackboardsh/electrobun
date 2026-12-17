#include <webkit2/webkit2.h>
#include "../webkit_mask.h"
#include <cassert>
#include <cstdio>

using electrobun::WebKitMask;

static void settle() {
    // Allow GTK's frame clock to deliver pending size allocations.
    for (int i = 0; i < 50; ++i) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(2000);
    }
}

static void check(GtkWidget* popup, GtkWidget* layer, int x, int y, bool visible, bool input) {
    auto* top = gtk_widget_get_window(popup);
    auto* window = gtk_widget_get_parent_window(layer);
    assert(window != top && gdk_window_has_native(window));
    auto* region = gdk_window_get_visible_region(window);
    assert(bool(cairo_region_contains_point(region, x, y)) == visible);
    cairo_region_destroy(region);

    // Query the X server directly. On X11 GTK's device-position API can
    // return null over a native child. Both potential targets here are
    // native siblings so we can identify exactly which received the hit.
    auto* overlay = gtk_widget_get_parent(layer);
    auto* base = gtk_widget_get_window(gtk_bin_get_child(GTK_BIN(overlay)));
    auto* display = gdk_window_get_display(top);
    auto* xdisplay = GDK_DISPLAY_XDISPLAY(display);
    const int scale = gdk_window_get_scale_factor(top);
    XWarpPointer(xdisplay, None, GDK_WINDOW_XID(top), 0, 0, 0, 0,
                 x * scale, y * scale);
    Window root, child;
    int rx, ry, wx, wy;
    unsigned int modifiers;
    assert(XQueryPointer(xdisplay, GDK_WINDOW_XID(top), &root, &child,
                         &rx, &ry, &wx, &wy, &modifiers));
    assert(wx == x * scale && wy == y * scale);
    const Window expected = GDK_WINDOW_XID(input ? window : base);
    if (child != expected)
        std::fprintf(stderr, "Pointer (%d,%d) hit %lu, expected %lu (base %lu, overlay %lu)\n",
                     wx, wy, child, expected, GDK_WINDOW_XID(base), GDK_WINDOW_XID(window));
    assert(child == expected);
}

static void exercise(bool positioned) {
    auto* popup = gtk_window_new(GTK_WINDOW_POPUP);
    gtk_window_set_default_size(GTK_WINDOW(popup), 220, 140);
    auto* overlay = gtk_overlay_new();
    gtk_container_add(GTK_CONTAINER(popup), overlay);
    gtk_container_add(GTK_CONTAINER(overlay), gtk_event_box_new());
    auto* base = gtk_bin_get_child(GTK_BIN(overlay));
    gtk_widget_realize(base);
    assert(gdk_window_ensure_native(gtk_widget_get_window(base)));
    auto* webview = webkit_web_view_new();
    auto* layer = webview;
    if (positioned) {
        layer = gtk_fixed_new();
        gtk_widget_set_size_request(webview, 180, 100);
        gtk_widget_set_halign(layer, GTK_ALIGN_START);
        gtk_widget_set_valign(layer, GTK_ALIGN_START);
        gtk_fixed_put(GTK_FIXED(layer), webview, -20, 0);
    }
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), layer);
    std::vector<MaskRect> masks = {{45, 10, 12, 20}};
    const int hole = positioned ? 30 : 50;
    WebKitMask::update(webview, masks, false);
    gtk_widget_show_all(popup);
    settle();
    check(popup, layer, hole, 20, false, false);
    check(popup, layer, 70, 20, true, true);
    WebKitMask::update(webview, masks, true);
    check(popup, layer, 70, 20, true, false);
    WebKitMask::update(webview, masks, false);
    if (positioned) gtk_widget_set_size_request(webview, 230, 100);
    else gtk_window_resize(GTK_WINDOW(popup), 300, 180);
    settle();
    check(popup, layer, hole, 20, false, false);
    check(popup, layer, positioned ? 195 : 270, 20, true, true);
    WebKitMask::update(webview, {}, false);
    check(popup, layer, hole, 20, true, true);
    gtk_widget_destroy(popup);
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    exercise(false);
    exercise(true);
}
