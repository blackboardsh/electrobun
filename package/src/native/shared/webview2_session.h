#ifndef ELECTROBUN_WEBVIEW2_SESSION_H
#define ELECTROBUN_WEBVIEW2_SESSION_H

#include <Windows.h>
#include <WebView2.h>
#include <wrl.h>
#include <roapi.h>
#include <winrt/Windows.Data.Json.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <memory>
#include <string>

namespace electrobun {

inline void traceWebView2Session(const char* stage, HRESULT result = S_OK) {
    if (GetEnvironmentVariableW(L"ELECTROBUN_DEBUG_SESSIONS", nullptr, 0)) {
        std::fprintf(stderr, "[WebView2 session] %s: HRESULT 0x%08lx\n", stage, static_cast<unsigned long>(result));
    }
}

struct WebView2SessionApartment {
    HRESULT result = RoInitialize(RO_INIT_SINGLETHREADED);
    ~WebView2SessionApartment() { if (SUCCEEDED(result)) RoUninitialize(); }
};

// Completion state outlives a timed-out FFI call. COM objects are assigned and
// released only on the UI thread; the worker reads the result after the event.
struct WebView2SessionCompletion : std::enable_shared_from_this<WebView2SessionCompletion> {
    HANDLE event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    std::atomic<bool> cancelled{false};
    HRESULT result = E_FAIL;
    std::string json = "[]";
    Microsoft::WRL::ComPtr<ICoreWebView2Controller> temporaryController;
    std::function<void(std::function<void()>)> deferCompletion;
    bool finishing = false;

    ~WebView2SessionCompletion() { if (event) CloseHandle(event); }

