// Run only via check.sh in a private 24-bit Xvfb.
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

static Display *display;
static Window top;

// Check the entire frame, including the unchanged pixels between both edits.
static int matches(Window view) {
    XImage *image = XGetImage(display, view, 0, 0, 512, 320, AllPlanes, ZPixmap);
    assert(image);
    int ok = 1;
    for (int y = 0; ok && y < 320; ++y) {
        for (int x = 0; x < 512; ++x) {
            int hot = (x >= 24 && x < 42 && y >= 30 && y < 44) ||
                      (x >= 412 && x < 425 && y >= 221 && y < 232);
            if ((XGetPixel(image, x, y) & 0xffffff) != (hot ? 0x00cc88 : 0x203040)) {
                ok = 0;
                break;
            }
        }
    }
    XDestroyImage(image);
    return ok;
}

// XGetImage can see through to a child, but XFillRectangle on its parent
// would be clipped. Find the drawing leaf, excluding the input-only layer.
static Window findView(Window w) {
    Window root, parent, *children = NULL, view = None;
    unsigned n;
    if (!XQueryTree(display, w, &root, &parent, &children, &n)) return None;
    if (n) {
        for (unsigned i = 0; i < n && !view; ++i) view = findView(children[i]);
        XFree(children);
        if (view && parent == root) top = w;
        return view;
    }
    XWindowAttributes a;
    if (!XGetWindowAttributes(display, w, &a) || a.class != InputOutput ||
        a.map_state != IsViewable || a.width != 512 || a.height != 320) return None;
    return matches(w) ? w : None;
}

static int restored(Window view) {
    for (int i = 0; i < 50; ++i) {
        if (matches(view)) return 1;
        usleep(10000);
    }
    return 0;
}

static unsigned pixelAtMarker(Window view) {
    XImage *pixel = XGetImage(display, view, 30, 37, 1, 1, AllPlanes, ZPixmap);
    assert(pixel);
    unsigned rgb = XGetPixel(pixel, 0, 0) & 0xffffff;
    XDestroyImage(pixel);
    return rgb;
}

int main(int argc, char **argv) {
    // Never default to the caller's display when run without the harness.
    if (argc != 2 || argv[1][0] != ':') return 2;
    display = XOpenDisplay(argv[1]);
    assert(display);
    Window view = None;
    while (!(view = findView(DefaultRootWindow(display)))) usleep(10000);
    assert(top);
    Window cover = XCreateSimpleWindow(display, view, 15, 20, 422, 221, 0, 0, 0);
    XMapRaised(display, cover);
    assert(pixelAtMarker(view) == 0);
    XDestroyWindow(display, cover);
    int natural = restored(view);

    // Corrupt a second area and require a server-requested expose to heal it.
    // On this private Xvfb only, make the marker write, check and clear
    // indivisible with respect to a trailing redraw from the first expose.
    XGrabServer(display);
    GC gc = XCreateGC(display, view, 0, NULL);
    XSetForeground(display, gc, 0xabcdef);
    XFillRectangle(display, view, gc, 10, 10, 450, 245);
    XFreeGC(display, gc);
    assert(pixelAtMarker(view) == 0xabcdef);
    XClearArea(display, view, 10, 10, 450, 245, True);
    XUngrabServer(display);
    int clear = restored(view);
    printf("cover/uncover=%d clear/expose=%d\n", natural, clear);

    XEvent close = {0};
    close.xclient.type = ClientMessage;
    close.xclient.window = top;
    close.xclient.message_type = XInternAtom(display, "WM_PROTOCOLS", False);
    close.xclient.format = 32;
    close.xclient.data.l[0] = XInternAtom(display, "WM_DELETE_WINDOW", False);
    assert(XSendEvent(display, top, False, NoEventMask, &close));
    XCloseDisplay(display);
    return !(natural && clear);
}
