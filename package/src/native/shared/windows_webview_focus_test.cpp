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

using namespace electrobun;
using winrt::Windows::Data::Json::JsonObject;
static void require(bool value, const char* message) {
    if (!value) throw std::runtime_error(message);
}
template<class T> T symbol(HMODULE module, const char* name) {
    auto result = reinterpret_cast<T>(GetProcAddress(module, name));
    require(result != nullptr, name);
    return result;
}
static void until(const std::function<bool()>& predicate, const char* message, ULONGLONG timeout = 20000) {
    const auto deadline = GetTickCount64() + timeout;
    while (!predicate()) { require(GetTickCount64() < deadline, message); Sleep(20); }
}

// Run Win32 operations on the owning UI thread without using Electrobun's
// activateWindow/showWindow(..., true), which already explicitly focus a view
// and would conceal the WM_ACTIVATE regression. The scenarios inject no input.
constexpr UINT runOnUI = WM_APP + 73;
constexpr ULONG_PTR fixtureClick = 0x45424643;
static std::atomic<bool> fixtureReleased{false};
static LRESULT CALLBACK commandProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    if (message == WM_LBUTTONUP && GetMessageExtraInfo() == fixtureClick)
        fixtureReleased = true;
    if (message == runOnUI) {
        (*reinterpret_cast<const std::function<void()>*>(lParam))();
        return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}
static HWND commandWindow = nullptr;
static void onUI(const std::function<void()>& action) {
    SendMessageW(commandWindow, runOnUI, 0, reinterpret_cast<LPARAM>(&action));
}
// Explicit precondition for disposable hosted ARM64 Windows jobs only. No
// foreground grants, changes to system policy, or input to the WebView tests.
static bool hostedArmRunner() {
#if defined(_M_ARM64)
    auto matches = [](const wchar_t* name, const wchar_t* expected) {
        wchar_t text[64]{};
        const DWORD n = GetEnvironmentVariableW(name, text, 64);
        return n && n < 64 && std::wstring(text, n) == expected;
    };
    return matches(L"GITHUB_ACTIONS", L"true") && matches(L"RUNNER_ENVIRONMENT", L"github-hosted") &&
           matches(L"RUNNER_ARCH", L"ARM64") && matches(L"RUNNER_OS", L"Windows");
#else
    return false;
#endif
}

static bool idleDesktop() {
    DWORD session = 0;
    BOOL input = FALSE;
    USEROBJECTFLAGS flags{};
    GUITHREADINFO info{sizeof(info)};
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &session) || !session ||
        session != WTSGetActiveConsoleSessionId() ||
        !GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &flags, sizeof(flags), nullptr) ||
        !(flags.dwFlags & WSF_VISIBLE) ||
        !GetUserObjectInformationW(GetThreadDesktop(GetCurrentThreadId()), UOI_IO, &input, sizeof(input), nullptr) ||
        !input || GetSystemMetrics(SM_SWAPBUTTON) || !GetGUIThreadInfo(0, &info) ||
        info.hwndCapture || info.hwndMenuOwner || info.hwndMoveSize || GetCapture()) return false;
    for (int key : {VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_XBUTTON1, VK_XBUTTON2,
                    VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN}) {
        if (GetAsyncKeyState(key) & 0x8000) return false;
    }
    return true;
}

static bool ownsFixture() {
    DWORD owner = 0;
    return GetWindowThreadProcessId(commandWindow, &owner) == GetCurrentThreadId() &&
           owner == GetCurrentProcessId();
}

static const char* positionFixture(POINT& cursor) {
    if (!ownsFixture() || !idleDesktop() || !GetCursorPos(&cursor))
        return "Fixture requires an idle interactive console desktop";

    // The first ShowWindow can inherit SW_HIDE from Node. Use an undecorated
    // surface so a cursor at a monitor edge cannot land on a caption or frame.
    ShowWindow(commandWindow, SW_SHOWNOACTIVATE);
    if (!SetWindowPos(commandWindow, HWND_TOPMOST, cursor.x - 200, cursor.y - 150, 400, 300,
                      SWP_SHOWWINDOW | SWP_NOACTIVATE)) return "Position blank fixture";
    ShowWindow(commandWindow, SW_SHOWNOACTIVATE);
    UpdateWindow(commandWindow);
    SetForegroundWindow(commandWindow);
    return nullptr;
}

