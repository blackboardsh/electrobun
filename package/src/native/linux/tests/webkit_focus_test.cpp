#include <webkit2/webkit2.h>
#include "../webkit_focus.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

using electrobun::WebKitFocus;

static Display* display;
static Window parent, input;
static bool wantsFocus;
static std::vector<std::string> events;

static void record(uint32_t id, GtkWidget*, const char* event) {
    events.push_back(std::to_string(id) + ":" + event);
}

static bool keyboard(GtkWidget*, bool request) {
    if (request && wantsFocus) WebKitFocus::yieldInput(display, parent, input, wantsFocus);
    return !wantsFocus;
}

static void settle() {
    XSync(display, False);
    const auto until = g_get_monotonic_time() + 100000;
    while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(500);
    }
}

static void expect(std::vector<std::string> expected) {
    settle();
    if (events != expected) {
        for (const auto& event : events) std::fprintf(stderr, "got %s\n", event.c_str());
        for (const auto& event : expected) std::fprintf(stderr, "expected %s\n", event.c_str());
        std::abort();
    }
    events.clear();
}

static Window focused() {
    Window owner = None;
    int revert = 0;
    XGetInputFocus(display, &owner, &revert);
    return owner;
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    auto* top = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    auto* first = webkit_web_view_new();
    auto* second = webkit_web_view_new();
    gtk_container_add(GTK_CONTAINER(top), box);
    for (auto* page : {first, second}) {
        gtk_widget_set_size_request(page, 240, 200);
        gtk_container_add(GTK_CONTAINER(box), page);
    }
    gtk_widget_show_all(top);
    display = gdk_x11_display_get_xdisplay(gtk_widget_get_display(top));
    parent = GDK_WINDOW_XID(gtk_widget_get_window(top));
    input = XCreateWindow(display, parent, 0, 0, 5, 5, 0, 0, InputOnly,
                          CopyFromParent, 0, nullptr);
    XMapWindow(display, input);
    XSetInputFocus(display, parent, RevertToParent, CurrentTime);
    settle();
    WebKitFocus::watch(first, 1, record, keyboard);
    WebKitFocus::watch(second, 2, record, keyboard);

    WebKitFocus::focusPage(first);
    expect({"1:webview-focus"});
    WebKitFocus::focusPage(first);
    expect({});
    // The normal GTK focus signal must work without going through the SDK.
    gtk_widget_grab_focus(second);
    expect({"1:webview-blur", "2:webview-focus"});

    wantsFocus = true;
    WebKitFocus::focusGPU(display, parent);
    XSetInputFocus(display, input, RevertToParent, CurrentTime);
    expect({"2:webview-blur"});
    assert(focused() == input);
    WebKitFocus::focusPage(first);
    expect({"1:webview-focus"});
    assert(!wantsFocus && focused() != input);

    // Another X client owns keyboard focus. Don't activate our toplevel.
    const auto other = XCreateSimpleWindow(display, DefaultRootWindow(display),
                                           0, 0, 100, 100, 0, 0, 0);
    XMapWindow(display, other);
    XSetInputFocus(display, other, RevertToParent, CurrentTime);
    expect({"1:webview-blur"});
    wantsFocus = true;
    WebKitFocus::focusPage(second);
    expect({});
    assert(focused() == other);
    XSetInputFocus(display, parent, RevertToParent, CurrentTime);
    expect({"2:webview-focus"});

    // No delayed notifications from teardown, even when a focus change was
    // queued immediately before destruction.
    WebKitFocus::focusPage(first);
    gtk_widget_destroy(top);
    expect({});
    XDestroyWindow(display, other);
    std::puts("PASS WebKitGTK sibling, GPU, activation and destruction focus");
}
