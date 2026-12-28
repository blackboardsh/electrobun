// cl /std:c++17 /utf-8 managed_updates_windows_test.cpp user32.lib
// Send messages directly to private hidden windows. No desktop input or updater.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <cstdio>
#include <cstring>
#include <cwchar>

// Report failures on the CI console without opening an assertion dialog.
#define CHECK(condition) do { \
    if (!(condition)) { \
        std::fprintf(stderr, "Updates menu line %d: %s\n", __LINE__, #condition); \
        ExitProcess(1); \
    } \
} while (false)

// Substitute only NativeWrapper's lookup of a view's child HWND.
using Handle = void *(*)(void *);
struct View { HWND child; };
static bool available;
static void *nativeHandle(void *view) {
    return view ? static_cast<View *>(view)->child : nullptr;
}
static Handle symbol(const char *name) {
    CHECK(std::strcmp(name, "wgpuViewGetNativeHandle") == 0);
    return available ? nativeHandle : nullptr;
}
#include "managed_updates_windows.h"

static constexpr UINT updates = spark_updates::command;
static_assert(updates < 0xf000 && (updates & 15) == 0);
static constexpr wchar_t className[] = L"SparkUpdatesTest";
static constexpr LRESULT forwarded = 42;
static unsigned first, second;
static void activateFirst() { ++first; }
static void activateSecond() { ++second; }

static LRESULT CALLBACK procedure(HWND window, UINT message, WPARAM w, LPARAM l) {
    if (message == WM_SYSCOMMAND || message == WM_COMMAND) return forwarded;
    return DefWindowProcW(window, message, w, l);
}

static HWND hidden(HWND parent = nullptr) {
    HWND window = CreateWindowExW(0, className, L"", parent ? WS_CHILD : WS_OVERLAPPEDWINDOW,
                                 0, 0, 180, 120, parent, nullptr, GetModuleHandleW(nullptr), nullptr);
    CHECK(window && !IsWindowVisible(window));
    return window;
}

static void expectLabel(HMENU menu, const wchar_t *expected) {
    wchar_t text[128];
    CHECK(GetMenuStringW(menu, updates, text, 128, MF_BYCOMMAND) > 0);
    CHECK(std::wcscmp(text, expected) == 0);
}

static DWORD WINAPI tryFromWorker(void *view) {
    return hopInstallUpdates(view, activateFirst) ? 1 : 0;
}

int main() {
    WNDCLASSW type{};
    type.hInstance = GetModuleHandleW(nullptr);
    type.lpszClassName = className;
    type.lpfnWndProc = procedure;
    CHECK(RegisterClassW(&type));
    HWND root = hidden(), other = hidden();
    View view{hidden(root)}, otherView{hidden(other)};
    HMENU menu = GetSystemMenu(root, FALSE);
    CHECK(menu);
    int original = GetMenuItemCount(menu);
    CHECK(original > 0);

    CHECK(!hopInstallUpdates(&view, activateFirst)); // Missing wrapper export.
    available = true;
    CHECK(!hopInstallUpdates(nullptr, activateFirst));
    CHECK(!hopInstallUpdates(&view, nullptr));
    HANDLE thread = CreateThread(nullptr, 0, tryFromWorker, &view, 0, nullptr);
    CHECK(thread && WaitForSingleObject(thread, 5000) == WAIT_OBJECT_0);
    DWORD result;
    CHECK(GetExitCodeThread(thread, &result) && result == 0);
    CHECK(CloseHandle(thread));
    CHECK(GetMenuItemCount(menu) == original);

    CHECK(AppendMenuW(menu, MF_STRING, updates, L"Guest command"));
    CHECK(!hopInstallUpdates(&view, activateFirst));
    hopUpdateLabel("Ignored");
    expectLabel(menu, L"Guest command");
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates, 0) == forwarded);
    CHECK(RemoveMenu(menu, updates, MF_BYCOMMAND));

    CHECK(hopInstallUpdates(&view, activateFirst));
    CHECK(!hopInstallUpdates(&view, activateSecond));
    CHECK(!hopInstallUpdates(&otherView, activateSecond));
    CHECK(GetMenu(root) == nullptr && GetMenuItemCount(menu) == original + 1);
    CHECK(GetMenuItemID(menu, original) == updates);
    CHECK(GetMenuState(GetSystemMenu(other, FALSE), updates, MF_BYCOMMAND) == UINT(-1));
    expectLabel(menu, L"Updates\u2026");
    hopUpdateLabel(u8"Cancel Update Download\u2026");
    expectLabel(menu, L"Cancel Update Download\u2026");
    hopUpdateLabel("\xff");
    expectLabel(menu, L"Cancel Update Download\u2026");

    CHECK(SendMessageW(view.child, WM_SYSCOMMAND, updates, 0) == forwarded);
    CHECK(SendMessageW(other, WM_SYSCOMMAND, updates, 0) == forwarded);
    CHECK(SendMessageW(root, WM_COMMAND, updates, 0) == forwarded);
    CHECK(SendMessageW(root, WM_SYSCOMMAND, SC_CLOSE, 0) == forwarded);
    CHECK(first == 0 && second == 0);
    // The four low bits of WM_SYSCOMMAND are reserved by Windows.
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates | 7, 0) == 0);
    CHECK(first == 1 && second == 0);
    CHECK(DestroyWindow(view.child));
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates, 0) == 0);
    CHECK(first == 2);

    CHECK(RemoveMenu(menu, updates, MF_BYCOMMAND));
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates, 0) == forwarded);
    // A replacement system menu may independently reuse the same ID.
    GetSystemMenu(root, TRUE);
    HMENU replacement = GetSystemMenu(root, FALSE);
    CHECK(replacement && AppendMenuW(replacement, MF_STRING, updates, L"Replacement"));
    hopUpdateLabel("Ignored");
    expectLabel(replacement, L"Replacement");
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates, 0) == forwarded);
    CHECK(DestroyWindow(root));

    // WM_NCDESTROY frees the owner and the next window gets its own callback.
    CHECK(hopInstallUpdates(&otherView, activateSecond));
    expectLabel(GetSystemMenu(other, FALSE), L"Updates\u2026");
    CHECK(SendMessageW(other, WM_SYSCOMMAND, updates, 0) == 0);
    CHECK(first == 2 && second == 1);
    CHECK(DestroyWindow(other));
    CHECK(!IsWindow(otherView.child));
    hopUpdateLabel("Ignored after destruction");

    root = hidden();
    view.child = hidden(root);
    CHECK(hopInstallUpdates(&view, activateFirst));
    CHECK(SendMessageW(root, WM_SYSCOMMAND, updates, 0) == 0);
    CHECK(first == 3 && second == 1);
    CHECK(DestroyWindow(root));
    CHECK(UnregisterClassW(className, type.hInstance));
}
