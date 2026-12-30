#include <Windows.h>
#include <winrt/Windows.Data.Json.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include "callbacks.h"
#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "gdi32.lib")

using namespace electrobun;
static void require(bool value, const char* message) {
    if (!value) throw std::runtime_error(message);
}
template<class T> T symbol(HMODULE module, const char* name) {
    auto result = reinterpret_cast<T>(GetProcAddress(module, name));
    require(result != nullptr, name);
    return result;
}
static void until(const std::function<bool()>& predicate, const char* message) {
    const auto deadline = GetTickCount64() + 20000;
    while (!predicate()) { require(GetTickCount64() < deadline, message); Sleep(20); }
}
// Use a distinct, offline URL so WebView2 raises SourceChanged even if
// the initial document is already about:blank.
static constexpr char initialUrl[] = "about:blank?navigation";
static std::atomic<bool> commitMatches{false}, finishMatches{false};
static std::atomic<int> navigated{0}, popups{0};
static std::atomic<bool> ctrlDuringNavigation{false}, popupMatches{false};
static LRESULT CALLBACK holdCtrlKey(int code, WPARAM wParam, LPARAM lParam) {
    if (code >= 0) {
        BYTE keys[256] = {};
        GetKeyboardState(keys);
        keys[VK_CONTROL] = 0x80;
        SetKeyboardState(keys);
    }
    return CallNextHookEx(nullptr, code, wParam, lParam);
}
static void event(uint32_t, const char* type, const char* detail) {
    if (std::string(type) == "will-navigate") {
        ctrlDuringNavigation = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
    } else if (std::string(type) == "did-commit-navigation") {
        commitMatches = detail && std::string(detail) == initialUrl;
    } else if (std::string(type) == "did-navigate") {
        finishMatches = detail && std::string(detail) == initialUrl;
        ++navigated;
    } else if (std::string(type) == "new-window-open") {
        try {
            auto data = winrt::Windows::Data::Json::JsonObject::Parse(winrt::to_hstring(detail));
            popupMatches = data.GetNamedString(L"url") == L"about:blank?popup";
        } catch (...) { popupMatches = false; }
        ++popups;
    }
}

#include "windows_navigation_test.h"

using InstallGuard = uint32_t(*)(void*, const char*, DecideNavigationCallback);
static std::atomic<int> guardedBlocks{0}, guardedFinishes{0};
static std::atomic<bool> guardedPopup{false}, guardViolation{false};
static uint32_t guard(uint32_t id, const char* url) {
    return id == 44 && url && std::string_view(url).starts_with("about:blank?allowed");
}
static void guardedEvent(uint32_t id, const char* type, const char* detail) {
    if (id != 44 || !type || !detail) return;
    const std::string_view name(type);
    if (name == "new-window-open") guardedPopup = true;
    if (name == "will-navigate" && std::string_view(detail).find("\"allowed\":false") != std::string_view::npos) {
        ++guardedBlocks;
    }
    if (name == "did-navigate") {
        if (!guard(id, detail)) guardViolation = true;
        ++guardedFinishes;
    }
}

static std::atomic<int> deniedRequests{0}, acceptedPages{0};
static std::atomic<int> guardCalls{0};
static uint32_t documentGuard(uint32_t, const char* url) {
    ++guardCalls;
    return std::string_view(url).ends_with("/home");
}
static void requestEvent(uint32_t, const char* type, const char* detail) {
    if (!type || !detail) return;
    if (std::string_view(type) == "will-navigate" &&
        std::string_view(detail).find("\"allowed\":false") != std::string_view::npos) ++deniedRequests;
    if (std::string_view(type) == "did-navigate" && std::string_view(detail).ends_with("/home")) ++acceptedPages;
}

