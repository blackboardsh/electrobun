#pragma once

#include <cstdint>
#include <algorithm>
#include <array>
#include <memory>
#include <string>
#include <string_view>
#include <webkit2/webkit2.h>

namespace electrobun {

using DownloadObserver = uint32_t (*)(uint32_t, uint32_t, uint32_t, uint32_t, int64_t,
    int64_t, const char*, const char*, const char*, const char*);

// GTK thread only. No wrapper pointers cross into the asynchronous WebKit
// callbacks. A transfer can outlive its owning session during observer reentry.
class WebKitDownloadSession {
    enum Phase : uint32_t { requested, started, progress, completed, cancelled, failed };
    struct Transfer : std::enable_shared_from_this<Transfer> {
        WebKitDownloadSession& session;
        WebKitDownload* item;
        uint32_t id = 0; // Private until decide-destination.
        uint32_t view;
        DownloadObserver observer;
        std::string filename;
        std::string destination;
        guint timer = 0;
        bool done = false;

        Transfer(WebKitDownloadSession& parent, WebKitDownload* download)
            : session(parent), item(WEBKIT_DOWNLOAD(g_object_ref(download))),
              view(parent.view), observer(parent.observer) {}

        ~Transfer() { g_object_unref(item); }

        uint32_t notify(Phase phase, const char* error = nullptr) {
            if (!id) return 2; // No public request to notify.
            auto* response = webkit_download_get_response(item);
            const auto total = response ? webkit_uri_response_get_content_length(response) : -1;
            auto* request = webkit_download_get_request(item);
            return observer(view, id, phase, 0, webkit_download_get_received_data_length(item),
                total, request ? webkit_uri_request_get_uri(request) : nullptr,
                filename.c_str(), destination.c_str(), error);
        }

        void clearTimer() {
            if (timer) g_source_remove(timer);
            timer = 0;
        }

        void finish(Phase phase, const char* error = nullptr) {
            if (done) return;
            auto keepAlive = shared_from_this();
            done = true;
            clearTimer();
            g_signal_handlers_disconnect_by_data(item, this);
            for (auto& slot : session.active) {
                if (slot.get() == this) {
                    slot.reset();
                    break;
                }
            }
            if (phase == cancelled) webkit_download_cancel(item);
            notify(phase, error);
        }

        bool armTimer() {
            clearTimer();
            timer = g_timeout_add(session.timeoutMs, [](gpointer data) -> gboolean {
                auto* pending = static_cast<Transfer*>(data);
                pending->timer = 0;
                pending->finish(cancelled);
                return G_SOURCE_REMOVE;
            }, this);
            return timer != 0;
        }

        static gboolean decide(WebKitDownload*, const gchar* suggested, Transfer* raw) {
            auto self = raw->shared_from_this();
            // Concurrent downloads may reach this signal in either order.
            // Core accepts increasing request IDs. Give the host its full
            // decision interval independently of the initial response wait.
            if (self->id || !self->session.nextId || !self->armTimer()) {
                self->finish(cancelled);
                return TRUE;
            }
            self->filename = suggested ? suggested : "";
            self->id = self->session.nextId++;
            if (self->notify(requested)) self->finish(cancelled);
            return TRUE; // WebKitGTK >= 2.40 defers until set_destination or cancel.
        }

        static void created(WebKitDownload*, const gchar* uri, Transfer* raw) {
            auto self = raw->shared_from_this();
            g_autofree gchar* path = g_filename_from_uri(uri, nullptr, nullptr);
            if (!path) return self->finish(cancelled);
            self->destination = path;
            if (self->notify(started)) self->finish(cancelled);
        }

        static void received(WebKitDownload*, guint64, Transfer* raw) {
            auto self = raw->shared_from_this();
            if (self->notify(progress)) self->finish(cancelled);
        }

        static void failure(WebKitDownload*, GError* error, Transfer* self) {
            // WebKit emits finished even after failure. Disconnect both here.
            self->finish(g_error_matches(error, WEBKIT_DOWNLOAD_ERROR,
                WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER) ? cancelled : failed, error->message);
        }

        static void finished(WebKitDownload*, Transfer* self) {
            self->finish(completed);
        }

        uint32_t control(uint32_t action, const char* path) {
            if (action == 1) {
                if (!timer) return 2;
                if (!path || !g_path_is_absolute(path) || !g_utf8_validate(path, -1, nullptr)) return 5;
                // A nonexistent parent can make directory-only paths pass
                // both file tests. Keep the host's decision open for retry.
                const std::string_view candidate(path);
                const auto leaf = candidate.substr(candidate.rfind('/') + 1);
                if (leaf.empty() || leaf == "." || leaf == "..") return 5;
                if (g_file_test(path, G_FILE_TEST_EXISTS) || g_file_test(path, G_FILE_TEST_IS_SYMLINK))
                    return 2;
                g_autofree gchar* uri = g_filename_to_uri(path, nullptr, nullptr);
                if (!uri) return 5;
                clearTimer();
                webkit_download_set_allow_overwrite(item, FALSE);
                webkit_download_set_destination(item, uri);
                return 0;
            }
            if (path) return 5;
            if (action == 3 || action == 4) return 1;
            if (action != 2) return 5;
            finish(cancelled);
            return 0;
        }
    };

    uint32_t view;
    DownloadObserver observer;
    guint timeoutMs;
    uint32_t nextId = 1;
    // Match the Core per-view limit even before WebKit has a filename.
    std::array<std::shared_ptr<Transfer>, 16> active{};

public:
    WebKitDownloadSession(uint32_t id, DownloadObserver callback, guint timeout = 30000)
        : view(id), observer(callback), timeoutMs(timeout) {}

    ~WebKitDownloadSession() {
        for (auto& slot : active) if (slot) slot->finish(cancelled);
    }

    void start(WebKitDownload* item) {
        auto slot = std::find(active.begin(), active.end(), nullptr);
        if (!nextId || slot == active.end()) return webkit_download_cancel(item);
        auto transfer = std::make_shared<Transfer>(*this, item);
        if (!transfer->armTimer()) return webkit_download_cancel(item);
        *slot = transfer;
        g_signal_connect(item, "decide-destination", G_CALLBACK(Transfer::decide), transfer.get());
        g_signal_connect(item, "created-destination", G_CALLBACK(Transfer::created), transfer.get());
        g_signal_connect(item, "received-data", G_CALLBACK(Transfer::received), transfer.get());
        g_signal_connect(item, "failed", G_CALLBACK(Transfer::failure), transfer.get());
        g_signal_connect(item, "finished", G_CALLBACK(Transfer::finished), transfer.get());
    }

    uint32_t control(uint32_t id, uint32_t action, const char* path) {
        for (const auto& slot : active) {
            if (!id || !slot || slot->id != id) continue;
            auto keepAlive = slot;
            return keepAlive->control(action, path);
        }
        return 6;
    }
};

} // namespace electrobun
