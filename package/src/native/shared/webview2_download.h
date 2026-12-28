#pragma once

#include "webview2_download_session.h"
#include <Windows.h>
#include <WebView2.h>
#include <wrl.h>
#include <memory>

namespace electrobun {

// Install before replaying pending navigation, including for views with no
// preload. A sandbox can receive its guard after controller creation, so
// resolve the live owner at DownloadStarting, not when attaching the hook.
template<class View>
HRESULT installWebView2DownloadHook(
    ICoreWebView2* webview,
    std::weak_ptr<View> owner,
    HRESULT (*legacy)(ICoreWebView2DownloadStartingEventArgs*),
    EventRegistrationToken* token
) {
    using namespace Microsoft::WRL;
    ComPtr<ICoreWebView2_4> downloads;
    const HRESULT hr = webview->QueryInterface(IID_PPV_ARGS(&downloads));
    if (FAILED(hr)) return hr;
    auto hook = Callback<ICoreWebView2DownloadStartingEventHandler>(
        [owner, legacy](ICoreWebView2*, ICoreWebView2DownloadStartingEventArgs* args) -> HRESULT {
            const auto view = owner.lock();
            if (!view || view->isRemoved() || view->guarded()) return cancelWebView2Download(args);
            if (auto session = view->downloads) return session->request(args);
            return legacy ? legacy(args) : S_OK;
        });
    return hook ? downloads->add_DownloadStarting(hook.Get(), token) : E_OUTOFMEMORY;
}

} // namespace electrobun
