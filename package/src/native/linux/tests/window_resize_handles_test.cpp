#include <gtk/gtk.h>
#include "../window_management.h"
#include "../pointer_passthrough.h"
#include "../ui_menu_input.h"
#include "../ui_shift_input.h"
#include <gdk/gdkx.h>
#include <X11/Xatom.h>
#include <X11/extensions/shape.h>
#include <X11/keysym.h>

#include <algorithm>
#include <array>
#include <cstdio>
#include <functional>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

static std::map<GdkCursor*, std::string> cursorNames;
static GdkCursor* recordCursor(GdkDisplay* display, const gchar* name) {
    GdkCursor* cursor = gdk_cursor_new_from_name(display, name);
    if (cursor) cursorNames[cursor] = name;
    return cursor;
}

struct Drag {
    GtkWindow* window;
    GdkWindowEdge edge;
    gint button, x, y;
    guint time;
};
static std::vector<Drag> drags;
static void recordDrag(GtkWindow* window, GdkWindowEdge edge, gint button,
                       gint x, gint y, guint time) {
    drags.push_back({window, edge, button, x, y, time});
}

// Keep real GTK windows, input shapes and signal dispatch. Intercept only the
// final WM drag request so this test never moves the user's physical pointer.
#define gdk_cursor_new_from_name recordCursor
#define gtk_window_begin_resize_drag recordDrag
#include "../window_resize_handles.h"
#undef gtk_window_begin_resize_drag
#undef gdk_cursor_new_from_name

// Change one reported monitor property without changing the desktop itself.
// Signal routing, GLib scheduling, snapshots and teardown use the real GDK.
static int scaleOffset = 0;
static int observedScale(GdkMonitor* monitor) {
    return gdk_monitor_get_scale_factor(monitor) + scaleOffset;
}
// Exercise real X11 property delivery without changing the desktop root.
static Window testRoot = None;
static int selectTestRoot(Display* display, Window root, long mask) {
    return XSelectInput(display, testRoot ? testRoot : root, mask);
}
static int workOffset = 0;
static void observedArea(GdkMonitor* monitor, GdkRectangle* rect) {
    gdk_monitor_get_workarea(monitor, rect);
    rect->height -= workOffset;
}
#define XSelectInput selectTestRoot
#define gdk_monitor_get_workarea observedArea
#define gdk_monitor_get_scale_factor observedScale
#include "../display_observer.h"
#undef gdk_monitor_get_scale_factor
#undef gdk_monitor_get_workarea
#undef XSelectInput

static void require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

static void pump() {
    while (g_main_context_iteration(nullptr, FALSE)) {}
}

static void await(const std::function<bool()>& predicate, const char* message) {
    const gint64 deadline = g_get_monotonic_time() + 3 * G_TIME_SPAN_SECOND;
    do {
        pump();
        if (predicate()) return;
        g_usleep(1000);
    } while (g_get_monotonic_time() < deadline);
    require(false, message);
}

static std::vector<Window> children(GdkWindow* parent) {
    Window root, ancestor, *values = nullptr;
    unsigned count = 0;
    require(XQueryTree(GDK_WINDOW_XDISPLAY(parent), GDK_WINDOW_XID(parent),
                       &root, &ancestor, &values, &count), "XQueryTree failed");
    std::vector<Window> result;
    if (count) result.assign(values, values + count);
    if (values) XFree(values);
    return result;
}

struct Handle {
    GdkWindow* window;
    XWindowAttributes geometry;
    std::vector<XRectangle> input;
    std::vector<XRectangle> bounding;

    bool contains(int x, int y) const {
        x -= geometry.x;
        y -= geometry.y;
        const auto containsPoint = [x, y](const auto& rect) {
            return x >= rect.x && y >= rect.y &&
                   x < rect.x + rect.width && y < rect.y + rect.height;
        };
        return std::any_of(input.begin(), input.end(), containsPoint) &&
               std::any_of(bounding.begin(), bounding.end(), containsPoint);
    }
};

