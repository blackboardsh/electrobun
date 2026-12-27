#pragma once

#include <WebView2.h>
#include <wrl.h>
#include <winrt/base.h>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <vector>
#include "session_network.h"

namespace electrobun {

struct WebView2Network {
    template<class T> using Ptr = Microsoft::WRL::ComPtr<T>;
    struct Rule {
        std::wstring origin, method, name, value;
        uint32_t action;
    };
    std::vector<Rule> rules;
    std::wstring arguments;
    uint32_t token;
    ElectrobunNetworkHit hit;

    // WebView2 supplies an absolute, canonical URI (including IDNA and default
    // port normalization). Inspect only the authority, never forward a URL.
    static bool matches(std::wstring_view url, std::wstring_view origin) {
        const size_t scheme = url.starts_with(L"https://") ? 8 : url.starts_with(L"http://") ? 7 : 0;
        if (!scheme || !origin.starts_with(url.substr(0, scheme))) return false;
        auto authority = url.substr(scheme);
        authority = authority.substr(0, authority.find_first_of(L"/?#"));
        const auto user = authority.rfind(L'@');
        if (user != authority.npos) authority.remove_prefix(user + 1);
        return authority == origin.substr(scheme);
    }

    // Return a zero-based rule index, or rules.size() if none match.
    size_t match(std::wstring_view url, std::wstring_view method) const {
        for (size_t i = 0; i < rules.size(); ++i) {
            const auto& rule = rules[i];
            if ((rule.method.empty() || method == rule.method) && matches(url, rule.origin))
                return i;
        }
        return rules.size();
    }

    static HRESULT block(ICoreWebView2Environment* env, ICoreWebView2WebResourceRequestedEventArgs* args) {
        Ptr<ICoreWebView2WebResourceResponse> response;
        HRESULT hr = env->CreateWebResourceResponse(nullptr, 403, L"Forbidden", L"Cache-Control: no-store", &response);
        return FAILED(hr) ? hr : args->put_Response(response.Get());
    }

    static HRESULT setHeader(ICoreWebView2WebResourceRequest* request, const Rule& rule) {
        Ptr<ICoreWebView2HttpRequestHeaders> headers;
        HRESULT hr = request->get_Headers(&headers);
        return FAILED(hr) ? hr : headers->SetHeader(rule.name.c_str(), rule.value.c_str());
    }

    HRESULT filter(ICoreWebView2Environment* env, ICoreWebView2WebResourceRequestedEventArgs* args) const {
        Ptr<ICoreWebView2WebResourceRequest> request;
        LPWSTR uri = nullptr, method = nullptr;
        const bool ok = SUCCEEDED(args->get_Request(&request)) && request &&
            SUCCEEDED(request->get_Uri(&uri)) && uri &&
            SUCCEEDED(request->get_Method(&method)) && method;
        const auto index = ok ? match(uri, method) : rules.size();
        CoTaskMemFree(uri);
        CoTaskMemFree(method);
        if (!ok) return block(env, args);
        if (index == rules.size()) return S_OK;
        const auto& rule = rules[index];
        if (rule.action == 2) {
            HRESULT hr = block(env, args);
            if (FAILED(hr)) return hr;
        } else if (rule.action == 3 && FAILED(setHeader(request.Get(), rule))) {
            return block(env, args);
        }
        hit(token, static_cast<uint32_t>(index));
        return S_OK;
    }

    bool attach(ICoreWebView2* view, ICoreWebView2Environment* env, const std::wstring& folder) const {
        Ptr<ICoreWebView2Environment7> v7;
        LPWSTR actual = nullptr;
        const bool isolated = !folder.empty() && env &&
            SUCCEEDED(env->QueryInterface(IID_PPV_ARGS(&v7))) &&
            SUCCEEDED(v7->get_UserDataFolder(&actual)) && actual &&
            CompareStringOrdinal(folder.c_str(), -1, actual, -1, TRUE) == CSTR_EQUAL;
        CoTaskMemFree(actual);
        if (!isolated || !view) return false;
        if (rules.empty()) return true;

        Ptr<ICoreWebView2_22> v22;
        if (FAILED(view->QueryInterface(IID_PPV_ARGS(&v22)))) return false;
        for (auto pattern : { L"http://*", L"https://*" }) {
            if (FAILED(v22->AddWebResourceRequestedFilterWithRequestSourceKinds(
                pattern, COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
                COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL))) return false;
        }
        EventRegistrationToken registration{};
        return SUCCEEDED(view->add_WebResourceRequested(
            Microsoft::WRL::Callback<ICoreWebView2WebResourceRequestedEventHandler>(
                [this, environment = Ptr<ICoreWebView2Environment>(env)](
                    ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* args) -> HRESULT {
                    return filter(environment.Get(), args);
                }).Get(), &registration));
    }
};

// Registration races with creation on the FFI thread as well as offline
// cookie operations on the UI thread. Never hold the lock across COM calls.
// Policies are immutable and pointers remain valid for the process lifetime.
class WebView2NetworkProfiles {
    std::mutex mutex;
    std::map<std::string, WebView2Network> policies;
    std::set<std::string> used;
    bool historyFull = false;
    static bool eligible(std::string_view name) {
        if (name.starts_with("persist:")) name.remove_prefix(8);
        return name.size() <= 48 && !name.empty() && name.front() >= 'a' && name.front() <= 'z' &&
            name != "default" && name != "system" && name != "private" &&
            name.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789-_") == name.npos;
    }
public:
    static bool overridden() {
        return GetEnvironmentVariableW(L"WEBVIEW2_USER_DATA_FOLDER", nullptr, 0) ||
               GetEnvironmentVariableW(L"WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS", nullptr, 0);
    }

    const WebView2Network* begin(const std::string& partition) {
        if (!eligible(partition)) return nullptr;
        std::lock_guard lock(mutex);
        const auto policy = policies.find(partition);
        if (policy != policies.end()) return &policy->second;
        if (used.size() < 256) used.insert(partition);
        else historyFull = true;
        return nullptr;
    }

    uint32_t install(const char* partition, const char* proxy, const ElectrobunNetworkRule* rules,
                     uint32_t count, uint32_t token, ElectrobunNetworkHit hit) {
        if (!partition || !eligible(partition) || !proxy || !hit || count > 64 ||
            (count && !rules) || (!count && !*proxy)) return 5;
        if (overridden()) return 1;
        WebView2Network config{{}, {}, token, hit};
        if (*proxy) {
            const std::string_view address(proxy);
            if (!address.starts_with("http://") || address.size() > 270 ||
                address.substr(7).find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789.:-") != address.npos)
                return 5;
            config.arguments = std::wstring(L"--proxy-server=") + winrt::to_hstring(proxy).c_str();
        }
        for (uint32_t i = 0; i < count; ++i) {
            const auto& r = rules[i];
            if (!r.origin || !r.method || !r.name || !r.value || r.action < 1 || r.action > 3) return 5;
            config.rules.push_back({winrt::to_hstring(r.origin).c_str(), winrt::to_hstring(r.method).c_str(),
                                    winrt::to_hstring(r.name).c_str(), winrt::to_hstring(r.value).c_str(), r.action});
        }
        std::lock_guard lock(mutex);
        if (historyFull || used.contains(partition) || policies.contains(partition)) return 2;
        if (policies.size() >= 32) return 8;
        policies.emplace(partition, std::move(config));
        return 0;
    }
};

} // namespace electrobun
