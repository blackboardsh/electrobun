// No build-time GTK or WebKit dependency. The Linux SDK is cross-compiled
// from macOS as well as Linux, using the same X11 / XWayland path as Spark.
#include "platform.h"
#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

namespace compact {
namespace {
struct Rect { int x, y, w, h; };
using Signal = void (*)();
using PositionMenu = void (*)(void *, int *, int *, int *, void *);

// GTK 3.22+ uses logical coordinates. GDK, GLib and Cairo are dependencies
// of libgtk-3 so the same handle resolves their symbols without RTLD_GLOBAL.
#define GTK_FUNCTIONS(X) \
    X(int, gtk_init_check, int *, char ***) \
    X(void, gtk_main) \
    X(void, gtk_main_quit) \
    X(void *, gtk_window_new, int) \
    X(void, gtk_window_set_title, void *, const char *) \
    X(void, gtk_window_set_default_size, void *, int, int) \
    X(void, gtk_window_set_resizable, void *, int) \
    X(void, gtk_window_set_position, void *, int) \
    X(void, gtk_window_set_keep_above, void *, int) \
    X(void, gtk_window_set_decorated, void *, int) \
    X(void, gtk_window_set_accept_focus, void *, int) \
    X(void, gtk_window_set_focus_on_map, void *, int) \
    X(void, gtk_window_present, void *) \
    X(void, gtk_window_move, void *, int, int) \
    X(void, gtk_widget_set_app_paintable, void *, int) \
    X(void, gtk_widget_add_events, void *, int) \
    X(void, gtk_widget_set_size_request, void *, int, int) \
    X(void, gtk_widget_set_visual, void *, void *) \
    X(void, gtk_widget_realize, void *) \
    X(void, gtk_widget_show_all, void *) \
    X(void, gtk_widget_destroy, void *) \
    X(void *, gtk_widget_get_screen, void *) \
    X(void *, gtk_widget_get_window, void *) \
    X(int, gtk_widget_get_allocated_width, void *) \
    X(int, gtk_widget_get_allocated_height, void *) \
    X(int, gtk_widget_get_scale_factor, void *) \
    X(void, gtk_widget_queue_draw, void *) \
    X(void, gtk_widget_input_shape_combine_region, void *, const void *) \
    X(void *, gtk_menu_new) \
    X(void *, gtk_menu_item_new_with_label, const char *) \
    X(void *, gtk_check_menu_item_new_with_label, const char *) \
    X(void, gtk_check_menu_item_set_active, void *, int) \
    X(void, gtk_menu_item_set_label, void *, const char *) \
    X(void, gtk_menu_shell_insert, void *, void *, int) \
    X(void *, gtk_settings_get_default) \
    X(void *, gdk_screen_get_rgba_visual, void *) \
    X(void, gdk_set_allowed_backends, const char *) \
    X(void *, gdk_display_get_default) \
    X(void *, gdk_display_get_default_seat, void *) \
    X(void *, gdk_seat_get_pointer, void *) \
    X(void, gdk_device_get_position, void *, void **, int *, int *) \
    X(int, gdk_event_get_coords, const void *, double *, double *) \
    X(int, gdk_event_get_button, const void *, unsigned *) \
    X(int, gdk_event_get_scroll_deltas, const void *, double *, double *) \
    X(int, gdk_event_get_scroll_direction, const void *, int *) \
    X(int, gdk_event_get_keyval, const void *, unsigned *) \
    X(int, gdk_event_get_keycode, const void *, uint16_t *) \
    X(int, gdk_event_get_state, const void *, unsigned *) \
    X(int, gdk_display_get_n_monitors, void *) \
    X(void *, gdk_display_get_primary_monitor, void *) \
    X(void *, gdk_display_get_monitor, void *, int) \
    X(int, gdk_monitor_get_scale_factor, void *) \
    X(void, gdk_monitor_get_geometry, void *, Rect *) \
    X(void, gdk_monitor_get_workarea, void *, Rect *) \
    X(void *, gdk_x11_display_get_xdisplay, void *) \
    X(unsigned long, gdk_x11_window_get_xid, void *) \
    X(unsigned long, g_signal_connect_data, void *, const char *, Signal, void *, void *, int) \
    X(void *, g_object_ref_sink, void *) \
    X(void, g_object_unref, void *) \
    X(void, g_object_get, void *, const char *, ...) \
    X(int64_t, g_get_monotonic_time) \
    X(unsigned, g_timeout_add, unsigned, int (*)(void *), void *) \
    X(int, g_source_remove, unsigned) \
    X(void *, cairo_region_create) \
    X(int, cairo_region_status, void *) \
    X(void, cairo_region_destroy, void *) \
    X(void *, cairo_image_surface_create, int, int, int) \
    X(unsigned char *, cairo_image_surface_get_data, void *) \
    X(int, cairo_image_surface_get_stride, void *) \
    X(void, cairo_surface_destroy, void *) \
    X(int, cairo_surface_status, void *) \
    X(void, cairo_surface_flush, void *) \
    X(void, cairo_surface_mark_dirty, void *) \
    X(void, cairo_surface_set_device_scale, void *, double, double) \
    X(void, cairo_set_source_surface, void *, void *, double, double) \
    X(void, cairo_set_operator, void *, int) \
    X(void, cairo_paint, void *)

#define DECL(result, name, ...) static result (*name)(__VA_ARGS__);
GTK_FUNCTIONS(DECL)
#undef DECL

static void *gtk;
static bool loadGtk() {
    gtk = dlopen("libgtk-3.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!gtk) { fprintf(stderr, "Spark: %s\n", dlerror()); return false; }
#define LOAD(result, name, ...) \
    name = reinterpret_cast<decltype(name)>(dlsym(gtk, #name)); \
    if (!name) { fprintf(stderr, "Spark: GTK 3.22+ required (%s)\n", #name); return false; }
    GTK_FUNCTIONS(LOAD)
#undef LOAD
    return true;
}
#undef GTK_FUNCTIONS

template<class Fn>
void connect(void *object, const char *event, Fn fn, void *arg = nullptr) {
    g_signal_connect_data(object, event, reinterpret_cast<Signal>(fn), arg, nullptr, 0);
}

static void *widget, *display, *surface;
static int pendingX, pendingY;
static bool moved;
static unsigned width, height;
static int scale;
static int64_t last;
static unsigned timer;

// Cairo retains image data while GTK paints an expose. Keep an owned copy
// across frames and convert Spark's premultiplied RGBA to native ARGB32.
static bool presentBitmap(const uint32_t *pixels, unsigned w, unsigned h) {
    if (!pixels || !w || !h || w != width || h != height) return false;
    if (!surface) {
        surface = cairo_image_surface_create(0 /* CAIRO_FORMAT_ARGB32 */, w, h);
        if (cairo_surface_status(surface)) {
            cairo_surface_destroy(surface);
            surface = nullptr;
            return false;
        }
        cairo_surface_set_device_scale(surface, scale, scale);
    }
    cairo_surface_flush(surface);
    auto bytes = cairo_image_surface_get_data(surface);
    const int stride = cairo_image_surface_get_stride(surface);
    for (unsigned y = 0; y < h; ++y) {
        auto dst = reinterpret_cast<uint32_t *>(bytes + size_t(y) * stride);
        for (unsigned x = 0; x < w; ++x) {
            const uint32_t p = *pixels++;
            dst[x] = (p & 0xff00ff00u) | ((p & 0xff) << 16) | ((p >> 16) & 0xff);
        }
    }
    cairo_surface_mark_dirty(surface);
    gtk_widget_queue_draw(widget);
    return true;
}

static int paint(void *, void *cr, void *) {
    if (surface) {
        cairo_set_operator(cr, 1 /* CAIRO_OPERATOR_SOURCE */);
        cairo_set_source_surface(cr, surface, 0, 0);
        cairo_paint(cr);
    }
    return 1;
}

static void syncSize() {
    const int factor = gtk_widget_get_scale_factor(widget);
    window.width = gtk_widget_get_allocated_width(widget);
    window.height = gtk_widget_get_allocated_height(widget);
    const unsigned w = window.width * factor;
    const unsigned h = window.height * factor;
    if (!w || !h || (w == width && h == height && scale == factor)) return;
    if (surface) cairo_surface_destroy(surface);
    surface = nullptr;
    input.pixelWidth = width = w;
    input.pixelHeight = height = h;
    scale = factor;
    resize(w, h);
}

static bool held[256]; // X11 physical key codes, independent of Shift.
static int keyboard(void *, void *event, void *press) {
    unsigned sym = 0, state = 0;
    uint16_t code = 0;
    if (!gdk_event_get_keyval(event, &sym) || !gdk_event_get_keycode(event, &code)) return 0;
    const bool down = press != nullptr;
    const bool repeat = code < 256 && held[code];
    if (code < 256) held[code] = down;
    gdk_event_get_state(event, &state);
    const unsigned mods = (state & 1) | ((state & 4) >> 1) | ((state & 8) >> 1) |
        ((state & ((1u << 26) | 64)) ? 8 : 0); // Shift, Control, Mod1, Super/Mod4
    char ascii[] = {char(sym), 0};
    const char *name;
    switch (sym) {
    case 0xff51: case 0xff96: name = "ArrowLeft"; break;
    case 0xff52: case 0xff97: name = "ArrowUp"; break;
    case 0xff53: case 0xff98: name = "ArrowRight"; break;
    case 0xff54: case 0xff99: name = "ArrowDown"; break;
    case 0xffe1: case 0xffe2: name = "Shift"; break;
    default:
        if (sym < 32 || sym > 126) return 0;
        name = ascii;
    }
    key(0, name, mods, down, down && repeat);
    return 0;
}

static int blur(void *, void *, void *) {
    memset(held, 0, sizeof held);
    input.keys = input.pressed = 0;
    input.down = input.secondary = input.clicked = false;
    input.pressShift = false;
    input.dx = input.dy = input.wheel = 0;
    return 0;
}

enum PointerEvent : uintptr_t { motion, press, release, scroll };
static int pointer(void *, void *event, void *data) {
    const auto kind = static_cast<PointerEvent>(reinterpret_cast<uintptr_t>(data));
    double x, y;
    if (gdk_event_get_coords(event, &x, &y)) {
        if (kind == motion && input.down && input.moved) {
            input.dx += x - input.x;
            input.dy += y - input.y;
        }
        input.x = x;
        input.y = y;
        input.moved = true;
    }
    if (kind == scroll) {
        double dx, dy;
        int direction;
        if (gdk_event_get_scroll_deltas(event, &dx, &dy)) input.wheel += dy * 48;
        else if (gdk_event_get_scroll_direction(event, &direction))
            input.wheel += direction == 0 ? -48 : direction == 1 ? 48 : 0;
    } else if (kind == press || kind == release) {
        unsigned button;
        if (!gdk_event_get_button(event, &button)) return 0;
        if (button == 1) {
            input.down = kind == press;
            if (input.down) {
                unsigned state = 0;
                gdk_event_get_state(event, &state);
                input.pressShift = (state & 1) != 0;
                input.pressX = input.x;
                input.pressY = input.y;
                input.clicked = true;
            }
        }
        if (button == 3) input.secondary = kind == press;
    }
    return 0;
}

static int tick(void *) {
    syncSize();
    const int64_t now = g_get_monotonic_time();
    const double elapsed = (now - last) * 1e-6;
    last = now;
    if (frame(elapsed)) return 1;
    timer = 0;
    gtk_main_quit();
    return 0;
}

static int closeWindow(void *, void *, void *) {
    gtk_main_quit();
    return 1; // Keep the native handle alive until unmount().
}

static void *popup, *show, *exitItem, *icon;
static bool changing;
static void showWindow(void *, void *) { gtk_window_present(widget); }
static void quit(void *, void *) { gtk_main_quit(); }
static void select(void *, void *data) {
    if (changing) return; // Setting a checkbox can emit activate synchronously.
    activate(static_cast<unsigned>(reinterpret_cast<uintptr_t>(data)));
}

// Ayatana exports the same GtkMenu to StatusNotifierItem panels. Treat it
// as optional like NativeWrapper does. Older XEmbed panels use GtkStatusIcon.
static bool indicator(const char *image) {
    void *lib = dlopen("libayatana-appindicator3.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return false;
    const auto create = reinterpret_cast<void *(*)(const char *, const char *, int)>(dlsym(lib, "app_indicator_new"));
    const auto setMenu = reinterpret_cast<void (*)(void *, void *)>(dlsym(lib, "app_indicator_set_menu"));
    const auto status = reinterpret_cast<void (*)(void *, int)>(dlsym(lib, "app_indicator_set_status"));
    if (!create || !setMenu || !status) return false;
    char id[64];
    snprintf(id, sizeof id, "electrobun-spark-%d", getpid());
    icon = create(id, image, 0);
    if (!icon) return false;
    setMenu(icon, popup);
    status(icon, 1);
    return true;
}

static PositionMenu positionMenu;
static void (*popupMenu)(void *, void *, void *, PositionMenu, void *, unsigned, uint32_t);
static void openMenu(void *source, unsigned button, uint32_t time, void *) {
    popupMenu(popup, nullptr, nullptr, positionMenu, source, button, time);
}
static bool legacyIcon(const char *image) {
    const char *name = image[0] == '/' ? "gtk_status_icon_new_from_file" : "gtk_status_icon_new_from_icon_name";
    auto create = reinterpret_cast<void *(*)(const char *)>(dlsym(gtk, name));
    popupMenu = reinterpret_cast<decltype(popupMenu)>(dlsym(gtk, "gtk_menu_popup"));
    positionMenu = reinterpret_cast<PositionMenu>(dlsym(gtk, "gtk_status_icon_position_menu"));
    if (!create || !popupMenu || !positionMenu) return false;
    icon = create(image);
    if (!icon) return false;
    connect(icon, "activate", showWindow);
    connect(icon, "popup-menu", openMenu);
    return true;
}

static void installTray() {
    popup = g_object_ref_sink(gtk_menu_new());
    show = gtk_menu_item_new_with_label(menu.show);
    exitItem = gtk_menu_item_new_with_label("Quit");
    connect(show, "activate", showWindow);
    connect(exitItem, "activate", quit);
    gtk_menu_shell_insert(popup, show, 0);
    gtk_menu_shell_insert(popup, exitItem, 1);
    refreshMenu();
    char image[PATH_MAX];
    const auto n = readlink("/proc/self/exe", image, sizeof image - 1);
    const char *name = "application-x-executable";
    if (n > 0 && size_t(n) < sizeof image - 1) {
        image[n] = 0;
        char *base = strrchr(image, '/');
        if (base && size_t(base-image) + sizeof "/../Resources/icon.png" <= sizeof image) {
            strcpy(base, "/../Resources/icon.png");
            if (!access(image, R_OK)) name = image;
        }
    }
    if (!indicator(name) && !legacyIcon(name)) fprintf(stderr, "Spark: no supported system tray\n");
}
} // namespace

void refreshMenu() {
    if (!popup) return;
    changing = true;
    gtk_menu_item_set_label(show, menu.show);
    int position = 1;
    for (unsigned i = 0; i < menu.count; i++) {
        Item &item = menu.items[i];
        // Match managed_updates.trayMenu. A guest may relabel these built-ins,
        // but the host always handles them and keeps them first and last.
        if (!strcmp(item.action, "@show")) {
            gtk_menu_item_set_label(show, item.title);
            continue;
        }
        if (!strcmp(item.action, "@quit")) {
            gtk_menu_item_set_label(exitItem, item.title);
            continue;
        }
        if (item.widget && item.widgetCheckbox != item.checkbox) {
            gtk_widget_destroy(item.widget);
            item.widget = nullptr;
        }
        if (!item.widget) {
            item.widgetCheckbox = item.checkbox;
            item.widget = item.checkbox ? gtk_check_menu_item_new_with_label(item.title)
                                    : gtk_menu_item_new_with_label(item.title);
            connect(item.widget, "activate", select, reinterpret_cast<void *>(uintptr_t(i)));
            gtk_menu_shell_insert(popup, item.widget, position);
        }
        ++position;
        gtk_menu_item_set_label(item.widget, item.title);
        if (item.checkbox) gtk_check_menu_item_set_active(item.widget, item.checked);
    }
    gtk_widget_show_all(popup);
    changing = false;
}

bool reducedMotion() {
    int animate = 1;
    if (auto settings = gtk_settings_get_default())
        g_object_get(settings, "gtk-enable-animations", &animate, nullptr);
    return !animate;
}

void move(int x, int y) {
    if (widget) gtk_window_move(widget, x, y);
    else { moved = true; pendingX = x; pendingY = y; }
}

bool cursor(double xy[2]) {
    auto seat = gdk_display_get_default_seat(display);
    auto pointer = seat ? gdk_seat_get_pointer(seat) : nullptr;
    if (!pointer) return false;
    int x = 0, y = 0;
    gdk_device_get_position(pointer, nullptr, &x, &y);
    xy[0] = x;
    xy[1] = y;
    return true;
}

unsigned displays(double *records, unsigned capacity, bool primary) {
    const int n = gdk_display_get_n_monitors(display);
    auto main = gdk_display_get_primary_monitor(display);
    if (!main && n) main = gdk_display_get_monitor(display, 0);
    unsigned count = 0;
    for (int i=0; i<n && count<capacity; ++i) {
        auto monitor = gdk_display_get_monitor(display, i);
        if (!monitor || (primary && monitor != main)) continue;
        Rect b{}, w{};
        gdk_monitor_get_geometry(monitor, &b);
        gdk_monitor_get_workarea(monitor, &w);
        double record[] = {double(i), double(b.x), double(b.y), double(b.w), double(b.h),
            double(w.x), double(w.y), double(w.w), double(w.h), double(gdk_monitor_get_scale_factor(monitor)),
            double(monitor == main)};
        memcpy(records+11*count, record, sizeof record);
        count++;
    }
    return count;
}

int run() {
    if (!loadGtk()) return 1;
    // Native Wayland does not expose the global pointer, virtual desktop
    // placement or the XID required by Thunder.
    gdk_set_allowed_backends("x11");
    if (!gtk_init_check(nullptr, nullptr)) {
        fprintf(stderr, "Spark: GTK could not open the X11 or XWayland display\n");
        return 1;
    }
    display = gdk_display_get_default();
    if (!display || !start()) return 1;
    widget = gtk_window_new(0);
    gtk_window_set_title(widget, window.title);
    gtk_window_set_default_size(widget, window.width, window.height);
    gtk_window_set_keep_above(widget, window.topmost);
    if (moved) move(pendingX, pendingY);
    else gtk_window_set_position(widget, 1 /* GTK_WIN_POS_CENTER */);
    if (window.transparent) {
        auto visual = gdk_screen_get_rgba_visual(gtk_widget_get_screen(widget));
        if (!visual) { fprintf(stderr, "Spark: no RGBA visual\n"); return 1; }
        gtk_widget_set_visual(widget, visual);
        gtk_window_set_decorated(widget, 0);
        // A childless non-resizable GTK toplevel otherwise requests 200x200,
        // ignoring its default size and displacing the guest's anchor point.
        gtk_widget_set_size_request(widget, window.width, window.height);
        gtk_window_set_resizable(widget, 0);
    }
    if (window.passthrough) {
        gtk_window_set_accept_focus(widget, 0);
        gtk_window_set_focus_on_map(widget, 0);
        auto region = cairo_region_create();
        if (cairo_region_status(region)) { cairo_region_destroy(region); return 1; }
        gtk_widget_input_shape_combine_region(widget, region);
        cairo_region_destroy(region);
    }
    gtk_widget_set_app_paintable(widget, 1);
    // Motion, button press/release, key press/release, focus, discrete + smooth scroll.
    gtk_widget_add_events(widget, (1<<2)|(1<<8)|(1<<9)|(1<<10)|(1<<11)|(1<<14)|(1<<21)|(1<<23));
    connect(widget, "motion-notify-event", pointer);
    connect(widget, "button-press-event", pointer, reinterpret_cast<void *>(press));
    connect(widget, "button-release-event", pointer, reinterpret_cast<void *>(release));
    connect(widget, "scroll-event", pointer, reinterpret_cast<void *>(scroll));
    connect(widget, "key-press-event", keyboard, widget);
    connect(widget, "key-release-event", keyboard);
    connect(widget, "focus-out-event", blur);
    connect(widget, "draw", paint);
    connect(widget, "delete-event", closeWindow);
    gtk_widget_realize(widget);
    auto handle = gdk_x11_window_get_xid(gtk_widget_get_window(widget));
    auto dpy = gdk_x11_display_get_xdisplay(display);
    if (!handle || !dpy) return 1;
    gtk_widget_show_all(widget);
    if (menu.show[0]) installTray();
    mount(reinterpret_cast<void *>(handle), dpy, presentBitmap);
    syncSize();
    last = g_get_monotonic_time();
    timer = g_timeout_add(16, tick, nullptr);
    gtk_main();
    if (timer) g_source_remove(timer);
    unmount();
    if (surface) cairo_surface_destroy(surface);
    if (icon) g_object_unref(icon);
    if (popup) g_object_unref(popup);
    gtk_widget_destroy(widget);
    return 0;
}
} // namespace compact
