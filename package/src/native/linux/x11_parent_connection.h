#pragma once

#include "x11_osr_input.h"
#include <X11/Xlib.h>
#include <memory>

namespace electrobun {

struct UIXim {
    Display* display;
    XIM im;
    XIMStyle style;
};

// Each CEF parent owns a private Display. GPU children share its XIM until
// the last XIC is destroyed. CEF clients retain only the Display, so a late
// browser creation cannot prolong input registration or the event source.
template<class Client>
struct X11ParentConnection {
    std::shared_ptr<Display> display;
    // Borrow GDK's connection on the same server for Vulkan. Its lifetime
    // is independent of this parent and its private event connection.
    Display* const presentationDisplay;
    UIXim xim{};
    X11OSRInput<Client> osr;

    X11ParentConnection(Display* d, Display* presentation)
        : display(d, XCloseDisplay), presentationDisplay(presentation) {}
    X11ParentConnection(const X11ParentConnection&) = delete;
    X11ParentConnection& operator=(const X11ParentConnection&) = delete;
    ~X11ParentConnection() {
        if (xim.im) XCloseIM(xim.im);
    }

    void retireParent(Window parent) const {
        // An asynchronous SetAsChild may still need to create its native
        // child. Hide the parent now but keep its XID valid until the last
        // client releases this private Display. XCloseDisplay's default
        // DestroyAll mode then destroys the parent and its other resources.
        XUnmapWindow(display.get(), parent);
        XFlush(display.get());
    }
};

} // namespace electrobun