    void finish(HRESULT hr, std::string value = "[]") {
        if (finishing) return;
        finishing = true;
        traceWebView2Session("operation completed", hr);
        result = hr;
        json = std::move(value);
        auto closeAndSignal = [self = shared_from_this()] {
            if (self->temporaryController) {
                self->temporaryController->Close();
                self->temporaryController.Reset();
            }
            SetEvent(self->event);
        };
        // Closing the last controller inside a WebView2 completion callback can
        // destroy the browser's callback state while it is still on the stack.
        // Defer teardown one UI-loop turn, then release the waiting FFI caller.
        if (temporaryController && deferCompletion) deferCompletion(std::move(closeAndSignal));
        else closeAndSignal();
    }
};

using WebView2SessionResult = std::shared_ptr<WebView2SessionCompletion>;
namespace session_json = winrt::Windows::Data::Json;

inline session_json::JsonObject parseSessionObject(const std::string& text) {
    return session_json::JsonObject::Parse(winrt::to_hstring(text));
}

inline session_json::JsonObject webView2CookieJson(ICoreWebView2Cookie* cookie) {
    session_json::JsonObject result;
    const auto addString = [&](const wchar_t* key, auto getter) {
        LPWSTR value = nullptr;
        const HRESULT hr = (cookie->*getter)(&value);
        if (SUCCEEDED(hr)) {
            result.SetNamedValue(key, session_json::JsonValue::CreateStringValue(value ? value : L""));
        }
        CoTaskMemFree(value);
    };
    addString(L"name", &ICoreWebView2Cookie::get_Name);
    addString(L"value", &ICoreWebView2Cookie::get_Value);
    addString(L"domain", &ICoreWebView2Cookie::get_Domain);
    addString(L"path", &ICoreWebView2Cookie::get_Path);
    BOOL secure = FALSE, httpOnly = FALSE, isSession = TRUE;
    cookie->get_IsSecure(&secure);
    cookie->get_IsHttpOnly(&httpOnly);
    cookie->get_IsSession(&isSession);
    result.SetNamedValue(L"secure", session_json::JsonValue::CreateBooleanValue(secure != FALSE));
    result.SetNamedValue(L"httpOnly", session_json::JsonValue::CreateBooleanValue(httpOnly != FALSE));
    result.SetNamedValue(L"session", session_json::JsonValue::CreateBooleanValue(isSession != FALSE));
    COREWEBVIEW2_COOKIE_SAME_SITE_KIND sameSite = COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX;
    if (SUCCEEDED(cookie->get_SameSite(&sameSite))) {
        const wchar_t* value = sameSite == COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT ? L"strict" :
            sameSite == COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE ? L"no_restriction" : L"lax";
        result.SetNamedValue(L"sameSite", session_json::JsonValue::CreateStringValue(value));
    }
    double expires = 0;
    if (!isSession && SUCCEEDED(cookie->get_Expires(&expires))) {
        result.SetNamedValue(L"expirationDate", session_json::JsonValue::CreateNumberValue(expires));
    }
    return result;
}

inline bool webView2CookieMatches(const session_json::JsonObject& cookie,
                                 const session_json::JsonObject& filter) {
    for (const auto* name : {L"name", L"domain", L"path"}) {
        if (filter.HasKey(name) && filter.GetNamedString(name) != cookie.GetNamedString(name)) return false;
    }
    for (const auto* name : {L"secure", L"session"}) {
        if (filter.HasKey(name) && filter.GetNamedBoolean(name) != cookie.GetNamedBoolean(name)) return false;
    }
    return true;
}

inline COREWEBVIEW2_BROWSING_DATA_KINDS webView2StorageKinds(const std::string& text) {
    const auto types = session_json::JsonArray::Parse(winrt::to_hstring(text));
    unsigned kinds = 0;
    for (const auto& type : types) {
        const auto name = type.GetString();
        if (name == L"all") return static_cast<COREWEBVIEW2_BROWSING_DATA_KINDS>(
            COREWEBVIEW2_BROWSING_DATA_KINDS_ALL_SITE | COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE);
        if (name == L"cookies") kinds |= COREWEBVIEW2_BROWSING_DATA_KINDS_COOKIES;
        else if (name == L"localStorage") kinds |= COREWEBVIEW2_BROWSING_DATA_KINDS_LOCAL_STORAGE;
        else if (name == L"indexedDB") kinds |= COREWEBVIEW2_BROWSING_DATA_KINDS_INDEXED_DB;
        else if (name == L"webSQL") kinds |= COREWEBVIEW2_BROWSING_DATA_KINDS_WEB_SQL;
        else if (name == L"cache") kinds |= COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE;
        // WebView2 exposes no standalone sessionStorage clearing flag. Leave
        // this unsupported type alone rather than deleting unrelated DOM data.
    }
    return static_cast<COREWEBVIEW2_BROWSING_DATA_KINDS>(kinds);
}

inline Microsoft::WRL::ComPtr<ICoreWebView2CookieManager> webView2CookieManager(ICoreWebView2* view) {
    Microsoft::WRL::ComPtr<ICoreWebView2_2> view2;
    Microsoft::WRL::ComPtr<ICoreWebView2CookieManager> manager;
    if (view && SUCCEEDED(view->QueryInterface(IID_PPV_ARGS(&view2)))) view2->get_CookieManager(&manager);
    return manager;
}

// A query after a mutation is an ordering barrier: temporary controllers stay
// alive until the browser has processed the mutation, and remove() cannot leave
// an outstanding enumeration that deletes a later set() of the same cookie.
inline void finishWebView2CookieMutation(ICoreWebView2CookieManager* manager,
                                        const WebView2SessionResult& completion, HRESULT result) {
    if (FAILED(result)) { completion->finish(result); return; }
    const HRESULT hr = manager->GetCookies(nullptr,
        Microsoft::WRL::Callback<ICoreWebView2GetCookiesCompletedHandler>(
            [completion](HRESULT result, ICoreWebView2CookieList*) -> HRESULT {
                completion->finish(result);
                return S_OK;
            }).Get());
    if (FAILED(hr)) completion->finish(hr);
}

} // namespace electrobun
#endif
