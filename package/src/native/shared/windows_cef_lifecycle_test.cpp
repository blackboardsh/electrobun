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

using namespace electrobun;
static void require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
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

int wmain(int argc, wchar_t** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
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
    require(module != nullptr, "LoadLibraryW failed");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    using Init = void*(*)(uint32_t, void*, const char*, const char*, double, double, double, double,
        bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
        HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
    auto init = symbol<Init>(module, "initWebview");
    auto getState = symbol<bool(*)(uint32_t, char*, uint32_t)>(module, "cefTestGetState");
    auto remove = symbol<void(*)(void*)>(module, "webviewRemove");
    auto hide = symbol<void(*)(void*, bool)>(module, "webviewSetHidden");
    auto resize = symbol<void(*)(void*, double, double, double, double, const char*)>(module, "resizeWebview");
    HWND parent = CreateWindowExW(0, L"STATIC", L"Electrobun CEF lifecycle regression",
        WS_OVERLAPPEDWINDOW, 0, 0, 400, 300, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    require(parent != nullptr, "Create hidden parent");
    std::atomic<int> status{0};
    std::thread worker([&] {
        try {
            winrt::init_apartment(winrt::apartment_type::multi_threaded);
            until([] {
                HWND found = nullptr;
                while ((found = FindWindowExW(HWND_MESSAGE, found, L"CefPumpWindowClass", nullptr))) {
                    DWORD owner = 0;
                    GetWindowThreadProcessId(found, &owner);
                    if (owner == GetCurrentProcessId()) return true;
                }
                return false;
            }, "CEF did not initialize with cached resources");
            const auto state = [&](uint32_t id) {
                char output[1024] = {};
                require(getState(id, output, sizeof(output)), "Read CEF lifecycle state");
                return winrt::Windows::Data::Json::JsonObject::Parse(winrt::to_hstring(output));
            };
            const auto drained = [&] {
                const auto result = state(0);
                return result.GetNamedNumber(L"browsers") == 0 && result.GetNamedNumber(L"pending") == 0;
            };
            const auto create = [&](uint32_t id, bool osr) {
                void* view = init(id, parent, "cef", "about:blank", 0, 0, 100, 100, false,
                    "", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", osr, true);
                require(view != nullptr, "Create CEF webview");
                return view;
            };
            // Repeated windowed and offscreen removals must reach OnBeforeClose
            // while the top-level application window remains open.
            for (uint32_t i = 0; i < 6; ++i) {
                const bool osr = (i % 2) != 0;
                const uint32_t id = 100 + i;
                void* view = create(id, osr);
                hide(view, true); // Includes hiding before async creation finishes.
                until([&] { return state(id).GetNamedBoolean(L"ready"); }, "CEF browser never became ready");
                if (!osr) {
                    HWND child = reinterpret_cast<HWND>(static_cast<uintptr_t>(state(id).GetNamedNumber(L"hwnd")));
                    require(child && child != parent, "Expected a separate CEF child HWND");
                    require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) == 0, "Creation revealed hidden CEF child");
                    resize(view, 0, 0, 140, 120, "[]");
                    until([&] { RECT bounds; GetClientRect(child, &bounds); return bounds.right >= 140; }, "CEF resize did not apply");
                    require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) == 0, "Resize revealed hidden CEF child");
                    void* sibling = create(200 + i, false);
                    until([&] { return state(200 + i).GetNamedBoolean(L"ready"); }, "CEF sibling never became ready");
                    require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) == 0, "Sibling creation revealed hidden CEF child");
                    hide(view, false);
                    require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) != 0, "Explicit reveal did not show CEF child");
                    remove(sibling);
                }
                remove(view);
                until(drained, "Removed CEF browser did not reach OnBeforeClose");
                require(IsWindow(parent), "Removing CEF child destroyed the application window");
            }
            // Removing an async view before OnAfterCreated must close the
            // eventually-created browser too, without reattaching it.
            for (uint32_t i = 0; i < 8; ++i) remove(create(300 + i, (i % 2) != 0));
            until(drained, "Removed pending CEF browsers leaked");
            require(IsWindow(parent), "Pending removal destroyed application window");
            std::puts("PASS: real CEF windowed, offscreen, and pending removal drain before application shutdown");
            std::puts("PASS: real hidden CEF child stays hidden during creation, resize, and sibling creation");
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: %s\n", error.what()); status = 1;
        } catch (const winrt::hresult_error& error) {
            std::fprintf(stderr, "FAIL: HRESULT 0x%08lx\n", static_cast<unsigned long>(error.code().value)); status = 1;
        } catch (...) { std::fprintf(stderr, "FAIL: unknown exception\n"); status = 1; }
        stop();
    });
    loop("dev.electrobun.cef-lifecycle-regression", "CEF lifecycle regression", "dev");
    worker.join();
    DestroyWindow(parent);
    return status;
}
