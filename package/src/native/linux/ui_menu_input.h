#pragma once

#include <gtk/gtk.h>
#include <X11/Xlib.h>

namespace electrobun {

// A GTK menu can grab the keyboard while X focus remains on our InputOnly
// child. GDK cannot dispatch keys for that unregistered X window. Run the
// menu's own bindings before the UI can consume Escape, arrows or Enter.
// Releases still reach the view so keys held before opening do not stick.
template<class IsInputWindow>
inline bool routeGtkMenuKeyPress(XEvent* event, IsInputWindow isInputWindow) {
    if (event->type != KeyPress) return false;
    GtkWidget* grab = gtk_grab_get_current();
    if (!grab || !GTK_IS_MENU(grab) || !isInputWindow(event->xkey.window)) return false;
    const auto mods = static_cast<GdkModifierType>(event->xkey.state & gtk_accelerator_get_default_mod_mask());
    gtk_bindings_activate(G_OBJECT(grab), XLookupKeysym(&event->xkey, 0), mods);
    return true;
}

} // namespace electrobun
