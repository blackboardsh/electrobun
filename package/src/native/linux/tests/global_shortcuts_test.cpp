#include "../global_shortcuts.h"
#include <X11/keysym.h>
#include <cassert>
#include <cstdio>
#include <thread>
#include <poll.h>

using electrobun::shortcuts::Controller;

static int opens = 0;
static Display* display = nullptr;
static Display* openDisplay(const char* name) {
    // Simulate a transient failure and ensure the next registration retries.
    if (++opens == 1) return nullptr;
    return display = XOpenDisplay(name);
}

static Controller shortcuts(openDisplay);
static constexpr auto first = "Ctrl+Alt+Shift+Super+J";
static constexpr auto second = "Ctrl+Alt+Shift+Super+K";
static int deliveries = 0;

static void onShortcut(const char* accelerator) {
    assert(std::string(accelerator) == first);
    assert(shortcuts.remove(accelerator));
    assert(shortcuts.remove(second)); // Destroy the source in its own dispatch.
    assert(std::string(accelerator) == first);
    ++deliveries;
}

int main() {
    assert(XInitThreads());
    shortcuts.listen(nullptr);
    assert(!shortcuts.add(first));
    shortcuts.listen(onShortcut);
    assert(!shortcuts.add("Ctrl+Funknown"));
    assert(!shortcuts.add("Ctrl+"));
    assert(!shortcuts.contains(first));
    assert(!opens);
    assert(!shortcuts.add(first));
    std::thread worker([] {
        assert(shortcuts.add(first));
        assert(!shortcuts.add(first));
    });
    worker.join();
    assert(opens == 2 && shortcuts.contains(first));

    // Observe a real fd wakeup via a private, unmapped window. Do not
    // generate keyboard input on the desktop or depend on focus.
    auto window = XCreateSimpleWindow(display, DefaultRootWindow(display), 0, 0, 1, 1, 0, 0, 0);
    XEvent message{};
    message.xclient.type = ClientMessage;
    message.xclient.window = window;
    message.xclient.message_type = XInternAtom(display, "ELECTROBUN_SHORTCUT_TEST", False);
    message.xclient.format = 32;
    assert(XSendEvent(display, window, False, NoEventMask, &message));
    XFlush(display);
    pollfd fd{ConnectionNumber(display), POLLIN, 0};
    assert(poll(&fd, 1, 2000) == 1);
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(XPending(display) == 0);
    assert(!g_main_context_pending(nullptr));

    // Queue only in this client's local Xlib buffer. A subsequent
    // registration must schedule pending work without an fd wakeup.
    XEvent key{};
    key.xkey.type = KeyPress;
    key.xkey.keycode = XKeysymToKeycode(display, XK_j);
    key.xkey.state = ControlMask | Mod1Mask | ShiftMask | Mod4Mask | LockMask | Mod2Mask;
    XPutBackEvent(display, &key);
    key.xkey.state = 0;
    XPutBackEvent(display, &key);
    assert(shortcuts.add(second));
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(!deliveries);
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(deliveries == 1);
    assert(!shortcuts.contains(first) && !shortcuts.contains(second));
    assert(!g_main_context_pending(nullptr));

    assert(shortcuts.add(first));
    shortcuts.clear();
    assert(!shortcuts.contains(first));
    assert(shortcuts.add(first));
    shortcuts.listen(nullptr);
    assert(shortcuts.contains(first) && !shortcuts.add(first));
    key.xkey.state = ControlMask | Mod1Mask | ShiftMask | Mod4Mask;
    XPutBackEvent(display, &key);
    XPutBackEvent(display, &key);
    assert(shortcuts.add(second));
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(deliveries == 1 && shortcuts.contains(first));
    shortcuts.listen(onShortcut);
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(deliveries == 2 && !shortcuts.contains(first));
    assert(opens == 4);
    assert(shortcuts.add(first));
    assert(opens == 5);
    shortcuts.stop();
    shortcuts.stop();
    shortcuts.listen(onShortcut);
    assert(!shortcuts.contains(first) && !shortcuts.add(second));
    assert(!g_main_context_pending(nullptr));
    std::puts("PASS event-driven X11 global shortcuts");
}
