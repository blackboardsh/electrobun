#pragma once

#include <glib.h>
#include <utility>

namespace electrobun {

// Windowless CloseBrowser can run OnBeforeClose synchronously. Always post a
// fresh source to CEF's GLib loop, even on the UI thread. A generic dispatch
// helper can run inline while Chromium is still creating the browser.
template<class BrowserRef>
void deferCreatedBrowserClose(BrowserRef browser) {
    g_idle_add_full(G_PRIORITY_DEFAULT, [](gpointer data) -> gboolean {
        const auto& pending = *static_cast<BrowserRef*>(data);
        // An intervening parent close or global shutdown can win the race.
        if (pending->IsValid()) pending->GetHost()->CloseBrowser(true);
        return G_SOURCE_REMOVE;
    }, new BrowserRef(std::move(browser)), [](gpointer data) {
        delete static_cast<BrowserRef*>(data);
    });
}

} // namespace electrobun
