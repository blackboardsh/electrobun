#include <webkit2/webkit2.h>
#include "../webkit_focus.h"

#include <X11/keysym.h>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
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

static void menuKeys(GtkWidget* top, GtkWidget* page) {
    // Use the XTest runtime on the private Xvfb display. Real GDK key
    // dispatch must reach the host before WebKit can consume the key.
    static auto* xtst = dlopen("libXtst.so.6", RTLD_NOW);
    assert(xtst);
    using Fake = int (*)(Display*, unsigned, Bool, unsigned long);
    auto key = reinterpret_cast<Fake>(dlsym(xtst, "XTestFakeKeyEvent"));
    auto button = reinterpret_cast<Fake>(dlsym(xtst, "XTestFakeButtonEvent"));
    assert(key && button);
    auto press = [key](KeySym symbol, KeySym modifier = NoSymbol, bool releaseModifierFirst = false) {
        if (modifier) key(display, XKeysymToKeycode(display, modifier), True, 0);
        key(display, XKeysymToKeycode(display, symbol), True, 0);
        if (releaseModifierFirst) key(display, XKeysymToKeycode(display, modifier), False, 0);
        key(display, XKeysymToKeycode(display, symbol), False, 0);
        if (modifier && !releaseModifierFirst) key(display, XKeysymToKeycode(display, modifier), False, 0);
        settle();
    };

    wantsFocus = true;
    WebKitFocus::focusGPU(display, parent);
    XSetInputFocus(display, input, RevertToParent, CurrentTime);
    expect({"2:webview-blur"});
    XWarpPointer(display, None, parent, 0, 0, 0, 0, 60, 60);
    button(display, 1, True, 0);
    button(display, 1, False, 0);
    expect({"1:webview-focus"});
    assert(!wantsFocus && focused() != input);

    static unsigned guest, down, up;
    auto observe = +[](GtkWidget*, GdkEventKey* event, gpointer) -> gboolean {
        if (event->keyval == GDK_KEY_F10 || event->keyval == GDK_KEY_F9) ++guest;
        return TRUE;
    };
    g_signal_connect(page, "key-press-event", G_CALLBACK(observe), nullptr);
    g_signal_connect(page, "key-release-event", G_CALLBACK(observe), nullptr);
    press(XK_F10);
    assert(guest == 2);
    WebKitFocus::MenuKey menu;
    menu.set(top, +[](uint32_t mods, uint32_t pressed, const char* name) {
        assert(!mods && std::string(name) == "F10");
        if (pressed) ++down;
        else ++up;
        return true;
    });
    press(XK_F10);
    assert(guest == 2 && down == 1 && up == 1);
    for (auto modifier : {XK_Shift_L, XK_Control_L, XK_Alt_L, XK_Super_L}) press(XK_F10, modifier);
    press(XK_F10, XK_Shift_L, true);
    press(XK_F9);
    assert(guest == 14 && down == 1 && up == 1);

    auto* other = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* child = webkit_web_view_new();
    gtk_container_add(GTK_CONTAINER(other), child);
    WebKitFocus::watch(child, 3, nullptr, keyboard);
    g_signal_connect(child, "key-press-event", G_CALLBACK(observe), nullptr);
    g_signal_connect(child, "key-release-event", G_CALLBACK(observe), nullptr);
    gtk_widget_show_all(other);
    gtk_widget_grab_focus(child);
    XSetInputFocus(display, GDK_WINDOW_XID(gtk_widget_get_window(other)), RevertToParent, CurrentTime);
    expect({"1:webview-blur"});
    press(XK_F10);
    assert(guest == 16 && down == 1 && up == 1);
    gtk_widget_destroy(other);
    XSetInputFocus(display, parent, RevertToParent, CurrentTime);
    expect({"1:webview-focus"});

    menu.set(top, nullptr);
    press(XK_F10);
    assert(guest == 18 && down == 1 && up == 1);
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
    XDestroyWindow(display, other);
    menuKeys(top, first);

    // No delayed notifications from teardown, even when a focus change was
    // queued immediately before destruction.
    WebKitFocus::focusPage(second);
    gtk_widget_destroy(top);
    expect({});
    for (bool wrapped : {false, true}) {
        auto* source = gtk_window_new(GTK_WINDOW_TOPLEVEL);
        auto* destination = gtk_window_new(GTK_WINDOW_TOPLEVEL);
        auto* before = gtk_overlay_new();
        auto* after = gtk_overlay_new();
        gtk_container_add(GTK_CONTAINER(source), before);
        gtk_container_add(GTK_CONTAINER(destination), after);
        auto* page = webkit_web_view_new();
        auto* layer = wrapped ? gtk_fixed_new() : page;
        if (wrapped) gtk_fixed_put(GTK_FIXED(layer), page, 0, 0);
        gtk_container_add(GTK_CONTAINER(before), layer);
        gtk_widget_show_all(source);
        gtk_widget_show_all(destination);
        gtk_widget_grab_focus(page);
        webkit_web_view_set_zoom_level(WEBKIT_WEB_VIEW(page), 1.25);
        WebKitFocus::transfer(page, layer, before, after, !wrapped, true, [] { return true; });
        gtk_widget_destroy(source);
        settle();
        assert(gtk_widget_get_toplevel(page) == destination);
        assert(gtk_window_get_focus(GTK_WINDOW(destination)) == page);
        assert(webkit_web_view_get_zoom_level(WEBKIT_WEB_VIEW(page)) == 1.25);
        gtk_widget_destroy(destination);
    }
    std::puts("PASS WebKitGTK sibling, GPU, activation, menu keys and destruction focus");
}
