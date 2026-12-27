// Exercise the offline session lifecycle on real WebView2 without a desktop build.
#include <winsock2.h>
#pragma comment(lib, "ws2_32.lib")
#include "webview2_session.h"
#include "webview2_download.h"
#include <vector>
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
    std::shared_ptr<WebView2Downloads> downloads;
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

static uint32_t lastId, lastCaps;
static std::vector<uint32_t> phases;
static std::string reportedPath;
static int rejectPhase = -1;
static bool createDuringTransfer = false;

static uint32_t observe(uint32_t view, uint32_t id, uint32_t phase, uint32_t caps, int64_t received,
                        int64_t total, const char* uri, const char* name, const char* path, const char* error) {
    require(view == 23 && uri && *uri && name && *name && received >= 0 && total >= -1, "Download metadata");
    if (phase == 0) {
        require(id > lastId && !*path && !caps, "Invalid preflight");
        lastId = id;
    }
    require(id == lastId, "Mismatched request");
    lastCaps = caps;
    phases.push_back(phase);
    reportedPath = path;
    std::cerr << "download " << id << " phase " << phase << " " << (error ? error : "") << std::endl;
    if (createDuringTransfer && phase == 1) {
        std::wstring destination;
        require(utf8ToWide(path, destination), "Invalid UTF8");
        HANDLE file = CreateFileW(destination.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, 0, nullptr);
        require(file != INVALID_HANDLE_VALUE, "Destination already exists");
        CloseHandle(file);
    }
    return rejectPhase == static_cast<int>(phase) ? 4 : 0;
}

// A loopback response held halfway through delivery gives pause/resume a
// deterministic in-progress operation, with no internet or desktop input.
static void checkFlow(ICoreWebView2* view, WebView2Downloads& session, const std::string& path, bool cancel) {
    WSADATA data;
    require(!WSAStartup(MAKEWORD(2, 2), &data), "WSAStartup");
    SOCKET server = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int len = sizeof(addr);
    require(server != INVALID_SOCKET && !bind(server, reinterpret_cast<sockaddr*>(&addr), len) &&
            !getsockname(server, reinterpret_cast<sockaddr*>(&addr), &len) && !listen(server, 1), "Loopback listener");
    u_long nonblocking = 1;
    require(!ioctlsocket(server, FIONBIO, &nonblocking), "Nonblocking socket");
    phases.clear();
    auto url = L"http://127.0.0.1:" + std::to_wstring(ntohs(addr.sin_port)) + L"/fixture.txt";
    winrt::check_hresult(view->Navigate(url.c_str()));
    SOCKET client = INVALID_SOCKET;
    pump([&] { client = accept(server, nullptr, nullptr); return client != INVALID_SOCKET; });
    closesocket(server);
    char request[4096];
    pump([&] { return recv(client, request, sizeof(request), 0) > 0; });
    const std::string half(16384, 'x');
    const std::string first =
        "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 32768\r\n"
        "Content-Disposition: attachment; filename=fixture.txt\r\nConnection: close\r\n\r\n" + half;
    auto respond = [&](const std::string& bytes) {
        size_t sent = 0;
        pump([&] {
            const int n = send(client, bytes.data() + sent, int(bytes.size() - sent), 0);
            require(n > 0 || WSAGetLastError() == WSAEWOULDBLOCK, "Send response");
            if (n > 0) sent += n;
            return sent == bytes.size();
        });
    };
    respond(first);
    pump([&] { return !phases.empty(); });
    require(phases.front() == 0 && !session.control(lastId, 1, path.c_str()) && lastCaps == 1, "Pause unavailable");
    require(!session.control(lastId, 3, nullptr), "Pause");
    pump([&] { return phases.back() >= 3; });
    require(phases.back() == 6 && lastCaps == 2, "Missing paused state");
    if (cancel) {
        require(!session.control(lastId, 2, nullptr) && phases.back() == 4 && !lastCaps, "Cancel paused transfer");
        closesocket(client);
        WSACleanup();
        return;
    }
    require(!session.control(lastId, 4, nullptr), "Resume");
    pump([&] { return phases.back() != 6; });
    require(phases.back() == 2 && lastCaps == 1, "Resume progress");
    respond(half);
    closesocket(client);
    WSACleanup();
    pump([&] { return phases.back() >= 3; });
    require(phases.back() == 3 && !lastCaps, "Completion after resume");
}