int wmain(int argc, wchar_t** argv) {
    // Create the fixture HWND and query caption rectangles in the same
    // physical pixel space as the wrapper, including on a mixed-DPI desktop.
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    setvbuf(stdout, nullptr, _IONBF, 0);
    SetUnhandledExceptionFilter([](EXCEPTION_POINTERS* exception) -> LONG {
        const void* address = exception->ExceptionRecord->ExceptionAddress;
        HMODULE owner = nullptr;
        GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCSTR>(address), &owner);
        char path[MAX_PATH] = {};
        GetModuleFileNameA(owner, path, MAX_PATH);
        std::fprintf(stderr, "Native exception 0x%08lx at %s + 0x%llx\n",
            exception->ExceptionRecord->ExceptionCode, path,
            static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(address) - reinterpret_cast<uintptr_t>(owner)));
        return EXCEPTION_EXECUTE_HANDLER;
    });
    require(argc == 3, "Pass the freshly built native wrapper DLL and local fixture origin");
    HMODULE module = LoadLibraryW(argv[1]);
    require(module != nullptr, "Load native wrapper");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    using Init = void*(*)(uint32_t, void*, const char*, const char*, double, double, double, double,
        bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
        HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
    auto subscribe = symbol<void(*)(navigationTest::Handler)>(module, "setWebviewLifecycleHandler");
    auto init = symbol<Init>(module, "initWebview");
    auto remove = symbol<void(*)(void*)>(module, "webviewRemove");
    auto evaluate = symbol<void(*)(void*, const char*)>(module, "evaluateJavaScriptWithNoCompletion");
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
    HWND parent = CreateWindowExW(0, L"STATIC", L"Browser regression", WS_OVERLAPPEDWINDOW,
        0, 0, 400, 300, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    require(parent != nullptr, "Create hidden parent");

    // Set only this thread's keyboard state; do not inject desktop input.
    BYTE previousKeys[256] = {};
    GetKeyboardState(previousKeys);
    BYTE heldKeys[256] = {};
    heldKeys[VK_CONTROL] = 0x80;
    SetKeyboardState(heldKeys);
    HHOOK keyboardState = SetWindowsHookExW(WH_GETMESSAGE, holdCtrlKey, nullptr, GetCurrentThreadId());
    require(keyboardState != nullptr, "Install thread-local keyboard-state hook");
    std::atomic<int> status{0};
    std::thread worker([&] {
        void* view = nullptr;
        HWND window = nullptr;
        try {
            winrt::init_apartment(winrt::apartment_type::multi_threaded);
            until([] {
                HWND found = nullptr;
                while ((found = FindWindowExW(HWND_MESSAGE, found, L"MessageWindowClass", nullptr))) {
                    DWORD owner = 0; GetWindowThreadProcessId(found, &owner);
                    if (owner == GetCurrentProcessId()) return true;
                }
                return false;
            }, "Native dispatcher did not initialize");
            void* empty = init(43, parent, "native", "", 0, 0, 100, 100, false,
                "persist:policy-regression", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(empty != nullptr, "Create empty sandbox for policy test");
            navigationTest::checkPolicyUnavailable(module, 43);
            auto setPopup = symbol<bool(*)(uint32_t, const char*)>(module, "webviewSetNativePopupURL");
            require(setPopup(43, "https://example.invalid/submit"), "Install popup destination before navigation");
            require(!setPopup(43, "https://other.invalid/submit"), "Popup destination must be immutable");
            remove(empty);
            subscribe(navigationTest::receive);
            view = init(41, parent, "native", initialUrl, 0, 0, 100, 100, false,
                "persist:browser-regression", nullptr, event, nullptr, nullptr, nullptr,
                "", "", "", false, true);
            require(view != nullptr, "Create browser view");
            until([] { return navigated.load() > 0 || popups.load() > 0; }, "Initial navigation missing");
            require(ctrlDuringNavigation, "Test requires Ctrl held during the initial navigation");
            require(navigated > 0 && popups == 0, "Host navigation was incorrectly treated as Ctrl-click");
            require(commitMatches, "did-commit-navigation detail must be the URL string");
            require(finishMatches, "did-navigate detail must be the URL string");
            evaluate(view, "window.open('about:blank?popup', '_blank')");
            until([] { return popups.load() > 0; }, "Popup request did not reach the app");
            require(popups == 1 && popupMatches, "Expected one popup event with requested URL");
            navigationTest::check(module, view);
            auto install = symbol<InstallGuard>(module, "installWebviewNavigationGuard");
            require(install(view, "[]", guard) != 0, "Refuse post-navigation guard installation");
            remove(view);
            view = nullptr;
            std::puts("PASS: Ctrl-held host navigation and real WebView2 popup routing");

            auto navigate = symbol<void(*)(void*, const char*)>(module, "loadURLInWebView");
            auto rules = symbol<void(*)(void*, const char*)>(module, "setWebviewNavigationRules");
            view = init(44, parent, "native", "", 0, 0, 100, 100, false,
                "persist:browser-regression", nullptr, guardedEvent, nullptr, nullptr, nullptr,
                "", "", "", false, true);
            require(view && install(view, R"(["^about:blank?allowed-but-blocked"])", guard) == 0,
                "Install guard on empty sandbox");
            require(install(view, "[]", guard) != 0, "Guard cannot be replaced");
            navigate(view, "about:blank?allowed-but-blocked");
            until([] { return guardedBlocks == 1 || guardedFinishes; }, "Initial rules ignored");
            rules(view, "[]");
            navigate(view, "about:blank?forbidden");
            until([] { return guardedBlocks == 2 || guardedFinishes; }, "Guard lost after rules update");
            navigate(view, "about:blank?allowed");
            until([] { return guardedFinishes >= 1; }, "Allowed navigation did not finish");
            evaluate(view, "window.open('about:blank?popup', '_blank');location.href='about:blank?allowed2'");
            until([] { return guardedFinishes >= 2; }, "Guarded document did not navigate");
            require(!guardedPopup && !guardViolation && guardedBlocks == 2, "Guarded popup or policy bypass");
            remove(view);
            view = nullptr;
            std::puts("PASS: non-replaceable navigation guard and popup suppression");

            // A cancelled navigation alone is insufficient. The parent process
            // also checks every HTTP request received by its loopback server.
            const auto origin = winrt::to_string(argv[2]);
            view = init(46, parent, "native", "", 0, 0, 100, 100, false,
                "persist:browser-regression", nullptr, requestEvent, nullptr, nullptr, nullptr,
                "", "", "", false, true);
            require(view != nullptr, "Create document request fixture");
            rules(view, R"(["^*"])");
            navigate(view, (origin + "/initial-denied").c_str());
            until([] { return deniedRequests == 1; }, "Missing initial denial");
            const auto policy = "[\"^*\",\"" + origin + "/home\",\"" + origin +
                "/redirect\",\"" + origin + "/credentials\"]";
            rules(view, policy.c_str());
            navigate(view, (origin + "/home").c_str());
            until([] { return acceptedPages == 1; }, "Allowed page did not load");
            evaluate(view, "location.href='/blocked'");
            until([] { return deniedRequests == 2; }, "Missing direct denial");
            evaluate(view, "location.href='/redirect'");
            until([] { return deniedRequests == 3; }, "Missing redirect denial");
            evaluate(view, "location.href='http://fixture:secret@'+location.host+'/credentials'");
            until([] { return deniedRequests == 4; }, "Missing credentials denial");
            evaluate(view, "if(window.originalDocument)fetch('/survived').then(()=>location.href='/done')");
            until([] { return deniedRequests == 5; }, "Denied navigation replaced the page");
            remove(view);
            view = nullptr;

            view = init(47, parent, "native", "", 0, 0, 100, 100, false,
                "persist:browser-regression", nullptr, requestEvent, nullptr, nullptr, nullptr,
                "", "", "", false, true);
            require(view && install(view, "[]", documentGuard) == 0, "Install HTTP guard");
            navigate(view, (origin + "/home").c_str());
            until([] { return acceptedPages == 2; }, "Guarded URL did not load");
            evaluate(view, "location.href='/guarded'");
            until([] { return deniedRequests == 6; }, "Guard was not consulted");
            evaluate(view, "if(window.originalDocument)fetch('/after-guard').then(()=>location.href='/done')");
            until([] { return deniedRequests == 7; }, "Guard replaced the page");
            require(guardCalls == 3, "Guard must run once per top-level navigation");
            remove(view);
            view = nullptr;
            std::puts("PASS: navigation policy denied initial, direct, redirect and credential requests");

            window = create(42, 50, 50, 400, 300, 0, "hiddenInset", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(window != nullptr, "Create hiddenInset window");
            const LRESULT large = SendMessageW(window, WM_GETICON, ICON_BIG, 0);
            const LRESULT smallHandle = SendMessageW(window, WM_GETICON, ICON_SMALL, 0);
            require(large && smallHandle && large != smallHandle, "Missing distinct large and small package icons");
            std::puts("PASS: packaged window icon sizes");
            auto skip = symbol<bool(*)(HWND, uint32_t, bool)>(module, "setWindowSkipTaskbar");
            const auto originalStyle = GetWindowLongPtrW(window, GWL_EXSTYLE);
            require(!skip(window, 43, true), "Stale window ID accepted");
            require(skip(window, 42, true) && !IsWindowVisible(window), "Revealed hidden window");
            require((GetWindowLongPtrW(window, GWL_EXSTYLE) & (WS_EX_APPWINDOW | WS_EX_TOOLWINDOW))
                == WS_EX_TOOLWINDOW, "Expected tool window");
            require(skip(window, 42, false) && GetWindowLongPtrW(window, GWL_EXSTYLE) == originalStyle,
                "Taskbar toggle lost original styles");
            SendMessageW(window, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
            until([&] { return IsZoomed(window) != FALSE; }, "Window did not maximize");
            RECT client; GetClientRect(window, &client);
            MapWindowPoints(window, nullptr, reinterpret_cast<POINT*>(&client), 2);
            MONITORINFO monitor{sizeof(MONITORINFO)};
            GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor);
            require(client.left >= monitor.rcWork.left && client.top == monitor.rcWork.top &&
                client.right <= monitor.rcWork.right && client.bottom <= monitor.rcWork.bottom,
                "Maximized hiddenInset client extends behind the taskbar");
            // Calculate for every destination while the HWND remains on its
            // original display. Offset monitors catch stale HWND selection.
            std::vector<RECT> destinations;
            EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR display, HDC, LPRECT, LPARAM context) -> BOOL {
                MONITORINFO info{sizeof(info)};
                if (GetMonitorInfoW(display, &info))
                    reinterpret_cast<std::vector<RECT>*>(context)->push_back(info.rcWork);
                return TRUE;
            }, reinterpret_cast<LPARAM>(&destinations));
            require(!destinations.empty(), "No monitor work areas");
            for (auto work : destinations) {
                NCCALCSIZE_PARAMS params{};
                WINDOWPOS pos{window, nullptr, work.left, work.top,
                    work.right - work.left, work.bottom - work.top, SWP_NOZORDER};
                params.rgrc[0] = work;
                GetWindowRect(window, &params.rgrc[1]);
                params.rgrc[2] = client;
                params.lppos = &pos;
                SendMessageW(window, WM_NCCALCSIZE, TRUE, reinterpret_cast<LPARAM>(&params));
                require(params.rgrc[0].top == work.top, "Used previous monitor for proposed maximize");
            }
            require((GetWindowLongPtrW(window, GWL_STYLE) & (WS_MAXIMIZEBOX | WS_MINIMIZEBOX | WS_SYSMENU)) ==
                (WS_MAXIMIZEBOX | WS_MINIMIZEBOX | WS_SYSMENU), "Missing standard frame capabilities");
            SendMessageW(window, WM_CLOSE, 0, 0);
            window = nullptr;
            std::puts("PASS: real hiddenInset maximization respects monitor work area");

            window = create(45, 50, 50, 500, 300, 0, "overlay", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(window != nullptr, "Create overlay window");
            auto show = symbol<void(*)(void*, bool)>(module, "showWindow");
            show(window, false);
            until([&] { return IsWindowVisible(window) != FALSE; }, "Overlay did not show");
            view = init(45, window, "native", "about:blank", 0, 0, 500, 300, true,
                "persist:browser-regression", nullptr, nullptr, nullptr, nullptr, nullptr,
                "", "", "", false, true);
            require(view != nullptr, "Create overlay webview");
            HWND container = FindWindowExW(window, nullptr, L"ContainerViewClass", nullptr);
            require(container != nullptr, "Missing overlay container");
            auto checkCaption = [&] {
                TITLEBARINFOEX info{sizeof(info)};
                SendMessageW(window, WM_GETTITLEBARINFOEX, 0, reinterpret_cast<LPARAM>(&info));
                const RECT& button = info.rgrect[3];
                require(!IsRectEmpty(&button), "Missing maximize button");
                POINT pt{(button.left + button.right) / 2, (button.top + button.bottom) / 2};
                require(SendMessageW(window, WM_NCHITTEST, 0, MAKELPARAM(pt.x, pt.y)) == HTMAXBUTTON,
                    "Maximize button does not hit the native frame");
                ScreenToClient(container, &pt);
                LONG rect[4]{};
                auto bounds = symbol<bool(*)(HWND, uint32_t, LONG*)>(module, "getWindowCaptionBounds");
                require(bounds(window, 45, rect) && rect[0] <= pt.x && rect[1] <= pt.y &&
                    rect[0] + rect[2] > pt.x && rect[1] + rect[3] > pt.y, "Published bounds miss maximize");
                HRGN region = CreateRectRgn(0, 0, 0, 0);
                bool clipped = GetWindowRgn(container, region) != ERROR &&
                    !PtInRegion(region, pt.x, pt.y) && PtInRegion(region, 10, pt.y);
                DeleteObject(region);
                require(clipped, "Container must expose only the native caption controls");
            };
            checkCaption();
            SendMessageW(window, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
            require(IsZoomed(window), "Overlay did not maximize");
            checkCaption();
            SendMessageW(window, WM_SYSCOMMAND, SC_RESTORE, 0);
            checkCaption();
            remove(view);
            view = nullptr;
            SendMessageW(window, WM_CLOSE, 0, 0);
            window = nullptr;
            std::puts("PASS: native overlay caption remains accessible through the container");
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: %s\n", error.what()); status = 1;
        } catch (...) { std::fprintf(stderr, "FAIL: unexpected native exception\n"); status = 1; }
        if (view) remove(view);
        if (window && IsWindow(window)) SendMessageW(window, WM_CLOSE, 0, 0);
        stop();
    });
    loop("dev.electrobun.browser-regression", "Browser regression", "dev");
    worker.join();
    UnhookWindowsHookEx(keyboardState);
    SetKeyboardState(previousKeys);
    DestroyWindow(parent);
    return status;
}
