#include <windows.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cwchar>
#include <thread>
#include "../shared/callbacks.h"

using namespace electrobun;
class NSWindow;

static void check(bool ok, const char* message) {
    if (ok) return;
    std::fprintf(stderr, "Dispatcher startup: %s (thread %lu)\n", message, GetCurrentThreadId());
    std::fflush(stderr);
    std::_Exit(1);
}

template<typename T> static T symbol(HMODULE module, const char* name) {
    const auto fn = reinterpret_cast<T>(GetProcAddress(module, name));
    check(fn != nullptr, name);
    return fn;
}

static DWORD uiThread;
static void (*stop)();
static unsigned closes;

static void onClose(uint32_t id) {
    check(id == 41 && GetCurrentThreadId() == uiThread, "wrong window or thread in close callback");
    ++closes;
    stop();
}

// Inspect the queue without dispatching the worker's request. The real event
// loop must pick up work submitted before startEventLoop is called.
static void waitForRequest() {
    HWND target = nullptr;
    while ((target = FindWindowExW(HWND_MESSAGE, target, L"MessageWindowClass", nullptr))) {
        DWORD pid = 0;
        const DWORD owner = GetWindowThreadProcessId(target, &pid);
        if (pid == GetCurrentProcessId() && owner == uiThread) break;
    }
    check(target != nullptr, "dispatcher missing from UI thread");
    constexpr UINT syncBlock = WM_USER + 1; // WM_EXECUTE_SYNC_BLOCK
    const auto deadline = GetTickCount64() + 5000;
    MSG message{};
    while (!PeekMessageW(&message, target, syncBlock, syncBlock, PM_NOREMOVE)) {
        const auto now = GetTickCount64();
        check(now < deadline, "worker never queued window creation");
        const auto wait = MsgWaitForMultipleObjects(0, nullptr, FALSE,
            static_cast<DWORD>(deadline - now), QS_POSTMESSAGE);
        check(wait == WAIT_OBJECT_0, "timed out waiting for UI dispatch");
    }
    check(message.hwnd == target, "request queued to wrong window");
}

int wmain(int argc, wchar_t** argv) {
    check(argc == 3, "expected wrapper path and startup mode");
    const bool workerMode = !std::wcscmp(argv[2], L"worker");
    check(workerMode || !std::wcscmp(argv[2], L"direct"), "invalid startup mode");
    const auto module = LoadLibraryExW(argv[1], nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    check(module != nullptr, "failed to load the staged native wrapper");
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    const auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
    const auto prepare = symbol<bool(*)()>(module, "prepareMainThreadDispatcher");
    const auto loop = symbol<void(*)(const char*, const char*, const char*)>(module, "startEventLoop");
    const auto title = symbol<void(*)(NSWindow*, const char*)>(module, "setWindowTitle");
    const auto close = symbol<void(*)(NSWindow*)>(module, "closeWindow");
    stop = symbol<void(*)()>(module, "stopEventLoop");
    uiThread = GetCurrentThreadId();

    std::atomic<HWND> window{nullptr};
    auto exercise = [&] {
        const HWND hwnd = create(41, 0, 0, 320, 180, 0, "default", false, 0, 0, onClose,
            nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
        check(hwnd && GetWindowThreadProcessId(hwnd, nullptr) == uiThread, "window created off UI thread");
        window.store(hwnd);
        const auto native = reinterpret_cast<NSWindow*>(hwnd);
        title(native, "Dispatcher startup");
        wchar_t text[64]{};
        check(GetWindowTextW(hwnd, text, 64) && !std::wcscmp(text, L"Dispatcher startup"), "title did not reach HWND");
        close(native);
    };

    std::thread worker;
    if (workerMode) {
        check(prepare() && prepare(), "dispatcher preparation must be idempotent");
        worker = std::thread([&] {
            check(!prepare(), "worker took ownership of UI dispatcher");
            exercise();
        });
        waitForRequest();
        check(window.load() == nullptr, "worker returned before UI dispatch");
    } else {
        // Native SDK applications may create a window directly before the loop.
        exercise();
    }
    loop("dev.electrobun.dispatcher", "Dispatcher startup", "dev");
    if (worker.joinable()) worker.join();
    check(closes == 1 && !IsWindow(window.load()), "loop exited without destroying the window");
    std::printf("PASS: %s dispatcher startup\n", workerMode ? "worker" : "direct");
}
