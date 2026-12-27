#pragma once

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
        owner->start(download, owner->id);
    }

public:
    static void watch(WebKitWebView* page, uint32_t id, Start start) {
        auto* context = webkit_web_view_get_context(page);
        if (!g_object_get_data(G_OBJECT(context), key)) {
            g_signal_connect(context, "download-started", G_CALLBACK(started), nullptr);
            g_object_set_data(G_OBJECT(context), key, GINT_TO_POINTER(1));
        }
        g_object_set_data_full(G_OBJECT(page), key, new Route{id, start},
            [](gpointer data) { delete static_cast<Route*>(data); });
    }

    // The page can outlive its owner until deferred GTK destruction. Keep
    // rejecting new downloads throughout that interval.
    static void block(WebKitWebView* page) {
        if (auto* owner = route(page)) owner->start = nullptr;
    }
};

} // namespace electrobun
