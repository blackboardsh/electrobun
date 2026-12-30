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

    // The X11 input child no longer sees F10 after a click in WebKit.
    // Only a host that provides a menu connects these toplevel handlers.
    struct MenuKey {
        using Handler = bool (*)(uint32_t, uint32_t, const char*);

        void move(GtkWidget* source, GtkWidget* destination) {
            auto callback = handler;
            set(source, nullptr);
            set(destination, callback);
        }

        void set(GtkWidget* top, Handler callback) {
            if (handler) g_signal_handlers_disconnect_by_data(top, this);
            handler = callback;
            claimed = false;
            if (!handler) return;
            g_signal_connect(top, "key-press-event", G_CALLBACK(route), this);
            g_signal_connect(top, "key-release-event", G_CALLBACK(route), this);
        }

    private:
        Handler handler = nullptr;
        bool claimed = false;

        static gboolean route(GtkWidget* top, GdkEventKey* event, gpointer data) {
            if (event->keyval != GDK_KEY_F10) return FALSE;
            auto& menu = *static_cast<MenuKey*>(data);
            const bool down = event->type == GDK_KEY_PRESS;
            // Releasing Shift before F10 must still finish the page's shortcut.
            if (!down && !menu.claimed) return FALSE;
            menu.claimed = false;
            // Include raw Super and level selectors. Lock keys are harmless.
            constexpr guint modifiers = GDK_SHIFT_MASK | GDK_CONTROL_MASK | GDK_MOD1_MASK |
                GDK_MOD3_MASK | GDK_MOD4_MASK | GDK_MOD5_MASK | GDK_SUPER_MASK |
                GDK_HYPER_MASK | GDK_META_MASK;
            if ((event->state & modifiers) || gtk_grab_get_current()) return FALSE;
            auto* page = gtk_window_get_focus(GTK_WINDOW(top));
            auto* state = page ? stateOf(page) : nullptr;
            if (!state || !gtk_widget_has_focus(page) || !gtk_widget_get_mapped(page) ||
                !state->keyboard(page, false)) return FALSE;
            const bool handled = menu.handler(0, down, "F10");
            menu.claimed = down && handled;
            return handled;
        }
    };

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

    // A fixed-size page can have a GtkFixed parent carrying its position.
    // Move that whole layer and keep a reference while GTK drops ownership.
    template<class Live>
    static void transfer(GtkWidget* page, GtkWidget* layer, GtkWidget* source,
                         GtkWidget* destination, bool fullSize, bool focused, Live live) {
        g_object_ref(layer);
        gtk_container_remove(GTK_CONTAINER(source), layer);
        if (live()) {
            if (fullSize && !gtk_bin_get_child(GTK_BIN(destination)))
                gtk_container_add(GTK_CONTAINER(destination), layer);
            else gtk_overlay_add_overlay(GTK_OVERLAY(destination), layer);
            if (focused && live()) focusPage(page);
        }
        g_object_unref(layer);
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
