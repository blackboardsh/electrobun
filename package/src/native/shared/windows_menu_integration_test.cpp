#include <Windows.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include "callbacks.h"
#include "../win/display_observer.h"
#include "../win/window_controls.h"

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
    const auto deadline = GetTickCount64() + 15000;
    while (!predicate()) { require(GetTickCount64() < deadline, message); Sleep(5); }
}
static std::mutex callbackMutex;
static unsigned callbacks = 0;
static std::string lastAction;
static uint32_t lastOwner = 0;
static void selected(uint32_t owner, const char* action) {
    std::lock_guard<std::mutex> lock(callbackMutex);
    lastOwner = owner;
    lastAction = action;
    ++callbacks;
}
static unsigned callbackCount() {
    std::lock_guard<std::mutex> lock(callbackMutex);
    return callbacks;
}
static void expectAction(unsigned before, const std::string& action, uint32_t owner = 0) {
    std::lock_guard<std::mutex> lock(callbackMutex);
    require(callbacks == before + 1, "Expected exactly one menu callback");
    require(lastOwner == owner && lastAction == action, "Menu dispatched a stale or wrong action");
}
static std::string action(int generation, int item) {
    return std::to_string(generation) + ":" + std::to_string(item);
}
static std::string menuJson(int generation) {
    std::string json = "[{\"label\":\"Actions\",\"submenu\":[";
    for (int item = 0; item < 16; ++item) {
        if (item) json += ',';
        json += "{\"label\":\"Action " + std::to_string(item) + "\",\"action\":\"" + action(generation, item) + "\"";
        if (item == 0) json += ",\"accelerator\":\"F6\"";
        json += '}';
    }
    return json + "]}]";
}
static HMENU submenu(HWND window) {
    HMENU bar = GetMenu(window);
    require(bar && IsMenu(bar), "Window has no valid menu bar");
    HMENU popup = GetSubMenu(bar, 0);
    require(popup && GetMenuItemCount(popup) == 16, "Expected 16 native menu commands");
    MENUINFO info{sizeof(MENUINFO)};
    info.fMask = MIM_STYLE;
    require(GetMenuInfo(popup, &info) && (info.dwStyle & MNS_NOTIFYBYPOS), "Native menu must dispatch by position");
    return popup;
}

// Drive the real modal TrackPopupMenu loop. Queue keyboard input only on
// this process's new Win32 menu window, never on the desktop input stream.
enum class Choice { First, Nested, Cancel };
static std::atomic<Choice> choice;
static std::atomic<unsigned> opened;
static LRESULT CALLBACK popupHook(int code, WPARAM window, LPARAM detail) {
    if (code == HCBT_CREATEWND) {
        HWND popup = reinterpret_cast<HWND>(window);
        if (GetClassLongPtrW(popup, GCW_ATOM) == 32768 && ++opened == 1) {
            // HCBT_CREATEWND runs before the popup starts tracking. Post
            // keys from its own modal loop once it is visible. Destroying
            // the popup also cancels its timer if tracking ended early.
            SetTimer(popup, 113, 120, [](HWND menu, UINT, UINT_PTR id, DWORD) {
                if (!IsWindowVisible(menu)) return;
                KillTimer(menu, id);
                auto key = [menu](WPARAM vk) { PostMessageW(menu, WM_KEYDOWN, vk, 1); };
                if (choice == Choice::Cancel) {
                    key(VK_ESCAPE);
                    return;
                }
                // Home can leave the first item unselected on Windows 11.
                key(VK_DOWN);
                if (choice == Choice::Nested) {
                    key(VK_DOWN);
                    key(VK_RIGHT);
                    key(VK_DOWN);
                }
                key(VK_RETURN);
            });
        }
    }
    return CallNextHookEx(nullptr, code, window, detail);
}

static void exercisePopup(HWND window, uint32_t owner, const std::function<void()>& open) {
    for (auto selection : {Choice::First, Choice::Nested, Choice::Cancel}) {
        const auto before = callbackCount();
        choice = selection;
        opened = 0;
        HHOOK hook = SetWindowsHookExW(WH_CBT, popupHook, nullptr, GetWindowThreadProcessId(window, nullptr));
        require(hook != nullptr, "Install native popup keyboard driver");
        open();
        UnhookWindowsHookEx(hook);
        require(opened >= 1, "Native popup did not open");
        if (selection == Choice::Cancel) require(callbackCount() == before, "Cancel dispatched a command");
        else expectAction(before, selection == Choice::First ? "first" : "nested", owner);
    }
}