static std::vector<Handle> handles(GtkWidget* widget) {
    GdkWindow* parent = gtk_widget_get_window(widget);
    GdkDisplay* display = gdk_window_get_display(parent);
    Display* xdisplay = GDK_WINDOW_XDISPLAY(parent);
    std::vector<Handle> result;
    for (Window child : children(parent)) {
        XWindowAttributes attributes{};
        require(XGetWindowAttributes(xdisplay, child, &attributes), "Missing X child");
        if (attributes.c_class != InputOnly) continue;
        GdkWindow* window = gdk_x11_window_lookup_for_display(display, child);
        require(window != nullptr, "Resize input window must be registered with GDK");
        // GTK also creates an internal input-only helper at (-1, -1).
        if (!cursorNames.count(gdk_window_get_cursor(window))) continue;
        int count = 0, ordering = 0;
        XRectangle* rectangles = XShapeGetRectangles(xdisplay, child, ShapeInput, &count, &ordering);
        std::vector<XRectangle> input;
        if (count) input.assign(rectangles, rectangles + count);
        if (rectangles) XFree(rectangles);
        rectangles = XShapeGetRectangles(xdisplay, child, ShapeBounding, &count, &ordering);
        std::vector<XRectangle> bounding;
        if (count) bounding.assign(rectangles, rectangles + count);
        if (rectangles) XFree(rectangles);
        result.push_back({window, attributes, input, bounding});
    }
    return result;
}

static bool press(GtkWidget* widget, GdkWindow* window, guint button,
                  GdkEventType type = GDK_BUTTON_PRESS) {
    GdkEvent* event = gdk_event_new(type);
    event->button.window = GDK_WINDOW(g_object_ref(window));
    event->button.send_event = TRUE;
    event->button.button = button;
    event->button.time = 12345;
    event->button.x_root = 321;
    event->button.y_root = 234;
    const bool handled = gtk_widget_event(widget, event);
    gdk_event_free(event);
    return handled;
}

static void verifyPerimeter(GtkWidget* window, GtkWidget* content) {
    const auto regions = handles(window);
    require(regions.size() == 8, "Expected eight native resize input windows");
    GtkAllocation allocation{};
    gtk_widget_get_allocation(content, &allocation);
    require(allocation.x == 0 && allocation.y == 0 &&
            allocation.width == gtk_widget_get_allocated_width(window) &&
            allocation.height == gtk_widget_get_allocated_height(window),
            "Resize handles must preserve full-size content at (0, 0)");

    // X11 shapes are measured in device pixels, GTK allocations in logical units.
    const int scale = gtk_widget_get_scale_factor(window);
    const int width = allocation.width * scale;
    const int height = allocation.height * scale;
    const int inset = 6 * scale;
    // Query both server shapes: an input shape is ineffective when GDK clips its
    // bounding shape behind a GTK child. Include corner cutouts so interior
    // controls remain clickable and every perimeter pixel has just one owner.
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            unsigned hits = 0;
            for (const auto& region : regions) hits += region.contains(x, y);
            require(hits <= 1, "Resize input shapes overlap");
            if (x == 0 || y == 0 || x == width - 1 || y == height - 1)
                require(hits == 1, "Resize input shapes leave a perimeter gap");
            if (x >= inset && y >= inset && x < width - inset && y < height - inset)
                require(hits == 0, "Resize handles intercept interior content");
        }
    }

    struct Probe { int x, y; GdkWindowEdge edge; const char* cursor; };
    const Probe probes[] = {
        {0, 0, GDK_WINDOW_EDGE_NORTH_WEST, "nw-resize"},
        {width / 2, 0, GDK_WINDOW_EDGE_NORTH, "n-resize"},
        {width - 1, 0, GDK_WINDOW_EDGE_NORTH_EAST, "ne-resize"},
        {0, height / 2, GDK_WINDOW_EDGE_WEST, "w-resize"},
        {width - 1, height / 2, GDK_WINDOW_EDGE_EAST, "e-resize"},
        {0, height - 1, GDK_WINDOW_EDGE_SOUTH_WEST, "sw-resize"},
        {width / 2, height - 1, GDK_WINDOW_EDGE_SOUTH, "s-resize"},
        {width - 1, height - 1, GDK_WINDOW_EDGE_SOUTH_EAST, "se-resize"},
    };
    for (const auto& probe : probes) {
        const auto found = std::find_if(regions.begin(), regions.end(), [&](const auto& region) {
            return region.contains(probe.x, probe.y);
        });
        require(found != regions.end(), "Missing resize handle at edge probe");
        require(found->geometry.map_state == IsViewable, "Resize handle is hidden");
        require(cursorNames[gdk_window_get_cursor(found->window)] == probe.cursor,
                "Resize handle has incorrect cursor");
        const auto previous = drags.size();
        require(press(window, found->window, GDK_BUTTON_PRIMARY), "Primary edge press was not handled");
        require(drags.size() == previous + 1, "Primary press must start exactly one resize");
        const Drag& drag = drags.back();
        require(drag.window == GTK_WINDOW(window) && drag.edge == probe.edge &&
                drag.button == GDK_BUTTON_PRIMARY && drag.x == 321 && drag.y == 234 &&
                drag.time == 12345, "Incorrect native resize request");
        press(window, found->window, GDK_BUTTON_SECONDARY);
        press(window, found->window, GDK_BUTTON_PRIMARY, GDK_2BUTTON_PRESS);
        require(drags.size() == previous + 1, "Nonprimary or double press began resize");
    }
    const auto previous = drags.size();
    press(window, gtk_widget_get_window(content), GDK_BUTTON_PRIMARY);
    require(drags.size() == previous, "Content press began resize");
}

