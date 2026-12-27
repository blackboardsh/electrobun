#include "webview_lifecycle.h"

#include <cassert>
#include <vector>

namespace {
using namespace electrobun::lifecycle;
struct Event {
    uint32_t id, phase;
    std::string url;
    int32_t code;
    std::string reason;
};
std::vector<Event> events;

void record(uint32_t id, uint32_t phase, const char* url, int32_t code, const char* reason) {
    events.push_back({id, phase, url ? url : "", code, reason ? reason : ""});
}

void expect(std::vector<uint32_t> phases) {
    assert(events.size() == phases.size());
    for (size_t i = 0; i < phases.size(); ++i) assert(events[i].phase == phases[i]);
    events.clear();
}
}

int main() {
    CefNavigation first, second;
    first.before(1, "unchecked", true, false);
    assert(!hasHandler() && events.empty());
    setHandler(record);
    assert(hasHandler());

    first.before(1, "blocked", false, false);
    first.fail(1, "blocked", -3, true);
    assert(events.back().reason == "policy");
    expect({blocked});

    first.before(1, "old", true, false);
    first.before(1, "new", true, false);
    first.fail(1, "old", -3, true);
    first.commit(1, "old");
    first.finish(1, "old", 200);
    first.before(1, "redirect", true, true);
    first.commit(1, "redirect");
    first.finish(1, "old", 200);
    first.finish(1, "redirect", 404);
    first.finish(1, "redirect", 404);
    assert(events.back().code == 404 && events.back().url == "redirect");
    expect({started, started, redirected, committed, finished});

    first.before(1, "retry", true, false);
    first.commit(1, "retry");
    first.fail(1, "retry", -105, false);
    first.finish(1, "retry", 0);
    first.fail(1, "retry", -105, false);
    assert(events.back().reason == "network" && events.back().code == -105);
    expect({started, committed, failed});

    first.before(1, "retry", true, false);
    second.commit(2, "internal");
    first.fail(1, "retry", -3, true);
    second.finish(2, "internal", 200);
    assert(events.back().id == 2);
    expect({started, started, committed, cancelled, finished});

    first.before(1, "server", true, false);
    first.commit(1, "server-redirect");
    first.rendererGone(1, 7);
    first.finish(1, "server-redirect", 200);
    assert(events.back().reason == "crashed" && events.back().code == 7);
    expect({started, redirected, committed, rendererGone});

    setHandler(nullptr);
    emit(1, blocked, "unsubscribed");
    assert(events.empty());
}
