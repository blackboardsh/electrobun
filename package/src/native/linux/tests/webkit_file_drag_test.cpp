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
static unsigned cancelled = 0;
static void expectCancel(uint64_t token, uint32_t status, uint32_t action) {
    assert(token == 40 + cancelled && status == 3 && !action);
    ++cancelled;
}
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
    alarm(25);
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
    gtk_widget_set_size_request(top, 200, 200);
    auto* box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_container_add(GTK_CONTAINER(top), box);
    auto* other = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_move(GTK_WINDOW(other), 600, 0);
    gtk_widget_show(other);
    drag::observePresses(display); // as installed by the first GPU surface
    auto start = [&](uint64_t token, drag::Done done) {
        auto* page = webkit_web_view_new();
        auto* sibling = webkit_web_view_new();
        drag::watchPage(page);
        drag::watchPage(sibling);
        gtk_box_pack_start(GTK_BOX(box), page, TRUE, TRUE, 0);
        gtk_box_pack_start(GTK_BOX(box), sibling, TRUE, TRUE, 0);
        gtk_widget_show_all(top);
        settle();
        XSetInputFocus(display, GDK_WINDOW_XID(gtk_widget_get_window(top)), RevertToParent, CurrentTime);
        XTestFakeMotionEvent(display, -1, 250, 50, 0);
        settle();
        XTestFakeMotionEvent(display, -1, 50, 50, 0);
        settle();
        assert(drag::beginPage(page, files, 2, 1, token, done) == 2);
        // GTK can animate a cancelled drag icon over the press location.
        // Wait until the replacement page actually owns the next click.
        auto* pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(gdk_display_get_default()));
        auto ready = [&] {
            return gdk_device_get_window_at_position(pointer, nullptr, nullptr) == gtk_widget_get_window(page);
        };
        for (int attempt = 0; attempt < 20 && !ready(); ++attempt) settle();
        assert(ready());
        // An ordinary click must leave WebKit's virtual window intact.
        // Promoting it creates an X11 sibling above embedded GPU surfaces.
        assert(!gdk_window_has_native(gtk_widget_get_window(page)));
        XTestFakeButtonEvent(display, 1, True, 0);
        settle();
        assert(!gdk_window_has_native(gtk_widget_get_window(page)));
        assert(drag::beginPage(sibling, files, 2, 1, token, done) == 2);
        assert(drag::beginPage(page, files, 2, 1, token, done) == 0);
        assert(!gdk_window_has_native(gtk_widget_get_window(page)));
        settle();
        // Another page can share the same XID. Its removal must not cancel.
        gtk_widget_destroy(sibling);
        settle();
        auto* state = drag::source(top);
        assert(state && state->page == page && state->drag && !state->failed && state->uris.size() == 2);
        return page;
    };
    for (unsigned i = 0; i < 2; ++i) {
        auto* page = start(40 + i, expectCancel);
        if (i == 0) {
            gtk_widget_destroy(page);
        } else {
            g_object_ref(page);
            gtk_container_remove(GTK_CONTAINER(box), page);
            gtk_container_add(GTK_CONTAINER(other), page);
            g_object_unref(page);
        }
        // The old source must retire even before the physical release.
        for (int attempt = 0; attempt < 10 && cancelled == i; ++attempt) settle();
        auto* state = drag::source(top);
        std::fprintf(stderr, "%s: %u cancelled, %zu retained URIs\n",
                     i ? "move" : "destroy", cancelled, state->uris.size());
        assert(cancelled == i + 1 && !state->done && !state->drag && state->uris.empty());
        XTestFakeButtonEvent(display, 1, False, 0);
        settle();
        assert(cancelled == i + 1);
    }
    start(42, finish);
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
