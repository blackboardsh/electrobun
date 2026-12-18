#pragma once

#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <utility>
#include "webkit_mask_region.h"

namespace electrobun {

// GtkOverlay creates a separate GdkWindow for each overlay child, even a
// windowless GtkFixed. Shaping WebKit alone leaves the overlay intercepting
// clicks in its holes. Shape the encompassing layer instead, so WebKit's
// own event and compositing windows are clipped together.
struct WebKitMask {
    std::vector<MaskRect> holes;
    bool passthrough = false;

    void apply(GtkWidget* view) const {
        if (!gtk_widget_get_realized(view)) return;
        GtkWidget* layer = gtk_widget_get_parent(view);
        if (!layer || !GTK_IS_FIXED(layer)) layer = view;
        auto* overlay = gtk_widget_get_parent(layer);
        if (!overlay || !GTK_IS_OVERLAY(overlay)) return;
        auto* shared = gtk_widget_get_window(overlay);
        auto* window = gtk_widget_get_parent_window(layer);
        if (!window || window == shared) {
            // The base child has no overlay window. Never modify a shared
            // ancestor's shape, especially the toplevel GTK window.
            if (!gtk_widget_get_has_window(view)) return;
            window = gtk_widget_get_window(view);
        }
        if (!window || window == shared || gdk_window_get_window_type(window) != GDK_WINDOW_CHILD) return;

        // GTK3 only intersects visual shapes with a native window's clip.
        // Promote the overlay on X11, leaving WebKit's own windows alone.
        if (GDK_IS_X11_DISPLAY(gdk_window_get_display(window)) && !gdk_window_ensure_native(window)) return;

        int x = 0, y = 0;
        if (layer != view && window != gtk_widget_get_window(view))
            gtk_widget_translate_coordinates(view, layer, 0, 0, &x, &y);
        auto* visible = holes.empty() ? nullptr : webKitVisibleRegion(
            gdk_window_get_width(window), gdk_window_get_height(window), x, y, holes);
        auto* empty = passthrough ? cairo_region_create() : nullptr;
        gdk_window_shape_combine_region(window, visible, 0, 0);
        gdk_window_input_shape_combine_region(window, passthrough ? empty : visible, 0, 0);
        if (empty) cairo_region_destroy(empty);
        if (visible) cairo_region_destroy(visible);
        gtk_widget_queue_draw(overlay);
        gdk_window_invalidate_rect(window, nullptr, TRUE);
        gtk_widget_queue_draw(view);
        gdk_frame_clock_request_phase(gtk_widget_get_frame_clock(overlay), GDK_FRAME_CLOCK_PHASE_AFTER_PAINT);
        gtk_widget_add_tick_callback(view, +[](GtkWidget* widget, GdkFrameClock*, gpointer) -> gboolean {
            gtk_widget_queue_draw(widget);
            return G_SOURCE_REMOVE;
        }, nullptr, nullptr);
    }

    static gboolean clipDraw(GtkWidget* view, cairo_t* cr, gpointer data) {
        auto* state = static_cast<WebKitMask*>(data);
        if (!state->holes.empty() && !GDK_IS_X11_DISPLAY(gtk_widget_get_display(view))) {
            auto* visible = webKitVisibleRegion(gtk_widget_get_allocated_width(view),
                                               gtk_widget_get_allocated_height(view), 0, 0, state->holes);
            cairo_save(cr);
            gdk_cairo_region(cr, visible);
            cairo_clip(cr);
            cairo_region_destroy(visible);
            GTK_WIDGET_GET_CLASS(view)->draw(view, cr);
            cairo_restore(cr);
            return TRUE;
        }
        return FALSE;
    }

    static void refresh(GtkWidget* view, gpointer data) {
        auto* state = static_cast<WebKitMask*>(data);
        if (state->passthrough || !state->holes.empty()) state->apply(view);
    }

    static void allocated(GtkWidget* view, GtkAllocation*, gpointer data) {
        refresh(view, data);
    }

    static void update(GtkWidget* view, std::vector<MaskRect> masks, bool passthrough) {
        auto* state = static_cast<WebKitMask*>(g_object_get_data(G_OBJECT(view), "electrobun-mask"));
        if (!state) {
            if (!passthrough && masks.empty()) return;
            // Allocation and realize callbacks can outlive the C++ wrapper.
            state = new WebKitMask();
            g_object_set_data_full(G_OBJECT(view), "electrobun-mask", state,
                [](gpointer ptr) { delete static_cast<WebKitMask*>(ptr); });
            g_signal_connect(view, "draw", G_CALLBACK(clipDraw), state);
            g_signal_connect_after(view, "realize", G_CALLBACK(refresh), state);
            g_signal_connect_after(view, "size-allocate", G_CALLBACK(allocated), state);
        }
        state->holes = std::move(masks);
        state->passthrough = passthrough;
        state->apply(view);
    }
};

} // namespace electrobun
