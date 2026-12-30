#pragma once
#include <X11/Xlib.h>
#include <X11/keysym.h>
#include <cstdint>

namespace electrobun {
// The native Wayland backend cannot warp or confine with Xlib. Only
// acquire on an X11 display, including a GTK window under XWayland.
class XPointerLock {
    Display* display = nullptr;
    Window owner = None;
    uint32_t id = 0;
    int cx = 0, cy = 0;

    bool focused(Display* d, Window target) {
        Window focus;
        int revert;
        XGetInputFocus(d, &focus, &revert);
        while (focus != None && focus != PointerRoot && focus != target) {
            Window root, parent, *children = nullptr;
            unsigned count;
            if (!XQueryTree(d, focus, &root, &parent, &children, &count)) return false;
            if (children) XFree(children);
            focus = parent;
        }
        return focus == target;
    }

    void center() {
        XWarpPointer(display, None, owner, 0, 0, 0, 0, cx, cy);
        XFlush(display);
    }

public:
    void release(uint32_t windowId) {
        if (!owner || windowId != id) return;
        XUngrabPointer(display, CurrentTime);
        XFlush(display);
        owner = None;
        display = nullptr;
    }

    bool update(Display* d, Window window, uint32_t windowId, uint32_t op, double* delta) {
        if (op == 1) {
            XWindowAttributes bounds{};
            if (owner || !focused(d, window) || !XGetWindowAttributes(d, window, &bounds) ||
                bounds.map_state != IsViewable) return false;
            const char blank[] = {0};
            auto bitmap = XCreateBitmapFromData(d, window, blank, 1, 1);
            if (!bitmap) return false;
            XColor color{};
            auto cursor = XCreatePixmapCursor(d, bitmap, bitmap, &color, &color, 0, 0);
            XFreePixmap(d, bitmap);
            if (!cursor) return false;
            const int result = XGrabPointer(d, window, True,
                PointerMotionMask | ButtonPressMask | ButtonReleaseMask,
                GrabModeAsync, GrabModeAsync, window, cursor, CurrentTime);
            XFreeCursor(d, cursor);
            if (result != GrabSuccess) return false;
            display = d;
            owner = window;
            id = windowId;
            cx = bounds.width / 2;
            cy = bounds.height / 2;
            center();
            return true;
        }
        if (display != d || owner != window || windowId != id) return false;
        if (!op || !focused(d, window)) { release(id); return false; }
        char keys[32]{};
        XQueryKeymap(d, keys);
        const auto escape = XKeysymToKeycode(d, XK_Escape);
        Window root, child;
        int rx, ry, x, y;
        unsigned mask;
        if ((escape && (keys[escape / 8] & (1 << (escape % 8)))) ||
            !XQueryPointer(d, window, &root, &child, &rx, &ry, &x, &y, &mask)) {
            release(id);
            return false;
        }
        delta[0] = x - cx;
        delta[1] = y - cy;
        if (x != cx || y != cy) center();
        return true;
    }
};
} // namespace electrobun
