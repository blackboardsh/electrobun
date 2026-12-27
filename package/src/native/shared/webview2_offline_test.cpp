// Exercise the offline session lifecycle on real WebView2 without a desktop build.
#include "webview2_session.h"
#include "webview2_download.h"
#include <iostream>
#include <stdexcept>

using namespace electrobun;
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Controller = ComPtr<ICoreWebView2Controller>;

static void require(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

template<class Done>
void pump(Done done) {
    const auto deadline = GetTickCount64() + 20000;
    while (!done()) {
        require(GetTickCount64() < deadline, "WebView2 completion timed out");
        MSG msg;
        if (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        } else MsgWaitForMultipleObjects(0, nullptr, FALSE, 50, QS_ALLINPUT);
    }
}

static Controller openProfile(const std::wstring& path) {
    HRESULT result = E_PENDING;
    Controller controller;
    winrt::check_hresult(CreateCoreWebView2EnvironmentWithOptions(nullptr, path.c_str(), nullptr,
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [&](HRESULT hr, ICoreWebView2Environment* env) -> HRESULT {
                if (FAILED(hr) || !env) { result = FAILED(hr) ? hr : E_FAIL; return S_OK; }
                hr = env->CreateCoreWebView2Controller(HWND_MESSAGE,
                    Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                        [&](HRESULT status, ICoreWebView2Controller* created) -> HRESULT {
                            controller = created;
                            result = status;
                            return S_OK;
                        }).Get());
                if (FAILED(hr)) result = hr;
                return S_OK;
            }).Get()));
    pump([&]{ return result != E_PENDING; });
    winrt::check_hresult(result);
    require(controller.Get() != nullptr, "No controller");
    return controller;
}

static auto managerFor(const Controller& controller) {
    ComPtr<ICoreWebView2> view;
    winrt::check_hresult(controller->get_CoreWebView2(&view));
    auto manager = webView2CookieManager(view.Get());
    require(manager.Get() != nullptr, "No cookie manager");
    return manager;
}

static void checkCookies(const Controller& controller, UINT expected) {
    HRESULT result = E_PENDING;
    UINT count = 0;
    winrt::check_hresult(managerFor(controller)->GetCookies(L"https://kitchen.example.test/",
        Callback<ICoreWebView2GetCookiesCompletedHandler>(
            [&](HRESULT hr, ICoreWebView2CookieList* list) -> HRESULT {
                result = SUCCEEDED(hr) && list ? list->get_Count(&count) : E_FAIL;
                return S_OK;
            }).Get()));
    pump([&]{ return result != E_PENDING; });
    winrt::check_hresult(result);
    require(count == expected, "Wrong cookie count");
}

struct DownloadOwner {
    bool guard = false;
    bool removed = false;
    bool guarded() const { return guard; }
    bool isRemoved() const { return removed; }
};

static unsigned legacyCalls = 0;
static HRESULT legacyDownload(ICoreWebView2DownloadStartingEventArgs*) {
    ++legacyCalls;
    return S_OK;
}

static void checkDownloads(const Controller& controller) {
    ComPtr<ICoreWebView2> view;
    winrt::check_hresult(controller->get_CoreWebView2(&view));
    ComPtr<ICoreWebView2_4> downloads;
    winrt::check_hresult(view.As(&downloads));

    for (bool preload : {false, true}) {
        auto owner = std::make_shared<DownloadOwner>();
        EventRegistrationToken hook{}, observer{};
        winrt::check_hresult(installWebView2DownloadHook(view.Get(), std::weak_ptr(owner),
            preload ? legacyDownload : nullptr, &hook));

        // Observe the actual event after the production handler. Always cancel
        // in this test, even on a regression, so no file or dialog escapes.
        bool seen = false;
        BOOL cancelled = FALSE, handled = FALSE;
        winrt::check_hresult(downloads->add_DownloadStarting(
            Callback<ICoreWebView2DownloadStartingEventHandler>(
                [&](ICoreWebView2*, ICoreWebView2DownloadStartingEventArgs* args) -> HRESULT {
                    args->get_Cancel(&cancelled);
                    args->get_Handled(&handled);
                    args->put_Cancel(TRUE);
                    args->put_Handled(TRUE);
                    seen = true;
                    return S_OK;
                }).Get(), &observer));
        for (int state = 0; state < 4; ++state) {
            if (state == 1) owner->guard = true; // guard installed after controller
            if (state == 2) { owner->guard = false; owner->removed = true; }
            if (state == 3) owner.reset();
            seen = false;
            legacyCalls = 0;
            winrt::check_hresult(view->NavigateToString(
                LR"(<a download="fixture.txt" href="data:text/plain,fixture"></a><script>document.querySelector('a').click()</script>)"));
            pump([&]{ return seen; });
            require(bool(cancelled) == (state != 0) && bool(handled) == (state != 0),
                "Incorrect guarded download cancellation");
            require(legacyCalls == (state == 0 && preload ? 1u : 0u), "Unexpected automatic save");
        }
        winrt::check_hresult(downloads->remove_DownloadStarting(observer));
        winrt::check_hresult(downloads->remove_DownloadStarting(hook));
    }
    std::cout << "WebView2 guarded and legacy download behavior passed\n";
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 2) return 2;
    winrt::init_apartment(winrt::apartment_type::single_threaded);
    auto& pool = OfflineWebView2Sessions::current();
    const auto a = std::wstring(argv[1]) + L"\\a";
    const auto b = std::wstring(argv[1]) + L"\\b";
    auto second = openProfile(b);
    auto first = openProfile(a);
    checkDownloads(second);
    for (int attempt = 0; attempt < 5; ++attempt) {
        auto completion = std::make_shared<WebView2SessionCompletion>();
        completion->offlineDirectory = a;
        completion->temporaryController = std::move(first);
        std::function<void()> deferred;
        completion->deferCompletion = [&](auto fn) { deferred = std::move(fn); };
        auto manager = managerFor(completion->temporaryController);
        ComPtr<ICoreWebView2Cookie> cookie;
        winrt::check_hresult(manager->CreateCookie(L"kitchen", L"fixture-token", L"kitchen.example.test", L"/", &cookie));
        winrt::check_hresult(cookie->put_IsSecure(TRUE));
        winrt::check_hresult(cookie->put_Expires(2051222400.0));
        finishWebView2CookieMutation(manager.Get(), completion, manager->AddOrUpdateCookie(cookie.Get()));
        pump([&]{ return bool(deferred); });
        deferred();
        winrt::check_hresult(completion->result);
        manager.Reset();
        require(!pool.take(b), "Controller leaked across profiles");
        first = pool.take(a);
        require(first && !pool.take(a), "Expected exclusive controller checkout");
        checkCookies(first, 1);
        checkCookies(second, 0);
        winrt::check_hresult(managerFor(first)->DeleteAllCookies());
        checkCookies(first, 0);
    }
    pool.put(a, std::move(first));
    const auto deadline = GetTickCount64() + 6500;
    pump([&]{ return GetTickCount64() >= deadline; });
    require(!pool.take(a), "Idle controller was not released");
    pool.put(b, std::move(second));
    pool.shutdown();
    require(!pool.take(b), "Shutdown retained a controller");
    std::cout << "WebView2 offline cookie ordering, isolation and expiry passed\n";
}