static void testPopupRouting(HMODULE module, HWND window) {
    constexpr auto json = R"([{"label":"First","action":"first"},{"label":"More","submenu":[{"label":"Nested","action":"nested"}]}])";
    auto show = symbol<void(*)(void*, bool)>(module, "showWindow");
    auto hide = symbol<void(*)(void*)>(module, "hideWindow");
    auto context = symbol<void(*)(const char*, StatusItemHandler)>(module, "showContextMenu");
    show(window, true);
    until([&] { return GetForegroundWindow() == window; }, "Context menu window did not gain focus");
    exercisePopup(window, 0, [&] { context(json, selected); });
    hide(window);
    std::puts("PASS: Windows context popup first, nested and cancel");

    auto create = symbol<void*(*)(uint32_t, const char*, const char*, bool, uint32_t, uint32_t, StatusItemHandler)>(
        module, "createTray");
    auto set = symbol<void(*)(void*, const char*)>(module, "setTrayMenu");
    auto remove = symbol<void(*)(void*)>(module, "removeTray");
    void* tray = create(803, "Popup test", "", false, 16, 16, selected);
    require(tray != nullptr, "Create tray icon on the Windows desktop");
    set(tray, json);
    HWND receiver = nullptr;
    while ((receiver = FindWindowExW(HWND_MESSAGE, receiver, L"TrayWindowClass", nullptr))) {
        if (GetWindowThreadProcessId(receiver, nullptr) == GetWindowThreadProcessId(window, nullptr)) break;
    }
    require(receiver != nullptr, "Missing tray event receiver");
    exercisePopup(receiver, 803, [&] {
        SendMessageW(receiver, WM_USER + 100, 803, WM_RBUTTONUP);
    });
    remove(tray);
    std::puts("PASS: Windows tray popup first, nested and cancel");
}

static std::atomic<unsigned> displayWakes{0};
static void displayChanged() { ++displayWakes; }

static HWND displayObserverWindow() {
    HWND found = nullptr;
    while ((found = FindWindowExW(nullptr, found, L"ElectrobunDisplayObserver", nullptr))) {
        DWORD process = 0;
        GetWindowThreadProcessId(found, &process);
        if (process == GetCurrentProcessId()) return found;
    }
    return nullptr;
}

static void testDisplaySubscription(HMODULE module) {
    WindowsLogicalMonitor first{}, second{};
    first.handle = reinterpret_cast<HMONITOR>(1);
    second.handle = reinterpret_cast<HMONITOR>(2);
    const std::vector<WindowsLogicalMonitor> original{first, second};
    require(DisplayObserver::sameLayout(original, {second, first}), "Monitor reordering is not a change");
    require(!DisplayObserver::sameLayout(original, {first}), "Monitor removal was missed");
    second.dpi = 144;
    require(!DisplayObserver::sameLayout(original, {first, second}), "Monitor scale change was missed");
    second.dpi = 96;
    second.physicalWorkArea.left = 60;
    require(!DisplayObserver::sameLayout(original, {first, second}), "Work area change was missed");

    auto listen = symbol<uint32_t(*)(void(*)())>(module, "setDisplayChangeHandler");
    auto release = symbol<void(*)(const char*)>(module, "freeDisplayJSON");
    require(!displayObserverWindow(), "Unsubscribed app allocated a display observer");
    for (int i = 0; i < 2; ++i) {
        require(listen(displayChanged) == 0, "Subscribe to desktop changes");
        HWND observer = displayObserverWindow();
        require(observer && !IsWindowVisible(observer), "Missing invisible desktop observer");
        SendMessageW(observer, WM_DISPLAYCHANGE, 0, 0);
        require(listen(displayChanged) == 0, "Reinstall display observer");
        require(displayWakes.load() == 0, "Unchanged topology emitted a wake");
        require(listen(nullptr) == 0 && listen(nullptr) == 0, "Idempotent display detach");
        require(!displayObserverWindow(), "Display observer leaked a window");
    }
    release(nullptr);
    for (const char* name : {"getAllDisplays", "getPrimaryDisplay"}) {
        const char* value = symbol<const char*(*)()>(module, name)();
        require(value && value[0], "Display query returned no data");
        release(value);
    }
}

