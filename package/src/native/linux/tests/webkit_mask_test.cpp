#include <webkit2/webkit2.h>
#include "../webkit_mask.h"
#include <gdk/gdkx.h>
#include <cassert>
#include <dlfcn.h>
#include <cstdio>

using electrobun::WebKitMask;

static void settle() {
    // Allow GTK's frame clock to deliver pending size allocations.
    for (int i = 0; i < 50; ++i) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(2000);
    }
}

static int target;
static gboolean pressed(GtkWidget*, GdkEventButton*, gpointer data) {
    target = GPOINTER_TO_INT(data);
    return TRUE;
}

static void check(GtkWidget* popup, GtkWidget* layer, int x, int y, bool visible, bool input) {
    auto* top = gtk_widget_get_window(popup);
    auto* window = gtk_widget_get_parent_window(layer);
    assert(window != top);
    auto* display = gdk_window_get_display(top);
    auto* xdisplay = GDK_DISPLAY_XDISPLAY(display);
    const int scale = gdk_window_get_scale_factor(top);
    target = 0;
    XWarpPointer(xdisplay, None, GDK_WINDOW_XID(top), 0, 0, 0, 0,
                 x * scale, y * scale);
    static auto* xtst = dlopen("libXtst.so.6", RTLD_NOW);
    assert(xtst);
    static auto click = reinterpret_cast<int (*)(Display*, unsigned int, int, unsigned long)>(
        dlsym(xtst, "XTestFakeButtonEvent"));
    assert(click);
    click(xdisplay, 1, True, 0);
    click(xdisplay, 1, False, 0);
    XSync(xdisplay, False);
    settle();
    if (target != (input ? 2 : 1))
        std::fprintf(stderr, "Unexpected GTK input at %d,%d (expected page=%d) target=%d\n", x, y, input, target);
    assert(target == (input ? 2 : 1));
    auto* image = XGetImage(xdisplay, GDK_WINDOW_XID(top), x * scale, y * scale, 1, 1, AllPlanes, ZPixmap);
    const auto color = XGetPixel(image, 0, 0) & 0xffffff;
    XDestroyImage(image);
    if (color != (visible ? 0xff0000u : 0x00ff00u))
        std::fprintf(stderr, "Unexpected color at %d,%d (expected page=%d) %06lx\n", x, y, visible, color);
    assert(color == (visible ? 0xff0000u : 0x00ff00u));
}

static void exercise(bool positioned) {
    auto* popup = gtk_window_new(GTK_WINDOW_POPUP);
    gtk_window_set_default_size(GTK_WINDOW(popup), 220, 140);
    auto* overlay = gtk_overlay_new();
    gtk_container_add(GTK_CONTAINER(popup), overlay);
    auto* host = gtk_drawing_area_new();
    g_signal_connect(host, "draw", G_CALLBACK(+[](GtkWidget*, cairo_t* cr, gpointer) -> gboolean {
        cairo_set_source_rgb(cr, 0, 1, 0);
        cairo_paint(cr);
        return TRUE;
    }), nullptr);
    gtk_container_add(GTK_CONTAINER(overlay), host);
    auto* webview = webkit_web_view_new();
    gtk_widget_add_events(host, GDK_BUTTON_PRESS_MASK);
    gtk_widget_add_events(webview, GDK_BUTTON_PRESS_MASK);
    g_signal_connect(host, "button-press-event", G_CALLBACK(pressed), GINT_TO_POINTER(1));
    g_signal_connect(webview, "button-press-event", G_CALLBACK(pressed), GINT_TO_POINTER(2));
    GdkRGBA red{1,0,0,1};
    webkit_web_view_set_background_color(WEBKIT_WEB_VIEW(webview), &red);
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
    bool loaded = false;
    g_signal_connect(webview, "load-changed", G_CALLBACK(+[](WebKitWebView*, WebKitLoadEvent event, gpointer data) {
        if (event == WEBKIT_LOAD_FINISHED) *static_cast<bool*>(data) = true;
    }), &loaded);
    webkit_web_view_load_html(WEBKIT_WEB_VIEW(webview), "<body style='background:red'>", nullptr);
    for (int i = 0; i < 50 && !loaded; ++i) settle();
    assert(loaded);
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
    WebKitMask::update(webview, {{45, 10, 40, 40, 20}}, false);
    settle();
    check(popup, layer, hole - 4, 11, true, true);
    check(popup, layer, hole + 15, 30, false, false);
    WebKitMask::update(webview, {}, false);
    // GTK paints the restored area on the next frame.
    settle();
    check(popup, layer, hole, 20, true, true);
    gtk_widget_destroy(popup);
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    exercise(false);
    exercise(true);
}
