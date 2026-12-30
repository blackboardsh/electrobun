#include <Windows.h>
#include <winrt/Windows.Data.Json.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <atomic>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <string>
#include <thread>
#include "callbacks.h"
#include "session_network.h"
#include "webview_output.h"
#pragma comment(lib, "windowsapp.lib")

using namespace electrobun;
using namespace winrt::Windows::Data::Json;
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
    while (!predicate()) {
        require(GetTickCount64() < deadline, message);
        Sleep(20);
    }
}

static void checkInputReplacement(HMODULE module, void* view, HWND child) {
    using Pointer = void(*)(void*, uint32_t, double, double, double, double, uint32_t);
    using Key = uint32_t(*)(void*, uint32_t, uint32_t, uint32_t, uint32_t, const char*, const char*);
    using Text = void(*)(void*, uint32_t, const char*, uint32_t);
    using Frame = void(*)(void*, double);
    using Set = void(*)(void*, void*, Pointer, Key, Text, Frame);
    using After = bool(*)(void*, uint32_t);
    using Motion = void(*)(void*, void*, void(*)(void*, bool));
    auto run = symbol<void(*)(void(*)(void*), void*)>(module, "uiRunOnMainThread");
    struct Probe {
        void* view;
        HWND child;
        Set set;
        After after;
        Motion motion;
        unsigned samples = 0;
        bool reduced = false, initial = false, replaced = false;
        bool stale = false;
        std::string text;
        unsigned marked = 0;
        bool isolated = false;
        bool held = false, released = false, arm = false, armed = false;
        std::atomic<bool> woke{false};

        static void changed(void* ctx, bool value) {
            auto& p = *static_cast<Probe*>(ctx);
            ++p.samples;
            p.reduced = value;
        }
        static void insert(void* ctx, uint32_t kind, const char* text, uint32_t) {
            auto& p = *static_cast<Probe*>(ctx);
            if (kind) ++p.marked;
            else p.text += text;
        }
        static void draw(void* ctx, double) {
            auto& p = *static_cast<Probe*>(ctx);
            if (p.arm) {
                p.arm = false;
                p.armed = p.after(p.view, 60);
            } else if (p.armed) p.woke = true;
        }
    };
    // Keep callback storage alive even if a timeout unwinds the worker.
    static Probe probe{view, child, symbol<Set>(module, "wgpuViewSetUIHandlers"),
                       symbol<After>(module, "wgpuViewRequestFrameAfter"),
                       symbol<Motion>(module, "wgpuViewSetUIMotionHandler")};
    probe.set(view, &probe, nullptr, nullptr, Probe::insert, nullptr);
    run([](void* ctx) {
        auto& p = *static_cast<Probe*>(ctx);
        // Never write the runner's settings. The real broadcast should
        // deduplicate an unchanged value, even on a hidden WGPU child.
        BOOL animate = FALSE;
        const bool known = SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animate, 0);
        const auto broadcast = GetAncestor(p.child, GA_ROOT);
        p.motion(p.view, &p, Probe::changed);
        p.motion(p.view, &p.stale, [](void*, bool) { probe.stale = true; });
        SendMessageW(broadcast, WM_SETTINGCHANGE, SPI_SETCLIENTAREAANIMATION, 0);
        p.initial = known && broadcast && p.samples == 1 && p.reduced == !animate;
        SendMessageW(p.child, WM_CHAR, L'A', 0);
        SendMessageW(p.child, WM_IME_STARTCOMPOSITION, 0, 0);
        SendMessageW(p.child, WM_CHAR, 0xd83d, 0);
        SetCapture(p.child);
        p.held = GetCapture() == p.child;
        // Replace handlers in one turn, deliberately reusing ctx. A pending
        // low surrogate cannot complete the previous UI's character.
        p.set(p.view, nullptr, nullptr, nullptr, nullptr, nullptr);
        p.set(p.view, &p, nullptr, nullptr, Probe::insert, Probe::draw);
        p.motion(p.view, &p, Probe::changed);
        SendMessageW(broadcast, WM_SETTINGCHANGE, SPI_SETCLIENTAREAANIMATION, 0);
        p.replaced = p.samples == 2 && p.reduced == !animate;
        SendMessageW(p.child, WM_CHAR, 0xde00, 0);
        SendMessageW(p.child, WM_CHAR, 0xd83d, 0);
        // A live resize can already arm the new UI's next frame before the
        // posted detach and install run. Input cleanup must preserve it.
        p.arm = true;
        SendMessageW(p.child, WM_SIZE, SIZE_RESTORED, MAKELPARAM(120, 90));
    }, &probe);
    run([](void* ctx) {
        auto& p = *static_cast<Probe*>(ctx);
        p.released = GetCapture() != p.child;
        SendMessageW(p.child, WM_IME_ENDCOMPOSITION, 0, 0);
        SendMessageW(p.child, WM_CHAR, 0xde00, 0);
        p.isolated = p.text == "A";
        SendMessageW(p.child, WM_CHAR, 0xd83d, 0);
        SendMessageW(p.child, WM_CHAR, 0xde00, 0);
        SendMessageW(p.child, WM_CHAR, L'B', 0);
    }, &probe);
    require(probe.armed, "Replacement did not arm a frame during resize");
    until([&] { return probe.woke.load(); }, "Reattaching input cancelled the replacement frame");
    probe.set(view, nullptr, nullptr, nullptr, nullptr, nullptr);
    run([](void*) {}, nullptr);
    require(probe.initial && probe.replaced && !probe.stale, "Wrong motion preference or attachment");
    require(probe.held, "Could not seed mouse capture on the WGPU child");
    require(probe.released, "Replacement inherited mouse capture");
    require(probe.marked == 0, "Replacement inherited active IME composition");
    require(probe.isolated, "Text crossed a UI attachment boundary");
    require(probe.text == "A\xf0\x9f\x98\x80" "B", "Replacement dropped valid Unicode input");
    std::puts("PASS: WGPU reattachment isolates input and preserves the replacement frame");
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
    require(argc == 2 || argc == 3, "Pass the freshly built native wrapper DLL and optional cube fixture");
    // The cube fixture runs in its own process. Load on the UI thread so the
    // fake can check that the wrapper never calls the driver on the worker.
    HMODULE cube = argc == 3 ? LoadLibraryW(argv[2]) : nullptr;
    require(argc == 2 || cube != nullptr, "Load the test Dawn DLL");
    // Enable the wrapper's environment/controller and completion HRESULTs in
    // this process only, including when testing a previously archived DLL.
    require(SetEnvironmentVariableW(L"ELECTROBUN_DEBUG_SESSIONS", L"1") != FALSE,
            "Enable WebView2 session diagnostics");
    HMODULE module = LoadLibraryW(argv[1]);
    require(module != nullptr, "LoadLibraryW failed");
    auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    auto stop = symbol<void(*)()>(module, "stopEventLoop");
    auto get = symbol<const char*(*)(const char*, const char*)>(module, "sessionGetCookies");
    auto set = symbol<bool(*)(const char*, const char*)>(module, "sessionSetCookie");
    auto remove = symbol<bool(*)(const char*, const char*, const char*)>(module, "sessionRemoveCookie");
    auto clear = symbol<void(*)(const char*, const char*)>(module, "sessionClearStorageData");
    using Init = void*(*)(uint32_t, void*, const char*, const char*, double, double, double, double,
        bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
        HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
    auto init = symbol<Init>(module, "initWebview");
    auto network = symbol<uint32_t(*)(const char*, const char*, const ElectrobunNetworkRule*,
        uint32_t, uint32_t, ElectrobunNetworkHit)>(module, "installSessionNetwork");
    auto setPopup = symbol<bool(*)(uint32_t, const char*)>(module, "webviewSetNativePopupURL");
    auto loadHtml = symbol<void(*)(void*, const char*)>(module, "loadHTMLInWebView");
    auto capture = symbol<uint32_t(*)(uint32_t, uint64_t*)>(module, "electrobunNativeGetWebviewOutputDocument");
    auto guarded = symbol<uint32_t(*)(uint32_t, uint64_t, uint32_t, const EBPageSettings*,
        uint64_t, EBWebviewOutputDone)>(module, "electrobunNativeStartWebviewOutputForDocument");
    auto state = symbol<bool(*)(uint32_t, char*, uint32_t)>(module, "webview2TestGetState");
    auto removeView = symbol<void(*)(void*)>(module, "webviewRemove");
    auto initGpu = symbol<void*(*)(uint32_t, void*, double, double, double, double, bool, bool, bool)>(module, "initWGPUView");
    auto hideGpu = symbol<void(*)(void*, BOOL)>(module, "wgpuViewSetHidden");
    auto resizeGpu = symbol<void(*)(void*, double, double, double, double)>(module, "wgpuViewSetFrame");
    auto removeGpu = symbol<void(*)(void*)>(module, "wgpuViewRemove");

    // Hidden parent belongs to the same thread that will run the native loop.
    HWND parent = CreateWindowExW(0, L"STATIC", L"Electrobun session regression",
        WS_OVERLAPPEDWINDOW, 0, 0, 400, 300, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    require(parent != nullptr, "Create hidden parent");
    const DWORD uiThread = GetCurrentThreadId();
    const auto loopStart = GetTickCount64();
    std::atomic<int> status{0};
    std::thread worker([&] {
        try {
            winrt::init_apartment(winrt::apartment_type::multi_threaded);
            until([] {
                HWND found = nullptr;
                while ((found = FindWindowExW(HWND_MESSAGE, found, L"MessageWindowClass", nullptr))) {
                    DWORD owner = 0;
                    GetWindowThreadProcessId(found, &owner);
                    if (owner == GetCurrentProcessId()) return true;
                }
                return false;
            }, "Native dispatcher did not initialize");
            if (cube) {
                auto dispatch = symbol<void(*)(void(*)(void*), void*)>(module, "uiRunOnMainThread");
                until([&] {
                    DWORD actual = 0;
                    dispatch([](void* id) { *static_cast<DWORD*>(id) = GetCurrentThreadId(); }, &actual);
                    return actual == uiThread;
                }, "Cube dispatcher did not reach the UI thread");
                symbol<void(*)(HMODULE)>(cube, "runWindowsCube")(module);
                stop();
                return;
            }
            static std::atomic<unsigned> blocked{0}, completions{0};
            static const ElectrobunNetworkRule rule{"http://127.0.0.1:32145", "", "", "", 2};
            auto install = [&](const char* partition) {
                return network(partition, "", &rule, 1, 22, [](uint32_t token, uint32_t index) {
                    if (token == 22 && index == 0) ++blocked;
                });
            };
            require(install("persist:session-a") == 0, "Install profile before offline use");
            // The message HWND can be discovered before the wrapper publishes
            // its dispatcher. Verify a synchronous round trip on the actual UI
            // thread before measuring cold WebView2 startup.
            auto dispatch = symbol<void(*)(void(*)(void*), void*)>(module, "uiRunOnMainThread");
            DWORD dispatchedThread = 0;
            dispatch([](void* id) { *static_cast<DWORD*>(id) = GetCurrentThreadId(); }, &dispatchedThread);
            std::fprintf(stderr, "[session test] dispatcher: expected=%lu actual=%lu elapsed=%llums\n",
                         uiThread, dispatchedThread, GetTickCount64() - loopStart);
            require(dispatchedThread == uiThread, "Session dispatcher did not run on the UI thread");
            const auto cookies = [&](const char* partition) {
                return JsonArray::Parse(winrt::to_hstring(get(partition, R"({"name":"probe"})")));
            };
            unsigned writeNumber = 0;
            const auto writeCookie = [&](const char* partition, const wchar_t* value) {
                JsonObject cookie;
                cookie.SetNamedValue(L"name", JsonValue::CreateStringValue(L"probe"));
                cookie.SetNamedValue(L"value", JsonValue::CreateStringValue(value));
                cookie.SetNamedValue(L"domain", JsonValue::CreateStringValue(L"example.com"));
                cookie.SetNamedValue(L"path", JsonValue::CreateStringValue(L"/"));
                cookie.SetNamedValue(L"expirationDate", JsonValue::CreateNumberValue(4102444800.0));
                const auto json = winrt::to_string(cookie.Stringify());
                // Keep these markers on stderr with the DLL traces. Log only
                // fixture identity and timing, never cookie names or values.
                ++writeNumber;
                std::fprintf(stderr, "[session test] set #%u profile=%s begin\n", writeNumber, partition);
                const auto started = GetTickCount64();
                const bool ok = set(partition, json.c_str());
                std::fprintf(stderr, "[session test] set #%u profile=%s success=%d elapsed=%llums\n",
                             writeNumber, partition, int(ok), GetTickCount64() - started);
                require(ok, "Set cookie failed");
            };
            const auto expectValue = [&](const char* partition, const wchar_t* value) {
                auto result = cookies(partition);
                require(result.Size() == 1, "Expected exactly one cookie in selected partition");
                require(result.GetObjectAt(0).GetNamedString(L"value") == value, "Cookie value/partition mismatch");
            };
            // Exercise a real controller before any application webview exists.
            std::puts("Testing cookies before any application webview exists");
            writeCookie("persist:session-a", L"\"quoted==\"");
            expectValue("persist:session-a", L"\"quoted==\"");
            writeCookie("persist:session-b", L"other");
            expectValue("persist:session-b", L"other");

            require(install("persist:session-b") == 2, "Deny configuration after offline use");
            // The destination need not match a blocking rule: the child
            // could redirect to the blocked origin or load subresources.
            // Compare two otherwise identical, empty sandboxed views before
            // the first navigation, as the SDK configures them.
            for (unsigned i = 0; i < 2; ++i) {
                const auto id = 64u + i;
                void* opener = init(id, parent, "native", "", 0, 0, 100, 100, false,
                    i ? "persist:session-b" : "persist:session-a", nullptr, nullptr,
                    nullptr, nullptr, nullptr, "", "", "", false, true);
                require(opener != nullptr, "Create popup policy probe");
                require(setPopup(id, "https://example.invalid/submit") == (i == 1),
                    "A browser-managed popup must not bypass session rules");
                removeView(opener);
            }
            std::puts("PASS: WebView2 rejects native popups on network-configured partitions");
            void* views[2] = {};
            for (unsigned i = 0; i < 2; ++i) {
                views[i] = init(20+i, parent, "native", i ? "about:blank" : "http://127.0.0.1:32145/probe", 0, 0, 100, 100, false,
                    i == 0 ? "persist:session-a" : "persist:session-b", nullptr, nullptr,
                    nullptr, nullptr, nullptr, "", "", "", false, true);
                require(views[i] != nullptr, "Create native webview");
                until([&] {
                    char output[8192] = {};
                    return state(20+i, output, sizeof(output)) &&
                        JsonObject::Parse(winrt::to_hstring(output)).GetNamedBoolean(L"ready");
                }, "Native webview did not become ready");
            }
            until([&] { return blocked.load() > 0; }, "Profile did not intercept initial navigation");
            auto reload = [&](uint64_t previous) {
                loadHtml(views[1], "<html>document</html>");
                uint64_t ticket = 0;
                until([&] { return capture(21, &ticket) == 0 && ticket && ticket != previous; },
                    "Missing document ticket");
                return ticket;
            };
            const auto stale = reload(0);
            reload(stale);
            require(guarded(21, stale, 4, nullptr, 19, [](uint64_t, uint32_t, const uint8_t*, uint32_t) {
                ++completions;
            }) == 3 && !completions, "Stale document accepted for output");
            std::puts("PASS: profile rules before first load and stale Save As rejection");
            for (int i = 0; i < 8; ++i) {
                require(remove("persist:session-a", "https://example.com/", "probe"), "Remove cookie failed");
                writeCookie("persist:session-a", L"\"quoted==\"");
                expectValue("persist:session-a", L"\"quoted==\"");
            }
            void* ephemeral = init(22, parent, "native", "about:blank", 0, 0, 100, 100, false,
                "memory-session", nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
            require(ephemeral != nullptr, "Create ephemeral sibling webview");
            until([&] {
                char output[8192] = {};
                return state(22, output, sizeof(output)) &&
                    JsonObject::Parse(winrt::to_hstring(output)).GetNamedBoolean(L"ready");
            }, "Ephemeral webview did not become ready");
            writeCookie("memory-session", L"transient");
            expectValue("memory-session", L"transient");
            // All three siblings share a container. The two persistent views
            // must remain addressable after creating the ephemeral sibling.
            expectValue("persist:session-a", L"\"quoted==\"");
            expectValue("persist:session-b", L"other");
            clear("persist:session-a", R"(["cookies"])");
            require(cookies("persist:session-a").Size() == 0, "Live selected profile not cleared");
            expectValue("persist:session-b", L"other");
            writeCookie("persist:session-a", L"offline");
            removeView(views[0]);
            clear("persist:session-a", R"(["localStorage"])");
            expectValue("persist:session-a", L"offline");
            clear("persist:session-a", R"(["all"])");
            require(cookies("persist:session-a").Size() == 0, "Offline selected profile not cleared");
            expectValue("persist:session-b", L"other");
            removeView(views[1]);
            removeView(ephemeral);
            std::puts("PASS: real WebView2 live/offline partition isolation, quoted cookies, mutation ordering, and selective/all clearing");

            void* gpu = initGpu(101, parent, 0, 0, 80, 80, false, false, false);
            require(gpu != nullptr, "Create WGPU child");
            HWND container = FindWindowExW(parent, nullptr, L"ContainerViewClass", nullptr);
            HWND child = FindWindowExW(container, nullptr, L"STATIC", nullptr);
            require(child != nullptr, "Find owned WGPU child");
            hideGpu(gpu, TRUE);
            resizeGpu(gpu, 0, 0, 120, 90);
            until([&] { RECT rect; GetClientRect(child, &rect); return rect.right >= 120; }, "WGPU resize did not apply");
            require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) == 0, "Resize revealed hidden WGPU child");
            void* sibling = initGpu(102, parent, 0, 0, 70, 70, false, false, false);
            require(sibling != nullptr, "Create sibling WGPU child");
            require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) == 0, "Sibling creation revealed hidden WGPU child");
            hideGpu(gpu, FALSE);
            require((GetWindowLongPtrW(child, GWL_STYLE) & WS_VISIBLE) != 0, "Explicit reveal did not show WGPU child");
            checkInputReplacement(module, gpu, child);
            removeGpu(sibling);
            removeGpu(gpu);
            std::puts("PASS: real hidden WGPU child remains hidden through resize and sibling creation");
        } catch (const std::exception& error) {
            std::fprintf(stderr, "FAIL: %s\n", error.what());
            status = 1;
        } catch (const winrt::hresult_error& error) {
            std::fprintf(stderr, "FAIL: HRESULT 0x%08lx\n", static_cast<unsigned long>(error.code().value));
            status = 1;
        } catch (...) { std::fprintf(stderr, "FAIL: unknown exception\n"); status = 1; }
        stop();
    });
    loop("dev.electrobun.session-regression", "Session regression", "dev");
    worker.join();
    if (cube && !status) symbol<void(*)()>(cube, "finishWindowsCube")();
    DestroyWindow(parent);
    // Keep the wrapper loaded until process teardown; its static UI objects
    // can still release references after the native loop has drained.
    return status;
}
