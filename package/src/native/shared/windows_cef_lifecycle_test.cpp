#include <Windows.h>
#include <winrt/Windows.Data.Json.h>
#include <atomic>
#include <cstring>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <string>
#include <thread>
#include "callbacks.h"
#include "windows_osr_bitmap.h"
#include "windows_cef_pump_test.h"
#include <vector>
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
struct Region {
    HRGN value = CreateRectRgn(0, 0, 0, 0);
    Region() { require(value != nullptr, "Allocate native region inspection"); }
    ~Region() { DeleteObject(value); }
};

static void testOSRBitmapResize() {
    HDC dc = CreateCompatibleDC(nullptr);
    require(dc != nullptr, "Create OSR test DC");
    const SIZE sizes[] = {{640, 480}, {17, 3}, {1, 1}, {37, 83}, {83, 37}};
    for (auto [width, height] : sizes) {
        std::vector<uint32_t> frame(width * height);
        for (size_t i = 0; i < frame.size(); ++i) frame[i] = 0xff000000u | static_cast<uint32_t>(i);
        HBITMAP bitmap = createOSRBitmap(dc, frame.data(), width, height);
        require(bitmap != nullptr, "Copy current CEF frame to DIB");
        BITMAP info{};
        require(GetObjectW(bitmap, sizeof(info), &info) == sizeof(info) &&
            info.bmBits && info.bmWidth == width && info.bmHeight == height &&
            info.bmWidthBytes == width * 4 && info.bmBitsPixel == 32,
            "DIB must fit the current physical size after shrink and grow");
        require(std::memcmp(info.bmBits, frame.data(), frame.size() * 4) == 0, "Preserve BGRA rows");
        require(DeleteObject(bitmap), "Release OSR bitmap");
    }
    const uint32_t pixel = 0;
    require(!createOSRBitmap(dc, nullptr, 1, 1) && !createOSRBitmap(dc, &pixel, 1, 0) &&
        !createOSRBitmap(dc, &pixel, -1, 1) && !createOSRBitmap(dc, &pixel, INT32_MAX, 1) &&
        !createOSRBitmap(dc, &pixel, 65536, 65536), "Reject invalid OSR geometry");
    require(DeleteDC(dc), "Release OSR test DC");
}

#include "windows_navigation_test.h"
#include "windows_cef_output_test.h"
#include "windows_cef_osr_dpi_test.h"

