// Exercise the staged Linux CEF wrapper in a private, window-manager-free
// Xvfb session. Keep Chromium out of this process so browser subprocesses,
// caches and network sockets cannot hide a leaked X11 descriptor.
#include "../../shared/callbacks.h"
#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <set>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include "../cef_deferred_close.h"
#include "../x11_parent_connection.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <initializer_list>
#include <memory>
#include <thread>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

using namespace electrobun;

// The same GTK bootstrap used by initializeCEF(). The test owns the GLib
// context, which lets the real wrapper dispatch to this thread inline.
void initializeGTK();
std::string getExecutableDir();
std::string getExecutableBaseName();
void runPendingResizeQueueTests();
struct AbstractView;
using Pointer = void (*)(void*, uint32_t, double, double, double, double, uint32_t);
using Key = uint32_t (*)(void*, uint32_t, uint32_t, uint32_t, uint32_t, const char*, const char*);
using Text = void (*)(void*, uint32_t, const char*, uint32_t);
extern "C" {
void* createWindowWithFrameAndStyleFromWorker(uint32_t, double, double, double, double,
    uint32_t, const char*, bool, double, double, WindowCloseHandler, WindowMoveHandler,
    WindowResizeHandler, WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
void* createGTKWindow(uint32_t, double, double, double, double, const char*,
    WindowCloseHandler, WindowMoveHandler, WindowResizeHandler, WindowFocusHandler,
    WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler, const char*, bool);
void showWindow(void*, bool);
void setWindowTitle(void*, const char*);
void setWindowIcon(void*, const char*);
void setWindowFrame(void*, double, double, double, double);
void setWindowPosition(void*, double, double);
void getWindowFrame(void*, double*, double*, double*, double*);
void getWindowContentOrigin(void*, double*, double*);
void getWindowContentSize(void*, double*, double*);
void minimizeWindow(void*);
void restoreWindow(void*);
bool isWindowMinimized(void*);
void closeWindow(void*);
void requestWindowClose(void*);
void webviewRemove(AbstractView*);
void resizeWebview(AbstractView*, double, double, double, double, const char*);
AbstractView* initWGPUView(uint32_t, void*, double, double, double, double, bool, bool, bool);
void* wgpuViewGetNativeHandle(AbstractView*);
void* wgpuViewGetNativeDisplay(AbstractView*);
void* wgpuViewGetPresentationDisplay(AbstractView*);
void wgpuViewSetUIHandlers(AbstractView*, void*, Pointer, Key, Text, void (*)(void*, double));
void wgpuViewSetUIMotionHandler(AbstractView*, void*, void (*)(void*, bool));
void wgpuViewSetUIDestroyHandler(AbstractView*, void*, void (*)(void*));
void wgpuViewRequestFrame(AbstractView*);
void wgpuViewSetFrame(AbstractView*, double, double, double, double);
void wgpuViewRemove(AbstractView*);
void wgpuRunGPUTest(void*);
void wgpuToggleGPUTestShader(void*);
// Probes in this test's private Dawn library.
void checkCubeReplacement(AbstractView*, AbstractView*);
Display* startParentCube(AbstractView*, Display*);
void checkCubeStopped();
void removeCubeDuringPresent(AbstractView*, Display*, void*);
void destroyCubeExternally(AbstractView*, Display*);
void shutdownOnNextPresent(AbstractView*, Display*);
}

namespace {
constexpr unsigned rounds = 32;
unsigned closed[rounds + 2]{};

void checkRetiredHandle() {
    // Model a retired handle with no readable storage. The real FFI must
    // resolve the owner before even looking up the SDK id or pending frame.
    const auto size = sysconf(_SC_PAGESIZE);
    assert(size > 0);
    auto* inaccessible = mmap(nullptr, size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(inaccessible != MAP_FAILED);
    auto* handle = static_cast<AbstractView*>(inaccessible);
    webviewRemove(handle);
    webviewRemove(handle);
    resizeWebview(handle, 0, 0, 10, 10, "[]");
    wgpuViewSetFrame(handle, 0, 0, 10, 10);
    assert(!wgpuViewGetNativeDisplay(handle) && !wgpuViewGetNativeHandle(handle));
    assert(!wgpuViewGetPresentationDisplay(handle));
    wgpuViewSetUIHandlers(handle, nullptr, nullptr, nullptr, nullptr, nullptr);
    wgpuViewSetUIMotionHandler(handle, nullptr, nullptr);
    wgpuViewSetUIDestroyHandler(handle, nullptr, nullptr);
    wgpuViewRequestFrame(handle);
    wgpuViewRemove(handle);
    wgpuRunGPUTest(handle);
    wgpuToggleGPUTestShader(handle);
    assert(munmap(inaccessible, size) == 0);
}

void checkOSRInput() {
    X11OSRInput<int> input;
    assert(!input.current());
    XButtonEvent press{};
    press.window = 42;
    press.button = Button1;
    press.time = 100;
    auto first = input.attach(1);
    assert(input.current()->clickCount(press, true) == 1);
    press.time += 100;
    assert(input.current()->clickCount(press, true) == 2);
    assert(input.current()->clickCount(press, false) == 2);

    // Chromium can finish shutting down the first child after another
    // child of the same transparent parent has begun receiving input.
    auto next = input.attach(2);
    first.reset();
    assert(input.current() == next && next->client == 2);
    press.time += 20;
    assert(input.current()->clickCount(press, true) == 1);
    press.time += 500;
    press.x += 4;
    assert(input.current()->clickCount(press, true) == 2);
    assert(input.current()->clickCount(press, true) == 3);
    assert(input.current()->clickCount(press, true) == 3);
    press.y += 5;
    assert(input.current()->clickCount(press, true) == 1);
    press.time += 501;
    assert(input.current()->clickCount(press, true) == 1);
    press.button = Button3;
    assert(input.current()->clickCount(press, true) == 1);

    // An unrelated X11 connection can receive exactly the same XID.
    X11OSRInput<int> replacement;
    auto last = replacement.attach(3);
    assert(last->clickCount(press, true) == 1);
    next.reset();
    assert(!input.current() && replacement.current() == last);
    last.reset();
    assert(!replacement.current());
}

template<class Predicate>
void until(Predicate done) {
    const auto deadline = g_get_monotonic_time() + 2000000;
    while (!done()) {
        assert(g_get_monotonic_time() < deadline);
        if (!g_main_context_iteration(nullptr, FALSE)) g_usleep(200);
    }
}

void checkMotion(void* parent) {
    assert(g_strcmp0(g_getenv("GSETTINGS_BACKEND"), "memory") == 0);
    auto* desktop = g_settings_new("org.gnome.desktop.interface");
    auto* gtk = gtk_settings_get_default();
    assert(gtk && g_settings_get_boolean(desktop, "enable-animations"));
    gboolean original = TRUE;
    g_object_get(gtk, "gtk-enable-animations", &original, nullptr);
    g_object_set(gtk, "gtk-enable-animations", TRUE, nullptr);

    auto* view = initWGPUView(1003, parent, 0, 0, 48, 32, false, false, false);
    assert(view);
    struct Probe {
        AbstractView* view;
        unsigned calls = 0;
        bool reduced = false, detach = false;
    } first{view}, next{view};
    auto changed = +[](void* raw, bool reduced) {
        assert(g_main_context_is_owner(g_main_context_default()));
        auto& p = *static_cast<Probe*>(raw);
        ++p.calls;
        p.reduced = reduced;
        if (p.detach) wgpuViewSetUIHandlers(p.view, nullptr, nullptr, nullptr, nullptr, nullptr);
    };
    auto frame = +[](void*, double) {};
    wgpuViewSetUIHandlers(view, &first, nullptr, nullptr, nullptr, frame);
    wgpuViewSetUIMotionHandler(view, &next, changed);
    assert(!next.calls);
    wgpuViewSetUIMotionHandler(view, &first, changed);
    assert(first.calls == 1 && !first.reduced);
    g_object_notify(G_OBJECT(gtk), "gtk-enable-animations");
    assert(first.calls == 1);

    std::thread writer([&] { assert(g_settings_set_boolean(desktop, "enable-animations", FALSE)); });
    writer.join();
    until([&] { return first.calls == 2; });
    assert(first.reduced);
    // Re-enabling one source cannot override suppression by the other.
    g_object_set(gtk, "gtk-enable-animations", FALSE, nullptr);
    assert(g_settings_set_boolean(desktop, "enable-animations", TRUE));
    assert(first.calls == 2);
    first.detach = true;
    g_object_set(gtk, "gtk-enable-animations", TRUE, nullptr);
    assert(first.calls == 3 && !first.reduced);
    g_object_set(gtk, "gtk-enable-animations", FALSE, nullptr);
    assert(first.calls == 3);

    wgpuViewSetUIHandlers(view, &next, nullptr, nullptr, nullptr, frame);
    wgpuViewSetUIMotionHandler(view, &next, changed);
    assert(next.calls == 1 && next.reduced);
    wgpuViewSetUIMotionHandler(view, &first, nullptr);
    g_object_set(gtk, "gtk-enable-animations", TRUE, nullptr);
    assert(next.calls == 2 && !next.reduced);
    wgpuViewSetUIMotionHandler(view, &next, nullptr);
    g_object_set(gtk, "gtk-enable-animations", FALSE, nullptr);
    assert(next.calls == 2);
    wgpuViewSetUIMotionHandler(view, &next, changed);
    assert(next.calls == 3 && next.reduced);
    wgpuViewRemove(view);
    g_object_set(gtk, "gtk-enable-animations", TRUE, nullptr);
    g_object_set(gtk, "gtk-enable-animations", original, nullptr);
    assert(first.calls == 3 && next.calls == 3);
    g_object_unref(desktop);
}

std::set<Window> childWindows(Display* observer, Window parent) {
    Window root, ancestor, *children = nullptr;
    unsigned count;
    assert(XQueryTree(observer, parent, &root, &ancestor, &children, &count));
    std::set<Window> result;
    for (unsigned i = 0; i < count; ++i) result.insert(children[i]);
    if (children) XFree(children);
    return result;
}

// Compare the actual server-side children from an independent connection.
// This observes the input XID too, which is not exposed through the SDK.
void checkSameIdReplacement(void* parent, Window window, Display* observer, bool reenter) {
    const auto baseline = childWindows(observer, window);
    constexpr uint32_t id = 1001;
    auto add = [parent]() { return initWGPUView(id, parent, 0, 0, 64, 32, false, false, false); };
    auto* first = add();
    assert(first);
    auto* display = static_cast<Display*>(wgpuViewGetNativeDisplay(first));
    assert(display && display != observer);
    // Leave a request buffered on the owner. Presentation must synchronize
    // that connection before using the child XID on GDK's connection.
    const auto firstXid = reinterpret_cast<Window>(wgpuViewGetNativeHandle(first));
    XStoreName(display, firstXid, "ready");
    auto* presentation = static_cast<Display*>(wgpuViewGetPresentationDisplay(first));
    assert(presentation == gdk_x11_display_get_xdisplay(gdk_display_get_default()));
    char* name = nullptr;
    assert(XFetchName(presentation, firstXid, &name) && name && !std::strcmp(name, "ready"));
    XFree(name);
    auto original = childWindows(observer, window);
    for (auto xid : baseline) original.erase(xid);
    assert(original.size() == 2 && original.contains(firstXid));

    struct Context {
        void* parent;
        AbstractView* first;
        bool reenter;
        unsigned removed = 0;
        AbstractView* nested = nullptr;
    } ctx{parent, first, reenter};
    wgpuViewSetUIHandlers(first, nullptr, nullptr, nullptr, nullptr, [](void*, double) {
        assert(false && "frame from retired attachment");
    });
    wgpuViewSetUIDestroyHandler(first, &ctx, [](void* raw) {
        auto& state = *static_cast<Context*>(raw);
        assert(++state.removed == 1 && !wgpuViewGetNativeHandle(state.first));
        wgpuViewRemove(state.first);
        if (state.reenter)
            state.nested = initWGPUView(id, state.parent, 0, 0, 64, 32, false, false, false);
    });
    wgpuRunGPUTest(first);
    wgpuViewSetFrame(first, 0, 0, 9, 9);
    wgpuViewRequestFrame(first);
    auto* next = add();
    if (reenter) {
        assert(!next); // the nested publication already retired this owner
        next = ctx.nested;
    }
    assert(next && next != first && ctx.removed == 1);
    checkCubeStopped();
    wgpuViewRemove(first);
    wgpuViewSetFrame(first, 0, 0, 7, 7);
    wgpuViewRequestFrame(first);
    XSync(display, False);
    const auto current = childWindows(observer, window);
    assert(current.size() == baseline.size() + 2);
    for (auto xid : original) assert(!current.contains(xid));
    assert(current.contains(reinterpret_cast<Window>(wgpuViewGetNativeHandle(next))));
    removeCubeDuringPresent(next, observer, nullptr);
    assert(childWindows(observer, window) == baseline);

    auto* external = add();
    assert(external);
    destroyCubeExternally(external, observer);
    assert(childWindows(observer, window) == baseline);
}

GtkWidget* makeGtkParent() {
    auto* parent = static_cast<GtkWidget*>(createGTKWindow(1000, 0, 0, 128, 96, "GTK retirement",
        nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, "default", false));
    assert(parent);
    showWindow(parent, false);
    return parent;
}

void checkGtkParent(Display* observer) {
    auto* parent = makeGtkParent();
    checkMotion(parent);
    auto* native = gtk_widget_get_window(parent);
    assert(native);
    auto* display = gdk_x11_display_get_xdisplay(gdk_window_get_display(native));
    XSync(display, False);
    const Window window = GDK_WINDOW_XID(native);
    checkSameIdReplacement(parent, window, observer, true);
    auto* child = initWGPUView(1002, parent, 0, 0, 48, 32, false, false, false);
    assert(child);
    removeCubeDuringPresent(child, observer, parent);
    XSync(display, False);
    assert(!childWindows(observer, DefaultRootWindow(observer)).contains(window));
}

void checkShutdown() {
    auto* observer = XOpenDisplay(nullptr);
    assert(observer);
    auto* parent = makeGtkParent();
    auto* child = initWGPUView(1001, parent, 0, 0, 48, 32, false, false, false);
    assert(child);
    bool detached = false;
    wgpuViewSetUIDestroyHandler(child, &detached, [](void* ctx) {
        *static_cast<bool*>(ctx) = true;
    });
    shutdownOnNextPresent(child, observer);
    gtk_main();
    checkCubeStopped();
    assert(detached && !wgpuViewGetNativeDisplay(child));
    assert(!initWGPUView(1001, parent, 0, 0, 48, 32, false, false, false));
    gtk_widget_destroy(parent);
    XCloseDisplay(observer);
}

void checkDeferredBrowserClose() {
    // CEF's windowless browser can be destroyed by CloseBrowser itself.
    // Emulate that synchronous callback on the actual GLib event context.
    struct Browser {
        bool& creating;
        unsigned& closes;
        bool valid = true;
        bool IsValid() const { return valid; }
        Browser* GetHost() { assert(valid); return this; }
        void CloseBrowser(bool force) {
            assert(!creating && force && valid);
            ++closes;
            valid = false;
        }
    };
    for (bool alreadyClosed : {false, true}) {
        bool creating = true;
        unsigned closes = 0;
        auto browser = std::make_shared<Browser>(Browser{creating, closes});
        std::weak_ptr<Browser> weak = browser;
        deferCreatedBrowserClose(browser);
        assert(!closes);
        creating = false;
        if (alreadyClosed) browser->valid = false;
        browser.reset();
        assert(!weak.expired());
        until([&] { return weak.expired(); });
        assert(closes == (alreadyClosed ? 0u : 1u));
    }
}

void checkPendingNativeChild(Display* chromium) {
    // A CEF client retains only the parent's Display. Chromium creates
    // its child over a separate connection after the parent is closed.
    auto owner = std::make_unique<X11ParentConnection<int>>(XOpenDisplay(nullptr), chromium);
    auto pending = owner->display;
    assert(pending);
    const Window root = DefaultRootWindow(pending.get());
    const Window parent = XCreateSimpleWindow(pending.get(), root, 0, 0, 80, 64, 0, 0, 0);
    XMapWindow(pending.get(), parent);
    XWindowAttributes attrs{};
    assert(XGetWindowAttributes(pending.get(), parent, &attrs) && attrs.map_state == IsViewable);
    owner->retireParent(parent);
    owner.reset();
    assert(XGetWindowAttributes(pending.get(), parent, &attrs) && attrs.map_state == IsUnmapped);

    const Window child = XCreateSimpleWindow(chromium, parent, 0, 0, 16, 16, 0, 0, 0);
    XMapWindow(chromium, child);
    assert(XGetWindowAttributes(chromium, child, &attrs) && attrs.map_state == IsUnviewable);
    XDestroyWindow(chromium, child);
    XSync(chromium, False);
    pending.reset();
    // Query the root, avoiding a BadWindow request against a retired XID.
    until([&] {
        Window treeRoot, treeParent, *children = nullptr;
        unsigned count;
        assert(XQueryTree(chromium, root, &treeRoot, &treeParent, &children, &count));
        bool found = false;
        for (unsigned i = 0; i < count; ++i) found |= children[i] == parent;
        if (children) XFree(children);
        return !found;
    });
}

void saveIcon(const char* path, guint32 rgba) {
    auto* icon = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 1, 1);
    assert(icon);
    gdk_pixbuf_fill(icon, rgba);
    assert(gdk_pixbuf_save(icon, path, "png", nullptr, nullptr));
    g_object_unref(icon);
}

struct Parent {
    uint32_t id;
    void* owner;
    AbstractView* view;
    Display* display;
    Window window;
    int fd;
    struct stat socket{};
    unsigned destroyed = 0;
    unsigned frames = 0;
    Display* deferredDisplay = nullptr;

    explicit Parent(uint32_t id, bool transparent) : id(id) {
        owner = createWindowWithFrameAndStyleFromWorker(id, 0, 0, 128, 96, 0,
            "default", transparent, 0, 0, [](uint32_t id) { ++closed[id]; },
            nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
        assert(owner);
        showWindow(owner, false);
        view = addView(id * 2);
        display = static_cast<Display*>(wgpuViewGetNativeDisplay(view));
        assert(display);
        fd = ConnectionNumber(display);
        assert(fstat(fd, &socket) == 0 && S_ISSOCK(socket.st_mode));
        const auto child = reinterpret_cast<Window>(wgpuViewGetNativeHandle(view));
        Window root, *children = nullptr;
        unsigned count;
        assert(XQueryTree(display, child, &root, &window, &children, &count));
        if (children) XFree(children);
        assert(window && root != window);
    }

    AbstractView* addView(uint32_t viewId) {
        auto* child = initWGPUView(viewId, owner, 0, 0, 48, 32, false, false, false);
        assert(child);
        // Installs an XIC. Destruction must release the presenter before
        // retiring its X11 surface and the connection's shared input method.
        wgpuViewSetUIHandlers(child, this, nullptr, nullptr, nullptr, [](void* p, double) {
            auto& host = *static_cast<Parent*>(p);
            // Simulate Dawn retiring a swapchain on the next sibling frame.
            // The retired parent's private X socket must already be gone.
            if (host.deferredDisplay) {
                XWindowAttributes attrs{};
                assert(XGetWindowAttributes(host.deferredDisplay, host.window, &attrs));
                host.deferredDisplay = nullptr;
            }
            ++host.frames;
        });
        wgpuViewSetUIDestroyHandler(child, this, [](void* p) {
            auto& host = *static_cast<Parent*>(p);
            XWindowAttributes attrs{};
            assert(XGetWindowAttributes(host.display, host.window, &attrs));
            ++host.destroyed;
        });
        return child;
    }

    void ping() {
        const auto target = frames + 1;
        wgpuViewRequestFrame(view);
        until([&] { return frames >= target; });
    }

    bool close(bool wmDelete) {
        if (wmDelete) requestWindowClose(owner);
        else closeWindow(owner);
        until([&] { return closed[id] && destroyed; });
        assert(closed[id] == 1 && destroyed == 1);
        // The fd number can be recycled by GTK. Count only the identical
        // socket, never an unrelated file or connection allocated later.
        struct stat after{};
        return fstat(fd, &after) != 0 || after.st_dev != socket.st_dev || after.st_ino != socket.st_ino;
    }

    void checkIcon(uint32_t argb) {
        Atom type;
        int format;
        unsigned long count, remaining;
        unsigned char* data = nullptr;
        const Atom icon = XInternAtom(display, "_NET_WM_ICON", False);
        assert(XGetWindowProperty(display, window, icon, 0, 3, False, XA_CARDINAL,
            &type, &format, &count, &remaining, &data) == Success);
        assert(data && type == XA_CARDINAL && format == 32 && count == 3 && remaining == 0);
        auto* pixels = reinterpret_cast<unsigned long*>(data);
        assert(pixels[0] == 1 && pixels[1] == 1 && uint32_t(pixels[2]) == argb);
        XFree(data);
    }

    void checkWindow() {
        setWindowTitle(owner, "CEF parent");
        char* title = nullptr;
        assert(XFetchName(display, window, &title));
        assert(title && !std::strcmp(title, "CEF parent"));
        XFree(title);
        checkIcon(0xff123456);
        setWindowIcon(owner, "second.png");
        checkIcon(0xffabcdef);
        setWindowFrame(owner, 7, 9, 160, 100);
        setWindowPosition(owner, 11, 13);
        double x, y, w, h;
        getWindowFrame(owner, &x, &y, &w, &h);
        assert(x == 11 && y == 13 && w == 160 && h == 100);
        getWindowContentOrigin(owner, &x, &y);
        getWindowContentSize(owner, &w, &h);
        assert(x == 11 && y == 13 && w == 160 && h == 100);
        // No WM is running. Supply the observable state normally set by one.
        minimizeWindow(owner);
        const Atom state = XInternAtom(display, "WM_STATE", False);
        const unsigned long value[] = { IconicState, None };
        XChangeProperty(display, window, state, state, 32, PropModeReplace,
            reinterpret_cast<const unsigned char*>(value), 2);
        assert(isWindowMinimized(owner));
        XDeleteProperty(display, window, state);
        restoreWindow(owner);
        assert(!isWindowMinimized(owner));
    }
};
}

int main(int argc, char** argv) {
    if (argc == 2 && !std::strcmp(argv[1], "--check-executable")) {
        const std::filesystem::path expected(argv[0]);
        assert(expected.is_absolute() && expected.native().size() > 1024);
        assert(expected.parent_path() == getExecutableDir());
        assert(expected.filename() == getExecutableBaseName());
        std::puts("PASS Linux executable and CEF helper path beyond 1024 bytes");
        return 0;
    }
    runPendingResizeQueueTests();
    checkOSRInput();
    initializeGTK();
    auto* context = g_main_context_default();
    assert(g_main_context_acquire(context));
    checkDeferredBrowserClose();
    saveIcon("Resources/appIcon.png", 0x123456ff);
    saveIcon("second.png", 0xabcdefff);
    Parent sibling(1, false);
    checkMotion(sibling.owner);
    checkPendingNativeChild(sibling.display);
    checkRetiredHandle();
    sibling.checkWindow();
    sibling.ping();
    checkGtkParent(sibling.display);
    unsigned leaked = 0;
    for (unsigned i = 0; i < rounds; ++i) {
        Parent parent(i + 2, (i & 2) != 0);
        assert(parent.display != sibling.display);
        if (i == 0) checkSameIdReplacement(parent.owner, parent.window, sibling.display, false);
        auto* child = parent.addView(parent.id * 2 + 1);
        assert(wgpuViewGetNativeDisplay(child) == parent.display);
        if (i == 0) checkCubeReplacement(child, sibling.view);
        wgpuViewSetFrame(child, 1, 2, 64, 32);
        wgpuViewRemove(child);
        if (i == 0) checkCubeStopped();
        assert(parent.destroyed == 1);
        parent.destroyed = 0;
        parent.ping();
        wgpuViewSetFrame(parent.view, 2, 1, 64, 32);
        // Exercise both close routes on transparent and opaque parents.
        Display* borrowed = nullptr;
        if (i < 4) {
            borrowed = startParentCube(parent.view, sibling.display);
            assert(borrowed != parent.display && borrowed == gdk_x11_display_get_xdisplay(gdk_display_get_default()));
        }
        if (!parent.close(i & 1)) ++leaked;
        if (i < 4) {
            checkCubeStopped();
            assert(!wgpuViewGetPresentationDisplay(parent.view));
            sibling.deferredDisplay = borrowed;
        }
        sibling.ping();
        assert(!sibling.deferredDisplay);
    }
    std::fprintf(stderr, "Linux CEF parent sockets retained after %u closes: %u\n", rounds, leaked);
    assert(!leaked && sibling.close(true));
    checkShutdown();
    g_main_context_release(context);
    std::puts("PASS Linux CEF parent and GPU child lifetimes");
    std::puts("PASS Linux cube GLib timer, reentrant replacement and surface retirement");
    std::puts("PASS CEF and GTK same-ID replacement, removal during present, external XID loss and shutdown");
}
