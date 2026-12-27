#include "../x11_event_source.h"
#include <cassert>
#include <cstdio>
#include <thread>

using namespace electrobun;

namespace {
struct Client {
    Display* display = XOpenDisplay(nullptr);
    Window window = 0;
    X11EventSource events;
    unsigned delivered = 0;
    unsigned dispatches = 0;
    bool stopOnEvent = false;

    Client() {
        assert(display);
        window = XCreateSimpleWindow(display, DefaultRootWindow(display), 0, 0, 1, 1, 0, 0, 0);
        XSync(display, False);
        events.attach(display, onReady, this, nullptr);
    }
    ~Client() {
        events.stop();
        XCloseDisplay(display);
    }

    void queue() {
        XEvent message{};
        message.xclient.type = ClientMessage;
        message.xclient.window = window;
        XPutBackEvent(display, &message);
    }

    static gboolean onReady(gpointer data) {
        auto& client = *static_cast<Client*>(data);
        assert(client.events.current());
        ++client.dispatches;
        for (unsigned i = 0; i < X11EventSource::batchLimit && XPending(client.display); ++i) {
            XEvent event;
            XNextEvent(client.display, &event);
            if (event.type != ClientMessage) continue;
            assert(event.xclient.window == client.window);
            ++client.delivered;
            if (client.stopOnEvent) {
                client.events.stop();
                break;
            }
        }
        return G_SOURCE_CONTINUE;
    }
};

void waitFor(Client& client, unsigned target) {
    const auto deadline = g_get_monotonic_time() + 2000000;
    while (client.delivered < target) {
        assert(g_get_monotonic_time() < deadline);
        g_main_context_iteration(nullptr, TRUE);
    }
}

void exercise() {
    Client first, second;
    assert(!g_main_context_pending(nullptr));
    // Write only to the server connection. Another window's queue stays idle.
    XEvent message{};
    message.xclient.type = ClientMessage;
    message.xclient.window = second.window;
    message.xclient.message_type = XInternAtom(first.display, "ELECTROBUN_EVENTS", False);
    message.xclient.format = 32;
    assert(XSendEvent(first.display, second.window, False, NoEventMask, &message));
    // No XFlush here. The source flushes pending writes before polling.
    waitFor(second, 1);
    assert(!first.delivered);

    // No socket readiness: the events already live in Xlib. Give both
    // displays a turn before draining more than one batch on either.
    for (unsigned i = 0; i < X11EventSource::batchLimit + 10; ++i) first.queue();
    second.queue();
    assert(g_main_context_iteration(nullptr, FALSE));
    assert(first.delivered == X11EventSource::batchLimit && second.delivered == 2);
    waitFor(first, X11EventSource::batchLimit + 10);
    assert(!g_main_context_pending(nullptr));

    // Model a paint-thread Xlib round trip consuming all pending socket data
    // after the UI loop is asleep.
    const auto target = first.delivered + 1;
    std::thread worker([&] {
        g_usleep(30000);
        WakeBufferedX11Input wake{first.display};
        first.queue();
    });
    waitFor(first, target);
    worker.join();
    assert(!g_main_context_pending(nullptr));

    second.stopOnEvent = true;
    second.queue();
    second.queue();
    waitFor(second, 3);
    assert(XEventsQueued(second.display, QueuedAlready) == 1);
    assert(!g_main_context_pending(nullptr));

    const auto before = first.dispatches;
    // A quiet display must let GLib sleep for an unrelated timer.
    const auto start = g_get_monotonic_time();
    bool done = false;
    g_timeout_add(100, [](gpointer data) -> gboolean {
        *static_cast<bool*>(data) = true;
        return G_SOURCE_REMOVE;
    }, &done);
    while (!done) g_main_context_iteration(nullptr, TRUE);
    assert(first.dispatches == before && g_get_monotonic_time() - start >= 90000);
}
}

int main() {
    assert(XInitThreads());
    const auto watchdog = g_timeout_add(5000, [](gpointer) -> gboolean {
        g_error("Timed out waiting for X11 events");
    }, nullptr);
    exercise();
    for (int i = 0; i < 64; ++i) {
        Client client;
        client.queue();
        assert(g_main_context_pending(nullptr));
        client.events.stop();
        client.events.stop();
        assert(!g_main_context_pending(nullptr));
    }
    g_source_remove(watchdog);
    assert(!g_main_context_pending(nullptr));
    std::puts("PASS isolated CEF parent event sources");
}
