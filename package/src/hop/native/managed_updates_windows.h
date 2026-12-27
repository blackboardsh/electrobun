// Append one command to the primary window's title-bar menu. A menu bar
// would change the client area and interfere with guest-managed menus.
#include <commctrl.h>
namespace spark_updates {
static constexpr UINT command = 0xEBD0; // Below SC_SIZE and aligned for WM_SYSCOMMAND.
static HWND owner;
static HMENU menu;
static void (*activate)();
static decltype(&DefSubclassProc) forward;
static decltype(&RemoveWindowSubclass) removeHook;

static LRESULT CALLBACK onMessage(HWND window, UINT msg, WPARAM w, LPARAM l,
                                  UINT_PTR id, DWORD_PTR) {
    if (msg == WM_SYSCOMMAND && (w & 0xfff0) == command && window == owner &&
        GetSystemMenu(owner, FALSE) == menu && GetMenuState(menu, command, MF_BYCOMMAND) != UINT(-1)) {
        activate();
        return 0;
    }
    if (msg == WM_NCDESTROY) {
        removeHook(window, onMessage, id);
        owner = nullptr;
        menu = nullptr;
    }
    return forward(window, msg, w, l);
}
}

extern "C" bool hopInstallUpdates(void *view, void (*callback)()) {
    using namespace spark_updates;
    auto handle = (Handle)symbol("wgpuViewGetNativeHandle");
    HWND window = handle ? GetAncestor((HWND)handle(view), GA_ROOT) : nullptr;
    if (!window || !callback || owner || GetWindowThreadProcessId(window, nullptr) != GetCurrentThreadId())
        return false;
    HMENU sys = GetSystemMenu(window, FALSE);
    if (!sys || GetMenuState(sys, command, MF_BYCOMMAND) != UINT(-1)) return false;
    static HMODULE controls = LoadLibraryExW(L"comctl32.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!controls) return false;
    auto install = (decltype(&SetWindowSubclass))GetProcAddress(controls, "SetWindowSubclass");
    forward = (decltype(&DefSubclassProc))GetProcAddress(controls, "DefSubclassProc");
    removeHook = (decltype(&RemoveWindowSubclass))GetProcAddress(controls, "RemoveWindowSubclass");
    if (!install || !forward || !removeHook || !install(window, onMessage, command, 0)) return false;
    if (!AppendMenuW(sys, MF_STRING, command, L"Updates\u2026")) {
        removeHook(window, onMessage, command);
        return false;
    }
    owner = window;
    menu = sys;
    activate = callback;
    return true;
}

extern "C" void hopUpdateLabel(const char *title) {
    using namespace spark_updates;
    wchar_t label[96];
    if (owner && GetSystemMenu(owner, FALSE) == menu &&
        MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, title, -1, label, 96))
        ModifyMenuW(menu, command, MF_BYCOMMAND | MF_STRING, command, label);
}