using SetOwner = uint32_t(*)(void*, uint32_t, void*, uint32_t, bool);
static void testWindowControls(HMODULE module, HWND first, HWND second) {
    MINMAXINFO track{};
    ContentLimits{200,100,400,300}.apply(track, 144, 16, 32);
    require(track.ptMinTrackSize.x == 316 && track.ptMinTrackSize.y == 182 &&
            track.ptMaxTrackSize.x == 616 && track.ptMaxTrackSize.y == 482, "DPI scaling includes frame once");
    auto limits = symbol<uint32_t(*)(void*, uint32_t, double, double, double, double)>(module,
        "electrobunNativeSetWindowContentLimits");
    auto resizable = symbol<uint32_t(*)(void*, uint32_t, bool)>(module, "electrobunNativeSetWindowResizable");
    auto parent = symbol<SetOwner>(module, "electrobunNativeSetWindowParent");
    auto content = symbol<void(*)(void*, double*, double*)>(module, "getWindowContentSize");
    auto show = symbol<void(*)(void*, bool)>(module, "showWindow");
    auto hide = symbol<void(*)(void*)>(module, "hideWindow");
    require(limits(first, 802, 0, 0, 0, 0) == 6 && resizable(first, 802, false) == 6 &&
            parent(second, 802, first, 802, true) == 6, "Stale ID reached a live HWND");
    require(limits(first, 801, 480, 280, 400, 440) == 5, "Invalid size interval accepted");
    require(limits(first, 801, 480, 280, 640, 440) == 0, "Apply client limits");
    double width = 0, height = 0;
    content(first, &width, &height);
    require(width >= 480 && width < 481 && height >= 280 && height < 281, "Minimum content excludes decorations");
    require(limits(first, 801, 0, 0, 400, 240) == 0, "Change maximum content bounds");
    content(first, &width, &height);
    require(width >= 400 && width < 401 && height >= 240 && height < 241, "Maximum client limits");
    require(limits(first, 801, 0, 0, 0, 0) == 0, "Clear client limits");
    require(resizable(first, 801, false) == 0 && !(GetWindowLongW(first, GWL_STYLE) & WS_THICKFRAME), "Disable resizing");
    require(resizable(first, 801, true) == 0 && (GetWindowLongW(first, GWL_STYLE) & WS_THICKFRAME), "Enable resizing");
    require(parent(second, 802, first, 801, true) == 0 && GetWindow(second, GW_OWNER) == first,
        "Set modal owner");
    require(!IsWindowVisible(second) && IsWindowEnabled(first), "Hidden modal blocked parent");
    SetWindowPos(second, nullptr, -30000, -30000, 0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOZORDER);
    show(second, false);
    require(IsWindowVisible(second) && !IsWindowEnabled(first), "Visible modal left parent enabled");
    hide(second);
    require(IsWindowEnabled(first), "Hiding modal left parent disabled");
    show(second, false);
    require(parent(second, 802, nullptr, 0, false) == 0 &&
        IsWindowEnabled(first) && !GetWindow(second, GW_OWNER), "Detach did not restore parent");
    hide(second);
    require(parent(second, 802, first, 801, false) == 0 && IsWindowEnabled(first), "Nonmodal owner");
    std::puts("PASS: client size limits, runtime resizing and modal ownership");
}

