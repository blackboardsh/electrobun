#pragma once

#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <X11/extensions/XInput2.h>
#include <cstdint>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

// GTK handles Xdnd on the toplevel. Only the actual X input child under
// the pointer may receive paths. No registration or grabs on WebViews.
namespace electrobun::file_drag {
using Deliver = uint32_t (*)(uint32_t, uint64_t, double, double, uint32_t, const char*);
using Done = void (*)(uint64_t, uint32_t, uint32_t);
using Legacy = bool (*)(void*, double, double, const char*);
constexpr uint32_t copy = 1, link = 2;
constexpr size_t maxCount = 64, maxPath = 131072, maxBytes = 1048576;

inline GdkDragAction toGtk(uint32_t actions) {
    return GdkDragAction((actions & copy ? GDK_ACTION_COPY : 0) |
                         (actions & link ? GDK_ACTION_LINK : 0));
}
inline uint32_t fromGtk(GdkDragAction actions) {
    return (actions & GDK_ACTION_COPY ? copy : 0) | (actions & GDK_ACTION_LINK ? link : 0);
}

struct Registration {
    uint64_t generation = 0;
    Deliver deliver = nullptr;
};
struct Target {
    Registration registration;
    uint32_t id = 0;
    void* ctx = nullptr;
    Legacy legacy = nullptr;
    double x = 0, y = 0;