static bool allVisible(GtkWidget* window, bool visible) {
    const auto regions = handles(window);
    return regions.size() == 8 && std::all_of(regions.begin(), regions.end(), [&](const auto& region) {
        return (region.geometry.map_state == IsViewable) == visible;
    });
}

static void verifyDisabled(GtkWidget* window) {
    await([&] { return allVisible(window, false); }, "Disabled resize handles remain visible");
    const auto previous = drags.size();
    for (const auto& region : handles(window)) press(window, region.window, GDK_BUTTON_PRIMARY);
    require(drags.size() == previous, "Disabled handle began resize");
}

static void verifyRestacking(GtkWidget* window) {
    GdkWindow* parent = gtk_widget_get_window(window);
    Display* display = GDK_WINDOW_XDISPLAY(parent);
    const Window child = XCreateSimpleWindow(display, GDK_WINDOW_XID(parent), 0, 0,
        gtk_widget_get_allocated_width(window), gtk_widget_get_allocated_height(window), 0, 0, 0);
    XMapRaised(display, child);
    XFlush(display);
    const auto onTop = [&] {
        const auto stack = children(parent); // XQueryTree returns bottom to top.
        const auto childIndex = std::find(stack.begin(), stack.end(), child);
        for (const auto& region : handles(window)) {
            const auto index = std::find(stack.begin(), stack.end(), GDK_WINDOW_XID(region.window));
            if (index <= childIndex) return false;
        }
        return true;
    };
    await(onTop, "A newly mapped native child obscures resize handles");
    XRaiseWindow(display, child);
    XFlush(display);
    await(onTop, "A restacked native child obscures resize handles");
    XDestroyWindow(display, child);
    XFlush(display);
    pump();
}

static void setWindowState(GtkWidget* window, std::initializer_list<const char*> names,
                           GdkWindowState expected) {
    // Act as a minimal WM for this owned window. This makes GTK process genuine
    // X11 property changes and state events even under Xvfb without a WM.
    GdkWindow* parent = gtk_widget_get_window(window);
    Display* display = GDK_WINDOW_XDISPLAY(parent);
    std::vector<Atom> states;
    for (const char* name : names) states.push_back(XInternAtom(display, name, False));
    XChangeProperty(display, GDK_WINDOW_XID(parent), XInternAtom(display, "_NET_WM_STATE", False),
                    XA_ATOM, 32, PropModeReplace, reinterpret_cast<unsigned char*>(states.data()),
                    states.size());
    XFlush(display);
    await([&] {
        return (gdk_window_get_state(parent) &
            (GDK_WINDOW_STATE_MAXIMIZED | GDK_WINDOW_STATE_FULLSCREEN)) == expected;
    }, "GTK did not observe the test window's native state change");
}

