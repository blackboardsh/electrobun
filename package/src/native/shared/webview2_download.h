#pragma once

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
            if (!view || view->isRemoved() || view->guarded()) {
                // Handled alone hides the UI but still writes the file. Deny
                // before consulting suggested paths or touching Downloads.
                HRESULT cancelled = args->put_Cancel(TRUE);
                if (FAILED(cancelled)) {
                    ComPtr<ICoreWebView2DownloadOperation> op;
                    if (SUCCEEDED(args->get_DownloadOperation(&op)) && op)
                        cancelled = op->Cancel();
                }
                const HRESULT hidden = args->put_Handled(TRUE);
                return FAILED(cancelled) ? cancelled : hidden;
            }
            return legacy ? legacy(args) : S_OK;
        });
    return hook ? downloads->add_DownloadStarting(hook.Get(), token) : E_OUTOFMEMORY;
}

} // namespace electrobun