    uint32_t send(uint32_t offered, const char* path) const {
        if (registration.deliver) {
            const auto action = registration.deliver(id, registration.generation, x, y, offered, path);
            return (action == copy || action == link) && (offered & action) ? action : 0;
        }
        return (offered & copy) && legacy && legacy(ctx, x, y, path) ? copy : 0;
    }
    bool sameReceiver(const Target& other) const {
        if (id != other.id || registration.deliver != other.registration.deliver) return false;
        return registration.deliver ? registration.generation == other.registration.generation
                                     : ctx == other.ctx && legacy == other.legacy;
    }
};
using Resolve = bool (*)(Display*, Window, Window, int, int, Target&);

inline GtkWidget* toplevel(Display* display, Window parent) {
    auto* gdk = gdk_display_get_default();
    if (!gdk || !GDK_IS_X11_DISPLAY(gdk) || gdk_x11_display_get_xdisplay(gdk) != display) return nullptr;
    auto* window = gdk_x11_window_lookup_for_display(gdk, parent);
    gpointer widget = nullptr;
    if (window) gdk_window_get_user_data(window, &widget);
    return GTK_IS_WINDOW(widget) ? GTK_WIDGET(widget) : nullptr;
}

inline bool locate(GtkWidget* widget, int x, int y, Target& target) {
    auto* gdk = gtk_widget_get_window(widget);
    if (!gdk) return false;
    auto* resolve = static_cast<Resolve*>(g_object_get_data(G_OBJECT(widget), "eb-file-destination"));
    if (!resolve) return false;
    auto* display = GDK_WINDOW_XDISPLAY(gdk);
    const Window parent = GDK_WINDOW_XID(gdk);
    const int scale = gdk_window_get_scale_factor(gdk);
    int dx, dy;
    Window child = None, unused;
    return XTranslateCoordinates(display, parent, parent, x * scale, y * scale, &dx, &dy, &child) &&
           child != None &&
           XTranslateCoordinates(display, parent, child, x * scale, y * scale, &dx, &dy, &unused) &&
           (*resolve)(display, parent, child, dx, dy, target);
}

struct Pending {
    Target target;
    int x, y;
    uint32_t action;
};
inline gboolean motion(GtkWidget* w, GdkDragContext* drag, gint x, gint y, guint time, gpointer) {
    Target target;
    const auto offered = fromGtk(gdk_drag_context_get_actions(drag));
    if (!offered || gtk_drag_dest_find_target(w, drag, nullptr) == GDK_NONE ||
        !locate(w, x, y, target)) return FALSE;
    const auto action = target.send(offered, nullptr);
    if (!action) return FALSE;
    gdk_drag_status(drag, toGtk(action), time);
    return TRUE;
}
inline gboolean drop(GtkWidget* w, GdkDragContext* drag, gint x, gint y, guint time, gpointer) {
    Target target;
    const auto offered = fromGtk(gdk_drag_context_get_actions(drag));
    auto type = gtk_drag_dest_find_target(w, drag, nullptr);
    if (!offered || type == GDK_NONE || !locate(w, x, y, target)) return FALSE;
    const auto action = target.send(offered, nullptr);
    if (!action || action != fromGtk(gdk_drag_context_get_selected_action(drag))) return FALSE;
    g_object_set_data_full(G_OBJECT(drag), "eb-file-pending", new Pending{target, x, y, action},
                           [](gpointer p) { delete static_cast<Pending*>(p); });
    gtk_drag_get_data(w, drag, type, time);
    return TRUE;
}

inline bool deliverUris(GtkWidget* w, const Pending& pending, gchar** uris) {
    bool accepted = false;
    size_t total = 0;
    for (size_t i = 0; uris && i < maxCount && uris[i]; ++i) {
        char* host = nullptr;
        char* path = g_filename_from_uri(uris[i], &host, nullptr);
        if (path && *path == '/' && (!host || !*host || !g_ascii_strcasecmp(host, "localhost")) &&
            g_utf8_validate(path, -1, nullptr) && std::strlen(path) <= maxPath &&
            (total += std::strlen(path)) <= maxBytes) {
            // Data arrives asynchronously. Never redirect it to a replacement
            // registration, including one installed by the previous callback.
            Target current;
            if (locate(w, pending.x, pending.y, current) && pending.target.sameReceiver(current))
                accepted |= pending.target.send(pending.action, path) == pending.action;
        }
        g_free(host);
        g_free(path);
    }
    return accepted;
}

inline void received(GtkWidget* w, GdkDragContext* drag, gint, gint,
                     GtkSelectionData* data, guint, guint time, gpointer) {
    auto* pending = static_cast<Pending*>(g_object_steal_data(G_OBJECT(drag), "eb-file-pending"));
    if (!pending) return;
    const int length = gtk_selection_data_get_length(data);
    bool accepted = false;
    if (length > 0 && size_t(length) <= 3 * maxBytes + 32 * maxCount) {
        gchar** uris = gtk_selection_data_get_uris(data);
        accepted = deliverUris(w, *pending, uris);
        g_strfreev(uris);
    }
    delete pending;
    gtk_drag_finish(drag, accepted, FALSE, time);
}

inline GtkTargetEntry uriTarget() { return {const_cast<gchar*>("text/uri-list"), 0, 0}; }

inline void install(GtkWidget* w, Resolve resolve) {
    if (g_object_get_data(G_OBJECT(w), "eb-file-destination")) return;
    g_object_set_data_full(G_OBJECT(w), "eb-file-destination", new Resolve(resolve),
                           [](gpointer p) { delete static_cast<Resolve*>(p); });
    auto uri = uriTarget();
    gtk_drag_dest_set(w, GtkDestDefaults(0), &uri, 1, toGtk(copy | link));
    g_signal_connect(w, "drag-motion", G_CALLBACK(motion), nullptr);
    g_signal_connect(w, "drag-drop", G_CALLBACK(drop), nullptr);
    g_signal_connect(w, "drag-data-received", G_CALLBACK(received), nullptr);
}

// Raw GPU surfaces don't necessarily have a UI-core pointer callback.
// Observe the primary press without consuming any X events.
inline Window pressed = None;
inline GtkWidget* pressedPage = nullptr; // borrowed until release or unmap
inline void recordPress(Window input, GtkWidget* page = nullptr) {
    pressed = input;
    pressedPage = page;
}
inline void observePresses(Display* display) {
    static const auto filter = [](GdkXEvent* raw, GdkEvent*, gpointer opcode) -> GdkFilterReturn {
        const auto* event = static_cast<XEvent*>(raw);
        if ((event->type == ButtonPress || event->type == ButtonRelease) &&
            event->xbutton.button == Button1)
            recordPress(event->type == ButtonPress && !event->xbutton.send_event ?
                (event->xbutton.subwindow ? event->xbutton.subwindow : event->xbutton.window) : None);
        // GTK usually selects XI2 on the parent instead of core events on
        // the raw input child. GDK has already populated the event cookie.
        if (event->type == GenericEvent && event->xcookie.extension == GPOINTER_TO_INT(opcode) &&
            (event->xcookie.evtype == XI_ButtonPress || event->xcookie.evtype == XI_ButtonRelease)) {
            const auto* button = static_cast<XIDeviceEvent*>(event->xcookie.data);
            if (button && button->detail == Button1)
                recordPress(button->evtype == XI_ButtonPress && !button->send_event ?
                    (button->child ? button->child : button->event) : None);
        }
        return GDK_FILTER_CONTINUE;
    };
    static bool installed = false;
    if (!installed) {
        installed = true;
        int opcode = 0, eventBase, errorBase;
        XQueryExtension(display, "XInputExtension", &opcode, &eventBase, &errorBase);
        gdk_window_add_filter(nullptr, filter, GINT_TO_POINTER(opcode));
    }
}

struct Source {
    GdkDragContext* drag = nullptr;
    Window owner = None;
    uint64_t token = 0;
    Done done = nullptr;
    uint32_t offered = 0;
    bool failed = false;
    std::vector<std::string> uris;
    // Identity only. WebKit siblings can share an XID, while GTK keeps
    // the Xdnd source on their common toplevel.
    GtkWidget* page = nullptr;