static void verifyWindowManagement() {
    using namespace electrobun::windows;
    require(Limits::pixels(.1) == 1 && Limits::pixels(0) == 0 &&
            Limits::pixels(3.5) == 4, "logical limit rounding");
    auto* parent = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    auto* child = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    auto* unrelated = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    gtk_window_set_decorated(child, FALSE);
    gtk_window_set_default_size(child, 300, 120);
    setParent(child, parent, true);
    require(!gtk_widget_get_visible(GTK_WIDGET(child)) && !gtk_widget_get_visible(GTK_WIDGET(parent)),
            "parenting revealed hidden windows");
    require(gtk_window_get_transient_for(child) == parent && gtk_window_get_modal(child) &&
            gtk_window_get_group(child) == gtk_window_get_group(parent) &&
            gtk_window_get_group(child) != gtk_window_get_group(unrelated), "wrong GTK modal scope");
    gtk_widget_show(GTK_WIDGET(parent));
    gtk_widget_show(GTK_WIDGET(child));
    await([&] { return gtk_widget_has_grab(GTK_WIDGET(child)); }, "visible modal lacks grab");
    auto sizeIs = [&](int w, int h) {
        int width, height;
        gtk_window_get_size(child, &width, &height);
        return width == w && height == h;
    };
    Limits{200, 140, 280, 160}.apply(child);
    await([&] { return sizeIs(280, 140); }, "GTK did not clamp current size");
    gtk_window_resize(child, 100, 210);
    await([&] { return sizeIs(200, 160); }, "GTK failed to constrain a new size");
    Limits{}.apply(child);
    gtk_window_resize(child, 300, 120);
    await([&] { return sizeIs(300, 120); }, "GTK failed to clear limits");
    gtk_widget_hide(GTK_WIDGET(child));
    require(!gtk_widget_has_grab(GTK_WIDGET(child)), "hidden modal kept grab");
    gtk_widget_show(GTK_WIDGET(child));
    require(gtk_widget_has_grab(GTK_WIDGET(child)), "modal did not resume on show");
    closing(child);
    require(!gtk_window_get_transient_for(child) && !gtk_window_get_modal(child) &&
            !gtk_widget_has_grab(GTK_WIDGET(child)), "closing did not release parent");
    setParent(child, unrelated, false);
    setParent(child, parent, true);
    gtk_widget_destroy(GTK_WIDGET(unrelated));
    require(gtk_window_get_modal(child), "previous parent removed current modality");
    gtk_widget_destroy(GTK_WIDGET(parent));
    require(gtk_widget_get_visible(GTK_WIDGET(child)) && !gtk_window_get_modal(child) &&
            !gtk_window_get_transient_for(child) && !gtk_widget_has_grab(GTK_WIDGET(child)),
            "orphaned child destroyed or still modal");
    gtk_widget_destroy(GTK_WIDGET(child));

    auto* display = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    Window root = DefaultRootWindow(display);
    Window owner = XCreateSimpleWindow(display, root, 0, 0, 200, 200, 0, 0, 0);
    Window window = XCreateSimpleWindow(display, root, 0, 0, 300, 120, 0, 0, 0);
    XSizeHints hints{};
    long supplied = 0;
    hints.flags = PWinGravity;
    hints.win_gravity = SouthEastGravity;
    XSetWMNormalHints(display, window, &hints);
    X11Policy policy;
    policy.limits = {200, 140, 280, 160};
    require(policy.apply(display, window), "X11 limits failed");
    XWindowAttributes attrs{};
    require(XGetWindowAttributes(display, window, &attrs) && attrs.width == 280 &&
            attrs.height == 140, "X11 did not clamp current size");
    policy.resizable = false;
    require(policy.apply(display, window), "X11 resize lock failed");
    int w = 170, h = 300;
    policy.constrain(display, window, w, h);
    require(w == 200 && h == 160 && XGetWMNormalHints(display, window, &hints, &supplied) &&
            hints.min_width == w && hints.max_width == w && hints.min_height == h &&
            hints.max_height == h, "X11 programmatic resize broke lock");
    policy.resizable = true;
    require(policy.apply(display, window) && XGetWMNormalHints(display, window, &hints, &supplied) &&
            hints.max_width == 280 && hints.min_height == 140, "X11 lost limits on unlock");
    policy.limits = {};
    require(policy.apply(display, window) && XGetWMNormalHints(display, window, &hints, &supplied) &&
            !(hints.flags & (PMinSize | PMaxSize)) && hints.win_gravity == SouthEastGravity,
            "X11 reset altered other hints");
    Window actual = None;
    require(policy.setParent(display, window, owner, false) == 0 &&
            XGetTransientForHint(display, window, &actual) && actual == owner &&
            XGetWindowAttributes(display, window, &attrs) && attrs.map_state == IsUnmapped,
            "X11 transient parent or visibility changed");
    if (!gdk_x11_screen_supports_net_wm_hint(gdk_screen_get_default(),
                                              gdk_atom_intern_static_string("_NET_WM_STATE_MODAL")))
        require(policy.setParent(display, window, owner, true) == 1 && !policy.modal,
                "X11 silently accepted unsupported modality");
    require(policy.setParent(display, window, None, false) == 0 &&
            !XGetTransientForHint(display, window, &actual), "X11 transient parent retained");
    XDestroyWindow(display, window);
    XDestroyWindow(display, owner);
}

