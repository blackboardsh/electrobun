#include <Windows.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include "callbacks.h"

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
static void expectAction(unsigned before, const std::string& action) {
    std::lock_guard<std::mutex> lock(callbackMutex);
    require(callbacks == before + 1, "Expected exactly one menu callback");
    require(lastOwner == 0 && lastAction == action, "Menu dispatched a stale or wrong action");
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
            first = create(801, 0, 0, 320, 240, 0, "default", false, 0, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
            require(first != nullptr && !IsWindowVisible(first), "Create hidden native menu window");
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
            SendMessageW(first, WM_CLOSE, 0, 0);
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