    void cancel() {
        if (!drag || failed) return;
        failed = true;
        page = nullptr;
        uris.clear();
        gtk_drag_cancel(drag); // drag-end can run synchronously
    }

    void finish(uint32_t action) {
        if (!done) return;
        auto callback = done;
        auto id = token;
        *this = {};
        callback(id, action ? 0 : 3, action);
    }
};
inline Source* source(GtkWidget* w) {
    return static_cast<Source*>(g_object_get_data(G_OBJECT(w), "eb-file-source"));
}
inline void provide(GtkWidget*, GdkDragContext* drag, GtkSelectionData* data, guint, guint, gpointer raw) {
    auto& state = *static_cast<Source*>(raw);
    if (drag != state.drag || state.failed) return;
    char* paths[maxCount + 1] = {};
    for (size_t i = 0; i < state.uris.size(); ++i) paths[i] = state.uris[i].data();
    gtk_selection_data_set_uris(data, paths);
}
inline gboolean failed(GtkWidget*, GdkDragContext* drag, GtkDragResult, gpointer raw) {
    auto& state = *static_cast<Source*>(raw);
    if (drag == state.drag) state.failed = true;
    return FALSE;
}
inline void ended(GtkWidget*, GdkDragContext* drag, gpointer raw) {
    auto& state = *static_cast<Source*>(raw);
    if (drag != state.drag) return;
    const auto selected = fromGtk(gdk_drag_context_get_selected_action(drag)) & state.offered;
    state.finish(!state.failed && (selected == copy || selected == link) ? selected : 0);
}
inline void cancel(GtkWidget* w, Window owner) {
    if (pressed == owner) recordPress(None);
    auto* state = w ? source(w) : nullptr;
    if (state && !state->page && owner == state->owner) state->cancel();
}
inline void cancelPage(GtkWidget* page) {
    if (pressedPage == page) recordPress(None);
    auto* state = source(gtk_widget_get_toplevel(page));
    if (state && state->page == page) state->cancel();
}
inline uint32_t begin(GtkWidget* w, Window input, const char* const* paths, uint32_t count,
                      uint32_t actions, uint64_t token, Done done, GtkWidget* page = nullptr) {
    if (!paths || count == 0 || count > maxCount || !actions || (actions & ~(copy | link)) ||
        !token || !done) return 5;
    auto* state = source(w);
    if (state && state->done) return 8;
    auto* gdk = gtk_widget_get_window(w);
    if (!gdk || !input || pressed != input) return 2;
    Window root, child;
    int rx, ry, x, y;
    unsigned int mask;
    if (!XQueryPointer(GDK_WINDOW_XDISPLAY(gdk), GDK_WINDOW_XID(gdk),
                       &root, &child, &rx, &ry, &x, &y, &mask) || !(mask & Button1Mask)) return 2;
    std::vector<std::string> uris;
    size_t total = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const auto* path = paths[i];
        if (!path || *path != '/') return 5;
        const size_t length = strnlen(path, maxPath + 1);
        if (length > maxPath || (total += length) > maxBytes ||
            !g_utf8_validate(path, length, nullptr)) return 5;
        auto* uri = g_filename_to_uri(path, nullptr, nullptr);
        if (!uri) return 5;
        uris.emplace_back(uri);
        g_free(uri);
    }
    if (!state) {
        state = new Source{};
        g_object_set_data_full(G_OBJECT(w), "eb-file-source", state,
                               [](gpointer p) { delete static_cast<Source*>(p); });
        g_signal_connect(w, "drag-data-get", G_CALLBACK(provide), state);
        g_signal_connect(w, "drag-failed", G_CALLBACK(failed), state);
        g_signal_connect(w, "drag-end", G_CALLBACK(ended), state);
        g_signal_connect(w, "destroy", G_CALLBACK(+[](GtkWidget*, gpointer raw) {
            static_cast<Source*>(raw)->finish(0);
        }), state);
    }
    auto target = uriTarget();
    auto* targets = gtk_target_list_new(&target, 1);
    const int scale = gdk_window_get_scale_factor(gdk);
    auto* drag = gtk_drag_begin_with_coordinates(w, targets, toGtk(actions), 1, nullptr, x / scale, y / scale);
    gtk_target_list_unref(targets);
    if (!drag) return 4;
    recordPress(None);
    *state = {drag, input, token, done, actions, false, std::move(uris), page};
    gtk_drag_set_icon_name(drag, "text-x-generic", 0, 0);
    return 0;
}
// A GTK page can share a GdkWindow with its siblings. Require both an
// event delivered to this page and a physical press still in progress.
inline void watchPage(GtkWidget* page) {
    g_signal_connect(page, "button-press-event", G_CALLBACK(+[](
        GtkWidget* page, GdkEventButton* event, gpointer) -> gboolean {
        if (event->button == 1 && !event->send_event && GDK_IS_X11_WINDOW(event->window)) {
            // Asking for the XID of a virtual WebKit window promotes it to
            // a native child above sibling GPU surfaces, freezing their paint.
            // The drag belongs to the toplevel. Track the exact page separately.
            recordPress(GDK_WINDOW_XID(gtk_widget_get_window(gtk_widget_get_toplevel(page))), page);
        }
        return FALSE;
    }), nullptr);
    g_signal_connect(page, "button-release-event", G_CALLBACK(+[](
        GtkWidget* page, GdkEventButton* event, gpointer) -> gboolean {
        if (event->button == 1 && pressedPage == page) recordPress(None);
        return FALSE;
    }), nullptr);
    g_signal_connect(page, "unmap", G_CALLBACK(+[](GtkWidget* page, gpointer) {
        cancelPage(page);
    }), nullptr);
}

inline uint32_t beginPage(GtkWidget* page, const char* const* files, uint32_t count,
                          uint32_t actions, uint64_t token, Done done) {
    auto* win = gtk_widget_get_window(page);
    if (!win || !GDK_IS_X11_WINDOW(win)) return 1;
    auto* top = gtk_widget_get_toplevel(page);
    if (!gtk_widget_get_mapped(page) || !GTK_IS_WINDOW(top) || !gtk_window_is_active(GTK_WINDOW(top)) ||
        pressedPage != page) return 2;
    pressedPage = nullptr;
    return begin(top, GDK_WINDOW_XID(gtk_widget_get_window(top)), files, count, actions, token, done, page);
}
} // namespace electrobun::file_drag
