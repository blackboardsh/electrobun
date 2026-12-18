#include <gdk/gdkx.h>
#include <webkit2/webkit2.h>
#include "../webkit_mask.h"
#include <X11/extensions/XTest.h>
#include <cstdlib>
#include <cstdio>

static bool loaded = false;
static int target = 0;
static gboolean pressed(GtkWidget*, GdkEventButton*, gpointer data) {
    target = GPOINTER_TO_INT(data);
    return TRUE;
}
static void settle(int ms) {
    const auto until = g_get_monotonic_time() + ms * 1000;
    while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(1000);
    }
}
static bool check(Display* display, int x, bool host) {
    target = 0;
    XTestFakeMotionEvent(display, 0, x, 100, 0);
    XFlush(display);
    settle(80);
    XTestFakeButtonEvent(display, 1, True, 0);
    XTestFakeButtonEvent(display, 1, False, 0);
    XTestFakeMotionEvent(display, 0, 350, 350, 0);
    XFlush(display);
    settle(100);
    auto* image = XGetImage(display, DefaultRootWindow(display), x, 100, 1, 1, AllPlanes, ZPixmap);
    const auto color = XGetPixel(image, 0, 0) & 0xffffff;
    XDestroyImage(image);
    std::fprintf(stderr, "sample x=%d expected %s got target=%d color=%06lx\n",
                 x, host ? "host" : "page", target, color);
    return target == (host ? 1 : 2) && color == (host ? 0x00ff00u : 0xff0000u);
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    auto* display = XOpenDisplay(std::getenv("OUTER_DISPLAY"));
    if (!display) return 1;
    auto* top = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* screen = gtk_window_get_screen(GTK_WINDOW(top));
    std::fprintf(stderr, "Backend=%s display=%s composited=%d\n", std::getenv("GDK_BACKEND"),
                 gdk_display_get_name(gdk_screen_get_display(screen)), gdk_screen_is_composited(screen));
    gtk_window_set_decorated(GTK_WINDOW(top), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(top), 800, 600);
    gtk_window_fullscreen(GTK_WINDOW(top));
    gtk_widget_set_visual(top, gdk_screen_get_rgba_visual(screen));
    gtk_widget_set_app_paintable(top, TRUE);
    auto* overlay = gtk_overlay_new();
    gtk_container_add(GTK_CONTAINER(top), overlay);
    auto* host = gtk_drawing_area_new();
    gtk_container_add(GTK_CONTAINER(overlay), host);
    gtk_widget_add_events(host, GDK_BUTTON_PRESS_MASK);
    g_signal_connect(host, "button-press-event", G_CALLBACK(pressed), GINT_TO_POINTER(1));
    g_signal_connect(host, "draw", G_CALLBACK(+[](GtkWidget*, cairo_t* cr, gpointer) -> gboolean {
        cairo_set_source_rgb(cr, 0, 1, 0);
        cairo_paint(cr);
        return TRUE;
    }), nullptr);
    auto* webview = webkit_web_view_new();
    GdkRGBA transparent{0,0,0,0};
    webkit_web_view_set_background_color(WEBKIT_WEB_VIEW(webview), &transparent);
    g_signal_connect(webview, "button-press-event", G_CALLBACK(pressed), GINT_TO_POINTER(2));
    g_signal_connect(webview, "load-changed", G_CALLBACK(+[](WebKitWebView*, WebKitLoadEvent event, gpointer) {
        if (event == WEBKIT_LOAD_FINISHED) loaded = true;
    }), nullptr);
    auto* layer = gtk_fixed_new();
    gtk_widget_set_size_request(webview, 500, 300);
    gtk_widget_set_halign(layer, GTK_ALIGN_START);
    gtk_widget_set_valign(layer, GTK_ALIGN_START);
    gtk_fixed_put(GTK_FIXED(layer), webview, 0, 0);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), layer);
    gtk_widget_show_all(top);
    if (GDK_IS_X11_DISPLAY(gtk_widget_get_display(host)) && std::getenv("NATIVE_HOST")) {
        std::fprintf(stderr, "Native host %lu\n", GDK_WINDOW_XID(gtk_widget_get_window(host)));
    }
    webkit_web_view_load_html(WEBKIT_WEB_VIEW(webview), "<body style='background:red'>", nullptr);
    for (int i = 0; i < 100 && !loaded; ++i) settle(50);
    settle(300);
    bool ok = loaded;
    ok &= check(display, 100, false);
    electrobun::WebKitMask::update(webview, {{80, 80, 70, 60}}, false);
    settle(250);
    ok &= check(display, 100, true);
    ok &= check(display, 200, false);
    electrobun::WebKitMask::update(webview, {}, false);
    settle(250);
    ok &= check(display, 100, false);
    gtk_widget_destroy(top);
    XCloseDisplay(display);
    return ok ? 0 : 1;
}
