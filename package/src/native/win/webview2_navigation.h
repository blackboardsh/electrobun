#pragma once

#include <WebView2.h>
#include <wrl.h>
#include <map>
#include <string>
#include <string_view>
#include "../shared/webview_lifecycle.h"
#include "webview2_output.h"

namespace electrobun {

inline std::string webView2RequestKey(std::string_view url) {
    const auto start = url.starts_with("https://") ? 8u : url.starts_with("http://") ? 7u : 0u;
    if (!start) return {};
    url = url.substr(0, url.find('#'));
    const auto authority = url.substr(start, url.find_first_of("/?", start) - start);
    const auto user = authority.rfind('@');
    if (user == authority.npos) return std::string(url);
    return std::string(url.substr(0, start)) + std::string(url.substr(start + user + 1));
}

// Owned by the controller's callbacks, used exclusively on its STA thread.
// NavigationStarting can overlap a previous navigation's completion. The
// target URL on failure is the request URL, not get_Source() (the old page).
struct WebView2Navigation {
    explicit WebView2Navigation(uint32_t id) : viewId(id) {}

    const uint32_t viewId;
    UINT64 latestId = 0;
    std::string target;
    bool pending = false;
    bool gone = false;
    wvoutput::Document output;

    // WebResourceRequested has neither a navigation ID nor a reliable
    // Sec-Fetch-Dest header. Correlate pending main and subframe loads by
    // URL, retiring each on completion, including superseded navigations.
    struct Document {
        std::string key, url;
        bool frame, allowed;
    };
    std::map<UINT64, Document> documents;

    void track(ICoreWebView2NavigationStartingEventArgs* args, const std::string& url, bool frame, bool allowed) {
        UINT64 id;
        if (FAILED(args->get_NavigationId(&id))) return;
        auto key = webView2RequestKey(url);
        if (key.empty()) documents.erase(id);
        else documents[id] = {std::move(key), url, frame, allowed};
    }

    void begin(ICoreWebView2NavigationStartingEventArgs* args, const std::string& url, bool allowed) {
        // Legacy did-navigate keeps using the latest ID even after the
        // lifecycle stream has ended for this view.
        output.ticket = 0; // Even a blocked attempt ends an outstanding Save As approval.
        if (allowed) output.invalidate();
        if (FAILED(args->get_NavigationId(&latestId)) || gone) {
            output.invalidate();
            return;
        }
        pending = allowed && lifecycle::hasHandler();
        if (!pending) {
            target.clear();
            if (!allowed) lifecycle::emit(viewId, lifecycle::blocked, url.c_str(), 0, "policy");
            return;
        }
        BOOL redirect = FALSE;
        args->get_IsRedirected(&redirect);
        target = url;
        lifecycle::emit(viewId, redirect ? lifecycle::redirected : lifecycle::started, target.c_str());
    }

    void commit(ICoreWebView2ContentLoadingEventArgs* args) {
        UINT64 id = 0;
        BOOL errorPage = FALSE;
        output.invalidate();
        if (!gone && SUCCEEDED(args->get_NavigationId(&id)) && id == latestId &&
            SUCCEEDED(args->get_IsErrorPage(&errorPage)) && !errorPage) {
            output.commit(id);
            if (pending) lifecycle::emit(viewId, lifecycle::committed, target.c_str());
        }
    }

    void complete(ICoreWebView2NavigationCompletedEventArgs* args, bool success) {
        if (!success && output.committed == latestId) output.invalidate();
        if (!pending) return;
        pending = false;
        std::string url;
        url.swap(target);
        if (!success) {
            COREWEBVIEW2_WEB_ERROR_STATUS error = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
            args->get_WebErrorStatus(&error);
            const bool aborted = error == COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED;
            lifecycle::emit(viewId, aborted ? lifecycle::cancelled : lifecycle::failed,
                url.c_str(), static_cast<int32_t>(error), aborted ? "cancelled" : "network");
            return;
        }
        int httpStatus = 0;
        Microsoft::WRL::ComPtr<ICoreWebView2NavigationCompletedEventArgs2> details;
        if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&details)))) {
            details->get_HttpStatusCode(&httpStatus);
        }
        lifecycle::emit(viewId, lifecycle::finished, url.c_str(), httpStatus);
    }

    void processFailed(ICoreWebView2ProcessFailedEventArgs* args) {
        COREWEBVIEW2_PROCESS_FAILED_KIND kind;
        if (gone || FAILED(args->get_ProcessFailedKind(&kind))) {
            output.invalidate();
            return;
        }
        // Utility, GPU, subframe and unresponsive notifications aren't a loss
        // of the main renderer. A browser-process exit also invalidates it.
        if (kind != COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED &&
            kind != COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED) return;
        gone = true;
        output.invalidate();
        pending = false;
        target.clear();
        lifecycle::emit(viewId, lifecycle::rendererGone, nullptr, static_cast<int32_t>(kind),
            kind == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED ? "renderer-exited" : "browser-exited");
    }
};

} // namespace electrobun
