#include <Windows.h>
#include <winrt/Windows.Data.Json.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <string>
#include <thread>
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

int wmain(int argc, wchar_t** argv) {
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
    require(argc == 2, "Pass the freshly built native wrapper DLL");
    HMODULE module = LoadLibraryW(argv[1]);
    require(module != nullptr, "Load native wrapper");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    using Init = void*(*)(uint32_t, void*, const char*, const char*, double, double, double, double,
        bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
        HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
    auto init = symbol<Init>(module, "initWebview");
    auto remove = symbol<void(*)(void*)>(module, "webviewRemove");
    auto evaluate = symbol<void(*)(void*, const char*)>(module, "evaluateJavaScriptWithNoCompletion");
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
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
                    // The HWND is visible before the dispatcher starts pumping messages.
                    if (owner == GetCurrentProcessId()) {
                        return SendMessageTimeoutW(found, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 1000, nullptr) != 0;
                    }
                }
                return false;
            }, "Native dispatcher did not initialize");
            // Use a framework window so WM_DESTROY releases the view container
            // before the event loop exits and static objects are destroyed.
            window = create(41, 0, 0, 400, 300, 0, "default", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(window != nullptr, "Create hidden parent");
            view = init(41, window, "native", initialUrl, 0, 0, 100, 100, false,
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
            remove(view);
            view = nullptr;
            SendMessageW(window, WM_CLOSE, 0, 0);
            window = nullptr;
            std::puts("PASS: Ctrl-held host navigation and real WebView2 popup routing");

            window = create(42, 50, 50, 400, 300, 0, "hiddenInset", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(window != nullptr, "Create hiddenInset window");
            SendMessageW(window, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
            until([&] { return IsZoomed(window) != FALSE; }, "Window did not maximize");
            RECT client; GetClientRect(window, &client);
            MapWindowPoints(window, nullptr, reinterpret_cast<POINT*>(&client), 2);
            MONITORINFO monitor{sizeof(MONITORINFO)};
            GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor);
            require(client.left >= monitor.rcWork.left && client.top >= monitor.rcWork.top &&
                client.right <= monitor.rcWork.right && client.bottom <= monitor.rcWork.bottom,
                "Maximized hiddenInset client extends behind the taskbar");
            require((GetWindowLongPtrW(window, GWL_STYLE) & (WS_MAXIMIZEBOX | WS_MINIMIZEBOX | WS_SYSMENU)) ==
                (WS_MAXIMIZEBOX | WS_MINIMIZEBOX | WS_SYSMENU), "Missing standard frame capabilities");
            SendMessageW(window, WM_CLOSE, 0, 0);
            window = nullptr;
            std::puts("PASS: real hiddenInset maximization respects monitor work area");

            window = create(43, 50, 50, 500, 300, 0, "overlay", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(window != nullptr, "Create overlay window");
            auto show = symbol<void(*)(void*, bool)>(module, "showWindow");
            show(window, false);
            until([&] { return IsWindowVisible(window) != FALSE; }, "Overlay did not show");
            view = init(43, window, "native", "about:blank", 0, 0, 500, 300, true,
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
    return status;
}
