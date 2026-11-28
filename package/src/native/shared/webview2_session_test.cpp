#include "webview2_session.h"
#include <cassert>
#include <iostream>

int main() {
    winrt::init_apartment(winrt::apartment_type::single_threaded);
    using namespace electrobun;
    const auto value = parseSessionObject(R"({"name":"probe","value":"\"abc==\"\\path\n\u0001","domain":"example.com","path":"/","secure":false,"session":true})");
    assert(value.GetNamedString(L"value") == L"\"abc==\"\\path\n\x01");
    const auto roundTrip = parseSessionObject(winrt::to_string(value.Stringify()));
    assert(roundTrip.GetNamedString(L"value") == value.GetNamedString(L"value"));
    assert(webView2CookieMatches(value, parseSessionObject(R"({"name":"probe","secure":false,"session":true})")));
    assert(!webView2CookieMatches(value, parseSessionObject(R"({"name":"other"})")));
    assert(!webView2CookieMatches(value, parseSessionObject(R"({"secure":true})")));
    assert(!webView2CookieMatches(value, parseSessionObject(R"({"domain":"other.example"})")));
    assert(webView2StorageKinds("[]") == 0);
    assert(webView2StorageKinds(R"(["sessionStorage"])") == 0);
    assert(webView2StorageKinds(R"(["sessionStorage","cookies"])") == COREWEBVIEW2_BROWSING_DATA_KINDS_COOKIES);
    assert(webView2StorageKinds(R"(["localStorage"])") == COREWEBVIEW2_BROWSING_DATA_KINDS_LOCAL_STORAGE);
    assert(webView2StorageKinds(R"(["indexedDB"])") == COREWEBVIEW2_BROWSING_DATA_KINDS_INDEXED_DB);
    assert(webView2StorageKinds(R"(["cookies","cache"])") ==
        (COREWEBVIEW2_BROWSING_DATA_KINDS_COOKIES | COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE));
    assert(webView2StorageKinds(R"(["all"])") ==
        (COREWEBVIEW2_BROWSING_DATA_KINDS_ALL_SITE | COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE));
    bool malformedRejected = false;
    try { parseSessionObject(R"({"value":"bad})"); }
    catch (const winrt::hresult_error&) { malformedRejected = true; }
    assert(malformedRejected);
    std::cout << "WebView2 session JSON and storage selection passed\n";
}