static void verifyDisplayChanges() {
    using namespace electrobun::screens;
    auto* display = gdk_display_get_default();
    auto* monitor = gdk_display_get_monitor(display, 0);
    require(monitor != nullptr, "Expected an X11 monitor");
    require(json(display).find(json(display, true)) != std::string::npos,
            "Primary monitor must use the same snapshot ID");
    static Observer observer;
    static int wakes = 0;
    auto wake = +[] { ++wakes; };
    require(observer.set(wake) == 0, "Cannot subscribe to monitors");
    auto notify = [&] { g_object_notify(G_OBJECT(monitor), "scale-factor"); };
    notify();
    pump();
    require(wakes == 0, "Initial or unchanged display state woke the app");
    ++scaleOffset;
    notify();
    notify();
    pump();
    require(wakes == 1, "Scale change did not coalesce");
    ++scaleOffset;
    notify();
    observer.stop();
    pump();
    require(wakes == 1, "Pending monitor event survived detach");
    observer.set(+[] { ++wakes; observer.stop(); });
    ++scaleOffset;
    notify();
    pump();
    scaleOffset = 0;
    notify();
    pump();
    require(wakes == 2, "Reentrant display detach was not final");

    auto* x = GDK_DISPLAY_XDISPLAY(display);
    testRoot = XCreateSimpleWindow(x, DefaultRootWindow(x), 0, 0, 10, 10, 0, 0, 0);
    XSync(x, False);
    require(observer.set(wake) == 0, "Cannot watch work area");
    ++workOffset;
    XChangeProperty(x, testRoot, XInternAtom(x, "_NET_WORKAREA", False),
                    XA_CARDINAL, 32, PropModeReplace, nullptr, 0);
    XFlush(x);
    await([&] { return wakes == 3; }, "X11 panel change did not wake observer");
    observer.stop();
    XDestroyWindow(x, testRoot);
    testRoot = None;
    workOffset = 0;
}

static void verifyShiftInput() {
    electrobun::UIShiftInput shift;
    XKeyEvent key{};
    key.display = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    int edges = 0;
    unsigned lastMods = 0;
    bool held = false;
    auto route = [&](KeySym symbol, int type, unsigned mods = 0, bool composing = false) {
        key.type = type;
        key.keycode = XKeysymToKeycode(key.display, symbol);
        require(key.keycode != 0, "Missing input test key");
        return shift.route(key, mods, composing, [&](unsigned current, bool down) {
            ++edges;
            lastMods = current;
            held = down;
        });
    };
    require(!route(XK_w, KeyPress) && !route(XK_F10, KeyPress), "Shift intercepted a regular key");
    require(route(XK_Shift_L, KeyPress) && held && lastMods == 1, "Left Shift press missing");
    route(XK_Shift_L, KeyPress, 1);
    route(XK_Shift_R, KeyPress, 1);
    route(XK_Shift_L, KeyRelease, 1);
    require(edges == 1 && held, "Shift released while the other side was held");
    route(XK_Shift_R, KeyRelease, 3, true);
    require(edges == 2 && !held && lastMods == 2, "A shortcut or composition swallowed the release");
    for (unsigned mod : {2u, 4u, 8u}) {
        route(XK_Shift_L, KeyPress, mod);
        route(XK_Shift_L, KeyRelease, 1);
    }
    route(XK_Shift_R, KeyPress, 0, true);
    route(XK_Shift_R, KeyRelease, 1);
    require(edges == 2, "A shortcut or composition pressed Shift for the scene");
    route(XK_Shift_R, KeyPress);
    route(XK_Shift_R, KeyRelease, 1);
    require(edges == 4 && !held && !lastMods, "Right Shift did not deliver one tap");
}

