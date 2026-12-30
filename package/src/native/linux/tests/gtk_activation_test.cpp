#include "../gtk_activation.h"
#include <cassert>
#include <cstdio>

int main(int argc, char** argv) {
    using namespace electrobun;
    assert(!preferWayland(true, "1", "wayland-0"));
    assert(!preferWayland(false, nullptr, "wayland-0"));
    assert(!preferWayland(false, "1", nullptr));
#ifdef GDK_WINDOWING_WAYLAND
    assert(preferWayland(false, "1", "wayland-0"));
#endif
    gtk_init(&argc, &argv);
    auto* window = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    auto* widget = GTK_WIDGET(window);
    assert(!presentGtkWithToken(window, nullptr));
    assert(!presentGtkWithToken(window, ""));
    assert(!presentGtkWithToken(window, "a b"));
    assert(!presentGtkWithToken(window, "\xff"));
    assert(!gtk_widget_get_visible(widget));
    assert(presentGtkWithToken(window, "electrobun-test_TIME1"));
    assert(gtk_widget_get_visible(widget));
    gtk_window_iconify(window);
    assert(presentGtkWithToken(window, "electrobun-test_TIME2"));
    auto* display = gtk_widget_get_display(widget);
    gdk_display_sync(display);
    std::printf("GTK accepted both requests on %s\n", G_OBJECT_TYPE_NAME(display));
    gtk_widget_destroy(widget);
}