int wmain(int argc, wchar_t** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    require(argc == 2, "Pass the freshly built native wrapper DLL");
    HMODULE module = LoadLibraryW(argv[1]);
    require(module != nullptr, "Load native wrapper");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    auto setMenu = symbol<void(*)(const char*, StatusItemHandler)>(module, "setApplicationMenu");
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
    std::atomic<int> status{0};
    std::thread worker([&] {
        HWND first = nullptr, second = nullptr;
        try {
            until([] {
                HWND found = nullptr;
                while ((found = FindWindowExW(HWND_MESSAGE, found, L"MessageWindowClass", nullptr))) {
                    DWORD owner = 0; GetWindowThreadProcessId(found, &owner);
                    if (owner == GetCurrentProcessId()) return true;
                }
                return false;
            }, "Native dispatcher did not initialize");
            testDisplaySubscription(module);
            first = create(801, 0, 0, 320, 240, 0, "default", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(first != nullptr && !IsWindowVisible(first), "Create hidden native menu window");
            testPopupRouting(module, first);
            setMenu(menuJson(0).c_str(), selected);
            second = create(802, 0, 0, 320, 240, 0, "default", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(second != nullptr && GetMenu(first) == GetMenu(second), "New window must share application menu");
            const DWORD initialObjects = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
            const UINT firstId = GetMenuItemID(submenu(first), 0);
            for (int generation = 1; generation <= 4100; ++generation) {
                setMenu(menuJson(generation).c_str(), selected);
                require(GetMenu(first) == GetMenu(second), "Replacement must rebind every window");
                HMENU popup = submenu(first);
                for (int item = 0; item < 16; ++item) {
                    const UINT id = GetMenuItemID(popup, item);
                    require(id > 0 && id <= 0xffff, "Menu command exceeded the 16-bit Win32 range");
                }
                require(GetMenuItemID(popup, 0) == firstId, "Rebuild must reuse owner-local command range");
                const int item = generation % 16;
                const unsigned before = callbackCount();
                SendMessageW(first, WM_MENUCOMMAND, item, reinterpret_cast<LPARAM>(popup));
                expectAction(before, action(generation, item));
            }
            const DWORD finalObjects = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
            require(finalObjects <= initialObjects + 16, "Native menu handles grew with each rebuild");
            std::puts("PASS: 65,600 native command allocations retain 16-bit routing and bounded handles");

            HMENU retainedPopup = submenu(first);
            SendMessageW(first, WM_ENTERMENULOOP, FALSE, 0);
            setMenu(menuJson(4101).c_str(), selected);
            require(IsMenu(retainedPopup), "Open menu generation was destroyed during replacement");
            unsigned before = callbackCount();
            SendMessageW(first, WM_MENUCOMMAND, 0, reinterpret_cast<LPARAM>(retainedPopup));
            expectAction(before, action(4100, 0));
            HMENU currentPopup = submenu(second);
            before = callbackCount();
            SendMessageW(second, WM_MENUCOMMAND, 0, reinterpret_cast<LPARAM>(currentPopup));
            expectAction(before, action(4101, 0));
            SendMessageW(first, WM_EXITMENULOOP, FALSE, 0);
            until([&] { return !IsMenu(retainedPopup); }, "Retired menu generation was not released");
            std::puts("PASS: retained menu generation routes its original action during replacement");

            const UINT command = GetMenuItemID(currentPopup, 0);
            before = callbackCount();
            SendMessageW(second, WM_COMMAND, MAKEWPARAM(command, 0), 0);
            SendMessageW(second, WM_COMMAND, MAKEWPARAM(command, 1), reinterpret_cast<LPARAM>(second));
            require(callbackCount() == before, "Unscoped command or control notification reached the menu handler");
            SendMessageW(second, WM_COMMAND, MAKEWPARAM(command, 1), 0);
            expectAction(before, action(4101, 0));
            before = callbackCount();
            SendMessageW(second, WM_COMMAND, MAKEWPARAM(command, 1), 0);
            expectAction(before, action(4101, 0));
            auto autoHide = symbol<void(*)(bool)>(module, "setApplicationMenuAutoHide");
            autoHide(true);
            require(!GetMenu(first) && !GetMenu(second), "Menu bars still attached");
            before = callbackCount();
            SendMessageW(second, WM_COMMAND, MAKEWPARAM(command, 1), 0);
            expectAction(before, action(4101, 0));
            setMenu(menuJson(4101).c_str(), selected);
            require(!GetMenu(first) && !GetMenu(second), "Menu replacement revealed hidden bars");
            autoHide(false);
            require(GetMenu(first) && GetMenu(first) == GetMenu(second), "Did not restore shared bars");
            testWindowControls(module, first, second);
            SendMessageW(first, WM_CLOSE, 0, 0);
            require(IsWindow(second) && !GetWindow(second, GW_OWNER), "Closing owner destroyed its child");
            first = nullptr;
            require(IsMenu(GetMenu(second)), "Closing one window destroyed the shared menu");
            before = callbackCount();
            SendMessageW(second, WM_MENUCOMMAND, 1, reinterpret_cast<LPARAM>(submenu(second)));
            expectAction(before, action(4101, 1));
            std::puts("PASS: accelerator-style callbacks repeat and shared menu survives one window closing");
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: %s\n", error.what()); status = 1;
        }
        if (first && IsWindow(first)) SendMessageW(first, WM_CLOSE, 0, 0);
        if (second && IsWindow(second)) SendMessageW(second, WM_CLOSE, 0, 0);
        stop();
    });
    loop("dev.electrobun.menu-regression", "Menu regression", "dev");
    worker.join();
    return status;
}
