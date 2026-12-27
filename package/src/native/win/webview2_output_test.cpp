// Build with MSVC /std:c++20 /EHsc and the WebView2 SDK loader import library.
// Run with a private WebView2 profile directory. No printer or print UI is used.
#define NOMINMAX
#undef NDEBUG
#include <windows.h>
#include "webview2_navigation.h"
#include <cassert>
#include <cstdio>
#include <string>

using namespace electrobun;
using namespace electrobun::wvoutput;
static DWORD owner;
static HANDLE finished;
static std::atomic<unsigned> calls;
static uint64_t completedToken;
static uint32_t result;
static std::string encoded;

static void done(uint64_t token, uint32_t status, const uint8_t* data, uint32_t length) {
    if (status == 0) assert(GetCurrentThreadId() != owner && data && length);
    else assert(!data && !length);
    ++calls;
    completedToken = token;
    result = status;
    encoded.assign(data ? reinterpret_cast<const char*>(data) : "", length);
    SetEvent(finished);
}

static void wait() {
    const auto deadline = GetTickCount64() + 30000;
    for (;;) {
        assert(GetTickCount64() < deadline);
        if (MsgWaitForMultipleObjects(1, &finished, FALSE, 1000, QS_ALLINPUT) == WAIT_OBJECT_0) return;
        MSG message;
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
}

int wmain(int argc, wchar_t** argv) {
    assert(argc == 2 && *argv[1]);
    assert(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
    owner = GetCurrentThreadId();
    finished = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HWND window = CreateWindowW(L"STATIC", L"", WS_OVERLAPPEDWINDOW,
                                0, 0, 640, 480, nullptr, nullptr, nullptr, nullptr);
    assert(window && finished);
    ComPtr<ICoreWebView2Environment> env;
    assert(SUCCEEDED(CreateCoreWebView2EnvironmentWithOptions(nullptr, argv[1], nullptr,
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [&](HRESULT hr, ICoreWebView2Environment* value) -> HRESULT {
                assert(SUCCEEDED(hr) && value);
                env = value;
                SetEvent(finished);
                return S_OK;
            }).Get())));
    wait();
    ComPtr<ICoreWebView2Controller> controller;
    assert(SUCCEEDED(env->CreateCoreWebView2Controller(window,
        Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
            [&](HRESULT hr, ICoreWebView2Controller* value) -> HRESULT {
                assert(SUCCEEDED(hr) && value);
                controller = value;
                SetEvent(finished);
                return S_OK;
            }).Get())));
    wait();
    assert(SUCCEEDED(controller->put_Bounds({0, 0, 640, 480})));
    assert(SUCCEEDED(controller->put_IsVisible(TRUE)));
    ComPtr<ICoreWebView2> browser;
    assert(SUCCEEDED(controller->get_CoreWebView2(&browser)));
    WebView2Navigation navigation(1);
    auto& document = navigation.output;
    const auto flags = capabilities(browser.Get());
    std::printf("Capabilities=%u\n", flags);
    assert(flags == (dialog | pdf | png | pdfSettings | dialogLaunchOnly));
    assert(SUCCEEDED(browser->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>(
        [&](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
            navigation.begin(args, "about:blank", true);
            return S_OK;
        }).Get(), nullptr)));
    assert(SUCCEEDED(browser->add_ContentLoading(Callback<ICoreWebView2ContentLoadingEventHandler>(
        [&](ICoreWebView2*, ICoreWebView2ContentLoadingEventArgs* args) -> HRESULT {
            navigation.commit(args);
            return S_OK;
        }).Get(), nullptr)));
    assert(SUCCEEDED(browser->add_ProcessFailed(Callback<ICoreWebView2ProcessFailedEventHandler>(
        [&](ICoreWebView2*, ICoreWebView2ProcessFailedEventArgs* args) -> HRESULT {
            navigation.processFailed(args);
            return S_OK;
        }).Get(), nullptr)));
    assert(SUCCEEDED(browser->add_NavigationCompleted(Callback<ICoreWebView2NavigationCompletedEventHandler>(
        [&](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
            BOOL success = FALSE;
            assert(SUCCEEDED(args->get_IsSuccess(&success)) && success);
            navigation.complete(args, true);
            SetEvent(finished);
            return S_OK;
        }).Get(), nullptr)));
    document.observing = true;
    uint64_t ticket = 42;
    assert(document.capture(&ticket) == 8 && !ticket);
    assert(document.start(browser.Get(), png, nullptr, 1, done) == 8);
    assert(SUCCEEDED(browser->NavigateToString(L"<html><body style='background:orange'>Test</body></html>")));
    wait();
    assert(document.committed && !lifecycle::hasHandler());
    assert(document.capture(&ticket) == 0 && ticket);
    Document other;
    other.observing = true;
    other.commit(document.committed); // a different controller with an identical navigation ID
    assert(other.start(browser.Get(), png, nullptr, 10, done, ticket) == 3);
    assert(other.ticket != ticket && !calls && Operation::live.empty());
    assert(SUCCEEDED(browser->NavigateToString(L"<html><body style='background:orange'>Test</body></html>")));
    wait();
    assert(document.start(browser.Get(), png, nullptr, 11, done, ticket) == 3);
    assert(!calls && Operation::live.empty());
    assert(document.capture(&ticket) == 0 && ticket);
    EBPageSettings page{792, 612, 12, 24, 36, 48};
    assert(document.start(browser.Get(), png, &page, 1, done) == 1);
    assert(document.start(browser.Get(), png, nullptr, 1, done, ticket) == 0);
    wait();
    std::printf("PNG status=%u bytes=%zu\n", result, encoded.size());
    assert(calls == 1 && result == 0 && completedToken == 1 && encoded.starts_with("\x89PNG"));
    assert(document.start(browser.Get(), pdf, &page, 2, done, ticket) == 0);
    wait();
    std::printf("PDF status=%u bytes=%zu\n", result, encoded.size());
    assert(calls == 2 && result == 0 && completedToken == 2 && encoded.starts_with("%PDF-"));
    auto box = encoded.find("/MediaBox");
    assert(box != std::string::npos && encoded.substr(box).starts_with("/MediaBox [0 0 792 612]"));
    assert(document.start(browser.Get(), png, nullptr, 3, done) == 0);
    Operation::cancel(3);
    Operation::cancel(3);
    wait();
    assert(calls == 3 && result == 3 && completedToken == 3);
    assert(document.start(browser.Get(), png, nullptr, 4, done) == 0);
    document.invalidate();
    assert(document.start(browser.Get(), png, nullptr, 12, done, ticket) == 3);
    wait();
    assert(calls == 4 && result == 3 && completedToken == 4);
    assert(SUCCEEDED(browser->NavigateToString(L"<html>Replacement</html>")));
    wait();
    assert(calls == 4 && document.committed);
    // A bounded output stream must reject oversized bytes synchronously.
    ComPtr<IStream> tinyStream;
    assert(SUCCEEDED(CreateStreamOnHGlobal(nullptr, TRUE, &tinyStream)));
    assert(SUCCEEDED(tinyStream->Write("12345", 5, nullptr)));
    auto oversize = std::make_shared<Operation>(5, done);
    deliver(oversize, S_OK, tinyStream.Get(), 4);
    wait();
    assert(calls == 5 && result == 4 && completedToken == 5);
    tinyStream.Reset();
    controller->Close();
    browser.Reset();
    controller.Reset();
    env.Reset();
    DestroyWindow(window);
    CloseHandle(finished);
    CoUninitialize();
}
