#pragma once

#include "../shared/webview_lifecycle.h"
#include <webkit2/webkit2.h>

namespace electrobun {

// load-changed and load-failed describe the main document. Unlike those
// signals, decide-policy is also delivered for unnamed child frames.
class WebKitLifecycle {
public:
    explicit WebKitLifecycle(uint32_t id) : id_(id) {}

    void watch(WebKitWebView* page) {
        g_signal_connect(page, "load-changed", G_CALLBACK(changed), this);
        g_signal_connect(page, "load-failed", G_CALLBACK(failed), this);
        g_signal_connect(page, "web-process-terminated", G_CALLBACK(terminated), this);
    }

    void retire(WebKitWebView* page) { g_signal_handlers_disconnect_by_data(page, this); }

    void policy(WebKitWebView* page, const char* url, bool allowed) {
        if (allowed) {
            // A real navigation, including retrying the failed URL, has its
            // own policy decision. WebKit's internal error document does not.
            skipErrorPage_ = false;
            return;
        }
        // WebKitGTK 4.1 has no is-main-frame flag for a navigation action. Only
        // report a denial when WebKit identifies this as its provisional URI.
        if (url && webkit_web_view_is_loading(page) &&
            g_strcmp0(url, webkit_web_view_get_uri(page)) == 0) {
            lifecycle::emit(id_, lifecycle::blocked, url, 0, "policy");
        }
    }

private:
    uint32_t id_;
    bool active_ = false;
    bool skipErrorPage_ = false;

    static void changed(WebKitWebView* page, WebKitLoadEvent event, gpointer data) {
        auto& self = *static_cast<WebKitLifecycle*>(data);
        const auto sink = lifecycle::handler.load();
        if (!sink) return;
        const char* url = webkit_web_view_get_uri(page);
        if (event == WEBKIT_LOAD_STARTED) {
            self.active_ = !self.skipErrorPage_;
            self.skipErrorPage_ = false;
            if (self.active_) sink(self.id_, lifecycle::started, url, 0, nullptr);
            return;
        }
        // WebKit emits FINISHED even after load-failed.
        if (!self.active_) return;
        if (event == WEBKIT_LOAD_REDIRECTED) {
            sink(self.id_, lifecycle::redirected, url, 0, nullptr);
        } else if (event == WEBKIT_LOAD_COMMITTED) {
            sink(self.id_, lifecycle::committed, url, 0, nullptr);
        } else if (event == WEBKIT_LOAD_FINISHED) {
            self.active_ = false;
            auto* main = webkit_web_view_get_main_resource(page);
            auto* response = main ? webkit_web_resource_get_response(main) : nullptr;
            const int32_t code = response ? webkit_uri_response_get_status_code(response) : 0;
            sink(self.id_, lifecycle::finished, url, code, nullptr);
        }
    }

    static gboolean failed(WebKitWebView*, WebKitLoadEvent, const gchar* url,
                           GError* error, gpointer data) {
        auto& self = *static_cast<WebKitLifecycle*>(data);
        if (!self.active_) return FALSE;
        self.active_ = false;
        const bool cancelled =
            g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) ||
            g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED) ||
            g_error_matches(error, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE);
        self.skipErrorPage_ = !cancelled;
        lifecycle::emit(self.id_, cancelled ? lifecycle::cancelled : lifecycle::failed,
                        url, error ? error->code : 0, cancelled ? "cancelled" : "network");
        return FALSE; // Preserve the legacy signal and WebKit's default error page.
    }

    static void terminated(WebKitWebView*, WebKitWebProcessTerminationReason reason, gpointer data) {
        auto& self = *static_cast<WebKitLifecycle*>(data);
        self.active_ = false;
        const char* category = reason == WEBKIT_WEB_PROCESS_CRASHED ? "crashed" :
            reason == WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT ? "memory-limit" : "terminated";
        lifecycle::emit(self.id_, lifecycle::rendererGone, nullptr, reason, category);
    }
};

} // namespace electrobun
