// Present the CPU renderer's RGBA8 output straight to NativeWrapper's child.
#ifdef _WIN32
static bool presentBitmap(void *window, void *, unsigned w, unsigned h, const void *pixels) {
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
    auto dc = GetDC((HWND)window);
    if (!dc)
        return false;
    int lines = SetDIBitsToDevice(dc, 0, 0, w, h, 0, 0, 0, h, pixels,
                                   (BITMAPINFO *)&header, DIB_RGB_COLORS);
    ReleaseDC((HWND)window, dc);
    return lines > 0;
}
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