namespace resourceTest {
struct Headers {
    uint64_t total, offset, length;
    uint32_t status;
    char mime[128];
};
static std::atomic<uint32_t> opened{0}, closed{0};
static std::atomic<int> outcome{0}, lifecycle{0};
static uint32_t open(uint32_t view, const char* origin, bool trusted, const char* url,
                     const char* range, void (*ready)(uint64_t), uint64_t* id) {
    if (++opened != 1 || lifecycle != 2 || !range || std::strcmp(range, "bytes=2-5") || view != 72 || !trusted || std::strcmp(origin, "views://resource") ||
        std::strcmp(url, "views://resource/__electrobun_resource/sample")) return 2;
    *id = 123;
    ready(*id); // legal before open returns
    return 0;
}
static uint32_t read(uint64_t id, Headers* headers, uint8_t* bytes, uint32_t capacity, uint32_t* length) {
    if (id != 123) return 6;
    *length = 0;
    if (headers) *headers = {6, 2, 4, 206, "text/plain"};
    else {
        if (!bytes || capacity < 4) return 5;
        memcpy(bytes, "ream", 4);
        *length = 4;
    }
    return 0;
}
static void close(uint64_t id) { if (id == 123) ++closed; }
static void navigation(uint32_t id, uint32_t phase, const char* url, int32_t, const char*) {
    if (id != 72 || !url) return;
    if (phase == 1 || phase == 2 || phase == 3) {
        if (!std::strcmp(url, "views://resource/index.html") &&
            ((phase == 1 && lifecycle == 0) || (phase == 3 && lifecycle == 1))) ++lifecycle;
        else if (lifecycle == 1) outcome = -1;
    }
    if (phase != 1) return;
    if (!std::strcmp(url, "views://resource/passed.html")) outcome = 1;
    if (std::strstr(url, "views://resource/failed.html")) outcome = -1;
}
using Install = uint32_t(*)(uint32_t, const char*, decltype(&open), decltype(&read), decltype(&close));
} // namespace resourceTest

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
    testWindowsCefPump();
    testOSRBitmapResize();
    require(argc == 2, "Pass the freshly built native wrapper DLL");
    HMODULE module = LoadLibraryW(argv[1]);
    require(module != nullptr, "LoadLibraryW failed");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    using Init = void*(*)(uint32_t, void*, const char*, const char*, double, double, double, double,
        bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
        HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
    auto subscribe = symbol<void(*)(navigationTest::Handler)>(module, "setWebviewLifecycleHandler");
    auto init = symbol<Init>(module, "initWebview");
    auto getState = symbol<bool(*)(uint32_t, char*, uint32_t)>(module, "cefTestGetState");
    auto holdCreation = symbol<bool(*)()>(module, "cefTestHoldNextCreation");
    auto releaseCreation = symbol<bool(*)(uint32_t)>(module, "cefTestReleaseCreation");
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
            const auto create = [&](uint32_t id, bool osr, bool fullSize = false) {
                void* view = init(id, parent, "cef", "about:blank", 0, 0, 100, 100, fullSize,
                    "", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", osr, true);
                require(view != nullptr, "Create CEF webview");
                return view;
            };
            const auto child = [&](uint32_t id) {
                until([&] { return state(id).GetNamedBoolean(L"ready"); }, "CEF browser never became ready");
                HWND result = reinterpret_cast<HWND>(static_cast<uintptr_t>(state(id).GetNamedNumber(L"hwnd")));
                require(result && result != parent && IsWindow(result), "Expected a real CEF child HWND");
                return result;
            };

            // Deliberately complete the older view after its newer sibling.
            // Both HWNDs are real CEF browsers; holding creation does not mock
            // resize, regions, visibility, or Win32 sibling order.
            require(holdCreation(), "Hold next real CEF creation");
            void* delayed = create(700, false);
            require(state(700).GetNamedBoolean(L"held") && !state(700).GetNamedBoolean(L"ready"),
                "CEF creation must actually be deferred");
            resize(delayed, 11, 13, 110, 90, "[]");
            resize(delayed, 37, 49, 200, 120, "[{\"x\":10,\"y\":12,\"width\":40,\"height\":30}]");
            const UINT dpi = GetDpiForWindow(parent);
            const RECT expected{MulDiv(37, dpi, 96), MulDiv(49, dpi, 96),
                                MulDiv(237, dpi, 96), MulDiv(169, dpi, 96)};
            until([&] { return !state(700).GetNamedBoolean(L"resizeQueued"); },
                "Drain resize operations while real CEF creation is held");
            void* newer = create(701, false);
            HWND newerChild = child(701);
            require(releaseCreation(700), "Release deferred real CEF creation");
            HWND delayedChild = child(700);
            HWND container = GetParent(delayedChild);
            require(container && container == GetParent(newerChild), "CEF views must be actual siblings");
            RECT actual{};
            require(GetWindowRect(delayedChild, &actual), "Read delayed CEF window bounds");
            MapWindowPoints(HWND_DESKTOP, container, reinterpret_cast<POINT*>(&actual), 2);
            require(EqualRect(&actual, &expected), "Delayed creation replayed stale initial bounds");
            HRGN region = CreateRectRgn(0, 0, 0, 0);
            require(region != nullptr, "Allocate native region inspection");
            const int regionKind = GetWindowRgn(delayedChild, region);
            const bool hasCorner = PtInRegion(region, 1, 1) != FALSE;
            const bool hasHole = PtInRegion(region, MulDiv(20, dpi, 96), MulDiv(20, dpi, 96)) == FALSE;
            DeleteObject(region);
            require(regionKind != ERROR && hasCorner && hasHole,
                "Delayed creation must apply the mask saved before its HWND existed");
            HWND behind = newerChild;
            while (behind && behind != delayedChild) behind = GetWindow(behind, GW_HWNDNEXT);
            require(behind == delayedChild, "Late older CEF view covered its logically newer sibling");
            require((GetWindowLongPtrW(delayedChild, GWL_STYLE) & WS_VISIBLE) != 0 &&
                    (GetWindowLongPtrW(newerChild, GWL_STYLE) & WS_VISIBLE) != 0,
                "Restoring logical order must retain visible CEF children");
            remove(newer);
            remove(delayed);
            until(drained, "Deferred CEF geometry fixture leaked a browser");

            // Full-size views use current client pixels, including a container
            // resize that happened before CEF had its native child.
            require(holdCreation(), "Hold full-size CEF creation");
            void* fullSize = create(702, false, true);
            require(SetWindowPos(container, nullptr, 0, 0, 260, 190,
                SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE), "Resize pending CEF container");
            require(releaseCreation(702), "Release full-size CEF creation");
            HWND fullSizeChild = child(702);
            RECT childBounds{}, containerBounds{};
            require(GetClientRect(fullSizeChild, &childBounds) && GetClientRect(container, &containerBounds),
                "Inspect actual full-size CEF viewport");
            require(EqualRect(&childBounds, &containerBounds), "Delayed full-size CEF used obsolete client bounds");
            remove(fullSize);
            until(drained, "Deferred full-size CEF fixture leaked a browser");
            std::puts("PASS: delayed real CEF creation preserves queued geometry, masks, and logical sibling order");

            // Repeated windowed and offscreen removals must reach OnBeforeClose
            // while the top-level application window remains open.
            for (uint32_t i = 0; i < 6; ++i) {
                const bool osr = (i % 2) != 0;
                const uint32_t id = 100 + i;
                Region ownerRegion;
                const LONG_PTR chrome = GetWindowLongPtrW(parent, GWL_STYLE) & (WS_CAPTION | WS_THICKFRAME);
                if (osr) {
                    RECT bounds{};
                    require(GetWindowRect(parent, &bounds), "Read complete OSR owner bounds");
                    // Include the non-client frame, not merely GetClientRect.
                    HRGN fullOwner = CreateRectRgn(0, 0, bounds.right - bounds.left, bounds.bottom - bounds.top);
                    require(fullOwner != nullptr, "Allocate full OSR owner region");
                    if (!SetWindowRgn(parent, fullOwner, FALSE)) {
                        DeleteObject(fullOwner);
                        require(false, "Install owner region including non-client frame");
                    }
                    // Win32 owns fullOwner after SetWindowRgn succeeds.
                    require(GetWindowRgn(parent, ownerRegion.value) != ERROR, "Snapshot actual OSR owner region");
                }
                const auto assertOwnerRegion = [&] {
                    Region actual;
                    require(GetWindowRgn(parent, actual.value) != ERROR && EqualRgn(ownerRegion.value, actual.value),
                        "OSR browser region operation clipped or cleared the application owner's non-client frame");
                    require((GetWindowLongPtrW(parent, GWL_STYLE) & (WS_CAPTION | WS_THICKFRAME)) == chrome,
                        "OSR region operation changed the application owner's non-client style");
                };
                void* view = create(id, osr);
                hide(view, true); // Includes hiding before async creation finishes.
                until([&] { return state(id).GetNamedBoolean(L"ready"); }, "CEF browser never became ready");
                outputTest::unavailable(module, id);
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
                } else {
                    assertOwnerRegion();
                    resize(view, 0, 0, 140, 120, "[{\"x\":10,\"y\":12,\"width\":40,\"height\":30}]");
                    until([&] { return !state(id).GetNamedBoolean(L"resizeQueued"); }, "Drain OSR masked resize");
                    assertOwnerRegion();
                    resize(view, 0, 0, 150, 130, "[]");
                    until([&] { return !state(id).GetNamedBoolean(L"resizeQueued"); }, "Drain OSR clear-mask resize");
                    assertOwnerRegion();
                }
                remove(view);
                until(drained, "Removed CEF browser did not reach OnBeforeClose");
                require(IsWindow(parent), "Removing CEF child destroyed the application window");
                if (osr) {
                    assertOwnerRegion();
                    require(SetWindowRgn(parent, nullptr, FALSE), "Clear fixture-owned OSR owner region");
                }
            }
            void* empty = init(43, parent, "cef", "", 0, 0, 100, 100, false,
                "persist:policy-regression", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(empty != nullptr, "Create empty sandbox for policy test");
            navigationTest::checkPolicyUnavailable(module, 43);
            auto guard = symbol<uint32_t(*)(void*, const char*, DecideNavigationCallback)>(
                module, "installWebviewNavigationGuard");
            require(guard(empty, "[]", [](uint32_t, const char*) { return 1u; }) == 1,
                "CEF must not advertise an unenforceable navigation guard");
            remove(empty);
            until(drained, "Policy test browser did not close");
            auto installResources = symbol<resourceTest::Install>(module, "electrobunNativeInstallWebviewResources");
            subscribe(resourceTest::navigation);
            void* resource = init(72, parent, "cef", "", 0, 0, 100, 100, false,
                "", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(resource != nullptr, "Create sandbox for CEF resources");
            auto install = [&] {
                return installResources(72, "views://resource", resourceTest::open, resourceTest::read, resourceTest::close);
            };
            require(install() == 0, "Install CEF local stream");
            auto navigate = symbol<void(*)(void*, const char*)>(module, "loadURLInWebView");
            navigate(resource, "views://resource/index.html");
            until([]{ return resourceTest::outcome != 0; }, "CEF resource navigation timed out");
            require(resourceTest::outcome == 1 && resourceTest::opened == 1 && resourceTest::closed == 1,
                "Expected one authenticated stream and no fallback after navigation");
            require(install() == 2, "Reinstalled a retired stream");
            remove(resource);
            until(drained, "Resource test browser did not close");
            std::puts("PASS: CEF local resource streams retire on same-origin navigation");
            subscribe(navigationTest::receive);
            void* lifecycleView = init(41, parent, "cef", navigationTest::target, 0, 0, 100, 100,
                false, "", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(lifecycleView != nullptr, "Create native lifecycle view");
            navigationTest::check(module, lifecycleView);
            remove(lifecycleView);
            until(drained, "Lifecycle test browser did not close");
            // Show only this private test window. The capture target is covered
            // by an opaque sibling and must come from CEF's compositor.
            subscribe(outputTest::navigation);
            require(SetWindowPos(parent, nullptr, 0, 0, 0, 0, SWP_SHOWWINDOW | SWP_NOACTIVATE |
                                 SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER), "Show CEF output fixture");
            void* outputView = init(outputTest::id, parent, "cef", outputTest::url, 0, 0, 128, 96,
                false, "", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(outputView != nullptr, "Create isolated CEF output view");
            const auto retiredTicket = outputTest::check(module, outputView, child(outputTest::id));
            until(drained, "Output fixture browser did not close");
            ShowWindow(parent, SW_HIDE);
            outputTest::checkParentClose(module, init, retiredTicket);
            until(drained, "Closing the output parent leaked a CEF browser");
            subscribe(nullptr);
            require(outputTest::calls == outputTest::expectedCalls, "Duplicate completion after CEF view removal");
            std::puts("PASS: covered CEF viewport PNG, same-URL tickets and cancellation");
            // Removing an async view before OnAfterCreated must close the
            // eventually-created browser too, without reattaching it.
            for (uint32_t i = 0; i < 8; ++i) remove(create(300 + i, (i % 2) != 0));
            until(drained, "Removed pending CEF browsers leaked");
            require(IsWindow(parent), "Pending removal destroyed application window");
            std::puts("PASS: real CEF windowed, offscreen, and pending removal drain before application shutdown");
            std::puts("PASS: real hidden CEF child stays hidden during creation, resize, and sibling creation");
            std::puts("PASS: real OSR creation and resize preserve the owner region and non-client frame");
            osrDpiTest::check(module, init, state, drained);
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: %s\n", error.what()); status = 1;
        } catch (const winrt::hresult_error& error) {
            std::fprintf(stderr, "FAIL: HRESULT 0x%08lx\n", static_cast<unsigned long>(error.code().value)); status = 1;
        } catch (...) { std::fprintf(stderr, "FAIL: unknown exception\n"); status = 1; }
        stop();
    });
    loop("dev.electrobun.cef-lifecycle-regression", "CEF lifecycle regression", "dev");
    worker.join();
    if (!status) require(outputTest::calls == outputTest::expectedCalls, "Late CEF completion during shutdown");
    DestroyWindow(parent);
    return status;
}