static void verifyMenuKeyboard() {
    Display* x = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    Window input = XCreateWindow(x, DefaultRootWindow(x), 0, 0, 80, 80, 0, 0, InputOnly, CopyFromParent, 0, nullptr);
    auto route = [&](KeySym sym, int type = KeyPress, bool own = true) {
        XEvent event{};
        event.xkey.type = type;
        event.xkey.display = x;
        event.xkey.window = own ? input : DefaultRootWindow(x);
        event.xkey.keycode = XKeysymToKeycode(x, sym);
        require(event.xkey.keycode != 0, "Missing menu test key");
        return electrobun::routeGtkMenuKeyPress(&event, [input](Window w) { return w == input; });
    };
    require(!route(XK_F10), "F10 must reach the app while the menu is closed");
    GtkWidget* menu = gtk_menu_new();
    g_object_ref_sink(menu);
    gtk_widget_realize(menu);
    // Observe the GTK binding signals without opening a popup or taking
    // keyboard focus from anything running on the same display.
    int moves = 0, activations = 0, cancels = 0;
    g_signal_connect(menu, "move-current", G_CALLBACK(+[](GtkMenuShell* shell, GtkMenuDirectionType direction, gpointer data) {
        if (direction == GTK_MENU_DIR_NEXT) ++*static_cast<int*>(data);
        g_signal_stop_emission_by_name(shell, "move-current");
    }), &moves);
    g_signal_connect(menu, "activate-current", G_CALLBACK(+[](GtkMenuShell* shell, gboolean, gpointer data) {
        ++*static_cast<int*>(data);
        g_signal_stop_emission_by_name(shell, "activate-current");
    }), &activations);
    g_signal_connect(menu, "cancel", G_CALLBACK(+[](GtkMenuShell* shell, gpointer data) {
        ++*static_cast<int*>(data);
        g_signal_stop_emission_by_name(shell, "cancel");
    }), &cancels);
    gtk_grab_add(menu);
    require(!route(XK_Down, KeyPress, false), "A foreign window's key reached the menu");
    require(route(XK_Down) && moves == 1, "The UI consumed menu navigation");
    require(!route(XK_w, KeyRelease), "A key held before opening the menu would stick");
    require(!route(XK_Return, KeyRelease) && !activations, "A key release activated the menu");
    require(route(XK_Return) && activations == 1, "Return must activate the selected item once");
    require(route(XK_Escape) && cancels == 1, "Escape must reach the open menu");
    gtk_grab_remove(menu);
    require(!route(XK_Escape), "A closed menu swallowed Escape");
    gtk_widget_destroy(menu);
    g_object_unref(menu);
    XDestroyWindow(x, input);
}

static void verifyPointerPassthrough() {
    Display* x = GDK_DISPLAY_XDISPLAY(gdk_display_get_default());
    auto emptyInput = [x](Window window) {
        int count = -1, ordering = 0;
        XRectangle* rects = XShapeGetRectangles(x, window, ShapeInput, &count, &ordering);
        if (rects) XFree(rects);
        return count == 0;
    };
    Window raw = XCreateSimpleWindow(x, DefaultRootWindow(x), 0, 0, 80, 80, 0, 0, 0);
    require(!emptyInput(raw), "Normal X11 windows must accept input");
    require(electrobun::enableX11PointerPassthrough(x, raw), "X11 passthrough unavailable");
    require(emptyInput(raw), "X11 overlay still accepts input");
    XDestroyWindow(x, raw);

    GtkWidget* widget = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_decorated(GTK_WINDOW(widget), FALSE);
    require(electrobun::enableGtkPointerPassthrough(widget), "GTK passthrough unavailable");
    require(!gtk_window_get_accept_focus(GTK_WINDOW(widget)), "GTK overlay can take focus");
    for (int i = 0; i < 2; ++i) {
        gtk_widget_show_all(widget);
        pump();
        require(emptyInput(GDK_WINDOW_XID(gtk_widget_get_window(widget))), "GTK overlay still accepts input");
        gtk_widget_hide(widget);
    }
    gtk_widget_destroy(widget);
    pump();
}

