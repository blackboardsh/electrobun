#pragma once

#include <webkit2/webkit2.h>

namespace electrobun {
// Configure a new context before any view can start a web process. Never
// reapply this setting to cached contexts: WebKit forbids changing it later.
inline WebKitWebContext* createPartitionWebKitContext(WebKitWebsiteDataManager* manager) {
    auto* context = webkit_web_context_new_with_website_data_manager(manager);
    webkit_web_context_set_sandbox_enabled(
        context,
        webkit_web_context_get_sandbox_enabled(webkit_web_context_get_default()));
    return context;
}
}
