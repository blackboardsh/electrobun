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

// GDI's generic BI_BITFIELDS conversion is costly on large RGBA updates.
// Pack damage directly into native BGRA scanlines. Both buffers can be
// unaligned and the source belongs to the retained raster.
static void packBgra(unsigned char *out, const unsigned char *in, unsigned pixels) {
#ifdef __clang__
    // Zig compiles this host with -Os, which leaves a scalar loop unvectorized.
    using Block = unsigned char __attribute__((vector_size(16)));
    while (pixels >= 4) {
        Block b;
        memcpy(&b, in, sizeof(b));
        b = __builtin_shufflevector(b, b, 2,1,0,3, 6,5,4,7, 10,9,8,11, 14,13,12,15);
        memcpy(out, &b, sizeof(b));
        in += 16;
        out += 16;
        pixels -= 4;
    }
#endif
    for (; pixels; --pixels, in += 4, out += 4) {
        out[0] = in[2];
        out[1] = in[1];
        out[2] = in[0];
        out[3] = in[3];
    }
}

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
        if (!dirty) return submitRegions(dc, w, h, pixels, nullptr, 0);
        const uint32_t rect[][4] = {{dirty[0], dirty[1], dirty[2], dirty[3]}};
        return submitRegions(dc, w, h, pixels, rect, 1);
    }

    size_t submitRegions(HDC dc, unsigned w, unsigned h, const unsigned char *pixels,
                         const uint32_t (*regions)[4], size_t count) {
        const bool retained = width == w && height == h;
        width = height = 0; // any failure requires a complete refresh
        if (!dc || !pixels || !w || !h || w > 16384 || h > 16384) return 0;
        size_t total = 0;
        if (retained && regions && count) {
            for (size_t i = 0; i < count; ++i) {
                const size_t written = submitTile(dc, w, h, pixels, regions[i]);
                if (!written) { total = 0; break; }
                total += written;
            }
        }
        if (!total) {
            // A partial failure cannot leave the other tiles stale.
            const uint32_t full[] = {0, 0, w, h};
            // Preserve the allocation-free path on scratch or GDI failure.
            if (!submitTile(dc, w, h, pixels, full) && !writeBitmap(dc, 0, 0, w, h, pixels)) return 0;
            total = size_t(w) * h * 4;
        }
        width = w;
        height = h;
        return total;
    }

    size_t submitTile(HDC dc, unsigned w, unsigned h, const unsigned char *pixels,
                      const uint32_t dirty[4]) {
        const unsigned x = dirty[0], y = dirty[1];
        if (x >= w || y >= h || !dirty[2] || !dirty[3]) return 0;
        const unsigned dx = dirty[2] < w - x ? dirty[2] : w - x;
        const unsigned dy = dirty[3] < h - y ? dirty[3] : h - y;
        const size_t stride = size_t(dx) * 4, bytes = stride * dy;
        // Even the widest valid surface fits four rows. Cap per-view memory
        // independently of frame size and reuse the buffer between updates.
        constexpr size_t limit = 256 * 1024;
        const size_t needed = bytes < limit ? bytes : limit;
        if (needed > capacity) {
            const size_t size = (needed + 65535) & ~size_t(65535);
            auto *p = static_cast<unsigned char *>(realloc(scratch, size));
            if (!p) return 0;
            scratch = p;
            capacity = size;
        }
        const unsigned rows = unsigned(capacity / stride);
        BITMAPINFO info = {};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = dx;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        for (unsigned top = 0; top < dy; top += rows) {
            const unsigned n = rows < dy - top ? rows : dy - top;
            for (unsigned row = 0; row < n; ++row)
                packBgra(scratch + row * stride, pixels + (size_t(y + top + row) * w + x) * 4, dx);
            info.bmiHeader.biHeight = -LONG(n);
            if (SetDIBitsToDevice(dc, x, y + top, dx, n, 0, 0, 0, n, scratch, &info, DIB_RGB_COLORS) <= 0)
                return 0;
        }
        return bytes;
    }
};
#else
// Use the same Xlib connection and default visual as the child. Install a
// background pixmap so the server can also repaint static UI on exposure.
struct ComponentX11Bitmap {
    Window pixmap;
    unsigned width, height;
    int (*release)(Display *, Window);

    void close(Display *d) {
        if (pixmap) release(d, pixmap);
        *this = {};
    }
};

static size_t submitBitmap(void *window, void *display, unsigned w, unsigned h, const void *pixels,
                           ComponentX11Bitmap &cache, const uint32_t (*regions)[4], size_t count) {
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
    // X11 destination coordinates are signed 16-bit. Use a full image when
    // a partial request cannot be represented, or after creating a pixmap.
    static auto clearArea = (int (*)(Display *,Window,int,int,unsigned,unsigned,int))dlsym(lib, "XClearArea");
    if (cache.width != w || cache.height != h) cache.close(d);
    bool whole = !cache.pixmap || !regions || !count || !clearArea || w > 32767 || h > 32767;
    for (size_t i=0; !whole && i<count; ++i) {
        const auto &r = regions[i];
        whole = !r[2] || !r[3] || r[0]>=w || r[1]>=h || r[2]>w-r[0] || r[3]>h-r[1];
    }
    const uint32_t all[][4] = {{0,0,w,h}};
    if (whole) { regions = all; count = 1; }
    auto gc = XCreateGC(d, win, 0, nullptr);
    if (!gc) return 0;
    if (!cache.pixmap) {
        cache.pixmap = XCreatePixmap(d, win, w, h, depth);
        cache.release = XFreePixmap;
        cache.width = w;
        cache.height = h;
    }
    // The server-side pixmap keeps all unchanged pixels. Convert and send
    // only the updated rectangles. Install the new background once per batch
    // so a subsequent exposure also restores the most recent complete image.
    size_t sent = 0;
    for (size_t n=0; cache.pixmap && n<count; ++n) {
        const auto &r = regions[n];
        const unsigned dx = r[2], dy = r[3];
        auto data = (uint32_t *)malloc(size_t(dx)*dy*4);
        if (!data) { sent = 0; break; }
        for (unsigned y=0; y<dy; ++y) {
            const auto *src = (const char *)pixels + (size_t(y+r[1])*w+r[0])*4;
            for (unsigned x=0; x<dx; ++x) {
                uint32_t p;
                memcpy(&p, src + x*4, 4);
                data[size_t(y)*dx+x] = (p & 0xff00ff00u) | ((p & 255)<<16) | ((p>>16) & 255);
            }
        }
        auto image = XCreateImage(d, XDefaultVisual(d, screen), depth, 2, 0, (char *)data, dx, dy, 32, dx*4);
        if (!image) { free(data); sent = 0; break; }
        XPutImage(d, cache.pixmap, gc, image, 0, 0, r[0], r[1], dx, dy);
        XDestroyImage(image);
        sent += size_t(dx)*dy*4;
    }
    XFreeGC(d, gc);
    if (!sent) {
        cache.close(d);
        return 0;
    }
    XSetWindowBackgroundPixmap(d, win, cache.pixmap);
    if (whole) XClearWindow(d, win);
    else for (size_t n=0; n<count; ++n) {
        const auto &r = regions[n];
        clearArea(d, win, r[0], r[1], r[2], r[3], 0);
    }
    XFlush(d);
    return sent;
}

static bool presentBitmap(void *window, void *display, unsigned w, unsigned h, const void *pixels) {
    ComponentX11Bitmap frame = {};
    const size_t sent = submitBitmap(window, display, w, h, pixels, frame, nullptr, 0);
    frame.close((Display *)display);
    return sent != 0;
}
#endif
