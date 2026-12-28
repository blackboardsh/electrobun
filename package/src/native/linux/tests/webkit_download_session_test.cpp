#include "../webkit_download_session.h"
#include <cassert>
#include <vector>
#include <unistd.h>

namespace {
std::vector<std::string> events;
uint32_t observe(uint32_t, uint32_t id, uint32_t phase, uint32_t, int64_t, int64_t,
                 const char*, const char* name, const char*, const char*) {
    events.push_back(std::to_string(id) + ":" + std::to_string(phase) + ":" + name);
    return 0;
}

void decide(WebKitDownload* item, const char* name) {
    gboolean handled = FALSE;
    g_signal_emit_by_name(item, "decide-destination", name, &handled);
    assert(handled);
}
} // namespace

int main() {
    WebKitDownload* items[17];
    for (auto& item : items) item = WEBKIT_DOWNLOAD(g_object_new(fake_download_get_type(), nullptr));
    {
        electrobun::WebKitDownloadSession session(1, observe, 1);
        for (auto* item : items) session.start(item);
        assert(items[16]->cancellations == 1);
        assert(events.empty() && session.control(0, 2, nullptr) == 6);
        assert(session.control(1, 2, nullptr) == 6);
        decide(items[1], "second");
        decide(items[0], "first");
        assert(session.control(1, 2, nullptr) == 0);
        assert(items[1]->cancellations == 1 && items[0]->cancellations == 0);
        // Expire the other decision and all fourteen silent pre-decision waits.
        g_usleep(5000);
        while (g_main_context_iteration(nullptr, FALSE)) {}
        for (auto* item : items) assert(item->cancellations == 1);
        assert((events == std::vector<std::string>{
            "1:0:second", "2:0:first", "1:4:second", "2:4:first"}));
        session.start(items[2]);
        session.start(items[3]);
        decide(items[2], "again");
        assert(events.back() == "3:0:again");
    }
    // Destruction cancels both kinds, notifying only the published request.
    assert(items[2]->cancellations == 2 && items[3]->cancellations == 2);
    assert(events.size() == 6 && events.back() == "3:4:again");

    // A missing final filename must not consume the decision, even when
    // the preceding directory does not exist and both file tests fail.
    events.clear();
    g_autofree gchar* scratch = g_dir_make_tmp("electrobun-download-XXXXXX", nullptr);
    assert(scratch);
    const std::string path = std::string(scratch) + "/approved #雪.txt";
    const std::string link = std::string(scratch) + "/dangling";
    assert(symlink(path.c_str(), link.c_str()) == 0);
    auto* active = items[4];
    {
        electrobun::WebKitDownloadSession session(1, observe);
        session.start(active);
        decide(active, "retry");
        for (const char* suffix : {"/", "/.", "/.."}) {
            assert(session.control(1, 1, (path + suffix).c_str()) == 5);
        }
        assert(session.control(1, 1, link.c_str()) == 2);
        assert(active->overwriteCalls == 0 && active->destinationCalls == 0);
        assert(session.control(1, 1, path.c_str()) == 0);
        assert(session.control(1, 1, path.c_str()) == 2);
        assert(active->overwriteCalls == 1 && active->destinationCalls == 1);
        auto* uri = static_cast<const char*>(g_object_get_data(G_OBJECT(active), "uri"));
        g_autofree gchar* actual = g_filename_from_uri(uri, nullptr, nullptr);
        assert(actual && path == actual);
        g_signal_emit_by_name(active, "created-destination", uri);
    }
    // Closing an accepted transfer cancels once and detaches late callbacks.
    g_signal_emit_by_name(active, "finished");
    assert(active->cancellations == 2); // Includes the pre-decision timeout above.
    assert((events == std::vector<std::string>{"1:0:retry", "1:1:retry", "1:4:retry"}));
    assert(unlink(link.c_str()) == 0);
    assert(rmdir(scratch) == 0);
    for (auto* item : items) {
        assert(G_OBJECT(item)->ref_count == 1);
        g_object_unref(item);
    }
}
