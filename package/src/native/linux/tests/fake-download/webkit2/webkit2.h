#pragma once

// Only the signals, reference ownership and timers are real GLib. No browser,
// network, download destination, or desktop session is used by this harness.
#include <glib-object.h>

struct WebKitDownload {
    GObject parent;
    unsigned cancellations;
    unsigned overwriteCalls;
    unsigned destinationCalls;
};
using WebKitDownloadClass = GObjectClass;
G_DEFINE_TYPE(WebKitDownload, fake_download, G_TYPE_OBJECT)
static void fake_download_init(WebKitDownload*) {}
static void fake_download_class_init(WebKitDownloadClass* klass) {
    const auto type = G_TYPE_FROM_CLASS(klass);
    g_signal_new("decide-destination", type, G_SIGNAL_RUN_LAST, 0, nullptr, nullptr, nullptr,
                 G_TYPE_BOOLEAN, 1, G_TYPE_STRING);
    g_signal_new("created-destination", type, G_SIGNAL_RUN_LAST, 0, nullptr, nullptr, nullptr,
                 G_TYPE_NONE, 1, G_TYPE_STRING);
    g_signal_new("received-data", type, G_SIGNAL_RUN_LAST, 0, nullptr, nullptr, nullptr,
                 G_TYPE_NONE, 1, G_TYPE_UINT64);
    g_signal_new("failed", type, G_SIGNAL_RUN_LAST, 0, nullptr, nullptr, nullptr,
                 G_TYPE_NONE, 1, G_TYPE_ERROR);
    g_signal_new("finished", type, G_SIGNAL_RUN_LAST, 0, nullptr, nullptr, nullptr, G_TYPE_NONE, 0);
}

#define WEBKIT_DOWNLOAD(value) static_cast<WebKitDownload*>(value)
#define WEBKIT_DOWNLOAD_ERROR g_quark_from_static_string("mock-error")
constexpr int WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER = 1;

inline void webkit_download_cancel(WebKitDownload* item) { ++item->cancellations; }
inline void* webkit_download_get_response(WebKitDownload*) { return nullptr; }
inline void* webkit_download_get_request(WebKitDownload*) { return nullptr; }
inline const char* webkit_uri_request_get_uri(void*) { return ""; }
inline guint64 webkit_download_get_received_data_length(WebKitDownload*) { return 0; }
inline guint64 webkit_uri_response_get_content_length(void*) { return 0; }
inline void webkit_download_set_allow_overwrite(WebKitDownload* item, gboolean allow) {
    g_assert_false(allow);
    ++item->overwriteCalls;
}
inline void webkit_download_set_destination(WebKitDownload* item, const gchar* uri) {
    g_assert_cmpuint(item->overwriteCalls, ==, 1);
    ++item->destinationCalls;
    g_object_set_data_full(G_OBJECT(item), "uri", g_strdup(uri), g_free);
}
