// Present the CPU renderer's RGBA8 output straight to NativeWrapper's child.
#ifdef _WIN32
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static bool writeBitmap(HDC dc, unsigned x, unsigned y, unsigned w, unsigned h, const void *pixels) {
    BITMAPV4HEADER header = {};
    header.bV4Size = sizeof(header);
    header.bV4Width = w;
    header.bV4Height = -(LONG)h;
    header.bV4Planes = 1;
    header.bV4BitCount = 32;
    header.bV4V4Compression = BI_BITFIELDS;
    header.bV4RedMask = 0xff;
    header.bV4GreenMask = 0xff00;
    header.bV4BlueMask = 0xff0000;
    return SetDIBitsToDevice(dc, x, y, w, h, 0, 0, 0, h, pixels,
                             (BITMAPINFO *)&header, DIB_RGB_COLORS) > 0;
}

static bool presentBitmap(void *window, void *, unsigned w, unsigned h, const void *pixels) {
    auto dc = GetDC((HWND)window);
    if (!dc) return false;
    bool ok = writeBitmap(dc, 0, 0, w, h, pixels);
    ReleaseDC((HWND)window, dc);
    return ok;
}

// One buffer per view. The presenter owns the complete, current RGBA surface.
// GDI needs tightly packed scanlines, so copy narrow rectangles into bounded
// scratch space. Wide or oversized updates can use full rows directly.
struct ComponentGdiBitmap {
    unsigned width, height;
    unsigned char *scratch;
    size_t capacity;

    void close() {
        free(scratch);
        *this = {};
    }

    size_t submit(HDC dc, unsigned w, unsigned h, const unsigned char *pixels,
                  const uint32_t *dirty) {
        const bool retained = width == w && height == h;
        width = height = 0; // any failure requires a complete refresh
        if (!dc || !pixels || !w || !h || w > 16384 || h > 16384) return 0;
        if (retained && dirty && dirty[0] < w && dirty[1] < h && dirty[2] && dirty[3]) {
            unsigned x = dirty[0], y = dirty[1];
            unsigned dx = dirty[2] < w - x ? dirty[2] : w - x;
            unsigned dy = dirty[3] < h - y ? dirty[3] : h - y;
            const auto *source = pixels + size_t(y) * w * 4;
            const size_t bytes = size_t(dx) * dy * 4;
            if (dx < w && bytes <= 1024 * 1024) {
                if (bytes > capacity) {
                    const size_t size = (bytes + 65535) & ~size_t(65535);
                    if (auto *p = static_cast<unsigned char *>(realloc(scratch, size))) {
                        scratch = p;
                        capacity = size;
                    }
                }
                if (bytes <= capacity) {
                    for (unsigned row = 0; row < dy; ++row)
                        memcpy(scratch + row * dx * 4, source + (row * w + x) * 4, dx * 4);
                    source = scratch;
                }
            }
            if (source != scratch) {
                x = 0;
                dx = w;
            }
            if (writeBitmap(dc, x, y, dx, dy, source)) {
                width = w;
                height = h;
                return size_t(dx) * dy * 4;
            }
        }
        if (!writeBitmap(dc, 0, 0, w, h, pixels)) return 0;
        width = w;
        height = h;
        return size_t(w) * h * 4;
    }
};
#else
// Use the same Xlib connection and default visual as the child. Install a
// background pixmap so the server can also repaint static UI on exposure.
static bool presentBitmap(void *window, void *display, unsigned w, unsigned h, const void *pixels) {
    static void *lib = dlopen("libX11.so.6", RTLD_NOW);
    if (!lib || !display)
        return false;
#define XPROC(name, type) static auto name = (type)dlsym(lib, #name); if (!name) return false
    XPROC(XDefaultScreen, int (*)(Display *));
    XPROC(XDefaultVisual, void *(*)(Display *, int));
    XPROC(XDefaultDepth, int (*)(Display *, int));
    XPROC(XCreateImage, void *(*)(Display *, void *, unsigned, int, int, char *, unsigned, unsigned, int, int));
    XPROC(XDestroyImage, int (*)(void *));
    XPROC(XCreateGC, void *(*)(Display *, Window, unsigned long, void *));
    XPROC(XFreeGC, int (*)(Display *, void *));
    XPROC(XCreatePixmap, Window (*)(Display *, Window, unsigned, unsigned, unsigned));
    XPROC(XFreePixmap, int (*)(Display *, Window));
    XPROC(XPutImage, int (*)(Display *, Window, void *, void *, int, int, int, int, unsigned, unsigned));
    XPROC(XSetWindowBackgroundPixmap, int (*)(Display *, Window, Window));
    XPROC(XClearWindow, int (*)(Display *, Window));
    XPROC(XFlush, int (*)(Display *));
#undef XPROC
    auto d = (Display *)display;
    Window win = (Window)window;
    int screen = XDefaultScreen(d);
    int depth = XDefaultDepth(d, screen);
    if (depth != 24 && depth != 32)
        return false;
    auto data = (uint32_t *)malloc(size_t(w)*h*4);
    if (!data)
        return false;
    for (size_t i = 0; i < size_t(w)*h; i++) {
        uint32_t p;
        memcpy(&p, (const char *)pixels + i*4, 4);
        data[i] = (p & 0xff00ff00u) | ((p & 255)<<16) | ((p>>16) & 255);
    }
    auto image = XCreateImage(d, XDefaultVisual(d, screen), depth, 2, 0, (char *)data, w, h, 32, w*4);
    if (!image) {
        free(data);
        return false;
    }
    auto gc = XCreateGC(d, win, 0, nullptr);
    if (gc) {
        Window pixmap = XCreatePixmap(d, win, w, h, depth);
        XPutImage(d, pixmap, gc, image, 0, 0, 0, 0, w, h);
        XSetWindowBackgroundPixmap(d, win, pixmap);
        XClearWindow(d, win);
        XFreePixmap(d, pixmap);
        XFreeGC(d, gc);
        XFlush(d);
    }
    XDestroyImage(image);
    return gc != nullptr;
}
#endif
