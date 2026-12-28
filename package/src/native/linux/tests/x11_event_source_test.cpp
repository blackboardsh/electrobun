#include "../x11_event_source.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>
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
    bool replenish = false;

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
        XEvent event;
        while (client.events.next(event)) {
            if (event.type != ClientMessage) continue;
            assert(event.xclient.window == client.window);
            ++client.delivered;
            if (client.replenish) client.queue();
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

void exerciseIdleFairness() {
    Client first, second;
    for (auto* client : {&first, &second}) {
        client->replenish = true;
        client->queue();
    }
    // The wrapper dispatches synchronous worker requests with g_idle_add.
    // Equal-priority fairness alone still strands that work under a flood.
    bool reached = false;
    g_idle_add([](gpointer data) -> gboolean {
        *static_cast<bool*>(data) = true;
        return G_SOURCE_REMOVE;
    }, &reached);
    for (int turn = 0; turn < 4 && !reached; ++turn)
        assert(g_main_context_iteration(nullptr, FALSE));
    assert(reached);
    for (auto* client : {&first, &second}) {
        assert(client->delivered >= X11EventSource::batchLimit);
        assert(XEventsQueued(client->display, QueuedAlready) > 0);
        client->replenish = false;
    }
    for (int turn = 0; turn < 4; ++turn)
        if (!g_main_context_iteration(nullptr, FALSE)) break;
    assert(!g_main_context_pending(nullptr));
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
    exerciseIdleFairness();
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