int main(int argc, char** argv) {
    if (!gtk_init_check(&argc, &argv)) {
        std::fprintf(stderr, "Cannot initialize GTK; set DISPLAY to an X11 server.\n");
        return 1;
    }
    GtkWidget* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    g_object_ref_sink(window);
    gtk_window_set_title(GTK_WINDOW(window), "Electrobun resize regression test");
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(window), 360, 240);
    GtkWidget* content = gtk_drawing_area_new();
    gtk_container_add(GTK_CONTAINER(window), content);
    try {
        verifyShiftInput();
        verifyMenuKeyboard();
        verifyPointerPassthrough();
        verifyDisplayChanges();
        verifyWindowManagement();
        electrobun::attachGtkWindowResizeHandles(window);
        electrobun::attachGtkWindowResizeHandles(window); // Installation is idempotent.
        gtk_widget_show_all(window);
        await([&] { return gtk_widget_get_mapped(window) && allVisible(window, true); },
              "Resize handles did not map");
        verifyPerimeter(window, content);

        // WebKit can add its GTK event window after the resize handles exist.
        gtk_container_remove(GTK_CONTAINER(window), content);
        content = gtk_event_box_new();
        gtk_container_add(GTK_CONTAINER(window), content);
        gtk_widget_show_all(window);
        await([&] { return gtk_widget_get_mapped(content) &&
                          gtk_widget_get_allocated_width(content) ==
                          gtk_widget_get_allocated_width(window); }, "Late GTK content did not map");
        verifyPerimeter(window, content);
        verifyRestacking(window);

        gtk_window_resize(GTK_WINDOW(window), 430, 280);
        await([&] { return gtk_widget_get_allocated_width(window) == 430 &&
                          gtk_widget_get_allocated_height(window) == 280; }, "Window did not resize");
        verifyPerimeter(window, content);

        gtk_window_set_resizable(GTK_WINDOW(window), FALSE);
        verifyDisabled(window);
        gtk_window_set_resizable(GTK_WINDOW(window), TRUE);
        await([&] { return allVisible(window, true); }, "Handles did not restore after resizable changed");

        setWindowState(window, {"_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ"},
                       GDK_WINDOW_STATE_MAXIMIZED);
        verifyDisabled(window);
        setWindowState(window, {}, static_cast<GdkWindowState>(0));
        await([&] { return allVisible(window, true); }, "Handles did not restore after unmaximize");
        setWindowState(window, {"_NET_WM_STATE_FULLSCREEN"}, GDK_WINDOW_STATE_FULLSCREEN);
        verifyDisabled(window);
        setWindowState(window, {}, static_cast<GdkWindowState>(0));
        await([&] { return allVisible(window, true); }, "Handles did not restore after fullscreen");

        const auto oldHandles = handles(window);
        for (const auto& region : oldHandles) g_object_ref(region.window);
        gtk_widget_hide(window);
        require(allVisible(window, false), "Unmapped window retained visible handles");
        gtk_widget_unrealize(window);
        for (const auto& region : oldHandles) {
            require(gdk_window_is_destroyed(region.window), "Unrealize leaked a native resize handle");
            g_object_unref(region.window);
        }
        gtk_widget_show_all(window);
        await([&] { return gtk_widget_get_mapped(window) && allVisible(window, true); },
              "Resize handles did not restore after re-realize");
        verifyPerimeter(window, content);
        verifyRestacking(window);
        gtk_widget_destroy(window);
        g_object_unref(window);
        pump();
        std::puts("Linux GTK window resize tests passed");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "Linux GTK window resize test failed: %s\n", error.what());
        gtk_widget_destroy(window);
        g_object_unref(window);
        return 1;
    }
}