static void checkPreflight(const Controller& controller, const std::filesystem::path& root) {
    ComPtr<ICoreWebView2> view;
    winrt::check_hresult(controller->get_CoreWebView2(&view));
    ComPtr<ICoreWebView2_4> downloads;
    winrt::check_hresult(view.As(&downloads));
    auto owner = std::make_shared<DownloadOwner>();
    auto session = owner->downloads = std::make_shared<WebView2Downloads>(23, observe, 1500);
    EventRegistrationToken token{};
    winrt::check_hresult(installWebView2DownloadHook(view.Get(), std::weak_ptr(owner), legacyDownload, &token));
    legacyCalls = 0;
    auto request = [&] {
        phases.clear();
        winrt::check_hresult(view->NavigateToString(
            LR"(<a download="fixture.txt" href="data:text/plain,fixture"></a><script>document.querySelector('a').click()</script>)"));
        pump([&]{ return !phases.empty(); });
        require(phases[0] == 0 && !legacyCalls, "Bypassed preflight");
    };
    const auto target = root / L"accepted.txt";
    std::string path;
    require(wideToUtf8(target.native(), path), "Invalid destination");
    request();
    require(!std::filesystem::exists(target) && phases.size() == 1, "Wrote before acceptance");
    require(session->control(lastId, 1, "relative.txt") == 5, "Accepted relative destination");
    require(session->control(lastId, 1, path.c_str()) == 0, "Could not approve");
    pump([&]{ return phases.back() >= 3; });
    require(phases[1] == 1 && phases.back() == 3 && reportedPath == path, "Missing completion");
    require(std::filesystem::file_size(target) == 7, "Wrong download");
    require(session->control(lastId, 2, nullptr) == 6, "Reused terminal ID");
    request();
    require(session->control(lastId, 1, path.c_str()) == 2, "Accepted existing destination");
    require(session->control(lastId, 2, nullptr) == 0 && phases.back() == 4, "Cancel pending");
    std::filesystem::remove(target);
    createDuringTransfer = true;
    request();
    require(session->control(lastId, 1, path.c_str()) == 0, "Could not start conflicting transfer");
    pump([&]{ return phases.back() >= 3; });
    require(phases.back() == 5 && std::filesystem::file_size(target) == 0, "Replaced a concurrent file");
    createDuringTransfer = false;
    std::filesystem::remove(target);
    rejectPhase = 1;
    request();
    require(session->control(lastId, 1, path.c_str()) == 0, "Could not start cancelled transfer");
    require(phases.size() == 3 && phases.back() == 4, "Cancellation after start");
    rejectPhase = 0;
    request();
    require(phases.size() == 2 && phases.back() == 4, "Rejected request not cancelled");
    rejectPhase = -1;
    checkFlow(view.Get(), *session, path, false);
    require(std::filesystem::file_size(target) == 32768, "Lost data after pause");
    std::filesystem::remove(target);
    checkFlow(view.Get(), *session, path, true);
    request();
    pump([&]{ return phases.size() == 2; });
    require(phases.back() == 4, "Missing timeout");
    request();
    session->shutdown();
    require(phases.size() == 2 && phases.back() == 4 && !legacyCalls, "Missing teardown cancellation");
    require(!std::filesystem::exists(target), "Cancelled download was published");
    for (const auto& file : std::filesystem::directory_iterator(root)) {
        if (file.path().filename().native().starts_with(L".electrobun-")) {
            for (const auto& child : std::filesystem::directory_iterator(file.path()))
                std::wcerr << child.path().filename().native() << std::endl;
            require(false, "Leaked staging directory");
        }
    }
    winrt::check_hresult(downloads->remove_DownloadStarting(token));
}

int wmain(int argc, wchar_t** argv) try {
    if (argc != 2) return 2;
    winrt::init_apartment(winrt::apartment_type::single_threaded);
    auto& pool = OfflineWebView2Sessions::current();
    const auto a = std::wstring(argv[1]) + L"\\a";
    const auto b = std::wstring(argv[1]) + L"\\b";
    auto second = openProfile(b);
    auto first = openProfile(a);
    checkDownloads(second);
    checkPreflight(first, argv[1]);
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
} catch (const std::exception& ex) {
    std::cerr << ex.what() << std::endl;
    return 1;
}
