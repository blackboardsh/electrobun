#pragma once

#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <cstdint>

namespace electrobun {

// GTK tracks a keyboard widget inside each toplevel. The native GPU UI has
// its own X input child, which is invisible to GtkWindow's focus chain.
struct WebKitFocus {
    using Notify = void (*)(uint32_t, GtkWidget*, const char*);
    using Keyboard = bool (*)(GtkWidget*, bool request);

    static void watch(GtkWidget* page, uint32_t id, Notify notify, Keyboard keyboard) {
        auto* state = new WebKitFocus{id, notify, keyboard};
        g_object_set_data_full(G_OBJECT(page), key, state, [](gpointer p) {
            delete static_cast<WebKitFocus*>(p);
        });
        g_signal_connect(page, "notify::has-focus", G_CALLBACK(changed), nullptr);
        g_signal_connect(page, "unmap", G_CALLBACK(unmapped), nullptr);
        // XI2 button presses may never pass through the core X11 ButtonPress
        // filter. Observe the actual page without consuming its click.
        g_signal_connect(page, "button-press-event", G_CALLBACK(pressed), nullptr);
    }

    static void focusPage(GtkWidget* page) {
        if (!gtk_widget_is_visible(page) || !gtk_widget_is_sensitive(page)) return;
        requestKeyboard(page);
        gtk_widget_grab_focus(page);
    }

    static void focusGPU(Display* display, Window parent) {
        auto* gdk = gdk_x11_lookup_xdisplay(display);
        auto* window = gdk ? gdk_x11_window_lookup_for_display(gdk, parent) : nullptr;
        if (!window) return;
        gpointer owner = nullptr;
        gdk_window_get_user_data(window, &owner);
        if (!GTK_IS_WINDOW(owner)) return;
        auto* page = gtk_window_get_focus(GTK_WINDOW(owner));
        // Moving focus to an X11 child alone can leave the old GTK widget
        // focused. Release only our page, never another GTK input control.
        if (page && stateOf(page)) gtk_window_set_focus(GTK_WINDOW(owner), nullptr);
    }

    // Called only for an input child belonging to this page's toplevel.
    // Never activate a background window on a programmatic focus request.
    static void yieldInput(Display* display, Window parent, Window input, bool& wantsFocus) {
        wantsFocus = false;
        Window owner = None;
        int revert = 0;
        XGetInputFocus(display, &owner, &revert);
        if (input && owner == input) {
            XSetInputFocus(display, parent, RevertToParent, CurrentTime);
            XFlush(display);
        }
    }

private:
    static constexpr const char* key = "electrobun-webkit-focus";
    uint32_t id;
    Notify notify;
    Keyboard keyboard;
    bool pending = false;
    bool focused = false;

    WebKitFocus(uint32_t id, Notify notify, Keyboard keyboard)
        : id(id), notify(notify), keyboard(keyboard) {}

    static WebKitFocus* stateOf(GtkWidget* page) {
        return static_cast<WebKitFocus*>(g_object_get_data(G_OBJECT(page), key));
    }

    static void requestKeyboard(GtkWidget* page) {
        if (auto* state = stateOf(page)) {
            state->keyboard(page, true);
            // The GTK focus widget may already be this page.
            schedule(page);
        }
    }

    static gboolean pressed(GtkWidget* page, GdkEventButton*, gpointer) {
        requestKeyboard(page);
        return FALSE;
    }

    static void changed(GtkWidget* page, GParamSpec*, gpointer) { schedule(page); }
    static void unmapped(GtkWidget* page, gpointer) { schedule(page); }

    static void schedule(GtkWidget* page) {
        auto* state = stateOf(page);
        if (!state || !state->notify || state->pending) return;
        // Resolve actual ownership after GTK finishes the transfer. This also
        // keeps host callbacks out of widget construction and container locks.
        state->pending = true;
        g_idle_add_full(G_PRIORITY_HIGH_IDLE, deliver, g_object_ref(page), g_object_unref);
    }

    static gboolean deliver(gpointer data) {
        auto* page = GTK_WIDGET(data);
        auto* state = stateOf(page);
        if (!state) return G_SOURCE_REMOVE;
        state->pending = false;
        auto* top = gtk_widget_get_toplevel(page);
        if (!GTK_IS_WINDOW(top) || gtk_widget_in_destruction(top) ||
            gtk_widget_in_destruction(page)) return G_SOURCE_REMOVE;
        const bool focused = gtk_widget_get_mapped(page) && gtk_widget_has_focus(page) &&
            gtk_window_get_focus(GTK_WINDOW(top)) == page && state->keyboard(page, false);
        if (focused != state->focused) {
            state->focused = focused;
            state->notify(state->id, page, focused ? "webview-focus" : "webview-blur");
        }
        return G_SOURCE_REMOVE;
    }
};

} // namespace electrobun
