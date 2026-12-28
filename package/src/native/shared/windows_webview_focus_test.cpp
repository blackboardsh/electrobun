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
// and would conceal the WM_ACTIVATE regression. No desktop input is injected.
constexpr UINT runOnUI = WM_APP + 73;
static LRESULT CALLBACK commandProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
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
static std::atomic<uint32_t> loadedId{}, selectedId{}, cancelledId{}, statusId{}, focusedId{}, findUiId{};
static void message(uint32_t id, const char* value) {
    std::string observation(value);
    if(observation=="probe ready")loadedId=id;
    if(observation=="probe selection 5")selectedId=id;
    if(observation.ends_with(" find true"))cancelledId=id;
    if(observation=="probe search true")findUiId=id;
    if(observation=="probe afterFindFocus true")focusedId=id;
    if(observation.starts_with("probe afterFindFocus "))statusId=id;
    if (std::string(value).starts_with("probe")) std::printf("%u %s\n", id, value);
    if (std::string(value) == "focused" || std::string(value) == "blurred") {
        documentFocus = std::string(value) == "focused" ? 1 : 0;
        documentReplyId = id;
    }
}

int wmain(int argc, wchar_t** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    const bool localOnly = argc == 3 && std::wstring(argv[2]) == L"--local-siblings";
    require(argc == 2 || localOnly, "Pass the freshly built native wrapper DLL [--local-siblings]");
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
        WS_OVERLAPPEDWINDOW, 510, 60, 300, 200, nullptr, nullptr, controlClass.hInstance, nullptr);
    require(commandWindow != nullptr, "Create UI command window");
    HWND originalForeground = localOnly ? nullptr : GetForegroundWindow();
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

            auto setMenu = symbol<void(*)(const char*, StatusItemHandler)>(module, "setApplicationMenu");
            auto press = [&](HWND host, WORD key) {
                require(host == GetForegroundWindow(), "Only type within foreground test host");
                INPUT inputs[4]{};
                for (unsigned i=0;i<4;i++) {
                    inputs[i].type = INPUT_KEYBOARD;
                    inputs[i].ki.wVk = i==0 || i==3 ? VK_CONTROL : key;
                    if (i>=2) inputs[i].ki.dwFlags = KEYEVENTF_KEYUP;
                }
                require(SendInput(4, inputs, sizeof(INPUT))==4,"Test keyboard input");
            };
            auto load = symbol<void(*)(void*, const char*)>(module,"loadHTMLInWebView");
            for (int mode : {0,1,2,3,4}) {
                test("Real WebView2 editor shortcut delivery", [&](HWND host, auto& views) {
                    if (mode==4) setMenu(R"([{"label":"Edit","submenu":[{"label":"Find","action":"editor-find","accelerator":"Ctrl+F"}]}])",
                       +[](uint32_t, const char* value){ std::printf("menu callback %s\n", value); });
                    require(hold(),"Defer controller until first document has been queued");
                    const auto id = nextId++;
                    std::printf("Scenario %d, editor %u\n",mode,id);
                    void* view = newView(host, views, id);
                    std::string editor = "<!doctype html><meta charset=utf-8><script>const mode=" + std::to_string(mode) + R"js(;
const send = value => chrome.webview.hostObjects.sync.eventBridge.postMessage('probe '+value);
const bind = (w, name) => w.addEventListener('keydown', e => {
    send(name+' keydown '+e.key+' '+e.ctrlKey+' '+e.isTrusted);
    if (!e.ctrlKey || e.altKey || e.shiftKey || e.metaKey || e.key.toLowerCase() !== 'f') return;
    if (mode !== 0 && !e.isComposing) {
        e.preventDefault();
        const input = w.document.getElementById("editor-find");
        input.hidden = false;
        input.focus();
        input.select();
    }
    send(name+' find '+e.defaultPrevented);
}, { capture: true });
bind(window, 'top');
window.addEventListener('load', () => {
    let doc = document;
    if(mode===2 || mode===3) {
        const child = document.querySelector('iframe').contentWindow;
        if (mode===3) bind(child, 'child');
        doc = child.document;
    }
    const editor = doc.querySelector('textarea');
    editor.focus();
    const search = doc.createElement('input');
    search.hidden = true;
    search.id = 'editor-find';
    search.value = 'hello';
    doc.body.prepend(search);
    window.reportSearch = () => send('search '+(doc.activeElement === search && doc.hasFocus() && !search.hidden && search.selectionStart === 0 && search.selectionEnd === search.value.length));
    window.reportSelection = () => send('selection '+editor.selectionEnd);
    send(navigator.userAgent);
    send('ready');
});
</script><textarea>hello</textarea><iframe srcdoc="<textarea>hello</textarea>"></iframe>)js";
                    load(view,editor.c_str());
                    const HWND child = finishHeld(id);
                    activate(host);
                    appActivate(host);
                    until([&]{return loadedId==id;},"Editor first document never loaded");
                    assertFocused(view, id, child, host, "Expected foreground editor");
                    press(host,'A');
                    Sleep(320);
                    evaluate(view, "reportSelection()");
                    until([&]{ return selectedId==id; },"Ctrl+A must select all five characters");
                    press(host,'F');
                    Sleep(710);
                    evaluate(view,"reportSearch();chrome.webview.hostObjects.sync.eventBridge.postMessage('probe afterFindFocus '+document.hasFocus())");
                    until([&]{return statusId==id;},"Expected focus result");
                    if (mode==1 || mode==3 || mode==4) {
                        require(cancelledId==id,"Expected trusted Ctrl+F to be cancelled in editor");
                        require(focusedId==id,"Expected page to retain focus");
                        require(findUiId==id,"Expected visible editor search box to be focused with its contents selected");
                    }
                });
            }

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
