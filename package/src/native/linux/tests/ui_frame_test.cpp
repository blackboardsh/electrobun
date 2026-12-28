#include "../ui_frame.h"
#include <cassert>
#include <initializer_list>
#include <thread>

using electrobun::UIFrameTimer;

static UIFrameTimer* active;
static int frames;
static int calls;
static bool animate;

static gboolean tick(gpointer data) {
    assert(GPOINTER_TO_UINT(data) == 42);
    ++calls;
    assert(active->consume());
    ++frames;
    if (animate) {
        animate = false;
        assert(active->request(42, 2, 0, tick));
    }
    return G_SOURCE_REMOVE;
}

static gint64 deadline() {
    auto* source = g_main_context_find_source_by_user_data(nullptr, GUINT_TO_POINTER(42));
    return source ? g_source_get_ready_time(source) : -1;
}

static void drain(guint ms) {
    auto* loop = g_main_loop_new(nullptr, false);
    g_timeout_add(ms, [](gpointer loop) -> gboolean {
        g_main_loop_quit(static_cast<GMainLoop*>(loop));
        return G_SOURCE_REMOVE;
    }, loop);
    g_main_loop_run(loop);
    g_main_loop_unref(loop);
}

int main() {
    UIFrameTimer timer;
    active = &timer;
    // A near deadline still yields until the next refresh.
    gint64 start = g_get_monotonic_time();
    assert(timer.request(42, 12, 1, tick));
    assert(!frames);
    while (!frames) g_main_context_iteration(nullptr, true);
    assert(g_get_monotonic_time() - start >= 12000);

    // Input interrupts a blink. Neither another input nor a pending blink
    // can postpone the input frame. Reentrant animation requests still work.
    start = g_get_monotonic_time();
    assert(timer.request(42, 1, 500, tick));
    assert(deadline() >= start + 500000);
    assert(timer.request(42, 1, 0, tick));
    const auto input = deadline();
    assert(input >= start && input <= g_get_monotonic_time() + 1000);
    assert(timer.request(42, 1, 0, tick));
    assert(timer.request(42, 1, 500, tick));
    assert(deadline() == input);
    animate = true;
    while (frames < 3) g_main_context_iteration(nullptr, true);
    assert(calls == 3 && deadline() == -1);

    // A handler replacement on another thread cancels even a ready source.
    assert(timer.request(42, 1, 5, tick));
    g_usleep(10000);
    std::thread([&] { timer.cancel(); }).join();
    assert(deadline() == -1);
    {
        UIFrameTimer retired;
        assert(retired.request(42, 1, 3, tick));
    }
    assert(deadline() == -1);
    drain(20);
    assert(calls == 3);

    // If the view ID has been reused, a stale callback cannot consume the
    // replacement's deadline. It dispatches but must not deliver a frame.
    UIFrameTimer old;
    assert(old.request(42, 1, 1, [](gpointer) -> gboolean {
        ++calls;
        assert(!active->consume());
        return G_SOURCE_REMOVE;
    }));
    assert(timer.request(42, 1, 15, tick));
    drain(40);
    assert(calls == 5 && frames == 4);

    // Explicit hiding retires blinks, including a pending source that has
    // already become ready. Handler replacement must not reset visibility.
    assert(timer.request(42, 1, 5, tick));
    g_usleep(10000);
    timer.setHidden(true);
    assert(deadline() == -1);
    timer.cancel();
    assert(timer.request(42, 1, 1, tick));
    assert(!timer.request(42, 1, 501, tick));
    assert(deadline() == -1);

    // An immediate animation frame survives hide/show. Its next blink
    // remains suppressed until the host explicitly shows the view.
    assert(timer.request(42, 1, 0, tick));
    const auto pending = deadline();
    timer.setHidden(true);
    assert(timer.request(42, 1, 30, tick));
    assert(pending >= 0 && pending == deadline());
    drain(20);
    assert(calls == 6 && frames == 5);
    timer.setHidden(false);
    assert(timer.request(42, 1, 10, tick));
    assert(!timer.request(42, 1, 501, tick));
    drain(30);
    assert(calls == 7 && frames == 6);

    // A worker queues an immediate redraw. Rebinding before the idle runs
    // must not turn the replacement's delayed blink into an input frame.
    timer.bind(true);
    for (UIFrameTimer* target : {&timer, &old}) {
        guint64 queued = 0;
        std::thread([&] {
            queued = timer.token();
            assert(queued);
            g_idle_add([](gpointer data) -> gboolean {
                auto& token = *static_cast<guint64*>(data);
                assert(!active->request(42, 1, 0, tick, token));
                token = 0;
                return G_SOURCE_REMOVE;
            }, &queued);
        }).join();
        active = target;
        active->bind(true);
        assert(active->request(42, 1, 500, tick));
        const auto blink = deadline();
        while (queued) g_main_context_iteration(nullptr, true);
        assert(deadline() == blink && calls == 7);
        assert(active->request(42, 1, 0, tick, active->token()));
        assert(deadline() != blink);
        active->cancel();
    }
}