static const char* activateFixtureAt(POINT cursor, bool& clicked) {
    if (!ownsFixture()) return "Lost blank fixture ownership";
    if (!IsWindowVisible(commandWindow) || !IsWindowEnabled(commandWindow))
        return "Blank fixture hidden or disabled";
    if (GetForegroundWindow() == commandWindow) return nullptr;
    POINT current{}, client = cursor;
    RECT rect{};
    if (!GetClientRect(commandWindow, &rect) || !ScreenToClient(commandWindow, &client))
        return "Cannot inspect blank fixture geometry";
    if (!PtInRect(&rect, client)) {
        std::fprintf(stderr, "Fixture client=%ld,%ld size=%ldx%ld\n",
                     client.x, client.y, rect.right, rect.bottom);
        return "Pointer outside blank fixture client";
    }
    if (!idleDesktop()) return "Desktop no longer idle for fixture";
    if (!GetCursorPos(&current) || current.x != cursor.x || current.y != cursor.y)
        return "Pointer moved during fixture preparation";
    const HWND hit = WindowFromPoint(current);
    if (hit != commandWindow) {
        DWORD pid = 0;
        if (hit) GetWindowThreadProcessId(hit, &pid);
        std::fprintf(stderr, "Fixture hwnd=%p hit=%p hitPid=%lu client=%ld,%ld size=%ldx%ld topmost=%d\n",
                     commandWindow, hit, pid, client.x, client.y, rect.right, rect.bottom,
                     int((GetWindowLongPtrW(commandWindow, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0));
        return "Pointer does not hit blank fixture";
    }

    INPUT click[2]{};
    click[0].type = click[1].type = INPUT_MOUSE;
    click[0].mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
    click[1].mi.dwFlags = MOUSEEVENTF_LEFTUP;
    click[0].mi.dwExtraInfo = click[1].mi.dwExtraInfo = fixtureClick;
    const UINT sent = SendInput(2, click, sizeof(INPUT));
    if (sent == 1) {
        // Never repeat a press. Complete a partial insertion with only the
        // release before returning an error, keeping the helper in place.
        for (int attempt = 0; attempt < 3; ++attempt) {
            if (SendInput(1, click + 1, sizeof(INPUT)) == 1)
                return "Partial fixture click released";
        }
        return "Failed to release partial fixture click";
    }
    if (sent != 2) return "Incomplete fixture click";
    clicked = true;
    return nullptr;
}

static void establishForeground() {
    const char* error = "Fixture dispatcher unavailable";
    POINT cursor{};
    onUI([&] { error = positionFixture(cursor); });
    if (error) throw std::runtime_error(error);
    // Allow the UI thread to process its first show/paint and activation
    // before checking the final hit target in a separate dispatcher turn.
    Sleep(100);
    bool clicked = false;
    error = "Fixture dispatcher unavailable";
    onUI([&] { error = activateFixtureAt(cursor, clicked); });
    if (error) throw std::runtime_error(error);
    until([&] {
        return (!clicked || fixtureReleased.load()) && GetForegroundWindow() == commandWindow &&
               !(GetAsyncKeyState(VK_LBUTTON) & 0x8000);
    }, "Blank fixture did not receive activation and release", 3000);
    BOOL restored = FALSE;
    onUI([&] {
        const auto style = GetWindowLongPtrW(commandWindow, GWL_STYLE);
        if (ownsFixture() && SetWindowLongPtrW(commandWindow, GWL_STYLE, (style & ~WS_POPUP) | WS_OVERLAPPEDWINDOW))
            restored = SetWindowPos(commandWindow, HWND_NOTOPMOST, 510, 60, 300, 200,
                                    SWP_FRAMECHANGED | SWP_NOACTIVATE);
    });
    require(restored && GetForegroundWindow() == commandWindow, "Restore activated fixture position");
    std::printf("Hosted ARM64 fixture foreground established (click=%d)\n", int(fixtureReleased.load()));
}

static HWND keyboardFocus(HWND window) {
    GUITHREADINFO information{sizeof(information)};
    require(GetGUIThreadInfo(GetWindowThreadProcessId(window, nullptr), &information) != FALSE,
        "Read actual UI-thread keyboard focus");
    return information.hwndFocus;
}
static bool ownsFocus(HWND child, HWND window) {
    HWND focus = keyboardFocus(window);
    return focus == child || (child && IsChild(child, focus));
}
// Thread-local focus does not imply foreground access. Diagnose the actual
// desktop of the UI thread without switching desktops, attaching input queues
// or reading another window's title. A failed query is distinct from FALSE.
static void reportDesktop() {
    DWORD session = 0;
    const BOOL haveSession = ProcessIdToSessionId(GetCurrentProcessId(), &session);
    USEROBJECTFLAGS flags{};
    const BOOL haveFlags = GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS,
                                                     &flags, sizeof(flags), nullptr);
    const DWORD uiThread = GetWindowThreadProcessId(commandWindow, nullptr);
    const HDESK desktop = GetThreadDesktop(uiThread);
    BOOL receivesInput = FALSE;
    const BOOL haveInput = desktop && GetUserObjectInformationW(desktop, UOI_IO,
                                                                &receivesInput, sizeof(receivesInput), nullptr);
    const DWORD inputError = haveInput ? 0 : GetLastError();
    const HDESK input = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    const DWORD openError = input ? 0 : GetLastError();
    if (input) CloseDesktop(input);

    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    GetStartupInfoW(&startup);
    LASTINPUTINFO last{sizeof(last)};
    DWORD lockMs = 0;
    const bool haveLock = SystemParametersInfoW(SPI_GETFOREGROUNDLOCKTIMEOUT, 0, &lockMs, 0) &&
                          GetLastInputInfo(&last);
    HWND foreground = GetForegroundWindow();
    DWORD owner = 0;
    if (foreground) GetWindowThreadProcessId(foreground, &owner);
    std::fprintf(stderr, "Focus desktop: pid=%lu uiThread=%lu session=%lu consoleSession=%lu "
                "stationVisible=%d receivesInput=%d inputQueryError=%lu openInputDesktopError=%lu "
                "startupShow=%d foreground=%p foregroundPid=%lu shell=%d foregroundTimeoutExpired=%d\n",
                GetCurrentProcessId(), uiThread, haveSession ? session : MAXDWORD, WTSGetActiveConsoleSessionId(),
                haveFlags ? int((flags.dwFlags & WSF_VISIBLE) != 0) : -1, haveInput ? int(!!receivesInput) : -1,
                inputError, openError, (startup.dwFlags & STARTF_USESHOWWINDOW) ? int(startup.wShowWindow) : -1,
                foreground, owner, int(foreground && foreground == GetShellWindow()),
                haveLock ? int(GetTickCount() - last.dwTime >= lockMs) : -1);
}
static void activate(HWND window) {
    BOOL accepted = FALSE;
    HWND active = nullptr;
    onUI([&] {
        ShowWindow(window, SW_SHOWNOACTIVATE);
        accepted = SetForegroundWindow(window);
        SetActiveWindow(window);
        active = GetActiveWindow();
    });
    try {
        until([&] { return GetForegroundWindow() == window; },
            "Test requires an interactive desktop that allows test-window activation", 3000);
    } catch (...) {
        std::fprintf(stderr, "Activation failed: requested=%p visible=%d SetForegroundWindow=%d "
                             "threadActiveAfterRequest=%p\n", window, int(!!IsWindowVisible(window)),
                     int(!!accepted), active);
        reportDesktop();
        throw;
    }
}
// Native callbacks are a separate channel from the document focus probe.
static std::atomic<uint32_t> nativeFocused{0}, lastBlurred{0}, retiring{0};
static std::atomic<bool> badFocusEvent{false};
static void nativeEvent(uint32_t id, const char* name, const char* detail) {
    const std::string event(name);
    if (event != "webview-focus" && event != "webview-blur") return;
    if (id == retiring || !detail || *detail) badFocusEvent = true;
    if (event == "webview-focus") {
        nativeFocused = id;
    } else {
        lastBlurred = id;
        nativeFocused.compare_exchange_strong(id, 0);
    }
}
static std::atomic<uint32_t> documentReplyId{0};
static std::atomic<int> documentFocus{-1};
static void message(uint32_t id, const char* value) {
    if (std::string(value) == "focused" || std::string(value) == "blurred") {
        documentFocus = std::string(value) == "focused" ? 1 : 0;
        documentReplyId = id;
    }
}

int wmain(int argc, wchar_t** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    const bool localOnly = argc == 3 && std::wstring(argv[2]) == L"--local-siblings";
    const bool activateFixture = argc == 3 && std::wstring(argv[2]) == L"--activate-fixture";
    if (activateFixture && !hostedArmRunner()) {
        std::fprintf(stderr, "Fixture activation requires a GitHub-hosted Windows ARM64 runner\n");
        return 1;
    }
    require(argc == 2 || localOnly || activateFixture, "Pass the freshly built native wrapper DLL");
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
    auto focus = symbol<void(*)(void*)>(module, "webviewFocus");
    auto flags = symbol<void(*)(bool, bool)>(module, "setNextWebviewFlags");
    auto hold = symbol<bool(*)()>(module, "webview2TestHoldNextController");
    auto release = symbol<bool(*)(uint32_t)>(module, "webview2TestReleaseController");
    auto getState = symbol<bool(*)(uint32_t, char*, uint32_t)>(module, "webview2TestGetState");
    auto appActivate = symbol<void(*)(void*)>(module, "activateWindow");
    auto setHidden = symbol<void(*)(void*, bool)>(module, "webviewSetHidden");
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");

    WNDCLASSW controlClass{};
    controlClass.lpfnWndProc = commandProc;
    controlClass.hInstance = GetModuleHandleW(nullptr);
    controlClass.lpszClassName = L"ElectrobunFocusRegressionControl";
    require(RegisterClassW(&controlClass) != 0, "Register UI command window");
    commandWindow = CreateWindowExW(0, controlClass.lpszClassName, L"Focus regression helper",
        activateFixture ? WS_POPUP : WS_OVERLAPPEDWINDOW, 510, 60, 300, 200,
        nullptr, nullptr, controlClass.hInstance, nullptr);
    require(commandWindow != nullptr, "Create UI command window");
    HWND originalForeground = (localOnly || activateFixture) ? nullptr : GetForegroundWindow();
    if (!localOnly) reportDesktop();
    std::atomic<int> failures{0};
    std::thread worker([&] {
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
            if (activateFixture) establishForeground();
            auto state = [&](uint32_t id) {
                char buffer[4096]{};
                require(getState(id, buffer, sizeof(buffer)), "Inspect real WebView2 controller");
                return JsonObject::Parse(winrt::to_hstring(buffer));
            };
            auto ready = [&](uint32_t id) {
                until([&] { return state(id).GetNamedBoolean(L"ready"); }, "WebView2 controller did not initialize");
                auto value = state(id);
                require(value.GetNamedBoolean(L"childOwned"), "Controller must own a real native child");
                return reinterpret_cast<HWND>(std::stoull(std::wstring(value.GetNamedString(L"childHwnd")), nullptr, 16));
            };
            auto assertFocused = [&](void* view, uint32_t id, HWND child, HWND host, const char* error) {
                until([&] { return ownsFocus(child, host); }, error, 2000);
                until([&] { return nativeFocused == id; }, "Missing native webview-focus event", 2000);
                // WebView2 propagates native focus to the renderer asynchronously.
                // Wait for that real document state, with one probe in flight.
                until([&] {
                    documentReplyId = 0;
                    documentFocus = -1;
                    evaluate(view, "chrome.webview.hostObjects.sync.eventBridge.postMessage(document.hasFocus() ? 'focused' : 'blurred')");
                    until([&] { return documentReplyId == id; }, "WebView2 document focus probe did not reply");
                    return documentFocus == 1;
                }, "Native focus did not reach the real WebView2 document", 3000);
            };
            uint32_t nextId = 701;
            auto test = [&](const char* name, const std::function<void(HWND, std::vector<void*>&)>& action) {
                HWND host = nullptr;
                std::vector<void*> views;
                try {
                    host = create(nextId++, 70, 70, 400, 300, 0, "default", false, 0, 0,
                        nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
                    require(host != nullptr, "Create real Electrobun host window");
                    action(host, views);
                    std::printf("PASS: %s\n", name);
                } catch (const std::exception& error) {
                    std::fprintf(stderr, "FAIL: %s: %s (foreground=%p focus=%p host=%p)\n",
                        name, error.what(), GetForegroundWindow(), host ? keyboardFocus(host) : nullptr, host);
                    ++failures;
                } catch (...) {
                    std::fprintf(stderr, "FAIL: %s: unexpected native exception\n", name);
                    ++failures;
                }
                release(0);
                for (auto view : views) remove(view);
                if (host && IsWindow(host)) SendMessageW(host, WM_CLOSE, 0, 0);
            };
            auto newView = [&](HWND host, std::vector<void*>& views, uint32_t id) {
                void* view = init(id, host, "native", "about:blank", 0, 0, 360, 220, false,
                    "persist:focus-regression", nullptr, nativeEvent, message, nullptr, nullptr,
                    "", "", "", false, true);
                require(view != nullptr, "Create real WebView2 view");
                views.push_back(view);
                return view;
            };
            auto finishHeld = [&](uint32_t id) {
                require(state(id).GetNamedBoolean(L"held"), "Controller creation must really be deferred");
                until([&] { return release(id); }, "Deferred WebView2 environment did not become ready");
                return ready(id);
            };

            if (localOnly) {
                // A PTY process can own thread-local keyboard focus without
                // becoming the foreground application. Do not request desktop
                // activation. These are real controller callbacks, independent
                // of the separate interactive document/activation suite.
                test("Local WebView2 sibling native focus, blur and retirement", [&](HWND host, auto& views) {
                    onUI([&] {
                        ShowWindow(host, SW_SHOWNOACTIVATE);
                        SetFocus(host);
                    });
                    const auto firstId = nextId++, secondId = nextId++;
                    void* first = newView(host, views, firstId);
                    const HWND firstChild = ready(firstId);
                    void* second = newView(host, views, secondId);
                    const HWND secondChild = ready(secondId);
                    require(firstChild != secondChild, "Controllers must have distinct children");
                    auto enter = [&](void* view, uint32_t id, HWND child) {
                        focus(view);
                        until([&] { return ownsFocus(child, host); }, "Controller did not take local keyboard focus", 5000);
                        until([&] { return nativeFocused == id; }, "No native focus for locally focused controller", 5000);
                        std::printf("Local focus reached controller %u\n", id);
                    };
                    enter(first, firstId, firstChild);
                    lastBlurred = 0;
                    enter(second, secondId, secondChild);
                    until([&] { return lastBlurred == firstId; }, "Switch did not blur first sibling", 5000);
                    enter(first, firstId, firstChild);
                    until([&] { return lastBlurred == secondId; }, "Return did not blur second sibling", 5000);
                    retiring = firstId;
                    remove(first);
                    views.erase(views.begin());
                    enter(second, secondId, secondChild);
                    require(!badFocusEvent, "Unexpected native focus detail or callback from retired sibling");
                });
                stop();
                return;
            }

            test("Win32 reactivation restores real WebView2 keyboard and document focus", [&](HWND host, auto& views) {
                const auto id = nextId++;
                void* view = newView(host, views, id);
                const HWND child = ready(id);
                activate(host);
                appActivate(host); // Establish initial focus using the already-working explicit API.
                assertFocused(view, id, child, host, "Explicit activation must initially focus WebView2");
                activate(commandWindow);
                require(!ownsFocus(child, host), "Helper activation must remove WebView2 focus");
                until([&] { return nativeFocused == 0 && lastBlurred == id; }, "Missing native webview-blur event", 2000);
                activate(host); // The OS sends WM_ACTIVATE; no Electrobun activation API here.
                assertFocused(view, id, child, host, "OS reactivation left keyboard focus on the top-level HWND");
                // Exercise the click-activation message variant without moving
                // the user's mouse or injecting a click into their desktop.
                onUI([&] {
                    SetFocus(host);
                    SendMessageW(host, WM_ACTIVATE, MAKEWPARAM(WA_CLICKACTIVE, FALSE),
                        reinterpret_cast<LPARAM>(commandWindow));
                });
                assertFocused(view, id, child, host, "Click activation left keyboard focus on the host");
            });
            test("Deferred foreground controller receives real WebView2 keyboard and document focus", [&](HWND host, auto& views) {
                activate(host);
                require(keyboardFocus(host) == host, "Empty host must initially own keyboard focus");
                require(hold(), "Arm deferred controller");
                const auto id = nextId++;
                void* view = newView(host, views, id);
                const HWND child = finishHeld(id);
                assertFocused(view, id, child, host, "Foreground controller completion left keyboard focus on the host");
            });
            test("Deferred background and hidden hosts preserve the foreground window", [&](HWND host, auto& views) {
                activate(commandWindow);
                const HWND before = keyboardFocus(commandWindow);
                for (bool visible : {false, true}) {
                    onUI([&] { ShowWindow(host, visible ? SW_SHOWNOACTIVATE : SW_HIDE); });
                    require(hold(), "Arm background deferred controller");
                    const auto id = nextId++;
                    newView(host, views, id);
                    finishHeld(id);
                    require(GetForegroundWindow() == commandWindow && keyboardFocus(commandWindow) == before,
                        "Background or hidden controller stole foreground keyboard focus");
                }
                onUI([&] { ShowWindow(host, SW_MINIMIZE); });
                activate(commandWindow);
                require(IsIconic(host), "Host must really be minimized");
                require(hold(), "Arm minimized deferred controller");
                const auto id = nextId++;
                newView(host, views, id);
                finishHeld(id);
                require(GetForegroundWindow() == commandWindow && keyboardFocus(commandWindow) == before && IsIconic(host),
                    "Minimized controller changed foreground keyboard focus or restored its host");
            });
            test("Deferred hidden and passthrough views preserve host keyboard focus", [&](HWND host, auto& views) {
                activate(host);
                for (bool hidden : {true, false}) {
                    require(hold(), "Arm noninteractive deferred controller");
                    flags(hidden, !hidden);
                    const auto id = nextId++;
                    newView(host, views, id);
                    finishHeld(id);
                    require(keyboardFocus(host) == host, "Noninteractive controller stole keyboard focus");
                }
            });
            test("Deferred sibling creation and reactivation preserve the focused WebView2 document", [&](HWND host, auto& views) {
                const auto firstId = nextId++;
                void* first = newView(host, views, firstId);
                const HWND firstChild = ready(firstId);
                activate(host);
                appActivate(host);
                assertFocused(first, firstId, firstChild, host, "Focus first sibling");
                require(hold(), "Arm sibling deferred controller");
                const auto secondId = nextId++;
                void* second = newView(host, views, secondId);
                const HWND secondChild = finishHeld(secondId);
                assertFocused(first, firstId, firstChild, host, "New sibling stole an existing WebView2's focus");
                activate(commandWindow);
                activate(host);
                assertFocused(first, firstId, firstChild, host, "Reactivation forgot the previously focused lower sibling");
                lastBlurred = 0;
                focus(second);
                assertFocused(second, secondId, secondChild, host, "Focus second sibling");
                until([&] { return lastBlurred == firstId; }, "Sibling switch must blur the first view", 2000);
            });
            test("Deferred controller preserves focused native child controls", [&](HWND host, auto& views) {
                activate(host);
                HWND edit = nullptr;
                onUI([&] {
                    edit = CreateWindowExW(0, L"EDIT", L"native focus sentinel", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                        0, 230, 250, 24, host, nullptr, GetModuleHandleW(nullptr), nullptr);
                    SetFocus(edit);
                });
                require(edit && keyboardFocus(host) == edit, "Focus native child sentinel");
                require(hold(), "Arm native-sibling deferred controller");
                const auto id = nextId++;
                newView(host, views, id);
                finishHeld(id);
                require(keyboardFocus(host) == edit, "New controller stole a native child control's focus");
            });
            test("Reactivation skips a hidden top sibling", [&](HWND host, auto& views) {
                const auto firstId = nextId++;
                void* first = newView(host, views, firstId);
                const HWND firstChild = ready(firstId);
                const auto secondId = nextId++;
                void* second = newView(host, views, secondId);
                const HWND secondChild = ready(secondId);
                activate(host);
                appActivate(host);
                assertFocused(second, secondId, secondChild, host, "Focus the top sibling before hiding it");
                setHidden(second, true);
                require(!state(secondId).GetNamedBoolean(L"visible"), "Top sibling must actually be hidden");
                activate(commandWindow);
                activate(host);
                assertFocused(first, firstId, firstChild, host, "Reactivation failed to select the visible sibling");
                // A remembered view must also be cleared when it is removed.
                // Keep the hidden sibling alive so the container survives.
                retiring = firstId;
                remove(first);
                views.erase(views.begin());
                activate(commandWindow);
                activate(host);
                require(keyboardFocus(host) == host, "Removed or hidden sibling received keyboard focus");
                require(!badFocusEvent, "Unexpected native focus detail or event from a retired view");
            });
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: focus test setup: %s\n", error.what());
            ++failures;
        } catch (...) {
            std::fprintf(stderr, "FAIL: unexpected focus test setup exception\n");
            ++failures;
        }
        onUI([&] {
            ShowWindow(commandWindow, SW_HIDE);
            if (IsWindow(originalForeground)) SetForegroundWindow(originalForeground);
        });
        stop();
    });
    loop("dev.electrobun.focus-regression", "WebView2 focus regression", "dev");
    worker.join();
    DestroyWindow(commandWindow);
    return failures == 0 ? 0 : 1;
}
