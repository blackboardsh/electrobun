#include "ui_focus.h"
#include "pointer_lock.h"

#include <cassert>
#include <cstdio>
#include <initializer_list>

int main() {
    Display* display = XOpenDisplay(nullptr);
    assert(display);
    const Window root = DefaultRootWindow(display);
    const auto makeWindow = [&](Window parent) {
        const Window window = XCreateSimpleWindow(display, parent, 0, 0, 100, 100, 0, 0, 0);
        XSelectInput(display, window, FocusChangeMask);
        XMapWindow(display, window);
        return window;
    };
    const Window first = makeWindow(root);
    const Window firstInput = makeWindow(first);
    const Window firstToolkitFocus = makeWindow(first);
    const Window second = makeWindow(root);
    const Window secondInput = makeWindow(second);
    XSync(display, False);

    const auto focusedWindow = [&] {
        Window focused = None;
        int revert = 0;
        XGetInputFocus(display, &focused, &revert);
        return focused;
    };
    const auto focus = [&](Window window) {
        XSetInputFocus(display, window, RevertToParent, CurrentTime);
        XSync(display, True);
    };
    using electrobun::focusChildOfCurrentToplevel;

    // Legitimate activation moves focus from the toplevel (or GTK's own
    // focus child) into its native UI input child.
    focus(first);
    assert(focusChildOfCurrentToplevel(display, first, firstInput));
    assert(focusedWindow() == firstInput);
    focus(firstToolkitFocus);
    assert(focusChildOfCurrentToplevel(display, first, firstInput));
    assert(focusedWindow() == firstInput);

    focus(secondInput);
    // Replay the old window's queued FocusIn notifications after a newer
    // window has become active. They must neither steal focus nor produce
    // another round of FocusOut/FocusIn events.
    for (int i = 0; i < 100; ++i) {
        assert(!focusChildOfCurrentToplevel(display, first, firstInput));
        assert(!focusChildOfCurrentToplevel(display, second, secondInput));
        assert(focusedWindow() == secondInput);
    }
    XSync(display, False);
    assert(XPending(display) == 0);

    // The harness always runs on a private Xvfb display. Exercise an actual
    // grab, recenter and automatic focus-loss release at both client sizes.
    electrobun::XPointerLock pointer;
    double delta[2]{};
    for (int size : {100, DisplayWidth(display, DefaultScreen(display))}) {
        const int height = size == 100 ? 100 : DisplayHeight(display, DefaultScreen(display));
        XResizeWindow(display, first, size, height);
        XRaiseWindow(display, first);
        focus(firstInput);
        assert(!pointer.update(display, second, 2, 1, delta));
        assert(pointer.update(display, first, 1, 1, delta));
        pointer.release(2);
        XWarpPointer(display, None, first, 0, 0, 0, 0, size / 2 + 7, height / 2 - 5);
        assert(pointer.update(display, first, 1, 2, delta));
        assert(delta[0] == 7 && delta[1] == -5);
        assert(pointer.update(display, first, 1, 2, delta));
        assert(delta[0] == 0 && delta[1] == 0);
        focus(secondInput);
        assert(!pointer.update(display, first, 1, 2, delta));
        assert(pointer.update(display, second, 2, 1, delta));
        pointer.release(2);
    }

    focus(None);
    assert(!focusChildOfCurrentToplevel(display, first, firstInput));
    assert(focusedWindow() == None);
    focus(PointerRoot);
    assert(!focusChildOfCurrentToplevel(display, first, firstInput));
    assert(focusedWindow() == PointerRoot);

    XDestroyWindow(display, first);
    XDestroyWindow(display, second);
    XCloseDisplay(display);
    std::puts("Native UI ignores stale focus events across toplevels");
}
