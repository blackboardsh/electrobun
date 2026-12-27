#include "../webkit_lifecycle.h"

#include <cassert>
#include <cstring>
#include <vector>

namespace {
using namespace electrobun;
struct Event {
    uint32_t phase;
    std::string url;
    int32_t code;
    std::string reason;
};
std::vector<Event> events;
unsigned legacyFinishes = 0;
SoupServerMessage* pending = nullptr;

void record(uint32_t id, uint32_t phase, const char* url, int32_t code, const char* reason) {
    assert(id == 42);
    events.push_back({phase, url ? url : "", code, reason ? reason : ""});
}

template<class Predicate>
void waitFor(Predicate ready) {
    const auto deadline = g_get_monotonic_time() + 10000000;
    while (!ready()) {
        if (g_get_monotonic_time() >= deadline)
            g_error("WebKit timeout after %zu events and %u legacy completions", events.size(), legacyFinishes);
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(1000);
    }
}

void expect(std::vector<uint32_t> phases) {
    assert(events.size() == phases.size());
    for (size_t i = 0; i < phases.size(); ++i) assert(events[i].phase == phases[i]);
    events.clear();
}

void serve(SoupServer* server, SoupServerMessage* message, const char* path, GHashTable*, gpointer) {
    if (strcmp(path, "/cancel") == 0) {
        pending = SOUP_SERVER_MESSAGE(g_object_ref(message));
#if SOUP_CHECK_VERSION(3, 2, 0)
        (void)server;
        soup_server_message_pause(message);
#else
        soup_server_pause_message(server, message);
#endif
        return;
    }
    if (strcmp(path, "/redirect") == 0) {
        soup_server_message_set_redirect(message, 302, "/end");
        return;
    }
    const char* html = strcmp(path, "/frames") == 0
        ? "<iframe src='/blocked-child'></iframe><iframe src='/child'></iframe>"
        : "<p>Ready</p>";
    soup_server_message_set_status(message, 200, nullptr);
    soup_server_message_set_response(message, "text/html", SOUP_MEMORY_STATIC, html, strlen(html));
}

gboolean decide(WebKitWebView* page, WebKitPolicyDecision* decision,
                WebKitPolicyDecisionType type, gpointer data) {
    if (type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) return FALSE;
    auto* action = webkit_navigation_policy_decision_get_navigation_action(
        WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char* url = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    const bool allow = !strstr(url, "/blocked");
    static_cast<WebKitLifecycle*>(data)->policy(page, url, allow);
    if (allow) return FALSE;
    webkit_policy_decision_ignore(decision);
    return TRUE;
}
}

int main(int argc, char** argv) {
    using namespace electrobun::lifecycle;
    gtk_init(&argc, &argv);
    auto* server = soup_server_new(nullptr, nullptr);
    soup_server_add_handler(server, nullptr, serve, nullptr, nullptr);
    assert(soup_server_listen_local(server, 0, SOUP_SERVER_LISTEN_IPV4_ONLY, nullptr));
    GSList* uris = soup_server_get_uris(server);
    const std::string origin = "http://127.0.0.1:" + std::to_string(g_uri_get_port(static_cast<GUri*>(uris->data)));
    g_slist_free_full(uris, [](gpointer uri) { g_uri_unref(static_cast<GUri*>(uri)); });

    auto* page = WEBKIT_WEB_VIEW(webkit_web_view_new());
    g_object_ref_sink(page);
    WebKitLifecycle tracker(42);
    setHandler(record);
    tracker.watch(page);
    g_signal_connect(page, "decide-policy", G_CALLBACK(decide), &tracker);
    g_signal_connect(page, "load-changed", G_CALLBACK(+[](WebKitWebView*, WebKitLoadEvent event, gpointer) {
        if (event == WEBKIT_LOAD_FINISHED) ++legacyFinishes;
    }), nullptr);

    auto load = [&](const char* path) { webkit_web_view_load_uri(page, (origin + path).c_str()); };
    auto completed = [] { return !events.empty() && events.back().phase == finished; };
    load("/frames");
    waitFor(completed);
    assert(events.back().code == 200 && events.back().url == origin + "/frames");
    expect({started, committed, finished});
    load("/redirect");
    waitFor(completed);
    assert(events[1].url == origin + "/end");
    expect({started, redirected, committed, finished});

    load("/blocked-main");
    waitFor([] { return !events.empty(); });
    assert(events.back().reason == "policy");
    expect({blocked});

    // The default WebKit error page generates a second load after failure.
    // Both legacy FINISHED signals must survive, neither is a successful load.
    const auto before = legacyFinishes;
    gchar* missing = g_build_filename(g_get_home_dir(), "absent.txt", nullptr);
    gchar* uri = g_filename_to_uri(missing, nullptr, nullptr);
    webkit_web_view_load_uri(page, uri);
    waitFor([&] { return legacyFinishes >= before + 2; });
    assert(events.back().code != 0 && events.back().url == uri);
    expect({started, failed});
    g_free(uri);
    g_free(missing);

    load("/cancel");
    waitFor([] { return pending != nullptr; });
    webkit_web_view_stop_loading(page);
    waitFor([] { return events.back().phase == cancelled; });
    expect({started, cancelled});
#if SOUP_CHECK_VERSION(3, 2, 0)
    soup_server_message_unpause(pending);
#else
    soup_server_unpause_message(server, pending);
#endif
    g_clear_object(&pending);
    load("/after");
    waitFor(completed);
    expect({started, committed, finished});

    webkit_web_view_terminate_web_process(page);
    waitFor([] { return !events.empty(); });
    assert(events.back().reason == "terminated");
    expect({rendererGone});
    tracker.retire(page);
    g_signal_emit_by_name(page, "load-changed", WEBKIT_LOAD_STARTED);
    assert(events.empty());
    setHandler(nullptr);
    g_object_unref(page);
    g_object_unref(server);
    g_print("PASS WebKitGTK main-document lifecycle\n");
}
