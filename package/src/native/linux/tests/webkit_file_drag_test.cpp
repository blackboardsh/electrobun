// Run only under Xvfb. A separate GTK process accepts the WebKit drag.
#include <webkit2/webkit2.h>
#include "../native_file_drag.h"
#include <X11/extensions/XTest.h>
#include <cassert>
#include <cstdio>
#include <unistd.h>
#include <sys/wait.h>

namespace drag = electrobun::file_drag;
static const char* files[] = {"/tmp/a #b", "/tmp/東京"};
static bool completed = false;
static Display* display;
static void finish(uint64_t token, uint32_t status, uint32_t action) {
    assert(token == 42 && status == 0 && action == drag::copy);
    completed = true;
}
static void settle() {
    XSync(display, False);
    const auto until = g_get_monotonic_time() + 100000;
    while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(500);
    }
}
static void receive(GtkWidget*, GdkDragContext*, gint, gint, GtkSelectionData* data, guint, guint, gpointer) {
    gchar** uris = gtk_selection_data_get_uris(data);
    assert(uris && g_strv_length(uris) == 2);
    for (int i = 0; i < 2; ++i) {
        auto* path = g_filename_from_uri(uris[i], nullptr, nullptr);
        assert(path && !strcmp(path, files[i]));
        g_free(path);
    }
    g_strfreev(uris);
    g_timeout_add(300, +[](gpointer) -> gboolean { gtk_main_quit(); return FALSE; }, nullptr);
}
int main(int argc, char** argv) {
    alarm(15);
    int ready[2];
    assert(pipe(ready) == 0);
    const pid_t child = fork();
    assert(child >= 0);
    gtk_init(&argc, &argv);
    display = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    auto* top = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(top), 200, 200);
    gtk_window_move(GTK_WINDOW(top), child ? 0 : 300, 0);
    if (!child) {
        auto target = drag::uriTarget();
        gtk_drag_dest_set(top, GTK_DEST_DEFAULT_ALL, &target, 1, GDK_ACTION_COPY);
        g_signal_connect(top, "drag-data-received", G_CALLBACK(receive), nullptr);
        gtk_widget_show_all(top);
        settle();
        assert(write(ready[1], "x", 1) == 1);
        gtk_main();
        return 0;
    }
    char byte;
    assert(read(ready[0], &byte, 1) == 1);
    auto* page = webkit_web_view_new();
    gtk_container_add(GTK_CONTAINER(top), page);
    drag::watchPage(page);
    gtk_widget_show_all(top);
    settle();
    XSetInputFocus(display, GDK_WINDOW_XID(gtk_widget_get_window(top)), RevertToParent, CurrentTime);
    XTestFakeMotionEvent(display, -1, 50, 50, 0);
    settle();
    assert(drag::beginPage(page, files, 2, 1, 42, finish) == 2);
    XTestFakeButtonEvent(display, 1, True, 0);
    settle();
    assert(drag::beginPage(page, files, 2, 1, 42, finish) == 0);
    settle();
    XTestFakeMotionEvent(display, -1, 320, 50, 0);
    settle();
    XTestFakeMotionEvent(display, -1, 350, 70, 0);
    settle();
    XTestFakeButtonEvent(display, 1, False, 0);
    for (int i = 0; i < 40 && !completed; ++i) settle();
    assert(completed);
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    std::puts("WebKitGTK drag delivered two host-authorized paths to a separate application");
}
