// Run in an isolated X display with GDK_BACKEND=x11.
#include "inactive_show.h"
#include <gdk/gdkx.h>
#include <cassert>
#include <cstdio>

static void settle() {
    for (int i = 0; i < 20; ++i) {
        while (gtk_events_pending()) gtk_main_iteration();
        g_usleep(5000);
    }
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    Display* d = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    Window root = DefaultRootWindow(d);
    Window editor = XCreateSimpleWindow(d, root, 0, 0, 240, 180, 0, 0, 0);
    XMapWindow(d, editor);
    XSync(d, False);
    settle();
    XSetInputFocus(d, editor, RevertToParent, CurrentTime);
    auto checkEditor = [&] {
        settle();
        Window focused;
        int revert;
        XGetInputFocus(d, &focused, &revert);
        assert(focused == editor);
    };
    checkEditor();
    for (int restart = 0; restart < 3; ++restart) {
        GtkWidget* app = gtk_window_new(GTK_WINDOW_TOPLEVEL);
        g_signal_connect(app, "map", G_CALLBACK(+[](GtkWidget* widget, gpointer) {
            assert(!gtk_window_get_focus_on_map(GTK_WINDOW(widget)));
        }), nullptr);
        electrobun::showGtkInactive(GTK_WINDOW(app));
        assert(gtk_window_get_focus_on_map(GTK_WINDOW(app)));
        checkEditor();
        gtk_widget_destroy(app);

        Window raw = XCreateSimpleWindow(d, root, 250, 0, 240, 180, 0, 0, 0);
        electrobun::mapX11Window(d, raw, false);
        Atom type;
        int format;
        unsigned long count, after;
        unsigned char* bytes = nullptr;
        assert(XGetWindowProperty(d, raw, XInternAtom(d, "_NET_WM_USER_TIME", False), 0, 1, False,
            XA_CARDINAL, &type, &format, &count, &after, &bytes) == Success);
        assert(type == XA_CARDINAL && format == 32 && count == 1 && *reinterpret_cast<unsigned long*>(bytes) == 0);
        XFree(bytes);
        checkEditor();
        XDestroyWindow(d, raw);
    }
    XDestroyWindow(d, editor);
    puts("GTK and X11 inactive restart tests passed");
}
