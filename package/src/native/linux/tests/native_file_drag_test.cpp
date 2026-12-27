// Exercise GTK's actual Xdnd negotiation on a private X server.
#include "../native_file_drag.h"
#include <X11/extensions/XTest.h>
#include <cassert>
#include <cstdio>
#include <vector>

namespace d = electrobun::file_drag;
static Display* display;
static Window input, target;
static uint64_t generation = 1;
static uint32_t accepted, completed, result, action;
static std::vector<std::string> paths;

static uint32_t deliver(uint32_t id, uint64_t gen, double x, double y,
                        uint32_t offered, const char* path) {
    assert(id == 7 && gen == generation);
    if (path) {
        assert(x == 30 && y == 40);
        paths.emplace_back(path);
    }
    return offered & accepted;
}

static bool resolve(Display*, Window, Window child, int x, int y, d::Target& out) {
    if (child != target) return false;
    out = {{generation, deliver}, 7, nullptr, nullptr, x / 2.0, y / 2.0};
    return true;
}

static void finished(uint64_t id, uint32_t status, uint32_t selected) {
    assert(id == 42);
    ++completed;
    result = status;
    action = selected;
}

static void settle(int ms = 80) {
    XSync(display, False);
    const auto until = g_get_monotonic_time() + ms * 1000;
    while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(500);
    }
}
static void move(int x, int y) {
    XTestFakeMotionEvent(display, -1, x, y, 0);
    settle();
}

static void button(bool down) {
    XTestFakeButtonEvent(display, 1, down, 0);
    settle();
}

static GtkWidget* surface(int offset, Window& child) {
    auto* w = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(w), 180, 180);
    gtk_window_move(GTK_WINDOW(w), offset, 0);
    gtk_widget_show_all(w);
    settle();
    auto* gdk = gtk_widget_get_window(w);
    assert(gdk_window_get_scale_factor(gdk) == 2);
    const auto parent = GDK_WINDOW_XID(gdk);
    assert(d::toplevel(display, parent) == w);
    XSetWindowAttributes attrs = {};
    attrs.event_mask = ButtonPressMask | ButtonReleaseMask | PointerMotionMask;
    child = XCreateWindow(display, parent, 20, 40, 280, 280, 0, 0, InputOnly,
                          CopyFromParent, 0, &attrs);
    XMapRaised(display, child);
    settle();
    return w;
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    display = gdk_x11_display_get_xdisplay(gdk_display_get_default());
    auto* src = surface(0, input);
    auto* dest = surface(220, target);
    d::observePresses(display);
    d::install(dest, resolve);
    d::install(dest, resolve);
    d::Target hit;
    assert(!d::locate(dest, 5, 5, hit));
    assert(d::locate(dest, 40, 60, hit));
    assert(hit.x == 30 && hit.y == 40);
    bool legacy = false;
    hit.legacy = [](void* flag, double, double, const char*) {
        *static_cast<bool*>(flag) = true;
        return true;
    };
    hit.ctx = &legacy;
    accepted = d::link;
    assert(hit.send(d::copy, nullptr) == 0 && !legacy);
    assert(hit.send(d::copy | d::link, nullptr) == d::link && !legacy);
    auto detached = hit;
    detached.registration = {};
    assert(detached.send(d::link, nullptr) == 0 && !legacy);
    assert(detached.send(d::copy, nullptr) == d::copy && legacy);
    accepted = d::copy;
    d::Pending pending{hit, 40, 60, d::copy};
    auto** list = g_uri_list_extract_uris("file://remote/no\r\nhttps://x.test/no\r\nfile:///tmp/two%20words\r\n");
    ++generation;
    assert(!d::deliverUris(dest, pending, list));
    assert(paths.empty());
    --generation;
    assert(d::deliverUris(dest, pending, list));
    assert(paths == std::vector<std::string>{"/tmp/two words"});
    g_strfreev(list);
    paths.clear();
    const char* files[] = {"/tmp/a #b", "/tmp/東京"};
    assert(d::begin(src, input, files, 2, 3, 42, finished) == 2);
    for (uint32_t choice : {d::copy, d::link, 0u}) {
        completed = 0;
        accepted = choice;
        move(100, 100);
        button(true);
        assert(d::begin(dest, target, files, 2, 3, 42, finished) == 2);
        const char* bad[] = {"relative"};
        assert(d::begin(src, input, bad, 1, 1, 42, finished) == 5);
        assert(d::begin(src, input, files, 2, 4, 42, finished) == 5);
        char borrowed[] = "/tmp/a #b";
        const char* outgoing[] = {borrowed, files[1]};
        assert(d::begin(src, input, outgoing, 2, 3, 42, finished) == 0);
        borrowed[5] = 'x'; // Only borrowed through begin().
        assert(d::begin(src, input, files, 2, 3, 42, finished) == 8);
        settle();
        if (choice) {
            move(490, 100);
            move(520, 120);
        } else {
            d::cancel(src, input);
        }
        button(false);
        for (int i = 0; i < 50 && !completed; ++i) settle(30);
        std::fprintf(stderr, "action %u: completions %u, status %u, selected %u, paths %zu\n",
                     choice, completed, result, action, paths.size());
        assert(completed == 1 && result == (choice ? 0u : 3u) && action == choice);
        if (choice) assert(paths == std::vector<std::string>(files, files + 2));
        else assert(paths.empty());
        paths.clear();
    }
    gtk_widget_destroy(dest);
    gtk_widget_destroy(src);
}
