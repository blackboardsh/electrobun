#pragma once

#include "webkit_download_session.h"
#include <cstdint>
#include <webkit2/webkit2.h>

namespace electrobun {

// WebKit signals downloads on the whole partition. Keep one stateless listener
// per context and route through the initiating page, never a wrapper pointer.
class WebKitDownloads {
    using Start = void (*)(WebKitDownload*, uint32_t);
    struct Route {
        uint32_t id;
        Start start;
        std::unique_ptr<WebKitDownloadSession> session;
    };
    static constexpr const char* key = "electrobun-download-route";

    static Route* route(WebKitWebView* page) {
        return static_cast<Route*>(g_object_get_data(G_OBJECT(page), key));
    }

    static void started(WebKitWebContext*, WebKitDownload* download, gpointer) {
        auto* page = webkit_download_get_web_view(download);
        auto* owner = page ? route(page) : nullptr;
        if (!owner) return; // Context-only downloads and unrelated clients.
        if (!owner->start || gtk_widget_in_destruction(GTK_WIDGET(page))) {
            webkit_download_cancel(download);
            return;
        }
        if (owner->session) owner->session->start(download);
        else owner->start(download, owner->id);
    }

public:
    static void watch(WebKitWebView* page, uint32_t id, Start start) {
        auto* context = webkit_web_view_get_context(page);
        if (!g_object_get_data(G_OBJECT(context), key)) {
            g_signal_connect(context, "download-started", G_CALLBACK(started), nullptr);
            g_object_set_data(G_OBJECT(context), key, GINT_TO_POINTER(1));
        }
        g_object_set_data_full(G_OBJECT(page), key, new Route{id, start, nullptr},
            [](gpointer data) { delete static_cast<Route*>(data); });
        g_signal_connect(page, "destroy", G_CALLBACK(+[](WebKitWebView* widget, gpointer) {
            block(widget);
        }), nullptr);
    }

    static uint32_t install(WebKitWebView* page, DownloadObserver observer, guint timeoutMs = 30000) {
        if (!observer) return 5;
        auto* owner = route(page);
        if (!owner) return 6;
        if (!owner->start || owner->session) return 2;
        if (webkit_get_major_version() < 2 ||
            (webkit_get_major_version() == 2 && webkit_get_minor_version() < 40)) return 1;
        owner->session = std::make_unique<WebKitDownloadSession>(owner->id, observer, timeoutMs);
        return 0;
    }

    static uint32_t control(WebKitWebView* page, uint32_t id, uint32_t action, const char* path) {
        auto* owner = route(page);
        if (!owner || !owner->session) return 6;
        return owner->session->control(id, action, path);
    }

    // The page can outlive its owner until deferred GTK destruction. Keep
    // rejecting new downloads throughout that interval.
    static void block(WebKitWebView* page) {
        if (auto* owner = route(page)) {
            owner->start = nullptr;
            owner->session.reset();
        }
    }
};

} // namespace electrobun
