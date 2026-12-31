#include <winsock2.h>   // Must come before Windows.h
#include <ws2tcpip.h>
#include <winhttp.h>
#include <Windows.h>
#include <windowsx.h>  // For GET_X_LPARAM and GET_Y_LPARAM
#include <string>
#include <cstring>
#include <functional>
#include <vector>
#include <iostream>
#include <fstream>
#include <sstream>
#include <ctime>
#include <chrono>
#include <functional>
#include <future>
#include <memory>
#include <utility>
#include <thread>
#include <cmath>
#include <limits>
#include <filesystem>
#include <windows.h>
#include <atomic>
#include "../shared/pending_resize_queue.h"
#include "../shared/retained_view_callback.h"
#include "dawn/webgpu.h"
#include "../shared/wgpu_cube.h"
#include "../shared/wgpu_request.h"
#include "../shared/wgpu_readback.h"
#include "dawn/native/D3D12Backend.h"
#include <wrl.h>
#include <WebView2.h>
#include "webview2_navigation.h"
#include <WebView2EnvironmentOptions.h>
#include <map>
#include <algorithm>
#include <stdint.h>
#include <shellapi.h>
#include <commctrl.h>
#include <mutex>
#include <atomic>
#include <cstdarg>
#include <roapi.h>
#include <winrt/Windows.Data.Json.h>
#include <winrt/base.h>
#include "../shared/windows_app_id.h"
#include <propkey.h>
#include <appmodel.h>
#include <shobjidl.h>  // For IFileOpenDialog
#include <shlobj.h>    // For SHGetKnownFolderPath, FOLDERID_Downloads
#include <shlguid.h>   // For CLSID_FileOpenDialog
#include <commdlg.h>   // For COMDLG_FILTERSPEC
#include <dcomp.h>     // For DirectComposition
#include <dxgi1_2.h>   // For DXGI 1.2 (CreateSwapChainForComposition)
#include <d3d11.h>     // For D3D11 (DComp swap chain creation)
#include <locale>      // For string conversion
#include <codecvt>     // For UTF-8 to wide string conversion
#include <d2d1.h>      // For Direct2D
#include <imm.h>       // IMM32 composition for native UI views
#include <dwmapi.h>    // DwmFlush frame pacing for native UI views
#include <UIAutomation.h> // UI Automation providers for native UI views
#include <condition_variable>
#ifndef WM_DPICHANGED_AFTERPARENT
#define WM_DPICHANGED_AFTERPARENT 0x02E3
#endif
#include <direct.h>    // For _getcwd

// Shared cross-platform utilities
#include "../shared/glob_match.h"
#include "../shared/callbacks.h"
#include "../shared/menu_callbacks.h"
#include "../shared/permissions.h"
#include "../shared/mime_types.h"
#include "../shared/config.h"
#include "../shared/preload_script.h"
#include "../shared/webview_html.h"
#include "../shared/cef_asset_access.h"
#include "../shared/webview_init.h"
#include "../shared/navigation_rules.h"
#include "../shared/thread_safe_map.h"
#include "../shared/shutdown_guard.h"
#include "../shared/ffi_helpers.h"
#include "../shared/json_menu_parser.h"
#include "../shared/download_event.h"
#include "../shared/app_paths.h"
#include "../shared/windows_utf.h"
#include "../shared/windows_notifications.h"
#include "../shared/windows_dialog_options.h"
#include "../shared/windows_profile_paths.h"
#include "../shared/windows_resource_paths.h"
#include "../shared/windows_asar.h"
#include "../shared/windows_asset_stream.h"
#include "../shared/windows_dpi.h"
#include "display_observer.h"
#include "power.h"
#include "tray.h"
#include "appearance_observer.h"
#include "windows_secret.h"
#include "window_controls.h"
#include "pointer_lock.h"
#include "save_as.h"
#include "clipboard.h"
#include "native_image.h"
#include "webview2_context_menu.h"
#include "file_drag.h"
#include "../shared/windows_hotkeys.h"
#include "../shared/windows_osr_bitmap.h"
#include "../shared/windows_cef_pump.h"
#include "../shared/windows_ui_frame_schedule.h"
#include "../shared/ui_ime.h"
#include "../shared/accelerator_parser.h"
#include "../shared/chromium_flags.h"
#include "../shared/webview2_permissions.h"
#include "../shared/webview2_options.h"
#include "../shared/webview2_download.h"
#include "../shared/webview2_network.h"
#include "../shared/webview2_window.h"
#include "../shared/view_transfer.h"
#include "../shared/webview2_clip.h"
#include "../shared/windows_overlay.h"
#include "../shared/webview2_session.h"
#include "../shared/cache_migration.h"
#include "../shared/views_url.h"
#include "../shared/console_forwarding.h"
#include "../shared/dialog_paths.h"
#include "../shared/cef_find_session.h"
#include "cef_page_zoom.h"
#include "../shared/menu_commands.h"

// DirectComposition compositor (GPU surface compositing for Windows)
#include "dcomp_compositor.h"

// DirectComposition zero-copy bridge state (per-surface)
// DCompBridgeState is defined later, after WGPU function pointer declarations.
// Forward declarations for the map:
struct DCompBridgeState;
static std::map<void*, std::shared_ptr<DCompBridgeState>> g_dcompBridges;
static std::mutex g_dcompBridgeMapMutex;

using namespace electrobun;

// Keep the launcher ABI compatible with libasar.dll. The destination is
// allocated exactly once and owned by the caller until asar_free_buffer.
extern "C" __declspec(dllexport) void* asar_open(const char* path) {
    if (!path) return nullptr;
    try {
        std::wstring widePath;
        if (!electrobun::utf8ToWide(path, widePath)) return nullptr;
        return electrobun::WindowsAsarArchive::open(
            electrobun::windowsExtendedLengthPath(widePath)).release();
    } catch (...) { return nullptr; }
}

extern "C" __declspec(dllexport) uint8_t* asar_read_file(void* archive, const char* path, uint64_t* size) {
    if (!size) return nullptr;
    *size = 0;
    if (!archive || !path) return nullptr;
    auto* asar = static_cast<electrobun::WindowsAsarArchive*>(archive);
    std::unique_ptr<uint8_t[]> buffer;
    size_t length = 0;
    if (!asar->readFile(path, [&](size_t bytes) {
        buffer.reset(new uint8_t[bytes]);
        length = bytes;
        return reinterpret_cast<char*>(buffer.get());
    })) return nullptr;
    *size = length;
    return buffer.release();
}

extern "C" __declspec(dllexport) void asar_free_buffer(uint8_t* buffer, uint64_t) {
    delete[] buffer;
}

extern "C" __declspec(dllexport) void asar_close(void* archive) {
    delete static_cast<electrobun::WindowsAsarArchive*>(archive);
}

// Push macro definitions to avoid conflicts with Windows headers
#pragma push_macro("GetNextSibling")
#pragma push_macro("GetFirstChild")
#undef GetNextSibling
#undef GetFirstChild

// CEF includes - always include for runtime detection
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/cef_browser.h"
#include "include/cef_command_line.h"
#include "include/cef_scheme.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_permission_handler.h"
#include "include/cef_dialog_handler.h"
#include "../shared/permissions_cef.h"
#include "../shared/cef_capture_consent.h"
#include "../shared/partition_context.h"
#include "include/cef_download_handler.h"
#include "include/cef_task.h"
#include "include/views/cef_display.h"
#include "../shared/webview_resources_cef.h"
#include "../shared/webview_output_cef.h"
#include "include/wrapper/cef_helpers.h"

// Restore macro definitions
#pragma pop_macro("GetFirstChild")
#pragma pop_macro("GetNextSibling")

// Link required Windows libraries
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "dcomp.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "d2d1.lib")
#pragma comment(lib, "imm32.lib")
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "uiautomationcore.lib")
#pragma comment(lib, "winhttp.lib")
#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "ws2_32.lib")
#pragma comment(linker, "/manifestdependency:\"type='win32' name='Microsoft.Windows.Common-Controls' version='6.0.0.0' processorArchitecture='*' publicKeyToken='6595b64144ccf1df' language='*'\"")


using namespace Microsoft::WRL;


// Ensure the exported functions have appropriate visibility
#define ELECTROBUN_EXPORT __declspec(dllexport)

extern "C" ELECTROBUN_EXPORT void setWebviewLifecycleHandler(electrobun::lifecycle::Handler handler) {
    electrobun::lifecycle::setHandler(handler);
}

// A navigation ID on ContentLoading cannot authenticate a queued message
// or permission request. WebMessageReceivedEventArgs(2) and
// PermissionRequestedEventArgs(3) lack a document identity, and a same-URL
// reload is indistinguishable. Host objects and the CEF bridge do not
// provide one either. Never install partial capabilities or retain callbacks.
using PolicyCurrentDocument = uint64_t (*)(uint32_t, const char*, bool);
using PolicyGrant = uint32_t (*)(uint32_t, uint64_t, const char*, bool, const char*);
using PolicyRequest = uint32_t (*)(uint32_t, uint64_t, const char*, bool, uint64_t, const char*, const char*);

extern "C" ELECTROBUN_EXPORT uint32_t installWebviewPolicy(
    uint32_t, const char*, uint32_t, PolicyCurrentDocument, PolicyGrant, PolicyRequest) {
    return 1; // unavailable
}

extern "C" ELECTROBUN_EXPORT uint32_t replyWebviewRequest(
    uint32_t, uint64_t, uint64_t, bool, const char*) {
    return 1; // No trusted delivery channel on Windows.
}

extern "C" ELECTROBUN_EXPORT void setMenuCallbackDispatcher(electrobun::MenuCallbackDispatcher dispatcher) {
    electrobun::configureMenuCallbackDispatcher(dispatcher);
}


#define WM_EXECUTE_SYNC_BLOCK (WM_USER + 1)
#define WM_EXECUTE_ASYNC_BLOCK (WM_USER + 2)
#define WM_DEVTOOLS_CREATE (WM_USER + 3)
#define WM_ELECTROBUN_NOTIFICATION (WM_USER + 4)

// Forward declarations
class AbstractView;
class ContainerView;
class NSWindow;
class NSStatusItem;
class WKWebView;
class MyScriptMessageHandlerWithReply;

// CEF function declarations
ELECTROBUN_EXPORT bool isCEFAvailable();

// Type definitions to match macOS types
typedef double CGFloat;

// Function pointer type definitions are in shared/callbacks.h
// Platform-specific aliases
typedef void (*HandlePostMessageWin)(uint32_t webviewId, const char* message);
typedef void (*callAsyncJavascriptCompletionHandler)(const char *messageId, uint32_t webviewId, uint32_t hostWebviewId, const char *responseJSON);
typedef SnapshotCallback zigSnapshotCallback;
typedef StatusItemHandler ZigStatusItemHandler;

// Window classes implemented by this DLL must be registered and created with
// the DLL's HINSTANCE. The host executable's module handle identifies a
// different class namespace.
static HINSTANCE g_hInstanceDll = NULL;

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        g_hInstanceDll = instance;
    }
    return TRUE;
}

static electrobun::WebviewHTML webviewHTML;

// Both Windows engines use the placeholder for empty as well as missing HTML.
static electrobun::WebviewHTML::Snapshot inlineHTMLForWebview(uint32_t id) {
    const auto html = webviewHTML.snapshot(id);
    if (html && !html->empty()) return html;
    static const auto placeholder = std::make_shared<const std::string>(
        "<html><body><h1>No content set</h1></body></html>");
    return placeholder;
}

// Global map to store container views by window handle
static PendingResizeQueue<AbstractView> g_pendingResizeQueue;
static std::map<HWND, std::unique_ptr<ContainerView>> g_containerViews;
static GetMimeType g_getMimeType = nullptr;
static GetHTMLForWebviewSync g_getHTMLForWebviewSync = nullptr;

// Global variables for CEF cache path isolation
static std::string g_electrobunChannel = "";
static std::string g_electrobunIdentifier = "";
static std::string g_electrobunName = "";

// Forward declaration for AbstractView
class AbstractView;

struct AllowedProtocols { bool views = true; bool appData = false; };
static std::map<uint32_t, AllowedProtocols> g_allowedProtocols;
static std::mutex g_allowedProtocolsMutex;

static bool protocolAllowed(uint32_t webviewId, bool appData) {
    std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
    auto it = g_allowedProtocols.find(webviewId);
    return it != g_allowedProtocols.end() && (appData ? it->second.appData : it->second.views);
}

// Forward declaration for navigation rules helper (defined after AbstractView class)
bool checkNavigationRules(AbstractView* view, const std::string& url);

// Forward declarations for HTML content management
extern "C" ELECTROBUN_EXPORT const char* getWebviewHTMLContent(uint32_t webviewId);
extern "C" ELECTROBUN_EXPORT void setWebviewHTMLContent(uint32_t webviewId, const char* htmlContent);

// Global mutex to serialize webview creation
static std::mutex g_webviewCreationMutex;

// Global map to store preload scripts by browser ID (needs to be early for load handler)
static std::map<int, std::string> g_preloadScripts;

static electrobun::CefAssetRegistry browserAssets;

// Global map to store CEFViews by container window handle (using void* to avoid forward declaration issues)
static std::map<HWND, void*> g_cefViews;
// Global map to store WebView2Views by container window handle (using void* to avoid forward declaration issues)
static std::map<HWND, void*> g_webview2Views;

// Global map to store pending CEF navigations for timing workaround - use browser ID instead of pointer
static std::map<int, std::string> g_pendingCefNavigations;
// Global map to store browser references by ID for safe access
static std::map<int, CefRefPtr<CefBrowser>> g_cefBrowsers;
// Global browser counter (moved from class static to global)
static int g_browser_count = 0;
static void destroyClosingCEFBrowserWindow(CefRefPtr<CefBrowser> browser);
static void closeCreatedCEFBrowser(CefRefPtr<CefBrowser> browser);
// Global map to store pending URLs for async browser creation
static std::map<HWND, std::string> g_pendingUrls;

// Global WebView2 instances - moved to global scope
static ComPtr<ICoreWebView2Controller> g_controller;
static ComPtr<ICoreWebView2> g_webview;

// Permission cache types and functions are in shared/permissions.h

static ComPtr<ICoreWebView2Environment> g_environment;  // Add global environment
static ComPtr<ICoreWebView2CustomSchemeRegistration> g_customScheme;
static ComPtr<ICoreWebView2EnvironmentOptions> g_envOptions;

static HMENU g_applicationMenu = NULL;
static bool autoHideApplicationMenu = false;

struct NativeMenuResources;
static std::map<HMENU, std::weak_ptr<NativeMenuResources>> g_menuResourcesByHandle;
struct NativeMenuResources {
    enum class Dispatch { ReturnCommand, NotifyByPosition };
    explicit NativeMenuResources(Dispatch mode) : dispatch(mode) {}
    const Dispatch dispatch;
    HMENU menu = nullptr;
    std::vector<HMENU> handles;
    electrobun::MenuCommands commands;
    bool valid = true;
    ZigStatusItemHandler handler = nullptr;
    uint32_t ownerId = 0;
    ~NativeMenuResources() {
        for (const auto handle : handles) g_menuResourcesByHandle.erase(handle);
        if (menu) DestroyMenu(menu);
    }
};
static std::shared_ptr<NativeMenuResources> g_applicationMenuResources;
static std::map<HWND, std::vector<std::shared_ptr<NativeMenuResources>>> g_openApplicationMenus;

static void registerNativeMenu(HMENU menu, const std::shared_ptr<NativeMenuResources>& resources) {
    if (!resources->menu) resources->menu = menu;
    // TrackPopupMenu(TPM_RETURNCMD) must return a command ID. Applying
    // MNS_NOTIFYBYPOS here would make the first action look like cancel.
    // All submenus inherit the dispatch mode of their owning menu tree.
    if (resources->dispatch == NativeMenuResources::Dispatch::ReturnCommand) return;
    resources->handles.push_back(menu);
    g_menuResourcesByHandle[menu] = resources;
    // Menubar commands identify the originating HMENU and position, so a
    // reentrant replacement cannot reinterpret an old ID as a new action.
    MENUINFO info = { sizeof(MENUINFO) };
    info.fMask = MIM_STYLE;
    info.dwStyle = MNS_NOTIFYBYPOS;
    SetMenuInfo(menu, &info);
}

// Accelerator table management for menu keyboard shortcuts
static std::vector<ACCEL> g_menuAccelerators;
static HACCEL g_hAccelTable = NULL;

// Transient notification icons share the dispatcher window, so each active
// balloon needs its own ID until the shell reports that it is done.
static electrobun::BalloonRegistry g_notifications;
using NotificationHandler = void (*)(const char*);
static std::atomic<NotificationHandler> g_notificationHandler{nullptr};

// Global state for custom window dragging
static BOOL g_isMovingWindow = FALSE;
static HWND g_targetWindow = NULL;
static POINT g_initialCursorPos = {};
static POINT g_initialWindowPos = {};
static std::map<HWND, bool> g_visibleOnAllWorkspaces;
static std::mutex g_visibleOnAllWorkspacesMutex;

// WebView positioning constants
static const int OFFSCREEN_OFFSET = -20000;

// DPI awareness must be selected before the first HWND is created. Electrobun
// is loaded into several different runtime executables, so setting it here is
// more reliable than depending on every runtime carrying the same manifest.
static void configurePerMonitorDpiAwareness() {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) return;

    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 is declared as ((HANDLE)-4).
    // Keep the dynamically-loaded calls compatible with older Windows SDKs.
    HANDLE perMonitorV2 = reinterpret_cast<HANDLE>(static_cast<INT_PTR>(-4));
    using SetProcessDpiAwarenessContextFn = BOOL(WINAPI*)(HANDLE);
    using SetThreadDpiAwarenessContextFn = HANDLE(WINAPI*)(HANDLE);

    bool processContextSelected = false;
    auto setProcessContext = reinterpret_cast<SetProcessDpiAwarenessContextFn>(
        GetProcAddress(user32, "SetProcessDpiAwarenessContext"));
    if (setProcessContext) {
        SetLastError(ERROR_SUCCESS);
        processContextSelected = setProcessContext(perMonitorV2) != FALSE;
        // A manifest or an earlier host call may already have selected the
        // process context. Do not try to replace it with a weaker fallback.
        if (!processContextSelected && GetLastError() == ERROR_ACCESS_DENIED) {
            processContextSelected = true;
        }
    }

    if (!processContextSelected) {
        HMODULE shcore = LoadLibraryW(L"shcore.dll");
        if (shcore) {
            using SetProcessDpiAwarenessFn = HRESULT(WINAPI*)(int);
            auto setProcessAwareness = reinterpret_cast<SetProcessDpiAwarenessFn>(
                GetProcAddress(shcore, "SetProcessDpiAwareness"));
            if (setProcessAwareness) {
                // PROCESS_PER_MONITOR_DPI_AWARE
                HRESULT result = setProcessAwareness(2);
                processContextSelected = SUCCEEDED(result) || result == E_ACCESSDENIED;
            }
            FreeLibrary(shcore);
        }
    }

    if (!processContextSelected) {
        using SetProcessDPIAwareFn = BOOL(WINAPI*)();
        auto setProcessDpiAware = reinterpret_cast<SetProcessDPIAwareFn>(
            GetProcAddress(user32, "SetProcessDPIAware"));
        if (setProcessDpiAware) setProcessDpiAware();
    }

    // Mixed-awareness hosts can have selected a weaker process default before
    // loading Electrobun. Ensure the UI/event-loop thread itself uses PMv2.
    auto setThreadContext = reinterpret_cast<SetThreadDpiAwarenessContextFn>(
        GetProcAddress(user32, "SetThreadDpiAwarenessContext"));
    if (setThreadContext) setThreadContext(perMonitorV2);
}

// Remote DevTools port
static int g_remoteDebugPort = 0;
static electrobun::WebView2Options g_webView2Options;

static bool IsPortAvailable(int port) {
    WSADATA wsaData;
    if (WSAStartup(MAKEWORD(2, 2), &wsaData) != 0) {
        return false;
    }
    SOCKET sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (sock == INVALID_SOCKET) {
        WSACleanup();
        return false;
    }
    int opt = 1;
    setsockopt(sock, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char*)&opt, sizeof(opt));

    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((u_short)port);

    int result = bind(sock, (struct sockaddr*)&addr, sizeof(addr));
    closesocket(sock);
    WSACleanup();
    return result == 0;
}

// CEF global variables
static std::atomic<bool> g_cef_initialized{false};
static CefRefPtr<CefApp> g_cef_app;
static electrobun::ChromiumFlagConfig g_userChromiumFlags;
static electrobun::AutoGrantPermissionSet g_autoGrantPermissions;
static HANDLE g_job_object = nullptr;  // Job object to track all child processes

static WCHAR g_shellAppId[35] = {};

static void clearWindowRelaunch(HWND hwnd) {
    if (!g_shellAppId[0]) return;
    winrt::com_ptr<IPropertyStore> store;
    if (FAILED(SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(store.put())))) return;
    PROPVARIANT empty{};
    for (const auto* key : {&PKEY_AppUserModel_ID, &PKEY_AppUserModel_RelaunchCommand,
                            &PKEY_AppUserModel_RelaunchDisplayNameResource, &PKEY_AppUserModel_RelaunchIconResource})
        store->SetValue(*key, empty);
}

static void configureWindowRelaunch(HWND hwnd) {
    if (!g_shellAppId[0]) return;
    const auto executable = electrobun::getModuleFileNameWide();
    if (executable.empty()) return;
    const auto launcher = std::filesystem::path(executable).parent_path() / L"launcher.exe";
    std::wstring displayName;
    if (!electrobun::utf8ToWide(g_electrobunName, displayName) || displayName.empty()) return;
    winrt::com_ptr<IPropertyStore> store;
    if (FAILED(SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(store.put())))) return;
    auto setString = [&](REFPROPERTYKEY key, const std::wstring& text) {
        PROPVARIANT value{};
        value.vt = VT_LPWSTR;
        value.pwszVal = const_cast<LPWSTR>(text.c_str());
        return store->SetValue(key, value);
    };
    // The Shell consumes the relaunch properties when the ID is assigned.
    // Never pin bun.exe directly, which would bypass launcher initialization.
    setString(PKEY_AppUserModel_RelaunchCommand, L"\"" + launcher.wstring() + L"\"");
    setString(PKEY_AppUserModel_RelaunchDisplayNameResource, displayName);
    setString(PKEY_AppUserModel_RelaunchIconResource, launcher.wstring() + L",0");
    setString(PKEY_AppUserModel_ID, g_shellAppId);
}

static void loadWebView2PermissionPolicy() {
    const std::wstring executablePath = electrobun::getModuleFileNameWide();
    if (executablePath.empty()) {
        g_autoGrantPermissions.clear();
        return;
    }

    const std::filesystem::path buildJsonPath =
        std::filesystem::path(executablePath).parent_path() /
        L".." / L"Resources" / L"build.json";
    const auto json = electrobun::readFileToString(buildJsonPath);
    // The dispatcher may start before the first controller initializes COM.
    g_autoGrantPermissions = electrobun::parseAutoGrantPermissions(json, &g_webView2Options.passwordAutosave);
    g_webView2Options.readBackgroundFlags(electrobun::parseChromiumFlags(json));
    const auto port = getenv("ELECTROBUN_WEBVIEW2_REMOTE_DEBUGGING_PORT");
    g_webView2Options.debugPort = electrobun::webView2DebugPort(port, g_remoteDebugPort, IsPortAvailable);
    if (const auto profile = getenv("ELECTROBUN_WEBVIEW2_REMOTE_DEBUGGING_PARTITION"))
        g_webView2Options.debugPartition = profile;

    if (!g_autoGrantPermissions.empty()) {
        printf(
            "WebView2: Loaded %zu auto-grant permission(s) from build.json\n",
            g_autoGrantPermissions.size());
    }
}

static bool shouldAutoGrantWebView2Permission(
    COREWEBVIEW2_PERMISSION_KIND kind) {
    using electrobun::AutoGrantPermission;
    AutoGrantPermission permission;
    switch (kind) {
        case COREWEBVIEW2_PERMISSION_KIND_CAMERA:
            permission = AutoGrantPermission::camera;
            break;
        case COREWEBVIEW2_PERMISSION_KIND_MICROPHONE:
            permission = AutoGrantPermission::microphone;
            break;
        case COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION:
            permission = AutoGrantPermission::geolocation;
            break;
        case COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS:
            permission = AutoGrantPermission::notifications;
            break;
        default:
            return false;
    }
    return electrobun::hasAutoGrantPermission(
        g_autoGrantPermissions, permission);
}

// Quit/shutdown coordination
static QuitRequestedHandler g_quitRequestedHandler = nullptr;
static std::atomic<bool> g_shutdownComplete{false};
static electrobun::WindowsHotkeys g_hotkeys;
static std::atomic<bool> g_eventLoopStopping{false};
static std::atomic<bool> g_cefShutdownTimedOut{false};
static std::atomic<int> g_pendingCefBrowserCreations{0};
static bool g_cefShutdownStartedOnUI = false;
static std::atomic<DWORD> g_mainThreadId{0};

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeSecret(
    uint32_t op, const char* service, const char* account, uint8_t* data,
    uint32_t length, uint32_t* used) {
    const windowsSecret::Provider api{CredReadW, CredWriteW, CredDeleteW, CredFree};
    return windowsSecret::perform(api, g_mainThreadId.load(), op, service, account, data, length, used);
}

static electrobun::WindowsCefPump g_cefPump;
static void runCEFMessagePump() {
    g_cefPump.run(CefDoMessageLoopWork);
}

static constexpr UINT_PTR CEF_SHUTDOWN_TIMER_ID = 3;
static constexpr UINT CEF_SHUTDOWN_TIMEOUT_MS = 3000;
static constexpr int CEF_GRACEFUL_SHUTDOWN_WAIT_MS = 15000;

static std::mutex g_remoteDevToolsThreadsMutex;
static std::vector<std::thread> g_remoteDevToolsThreads;

static void trackRemoteDevToolsThread(std::thread worker) {
    std::lock_guard<std::mutex> lock(g_remoteDevToolsThreadsMutex);
    g_remoteDevToolsThreads.push_back(std::move(worker));
}

static void joinRemoteDevToolsThreads() {
    std::vector<std::thread> workers;
    {
        std::lock_guard<std::mutex> lock(g_remoteDevToolsThreadsMutex);
        workers.swap(g_remoteDevToolsThreads);
    }
    for (auto& worker : workers) {
        if (worker.joinable()) {
            worker.join();
        }
    }
}

static void quitCEFMessageLoopWhenDrained() {
    if (g_eventLoopStopping.load() &&
        g_cefBrowsers.empty() &&
        g_pendingCefBrowserCreations.load() == 0) {
        const HWND pumpWindow = g_cefPump.window();
        if (pumpWindow) {
            KillTimer(pumpWindow, CEF_SHUTDOWN_TIMER_ID);
        }
        std::cout << "[CEF] All browsers reached OnBeforeClose" << std::endl;
        PostQuitMessage(0);
    }
}

static void trackCEFBrowser(CefRefPtr<CefBrowser> browser) {
    if (!browser) return;
    const auto [it, inserted] = g_cefBrowsers.emplace(
        browser->GetIdentifier(), browser);
    (void)it;
    if (inserted) {
        ++g_browser_count;
    }
}

static void untrackCEFBrowser(CefRefPtr<CefBrowser> browser) {
    if (!browser) return;
    if (g_cefBrowsers.erase(browser->GetIdentifier()) != 0 &&
        g_browser_count > 0) {
        --g_browser_count;
    }
}

class ElectrobunCefApp : public CefApp, public CefBrowserProcessHandler {
public:
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    void OnScheduleMessagePumpWork(int64_t delay_ms) override {
        if (!g_eventLoopStopping.load()) g_cefPump.schedule(delay_ms);
    }

    void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override {
        // Windows default flags — can be overridden via chromiumFlags in config
        static const std::vector<electrobun::DefaultFlag> defaults = {
            {"disable-web-security", ""},
            {"disable-features=VizDisplayCompositor", ""},
            {"remote-allow-origins", "*"},
            {"allow-insecure-localhost", ""},
            // Occlusion is tracked in the browser process; without this a
            // freshly shown window can report hidden and throttle its timers.
            {"disable-backgrounding-occluded-windows", ""},
        };
        electrobun::applyDefaultFlags(defaults, g_userChromiumFlags.skip, command_line);

        // Apply user-defined chromium flags from build.json
        electrobun::applyChromiumFlags(g_userChromiumFlags, command_line);
    }

    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        // Register views:// scheme
        registrar->AddCustomScheme("views",
            CEF_SCHEME_OPTION_STANDARD |
            CEF_SCHEME_OPTION_CORS_ENABLED |
            CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CSP_BYPASSING |
            CEF_SCHEME_OPTION_FETCH_ENABLED);
        registrar->AddCustomScheme("appdata",
            CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_CORS_ENABLED |
            CEF_SCHEME_OPTION_SECURE | CEF_SCHEME_OPTION_FETCH_ENABLED);
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunCefApp);
};

// Forward declaration for CEF client (needed for load handler)
class ElectrobunCefClient;

static lifecycle::CefNavigation* cefNavigation(ElectrobunCefClient* client, CefBrowser* browser);

// Only the owning CEF browser can advance or revoke this one document.
// Keep its routing state independent of the client reference cleared by UI
// teardown: IO must still deny reserved routes after detach.
struct CefResourceOwner {
    CefWebviewResources routes;
    int browserId = 0; // UI thread only
    bool fresh = true;
    void revoke(CefRefPtr<CefBrowser> browser) {
        if (browser && browser->GetIdentifier() == browserId) routes.revoke();
    }
};

// CEF Load Handler for debugging navigation
class ElectrobunLoadHandler : public CefLoadHandler {
public:
    std::shared_ptr<CefResourceOwner> resources;
    std::shared_ptr<CefWebviewOutput> output;
    uint32_t webview_id_ = 0;
    WebviewEventHandler webview_event_handler_ = nullptr;
    CefRefPtr<ElectrobunCefClient> client_ = nullptr;

    ElectrobunLoadHandler() {}

    void SetWebviewId(uint32_t id) { webview_id_ = id; }
    void SetWebviewEventHandler(WebviewEventHandler handler) { webview_event_handler_ = handler; }
    void SetClient(CefRefPtr<ElectrobunCefClient> client) { client_ = client; }

    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool, bool) override {
        if (!loading && output) output->settled(browser);
    }
    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) override;
    void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override;
    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode errorCode, const CefString& errorText, const CefString& failedUrl) override {
        if (frame && frame->IsMain()) {
            if (output) output->failed(browser);
            if (resources) resources->revoke(browser);
            if (auto* navigation = cefNavigation(client_.get(), browser.get())) {
                navigation->fail(webview_id_, failedUrl.ToString(), errorCode, errorCode == ERR_ABORTED);
            }
        }
        std::cout << "[CEF] LoadError: " << static_cast<int>(errorCode)
                  << " - " << errorText.ToString()
                  << " for URL: " << failedUrl.ToString() << std::endl;
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunLoadHandler);
};

// Global map to store CEF clients for browser connection
static std::map<HWND, CefRefPtr<ElectrobunCefClient>> g_cefClients;

// Forward declaration for helper functions (defined after class definitions)
void SetBrowserOnClient(CefRefPtr<ElectrobunCefClient> client, CefRefPtr<CefBrowser> browser);
void SetBrowserOnCEFView(HWND parentWindow, CefRefPtr<CefBrowser> browser);
void SetWebViewOnWebView2View(HWND containerWindow, void* webview);

// CEF Life Span Handler for async browser creation
class ElectrobunLifeSpanHandler : public CefLifeSpanHandler {
public:
    std::shared_ptr<CefResourceOwner> resources;
    std::shared_ptr<CefWebviewOutput> output;
    WebviewEventHandler popupHandler = nullptr;
    uint32_t popupOwner = 0;

    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int,
                       const CefString& target, const CefString&, WindowOpenDisposition,
                       bool userGesture, const CefPopupFeatures&, CefWindowInfo&,
                       CefRefPtr<CefClient>&, CefBrowserSettings&,
                       CefRefPtr<CefDictionaryValue>&, bool*) override {
        // Never let page content create an unmanaged browser that shares our client.
        if (popupHandler && !owner_detached_.load() && !g_eventLoopStopping.load()) {
            using winrt::Windows::Data::Json::JsonValue;
            winrt::Windows::Data::Json::JsonObject event;
            event.SetNamedValue(L"url", JsonValue::CreateStringValue(target.ToWString()));
            event.SetNamedValue(L"isCmdClick", JsonValue::CreateBooleanValue(false));
            event.SetNamedValue(L"modifierFlags", JsonValue::CreateNumberValue(0));
            event.SetNamedValue(L"userGesture", JsonValue::CreateBooleanValue(userGesture));
            const auto json = winrt::to_string(event.Stringify());
            popupHandler(popupOwner, _strdup("new-window-open"), _strdup(json.c_str()));
        }
        return true;
    }

    void MarkInitialBrowserCreationPending() {
        bool expected = false;
        if (initial_browser_creation_pending_.compare_exchange_strong(
                expected, true)) {
            g_pendingCefBrowserCreations.fetch_add(1);
        }
    }

    void ResolveInitialBrowserCreationPending() {
        if (initial_browser_creation_pending_.exchange(false)) {
            g_pendingCefBrowserCreations.fetch_sub(1);
        }
    }

    void SetBrowserCreatedCallback(
        std::function<void(CefRefPtr<CefBrowser>)> callback) {
        std::lock_guard<std::mutex> lock(callback_mutex_);
        if (!owner_detached_.load()) {
            browser_created_callback_ = std::move(callback);
        }
    }

    void DetachOwnerCallback() {
        owner_detached_.store(true);
        std::lock_guard<std::mutex> lock(callback_mutex_);
        browser_created_callback_ = nullptr;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        // Track every browser, including popups created by page content. The
        // shutdown barrier must not report drained while any CEF browser lives.
        trackCEFBrowser(browser);

        // CreateBrowser is asynchronous so native->runtime callbacks cannot
        // re-enter Bun before initWebview has returned and installed its native
        // pointer. Only the first browser created by this client resolves the
        // initial creation request; later popup browsers are tracked normally.
        ResolveInitialBrowserCreationPending();

        std::function<void(CefRefPtr<CefBrowser>)> callback;
        {
            std::lock_guard<std::mutex> lock(callback_mutex_);
            if (!owner_detached_.load()) {
                callback = std::move(browser_created_callback_);
            }
            browser_created_callback_ = nullptr;
        }

        if (g_eventLoopStopping.load() || owner_detached_.load()) {
            closeCreatedCEFBrowser(browser);
            quitCEFMessageLoopWhenDrained();
            return;
        }

        if (callback) {
            callback(browser);
        }
    }

    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        std::cout << "[CEF] DoClose: Browser ID " << browser->GetIdentifier()
                  << ", browser_count=" << g_browser_count << std::endl;

        if (!g_eventLoopStopping.load()) {
            // Windowless browsers have no native child to destroy. CEF closes
            // them immediately when we return false; the owner stays alive.
            if (browser->GetHost()->IsWindowRenderingDisabled()) return false;
            // Returning true suppresses CEF's WM_CLOSE to our top-level owner,
            // but also makes us responsible for completing native teardown.
            // Force-closing alone leaves the browser partially closed forever.
            destroyClosingCEFBrowserWindow(browser);
            return true;
        }

        // During application shutdown WindowProc bypasses application close
        // callbacks and destroys the top-level owner. Returning false asks CEF
        // to send that final WM_CLOSE and complete its documented windowed-
        // browser close sequence.
        std::cout << "[CEF] DoClose: Returning false for final owner teardown" << std::endl;
        return false;
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        std::cout << "[CEF] OnBeforeClose: Browser ID " << browser->GetIdentifier() << " closing" << std::endl;

        if (output) output->close(browser);
        browserAssets.close(browser->GetIdentifier());
        if (resources) resources->revoke(browser);
        untrackCEFBrowser(browser);

        std::cout << "[CEF] Remaining browsers: " << g_browser_count << std::endl;

        quitCEFMessageLoopWhenDrained();

        // Note: Do NOT quit the message loop here when browser count reaches 0.
        // OOPIFs are CEF browsers that can be removed while the main window stays open.
        // Window/app closing is handled separately by the window close handlers.
    }

private:
    std::mutex callback_mutex_;
    std::function<void(CefRefPtr<CefBrowser>)> browser_created_callback_;
    std::atomic<bool> initial_browser_creation_pending_{false};
    std::atomic<bool> owner_detached_{false};
    IMPLEMENT_REFCOUNTING(ElectrobunLifeSpanHandler);
};

// Forward declaration for DevTools callback
class ElectrobunCefClient;
typedef void (*RemoteDevToolsClosedCallback)(
    void* ctx, int target_id, bool browserClosed);
void RemoteDevToolsClosed(void* ctx, int target_id, bool browserClosed);
static constexpr UINT WM_DESTROY_DEVTOOLS_WINDOW = WM_APP + 0x31;

// Lightweight CefClient for the DevTools browser window
class RemoteDevToolsClient : public CefClient, public CefLifeSpanHandler {
public:
    RemoteDevToolsClient(RemoteDevToolsClosedCallback callback, void* ctx, int target_id)
        : callback_(callback), ctx_(ctx), target_id_(target_id) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override {
        return this;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        trackCEFBrowser(browser);
    }

    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        // DevTools normally hides WM_CLOSE. Send an explicit hierarchy-
        // teardown message instead so OnBeforeClose is guaranteed to follow.
        if (browser && browser->GetHost()) {
            const HWND browserWindow = browser->GetHost()->GetWindowHandle();
            const HWND ownerWindow = browserWindow
                ? GetAncestor(browserWindow, GA_ROOT)
                : nullptr;
            if (ownerWindow) {
                PostMessageW(
                    ownerWindow, WM_DESTROY_DEVTOOLS_WINDOW, 0, 0);
            }
        }
        return true;
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        untrackCEFBrowser(browser);
        if (callback_) {
            callback_(ctx_, target_id_, true);
        }
        quitCEFMessageLoopWhenDrained();
    }

    void DetachCallback() {
        callback_ = nullptr;
        ctx_ = nullptr;
    }

private:
    RemoteDevToolsClosedCallback callback_ = nullptr;
    void* ctx_ = nullptr;
    int target_id_ = 0;
    IMPLEMENT_REFCOUNTING(RemoteDevToolsClient);
};

// DevTools window class and WndProc
struct DevToolsWindowContext {
    RemoteDevToolsClosedCallback close_callback = nullptr;
    void* ctx = nullptr;
    int target_id = 0;
    CefRefPtr<CefBrowser> browser;
};

static std::once_flag g_devtoolsClassRegistered;
static const wchar_t* DEVTOOLS_WINDOW_CLASS = L"ElectrobunDevToolsClass";

static LRESULT CALLBACK DevToolsWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    DevToolsWindowContext* dtCtx = nullptr;

    if (msg == WM_NCCREATE) {
        CREATESTRUCTW* cs = (CREATESTRUCTW*)lParam;
        dtCtx = (DevToolsWindowContext*)cs->lpCreateParams;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)dtCtx);
    } else {
        dtCtx = (DevToolsWindowContext*)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    }

    switch (msg) {
        case WM_DESTROY_DEVTOOLS_WINDOW:
            DestroyWindow(hwnd);
            return 0;

        case WM_CLOSE:
            if (g_eventLoopStopping.load()) {
                DestroyWindow(hwnd);
                return 0;
            }
            // Hide the window instead of destroying it to avoid CEF teardown issues
            ShowWindow(hwnd, SW_HIDE);
            if (dtCtx && dtCtx->close_callback) {
                dtCtx->close_callback(dtCtx->ctx, dtCtx->target_id, false);
            }
            return 0;

        case WM_SIZE:
            if (dtCtx && dtCtx->browser) {
                HWND browserHwnd = dtCtx->browser->GetHost()->GetWindowHandle();
                if (browserHwnd) {
                    RECT rect;
                    GetClientRect(hwnd, &rect);
                    SetWindowPos(browserHwnd, nullptr, 0, 0,
                                 rect.right - rect.left, rect.bottom - rect.top,
                                 SWP_NOZORDER);
                }
            }
            break;

        case WM_DESTROY:
            return 0;
    }

    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

static void EnsureDevToolsWindowClassRegistered() {
    std::call_once(g_devtoolsClassRegistered, []() {
        WNDCLASSW wc = {};
        wc.lpfnWndProc = DevToolsWndProc;
        wc.hInstance = g_hInstanceDll;
        wc.lpszClassName = DEVTOOLS_WINDOW_CLASS;
        wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
        wc.hCursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
        wc.style = CS_HREDRAW | CS_VREDRAW;
        RegisterClassW(&wc);
    });
}

// WebView2 can receive an archive entry directly in its response stream.
// Loose files, CEF and custom scripts retain the string interface.
std::string loadViewsFile(const std::string& path, IStream** archiveStream = nullptr);

static std::string loadAppDataFile(const std::string& url) {
    const std::string relative = normalizeViewsRelativePath(url);
    if (relative.empty()) return "";
    std::wstring relativeWide, identifierWide, channelWide;
    if (!electrobun::utf8ToWide(relative, relativeWide) ||
        !electrobun::utf8ToWide(g_electrobunIdentifier, identifierWide) ||
        !electrobun::utf8ToWide(g_electrobunChannel, channelWide)) return "";
    const std::wstring base = electrobun::getEnvironmentVariableWide(L"LOCALAPPDATA");
    if (base.empty()) return "";
    std::error_code ec;
    const auto root = std::filesystem::weakly_canonical(
        std::filesystem::path(buildAppDataPath(base, identifierWide, channelWide, L"", L'\\')), ec);
    if (ec) return "";
    const auto target = std::filesystem::weakly_canonical(root / relativeWide, ec);
    if (ec) return "";
    auto rootIt = root.begin(), targetIt = target.begin();
    for (; rootIt != root.end(); ++rootIt, ++targetIt) {
        if (targetIt == target.end() || _wcsicmp(rootIt->c_str(), targetIt->c_str()) != 0) return "";
    }
    if (!std::filesystem::is_regular_file(target, ec) || ec) return "";
    std::ifstream stream(electrobun::windowsExtendedLengthPath(target), std::ios::binary);
    return stream ? electrobun::readAssetBytes(*stream.rdbuf()) : "";
}

// CEF Resource Handler for views:// scheme (based on Mac implementation)
class ElectrobunSchemeHandler : public CefResourceHandler {
public:
    explicit ElectrobunSchemeHandler(electrobun::CefAssetRegistry::Grant grant)
        : response_(std::move(grant)) {}

    bool Open(CefRefPtr<CefRequest> request, bool& handle_request, CefRefPtr<CefCallback> callback) override {
        handle_request = true; // false on failure would invoke legacy ProcessRequest
        const std::string url = request->GetURL();
        return response_.open(url, [&](uint32_t id, bool appData, electrobun::WebviewResponseBody& body) {
            const auto path = normalizeViewsRelativePath(url);
            if (!appData && path == "internal/index.html") {
                body.startHTML(inlineHTMLForWebview(id));
            } else {
                body.startFile() = appData ? loadAppDataFile(url) : loadViewsFile(path);
            }
            mimeType_ = electrobun::mimeTypeForPath(path);
            return body.size() != 0;
        });
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& response_length, CefString& redirectUrl) override {
        if (!response_.ready()) {
            response->SetStatus(404);
            response_length = 0;
            return;
        }
        response->SetStatus(200);
        response->SetMimeType(mimeType_);
        CefResponse::HeaderMap headers;
        headers.emplace("Access-Control-Allow-Origin", "*");
        headers.emplace("X-Content-Type-Options", "nosniff");
        response->SetHeaderMap(headers);
        response_length = static_cast<int64_t>(response_.size());
    }

    bool Read(void* data_out, int bytes_to_read, int& bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        return response_.read(data_out, bytes_to_read, bytes_read);
    }

    void Cancel() override { response_.cancel(); }

private:
    electrobun::CefAssetResponse response_;
    std::string mimeType_;
    IMPLEMENT_REFCOUNTING(ElectrobunSchemeHandler);
};

// CEF Scheme Handler Factory
class ElectrobunSchemeHandlerFactory : public CefSchemeHandlerFactory {
public:
    CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser> browser,
                                       CefRefPtr<CefFrame> frame,
                                       const CefString& scheme_name,
                                       CefRefPtr<CefRequest> request) override {
        // A null handler falls back to default handling. Deny unowned requests explicitly.
        return new ElectrobunSchemeHandler(browser ? browserAssets.find(browser->GetIdentifier()) : nullptr);
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunSchemeHandlerFactory);
};

// CEF Response Filter for script injection
#include "../shared/cef_response_filter.h"

// Forward declaration for ElectrobunCefClient
class ElectrobunCefClient;

// CEF Resource Request Handler to inject preload scripts via response filter
class ElectrobunResourceRequestHandler : public CefResourceRequestHandler {
public:
    CefRefPtr<ElectrobunCefClient> client_ = nullptr;

    ElectrobunResourceRequestHandler(CefRefPtr<ElectrobunCefClient> client) : client_(client) {}

    // Response filter to inject preload scripts into HTML before parsing
    // This ensures scripts execute BEFORE any page JavaScript
    CefRefPtr<CefResponseFilter> GetResourceResponseFilter(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        CefRefPtr<CefResponse> response) override;

    IMPLEMENT_REFCOUNTING(ElectrobunResourceRequestHandler);
};

// CEF Request Handler for views:// scheme support
class ElectrobunRequestHandler : public CefRequestHandler {
public:
    std::shared_ptr<CefResourceOwner> resources;
    std::shared_ptr<CefWebviewOutput> output;
    uint32_t webview_id_ = 0;
    WebviewEventHandler webview_event_handler_ = nullptr;
    AbstractView* abstract_view_ = nullptr;
    CefRefPtr<ElectrobunCefClient> client_ = nullptr;

    // Static debounce timestamp for ctrl+click handling
    static double lastCtrlClickTime;

    ElectrobunRequestHandler() {}

    void SetWebviewId(uint32_t id) { webview_id_ = id; }
    void SetWebviewEventHandler(WebviewEventHandler handler) { webview_event_handler_ = handler; }
    void SetAbstractView(AbstractView* view) { abstract_view_ = view; }
    void SetClient(CefRefPtr<ElectrobunCefClient> client) { client_ = client; }

    // Return resource request handler to enable response filtering
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        bool is_navigation,
        bool is_download,
        const CefString& request_initiator,
        bool& disable_default_handling) override {
        if (resources) {
            if (auto handler = resources->routes.intercept(browser, frame, request, is_navigation,
                    is_download, request_initiator, disable_default_handling)) return handler;
        }
        if (client_) {
            return new ElectrobunResourceRequestHandler(client_);
        }
        return nullptr;
    }

    void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status,
                                   int errorCode, const CefString&) override {
        if (output) output->invalidate(browser);
        if (resources) resources->revoke(browser);
        if (auto* navigation = cefNavigation(client_.get(), browser.get())) {
            navigation->rendererGone(webview_id_, errorCode ? errorCode : static_cast<int32_t>(status),
                status == TS_PROCESS_CRASHED ? "crashed" : "terminated");
        }
    }

    // Handle navigation requests with Ctrl+click detection
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       CefRefPtr<CefRequest> request,
                       bool user_gesture,
                       bool is_redirect) override {
        std::string url = request->GetURL().ToString();

        if (resources && frame && frame->IsMain()) resources->routes.begin(browser, url);
        if (output && frame && frame->IsMain()) output->beginNavigation(browser);
        // Check if Ctrl key is held
        SHORT ctrlState = GetKeyState(VK_CONTROL);
        bool isCtrlHeld = (ctrlState & 0x8000) != 0;

        printf("[CEF OnBeforeBrowse] url=%s user_gesture=%d is_redirect=%d ctrlState=0x%04X isCtrlHeld=%d hasHandler=%d webviewId=%u\n",
               url.c_str(), user_gesture, is_redirect, ctrlState, isCtrlHeld, webview_event_handler_ != nullptr, webview_id_);

        if (isCtrlHeld && !is_redirect && webview_event_handler_) {
            // Debounce: ignore ctrl+click navigations within 500ms
            auto now = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch()).count() / 1000.0;

            printf("[CEF OnBeforeBrowse] Ctrl held! now=%.3f lastTime=%.3f diff=%.3f\n",
                   now, lastCtrlClickTime, now - lastCtrlClickTime);

            if (now - lastCtrlClickTime >= 0.5) {
                lastCtrlClickTime = now;

                // Escape URL for JSON
                std::string escapedUrl;
                for (char c : url) {
                    switch (c) {
                        case '"': escapedUrl += "\\\""; break;
                        case '\\': escapedUrl += "\\\\"; break;
                        default: escapedUrl += c; break;
                    }
                }

                std::string eventData = "{\"url\":\"" + escapedUrl +
                                       "\",\"isCmdClick\":true,\"modifierFlags\":0}";
                if (frame && frame->IsMain()) {
                    if (auto* navigation = cefNavigation(client_.get(), browser.get())) {
                        navigation->before(webview_id_, url, false, false);
                    }
                }
                printf("[CEF OnBeforeBrowse] Firing new-window-open: %s\n", eventData.c_str());
                // Use strdup to create persistent copies for the FFI callback
                webview_event_handler_(webview_id_, _strdup("new-window-open"), _strdup(eventData.c_str()));
                return true;  // Cancel navigation
            } else {
                printf("[CEF OnBeforeBrowse] Debounced - too soon after last ctrl+click\n");
            }
        }

        // Check navigation rules synchronously from native-stored rules
        // Navigation is allowed by default
        bool shouldAllow = true;
        if (abstract_view_) {
            shouldAllow = checkNavigationRules(abstract_view_, url);
        }

        if (frame && frame->IsMain()) {
            if (auto* navigation = cefNavigation(client_.get(), browser.get())) {
                navigation->before(webview_id_, url, shouldAllow, is_redirect);
            }
        }

        // Fire will-navigate event with allowed status
        if (webview_event_handler_) {
            // Escape URL for JSON
            std::string escapedUrl;
            for (char c : url) {
                switch (c) {
                    case '"': escapedUrl += "\\\""; break;
                    case '\\': escapedUrl += "\\\\"; break;
                    default: escapedUrl += c; break;
                }
            }
            std::string eventData = "{\"url\":\"" + escapedUrl + "\",\"allowed\":" +
                                   (shouldAllow ? "true" : "false") + "}";
            webview_event_handler_(webview_id_, _strdup("will-navigate"), _strdup(eventData.c_str()));
        }

        return !shouldAllow;  // Return true to cancel navigation
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunRequestHandler);
};

// Initialize static debounce timestamp
double ElectrobunRequestHandler::lastCtrlClickTime = 0;

// CEF Context Menu Handler for devtools support
class ElectrobunContextMenuHandler : public CefContextMenuHandler {
public:
    ElectrobunContextMenuHandler() {}
    
    void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
        // Add "Inspect Element" menu item
        model->AddSeparator();
        model->AddItem(26501, "Inspect Element");
    }
    
    // Defined out-of-line after ElectrobunCefClient (needs full class definition)
    bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override;

private:
    IMPLEMENT_REFCOUNTING(ElectrobunContextMenuHandler);
};

// CEF Permission Handler for user media and other permissions
class ElectrobunPermissionHandler : public CefPermissionHandler {
public:
    bool OnRequestMediaAccessPermission(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString& requesting_origin,
        uint32_t requested_permissions,
        CefRefPtr<CefMediaAccessCallback> callback) override {
        if (electrobun::rejectNonDeviceMedia(requested_permissions, callback)) return true;
        
        std::string origin = requesting_origin.ToString();
        printf("CEF: Media access permission requested for %s (permissions: %u)\n", origin.c_str(), requested_permissions);

        // views:// is the app's own bundled-asset shell — always trusted, never prompt.
        if (origin.find("views://") == 0) {
            callback->Continue(requested_permissions);
            return true;
        }

        // Check cache first
        PermissionStatus cachedStatus = getPermissionFromCache(origin, PermissionType::USER_MEDIA);
        
        if (cachedStatus == PermissionStatus::ALLOWED) {
            printf("CEF: Using cached permission: User previously allowed media access for %s\n", origin.c_str());
            callback->Continue(requested_permissions); // Allow all requested permissions
            return true;
        } else if (cachedStatus == PermissionStatus::DENIED) {
            printf("CEF: Using cached permission: User previously blocked media access for %s\n", origin.c_str());
            callback->Cancel();
            return true;
        }
        
        // No cached permission, show dialog
        printf("CEF: No cached permission found for %s, showing dialog\n", origin.c_str());
        
        // Show Windows message box
        std::string message = "This page wants to access your camera and/or microphone.\n\nDo you want to allow this?";
        std::string title = "Camera & Microphone Access";
        
        int result = electrobun::messageBoxUtf8(
            nullptr,
            message,
            title,
            MB_YESNO | MB_ICONQUESTION | MB_TOPMOST
        );
        
        // Handle response and cache the decision
        if (result == IDYES) {
            callback->Continue(requested_permissions); // Allow all requested permissions
            cachePermission(origin, PermissionType::USER_MEDIA, PermissionStatus::ALLOWED);
            printf("CEF: User allowed media access for %s (cached)\n", origin.c_str());
        } else {
            callback->Cancel();
            cachePermission(origin, PermissionType::USER_MEDIA, PermissionStatus::DENIED);
            printf("CEF: User blocked media access for %s (cached)\n", origin.c_str());
        }
        
        return true; // We handled the permission request
    }
    
    bool OnShowPermissionPrompt(
        CefRefPtr<CefBrowser> browser,
        uint64_t prompt_id,
        const CefString& requesting_origin,
        uint32_t requested_permissions,
        CefRefPtr<CefPermissionPromptCallback> callback) override {
        if (electrobun::rejectCapturedSurfaceControl(requested_permissions, callback)) return true;
        
        std::string origin = requesting_origin.ToString();
        printf("CEF: Permission prompt requested for %s (permissions: %u)\n", origin.c_str(), requested_permissions);

        // views:// is the app's own bundled-asset shell — always trusted, never prompt.
        // This also covers Chromium's new Loopback/Local Network Access gate triggered
        // by the per-webview RPC websocket to ws://localhost:<port>.
        if (origin.find("views://") == 0) {
            callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
            return true;
        }

        // Handle different permission types
        PermissionType permType = PermissionType::OTHER;
        std::string message;
        std::string title = "Permission Request";

        // Check for specific permission types
        if (requested_permissions & CEF_PERMISSION_TYPE_CAMERA_STREAM ||
            requested_permissions & CEF_PERMISSION_TYPE_MIC_STREAM) {
            permType = PermissionType::USER_MEDIA;
            message = "This page wants to access your camera and/or microphone.\n\nDo you want to allow this?";
            title = "Camera & Microphone Access";
        } else if (requested_permissions & CEF_PERMISSION_TYPE_GEOLOCATION) {
            permType = PermissionType::GEOLOCATION;
            message = "This page wants to access your location.\n\nDo you want to allow this?";
            title = "Location Access";
        } else if (requested_permissions & CEF_PERMISSION_TYPE_NOTIFICATIONS) {
            permType = PermissionType::NOTIFICATIONS;
            message = "This page wants to show notifications.\n\nDo you want to allow this?";
            title = "Notification Permission";
        } else {
            // Unrecognized permission type — name what's being requested instead of
            // a generic "additional permissions" dialog so the user can decide.
            message = "This page is requesting permission for: " +
                      electrobun::describeCefPermissions(requested_permissions) +
                      ".\n\nDo you want to allow this?";
        }

        // Check cache first
        PermissionStatus cachedStatus = getPermissionFromCache(origin, permType);
        
        if (cachedStatus == PermissionStatus::ALLOWED) {
            printf("CEF: Using cached permission: User previously allowed %s for %s\n", title.c_str(), origin.c_str());
            callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
            return true;
        } else if (cachedStatus == PermissionStatus::DENIED) {
            printf("CEF: Using cached permission: User previously blocked %s for %s\n", title.c_str(), origin.c_str());
            callback->Continue(CEF_PERMISSION_RESULT_DENY);
            return true;
        }
        
        // No cached permission, show dialog
        printf("CEF: No cached permission found for %s, showing dialog\n", origin.c_str());
        
        // Show Windows message box
        int result = electrobun::messageBoxUtf8(
            nullptr,
            message,
            title,
            MB_YESNO | MB_ICONQUESTION | MB_TOPMOST
        );
        
        // Handle response and cache the decision
        if (result == IDYES) {
            callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
            cachePermission(origin, permType, PermissionStatus::ALLOWED);
            printf("CEF: User allowed %s for %s (cached)\n", title.c_str(), origin.c_str());
        } else {
            callback->Continue(CEF_PERMISSION_RESULT_DENY);
            cachePermission(origin, permType, PermissionStatus::DENIED);
            printf("CEF: User blocked %s for %s (cached)\n", title.c_str(), origin.c_str());
        }
        
        return true; // We handled the permission request
    }
    
    void OnDismissPermissionPrompt(
        CefRefPtr<CefBrowser> browser,
        uint64_t prompt_id,
        cef_permission_request_result_t result) override {
        
        printf("CEF: Permission prompt %I64u dismissed with result %d\n", prompt_id, result);
        // Optional: Handle prompt dismissal if needed
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunPermissionHandler);
};

// Helper functions for string conversion
std::wstring StringToWString(const std::string& str) {
    std::wstring result;
    if (!electrobun::utf8ToWide(str, result)) {
        return L"";
    }
    return result;
}

std::string WStringToString(const std::wstring& wstr) {
    std::string result;
    if (!electrobun::wideToUtf8(wstr, result)) {
        return "";
    }
    return result;
}

// CEF Dialog Handler for file dialogs
class ElectrobunDialogHandler : public CefDialogHandler {
public:
    bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                      FileDialogMode mode,
                      const CefString& title,
                      const CefString& default_file_path,
                      const std::vector<CefString>& accept_filters,
                      const std::vector<CefString>& accept_extensions,
                      const std::vector<CefString>& accept_descriptions,
                      CefRefPtr<CefFileDialogCallback> callback) override {
        
        printf("CEF Windows: File dialog requested - mode: %d\n", static_cast<int>(mode));
        
        // Run file dialog on main thread using Windows native dialog
        HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
        if (FAILED(hr)) {
            callback->Continue(std::vector<CefString>());
            return true;
        }
        
        IFileOpenDialog* pFileDialog = nullptr;
        hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_ALL, IID_IFileOpenDialog, (void**)&pFileDialog);
        if (FAILED(hr)) {
            CoUninitialize();
            callback->Continue(std::vector<CefString>());
            return true;
        }
        
        // Set dialog options based on mode
        DWORD dwFlags = 0;
        pFileDialog->GetOptions(&dwFlags);
        
        if (mode == FILE_DIALOG_OPEN_MULTIPLE) {
            dwFlags |= FOS_ALLOWMULTISELECT;
        } else if (mode == FILE_DIALOG_OPEN_FOLDER) {
            dwFlags |= FOS_PICKFOLDERS;
        }
        
        pFileDialog->SetOptions(dwFlags);
        
        // Set title if provided
        if (!title.empty()) {
            std::wstring wTitle = StringToWString(title.ToString());
            pFileDialog->SetTitle(wTitle.c_str());
        }
        
        // Set default file path if provided
        if (!default_file_path.empty()) {
            std::wstring wPath = StringToWString(default_file_path.ToString());
            
            IShellItem* pDefaultFolder = nullptr;
            hr = SHCreateItemFromParsingName(wPath.c_str(), nullptr, IID_IShellItem, (void**)&pDefaultFolder);
            if (SUCCEEDED(hr)) {
                if (mode == FILE_DIALOG_SAVE) {
                    pFileDialog->SetDefaultFolder(pDefaultFolder);
                } else {
                    pFileDialog->SetFolder(pDefaultFolder);
                }
                pDefaultFolder->Release();
            }
        }
        
        // Set file filters
        if (!accept_filters.empty()) {
            std::vector<COMDLG_FILTERSPEC> filterSpecs;
            std::vector<std::wstring> filterNames;
            std::vector<std::wstring> filterPatterns;
            filterNames.reserve(accept_filters.size());
            filterPatterns.reserve(accept_filters.size());
            
            for (const auto& filter : accept_filters) {
                std::wstring wFilter = StringToWString(filter.ToString());
                
                if (wFilter.find(L".") != 0 && wFilter != L"*" && wFilter != L"*.*") {
                    wFilter = L"." + wFilter;
                }
                
                std::wstring pattern = (wFilter == L"*" || wFilter == L"*.*") ? L"*.*" : L"*" + wFilter;
                std::wstring name = (wFilter == L"*" || wFilter == L"*.*") ? L"All files" : wFilter.substr(1) + L" files";
                
                filterNames.push_back(name);
                filterPatterns.push_back(pattern);
            }

            filterSpecs.reserve(filterNames.size());
            for (size_t index = 0; index < filterNames.size(); ++index) {
                COMDLG_FILTERSPEC spec;
                spec.pszName = filterNames[index].c_str();
                spec.pszSpec = filterPatterns[index].c_str();
                filterSpecs.push_back(spec);
            }
            
            if (!filterSpecs.empty()) {
                pFileDialog->SetFileTypes(static_cast<UINT>(filterSpecs.size()), filterSpecs.data());
            }
        }
        
        // Show the dialog
        hr = pFileDialog->Show(nullptr);
        
        std::vector<CefString> file_paths;
        if (SUCCEEDED(hr)) {
            if (mode == FILE_DIALOG_OPEN_MULTIPLE) {
                IShellItemArray* pShellItemArray = nullptr;
                hr = pFileDialog->GetResults(&pShellItemArray);
                if (SUCCEEDED(hr)) {
                    DWORD count = 0;
                    pShellItemArray->GetCount(&count);
                    
                    for (DWORD i = 0; i < count; i++) {
                        IShellItem* pShellItem = nullptr;
                        hr = pShellItemArray->GetItemAt(i, &pShellItem);
                        if (SUCCEEDED(hr)) {
                            PWSTR pszFilePath = nullptr;
                            hr = pShellItem->GetDisplayName(SIGDN_FILESYSPATH, &pszFilePath);
                            if (SUCCEEDED(hr)) {
                                // Convert wide string to regular string
                                std::string path = WStringToString(pszFilePath);
                                file_paths.push_back(path);
                                CoTaskMemFree(pszFilePath);
                            }
                            pShellItem->Release();
                        }
                    }
                    pShellItemArray->Release();
                }
            } else {
                IShellItem* pShellItem = nullptr;
                hr = pFileDialog->GetResult(&pShellItem);
                if (SUCCEEDED(hr)) {
                    PWSTR pszFilePath = nullptr;
                    hr = pShellItem->GetDisplayName(SIGDN_FILESYSPATH, &pszFilePath);
                    if (SUCCEEDED(hr)) {
                        // Convert wide string to regular string
                        std::string path = WStringToString(pszFilePath);
                        file_paths.push_back(path);
                        CoTaskMemFree(pszFilePath);
                    }
                    pShellItem->Release();
                }
            }
        }
        
        pFileDialog->Release();
        CoUninitialize();
        
        // Call the callback with results
        callback->Continue(file_paths);
        
        printf("CEF Windows: File dialog completed with %zu files selected\n", file_paths.size());
        return true; // We handled the dialog
    }
    
private:
    IMPLEMENT_REFCOUNTING(ElectrobunDialogHandler);
};

// CEF Download handler for Windows
class ElectrobunDownloadHandler : public CefDownloadHandler {
public:
    ElectrobunDownloadHandler() {}

    bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefDownloadItem> download_item,
                          const CefString& suggested_name,
                          CefRefPtr<CefBeforeDownloadCallback> callback) override {
        printf("CEF Windows: OnBeforeDownload for %s\n", suggested_name.ToString().c_str());

        // Get the Downloads folder using Windows API
        wchar_t* downloadsPath = nullptr;
        HRESULT hr = SHGetKnownFolderPath(FOLDERID_Downloads, 0, NULL, &downloadsPath);

        if (SUCCEEDED(hr) && downloadsPath) {
            std::string suggestedStr = suggested_name.ToString();
            std::wstring suggestedNameW;
            if (!electrobun::utf8ToWide(suggestedStr, suggestedNameW)) {
                printf("CEF Windows: Suggested download name is not valid UTF-8\n");
                suggestedNameW = L"download";
            }

            // Build the full destination path
            std::wstring destPath = downloadsPath;
            destPath += L"\\";
            destPath += suggestedNameW;

            // Handle duplicate filenames
            std::wstring basePath = destPath;
            std::wstring extension;
            size_t dotPos = destPath.find_last_of(L'.');
            size_t slashPos = destPath.find_last_of(L"\\/");
            if (dotPos != std::wstring::npos && (slashPos == std::wstring::npos || dotPos > slashPos)) {
                basePath = destPath.substr(0, dotPos);
                extension = destPath.substr(dotPos);
            }

            int counter = 1;
            while (GetFileAttributesW(destPath.c_str()) != INVALID_FILE_ATTRIBUTES) {
                destPath = basePath + L" (" + std::to_wstring(counter) + L")" + extension;
                counter++;
            }

            std::string utf8Path;
            if (!electrobun::wideToUtf8(destPath, utf8Path)) {
                printf("CEF Windows: Download path is not valid UTF-16\n");
                CoTaskMemFree(downloadsPath);
                callback->Continue("", false);
                return true;
            }

            printf("CEF Windows: Downloading to %s\n", utf8Path.c_str());

            // Continue the download to the specified path without showing a dialog
            callback->Continue(utf8Path, false);

            CoTaskMemFree(downloadsPath);
        } else {
            printf("CEF Windows: Could not get Downloads folder, using default behavior\n");
            callback->Continue("", false);
        }

        return true;  // We handled it
    }

    void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefDownloadItem> download_item,
                           CefRefPtr<CefDownloadItemCallback> callback) override {
        if (download_item->IsComplete()) {
            printf("CEF Windows: Download complete - %s\n", download_item->GetFullPath().ToString().c_str());
        } else if (download_item->IsCanceled()) {
            printf("CEF Windows: Download canceled\n");
        } else if (download_item->IsInProgress()) {
            int percent = download_item->GetPercentComplete();
            if (percent >= 0 && percent % 25 == 0) {  // Log at 0%, 25%, 50%, 75%, 100%
                printf("CEF Windows: Download progress %d%%\n", percent);
            }
        }
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunDownloadHandler);
};

// OSR (Off-Screen Rendering) Window for transparent CEF windows
// Renders directly to the parent layered window
class OSRWindow {
public:
    OSRWindow(HWND parent, int x, int y, int width, int height)
        : parent_(parent), browser_(nullptr) {}

    void SetBrowser(CefRefPtr<CefBrowser> browser) {
        browser_ = browser;
    }

    void UpdateBuffer(const void* buffer, int width, int height) {
        if (!parent_ || !buffer || width <= 0 || height <= 0) return;

        HDC hdc = GetDC(nullptr);
        if (!hdc) return;
        HDC memDC = CreateCompatibleDC(hdc);
        if (memDC) {
            HBITMAP bitmap = electrobun::createOSRBitmap(memDC, buffer, width, height);
            if (bitmap) {
                HGDIOBJ previous = SelectObject(memDC, bitmap);
                if (previous) {
                    UpdateLayeredWindow(hdc, memDC, width, height);
                    SelectObject(memDC, previous);
                }
                DeleteObject(bitmap);
            }
            DeleteDC(memDC);
        }
        ReleaseDC(nullptr, hdc);
    }

    void UpdateLayeredWindow(HDC hdc, HDC memDC, int width, int height) {
        RECT rect{};
        if (!GetWindowRect(parent_, &rect)) return;
        POINT ptSrc = {0, 0};
        POINT ptDest = {rect.left, rect.top};
        SIZE size = {width, height};
        BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};

        // Transparent windows are created for composition
        // (WS_EX_NOREDIRECTIONBITMAP); this CPU path needs a layered one.
        const LONG exStyle = GetWindowLong(parent_, GWL_EXSTYLE);
        if (!(exStyle & WS_EX_LAYERED)) {
            SetWindowLong(parent_, GWL_EXSTYLE, exStyle | WS_EX_LAYERED);
        }

        ::UpdateLayeredWindow(parent_, hdc, &ptDest, &size, memDC, &ptSrc, 0, &blend, ULW_ALPHA);
    }

    HWND GetHWND() const { return parent_; }

    UINT GetDpi() const {
        return electrobun::windowsDpiForWindow(parent_);
    }

    float GetDeviceScaleFactor() const {
        return static_cast<float>(GetDpi()) /
            electrobun::kWindowsDefaultDpi;
    }

    // Handle mouse events and forward to CEF
    void HandleMouseEvent(UINT message, WPARAM wParam, LPARAM lParam) {
        if (!browser_) {
            printf("OSRWindow: No browser set!\n");
            return;
        }

        CefRefPtr<CefBrowserHost> host = browser_->GetHost();
        if (!host) {
            printf("OSRWindow: No browser host!\n");
            return;
        }

        POINT clientPoint = {
            GET_X_LPARAM(lParam),
            GET_Y_LPARAM(lParam),
        };
        // Wheel messages carry screen coordinates; all other mouse messages
        // carry client coordinates. CEF expects view coordinates in DIPs.
        if (message == WM_MOUSEWHEEL) {
            ScreenToClient(parent_, &clientPoint);
        }

        const UINT dpi = GetDpi();
        CefMouseEvent mouse_event;
        mouse_event.x = electrobun::physicalToLogicalPixel(clientPoint.x, dpi);
        mouse_event.y = electrobun::physicalToLogicalPixel(clientPoint.y, dpi);

        // Set modifiers
        mouse_event.modifiers = 0;
        if (wParam & MK_CONTROL) mouse_event.modifiers |= EVENTFLAG_CONTROL_DOWN;
        if (wParam & MK_SHIFT) mouse_event.modifiers |= EVENTFLAG_SHIFT_DOWN;
        if (GetKeyState(VK_MENU) & 0x8000) mouse_event.modifiers |= EVENTFLAG_ALT_DOWN;

        switch (message) {
            case WM_MOUSEMOVE:
                host->SendMouseMoveEvent(mouse_event, false);
                break;

            case WM_LBUTTONDOWN:
            case WM_RBUTTONDOWN:
            case WM_MBUTTONDOWN: {
                CefBrowserHost::MouseButtonType btn_type =
                    (message == WM_LBUTTONDOWN) ? MBT_LEFT :
                    (message == WM_RBUTTONDOWN) ? MBT_RIGHT : MBT_MIDDLE;

                printf("OSRWindow: Sending click at (%d, %d)\n", mouse_event.x, mouse_event.y);

                host->SendMouseClickEvent(mouse_event, btn_type, false, 1);
                break;
            }

            case WM_LBUTTONUP:
            case WM_RBUTTONUP:
            case WM_MBUTTONUP: {
                CefBrowserHost::MouseButtonType btn_type =
                    (message == WM_LBUTTONUP) ? MBT_LEFT :
                    (message == WM_RBUTTONUP) ? MBT_RIGHT : MBT_MIDDLE;
                host->SendMouseClickEvent(mouse_event, btn_type, true, 1);
                break;
            }

            case WM_MOUSEWHEEL: {
                int delta = GET_WHEEL_DELTA_WPARAM(wParam);
                host->SendMouseWheelEvent(mouse_event, 0, delta);
                break;
            }
        }
    }

    // Handle keyboard events and forward to CEF
    void HandleKeyEvent(UINT message, WPARAM wParam, LPARAM lParam) {
        if (!browser_) return;

        CefRefPtr<CefBrowserHost> host = browser_->GetHost();
        if (!host) return;

        CefKeyEvent key_event;
        key_event.windows_key_code = (int)wParam;
        key_event.native_key_code = (int)lParam;
        key_event.is_system_key = (message == WM_SYSCHAR || message == WM_SYSKEYDOWN || message == WM_SYSKEYUP);

        if (message == WM_KEYDOWN || message == WM_SYSKEYDOWN) {
            key_event.type = KEYEVENT_RAWKEYDOWN;
        } else if (message == WM_KEYUP || message == WM_SYSKEYUP) {
            key_event.type = KEYEVENT_KEYUP;
        } else if (message == WM_CHAR || message == WM_SYSCHAR) {
            key_event.type = KEYEVENT_CHAR;
        }

        // Set modifiers
        key_event.modifiers = 0;
        if (GetKeyState(VK_SHIFT) & 0x8000) key_event.modifiers |= EVENTFLAG_SHIFT_DOWN;
        if (GetKeyState(VK_CONTROL) & 0x8000) key_event.modifiers |= EVENTFLAG_CONTROL_DOWN;
        if (GetKeyState(VK_MENU) & 0x8000) key_event.modifiers |= EVENTFLAG_ALT_DOWN;

        host->SendKeyEvent(key_event);
    }

private:
    HWND parent_;
    CefRefPtr<CefBrowser> browser_;
};

// CEF Render Handler for off-screen rendering (OSR) mode
class ElectrobunRenderHandler : public CefRenderHandler {
public:
    ElectrobunRenderHandler()
        : view_width_pixels_(800), view_height_pixels_(600), osr_window_(nullptr) {}

    void SetOSRWindow(OSRWindow* window) {
        osr_window_ = window;
    }

    void SetViewSize(int width, int height) {
        view_width_pixels_ = width;
        view_height_pixels_ = height;
    }

    // CefRenderHandler methods
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        const UINT dpi = osr_window_
            ? osr_window_->GetDpi()
            : electrobun::kWindowsDefaultDpi;
        rect.x = 0;
        rect.y = 0;
        rect.width = std::max(1L, electrobun::physicalToLogicalSize(
            view_width_pixels_ > 0 ? view_width_pixels_ : 800, dpi));
        rect.height = std::max(1L, electrobun::physicalToLogicalSize(
            view_height_pixels_ > 0 ? view_height_pixels_ : 600, dpi));
    }

    bool GetRootScreenRect(
        CefRefPtr<CefBrowser> browser,
        CefRect& rect
    ) override {
        if (!osr_window_ || !IsWindow(osr_window_->GetHWND())) return false;

        RECT physical = {};
        if (!GetWindowRect(osr_window_->GetHWND(), &physical)) return false;
        const CefRect pixelRect(
            physical.left,
            physical.top,
            physical.right - physical.left,
            physical.bottom - physical.top);
        rect = CefDisplay::ConvertScreenRectFromPixels(pixelRect);
        return true;
    }

    bool GetScreenPoint(
        CefRefPtr<CefBrowser> browser,
        int viewX,
        int viewY,
        int& screenX,
        int& screenY
    ) override {
        if (!osr_window_ || !IsWindow(osr_window_->GetHWND())) return false;

        const UINT dpi = osr_window_->GetDpi();
        POINT point = {
            electrobun::logicalToPhysicalPixel(viewX, dpi),
            electrobun::logicalToPhysicalPixel(viewY, dpi),
        };
        if (!ClientToScreen(osr_window_->GetHWND(), &point)) return false;
        screenX = point.x;
        screenY = point.y;
        return true;
    }

    bool GetScreenInfo(
        CefRefPtr<CefBrowser> browser,
        CefScreenInfo& screenInfo
    ) override {
        if (!osr_window_ || !IsWindow(osr_window_->GetHWND())) return false;

        RECT physicalRoot = {};
        if (!GetWindowRect(osr_window_->GetHWND(), &physicalRoot)) return false;
        const CefRect pixelRoot(
            physicalRoot.left,
            physicalRoot.top,
            physicalRoot.right - physicalRoot.left,
            physicalRoot.bottom - physicalRoot.top);
        CefRefPtr<CefDisplay> display =
            CefDisplay::GetDisplayMatchingBounds(pixelRoot, true);
        if (!display) return false;

        screenInfo.device_scale_factor = display->GetDeviceScaleFactor();
        screenInfo.depth = 32;
        screenInfo.depth_per_component = 8;
        screenInfo.is_monochrome = false;
        screenInfo.rect = display->GetBounds();
        screenInfo.available_rect = display->GetWorkArea();
        return true;
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override;

private:
    int view_width_pixels_;
    int view_height_pixels_;
    OSRWindow* osr_window_;

    IMPLEMENT_REFCOUNTING(ElectrobunRenderHandler);
};

// Forward declaration
void handleApplicationMenuSelection(UINT menuId, std::shared_ptr<NativeMenuResources> resources = g_applicationMenuResources);

// CEF Keyboard Handler for menu accelerators
class ElectrobunKeyboardHandler : public CefKeyboardHandler {
public:
    // Defined out-of-line after ElectrobunCefClient (needs full class definition)
    bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser,
                      const CefKeyEvent& event,
                      CefEventHandle os_event,
                      bool* is_keyboard_shortcut) override;

private:
    IMPLEMENT_REFCOUNTING(ElectrobunKeyboardHandler);
};

// CEF Client class with load and life span handlers
class ElectrobunCefClient : public CefClient, public CefDisplayHandler {
public:
    std::shared_ptr<electrobun::CefPageZoom> pageZoom;
    std::shared_ptr<CefResourceOwner> resources;
    std::shared_ptr<CefWebviewOutput> output;
    WebviewEventHandler webview_event_handler_ = nullptr;

    ElectrobunCefClient(uint32_t webviewId,
                       HandlePostMessage eventBridgeHandler,
                       HandlePostMessage bunBridgeHandler,
                       HandlePostMessage internalBridgeHandler,
                       bool sandbox, const std::shared_ptr<CefWebviewOutput>& viewOutput)
        : output(viewOutput),
          webview_id_(webviewId),
          event_bridge_handler_(eventBridgeHandler),
          bun_bridge_handler_(bunBridgeHandler),
          webview_tag_handler_(internalBridgeHandler),
          is_sandboxed_(sandbox),
          osr_enabled_(false) {
        m_loadHandler = new ElectrobunLoadHandler();
        m_loadHandler->SetClient(this); // Set client reference for load handler
        m_lifeSpanHandler = new ElectrobunLifeSpanHandler();
        m_requestHandler = new ElectrobunRequestHandler();
        m_loadHandler->output = output;
        m_lifeSpanHandler->output = output;
        m_requestHandler->output = output;
        if (sandbox) {
            resources = std::make_shared<CefResourceOwner>();
            m_loadHandler->resources = resources;
            m_lifeSpanHandler->resources = resources;
            m_requestHandler->resources = resources;
        }
        m_requestHandler->SetWebviewId(webviewId);
        m_requestHandler->SetClient(this); // Set client reference for response filter
        m_contextMenuHandler = new ElectrobunContextMenuHandler();
        m_permissionHandler = new ElectrobunPermissionHandler();
        m_dialogHandler = new ElectrobunDialogHandler();
        m_downloadHandler = new ElectrobunDownloadHandler();
        m_keyboardHandler = new ElectrobunKeyboardHandler();
        m_renderHandler = nullptr; // Created only when OSR is enabled
    }

    void EnableOSR(int width, int height) {
        osr_enabled_ = true;
        m_renderHandler = new ElectrobunRenderHandler();
        m_renderHandler->SetViewSize(width, height);
    }

    void SetOSRWindow(OSRWindow* window) {
        if (m_renderHandler) {
            m_renderHandler->SetOSRWindow(window);
        }
    }

    void SetOSRViewSize(int width, int height) {
        if (m_renderHandler && width > 0 && height > 0) {
            m_renderHandler->SetViewSize(width, height);
        }
    }

    void ClearOSRWindow() {
        if (m_renderHandler) {
            m_renderHandler->SetOSRWindow(nullptr);
        }
    }

    bool IsOSREnabled() const {
        return osr_enabled_;
    }

    void SetWebviewEventHandler(WebviewEventHandler handler) {
        webview_event_handler_ = handler;
        if (m_requestHandler) {
            m_requestHandler->SetWebviewEventHandler(handler);
        }
        if (m_loadHandler) {
            m_loadHandler->SetWebviewEventHandler(handler);
            m_loadHandler->SetWebviewId(webview_id_);
        }
        if (m_lifeSpanHandler) {
            m_lifeSpanHandler->popupOwner = webview_id_;
            m_lifeSpanHandler->popupHandler = handler;
        }
    }

    void SetAbstractView(AbstractView* view) {
        if (m_requestHandler) {
            m_requestHandler->SetAbstractView(view);
        }
    }

    void AddPreloadScript(const std::string& script) {
        if (resources && !script.empty()) resources->routes.revoke();
        std::lock_guard lock(preloadMutex);
        electrobun_script_ = script;
    }

    void MoveWindow(uint32_t from, uint32_t to) {
        std::lock_guard lock(preloadMutex);
        electrobun::movePreload(electrobun_script_, from, to);
    }

    void UpdateCustomPreloadScript(const std::string& script) {
        if (resources && !script.empty()) resources->routes.revoke();
        std::lock_guard lock(preloadMutex);
        custom_script_ = script;
    }
    
    CefRefPtr<CefLoadHandler> GetLoadHandler() override {
        return m_loadHandler;
    }
    
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override {
        return m_lifeSpanHandler;
    }
    
    CefRefPtr<CefRequestHandler> GetRequestHandler() override {
        return m_requestHandler;
    }
    
    CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
        return m_contextMenuHandler;
    }
    
    CefRefPtr<CefPermissionHandler> GetPermissionHandler() override {
        return m_permissionHandler;
    }
    
    CefRefPtr<CefDialogHandler> GetDialogHandler() override {
        return m_dialogHandler;
    }

    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override {
        return m_downloadHandler;
    }

    CefRefPtr<CefRenderHandler> GetRenderHandler() override {
        return m_renderHandler;
    }

    CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override {
        return m_keyboardHandler;
    }

    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override {
        return this;
    }

    bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                 CefRefPtr<CefFrame> frame,
                                 CefProcessId source_process,
                                 CefRefPtr<CefProcessMessage> message) override {
        std::string messageName = message->GetName().ToString();
        std::string messageContent = message->GetArgumentList()->GetString(0).ToString();
        
        // eventBridge - event-only bridge (always process for all webviews, including sandboxed)
        if (messageName == "EventBridgeMessage") {
            if (event_bridge_handler_) {
                event_bridge_handler_(webview_id_, messageContent.c_str());
            }
            return true;
        }
        // bunBridge and internalBridge - RPC bridges (only for non-sandboxed webviews)
        else if (!is_sandboxed_) {
            if (messageName == "BunBridgeMessage") {
                if (bun_bridge_handler_) {
                    bun_bridge_handler_(webview_id_, messageContent.c_str());
                }
                return true;
            } else if (messageName == "internalMessage") {
                if (webview_tag_handler_) {
                    webview_tag_handler_(webview_id_, messageContent.c_str());
                }
                return true;
            }
        }

        return false;
    }


    std::string GetCombinedScript() const {
        // Inject webviewId into global scope before other scripts
        std::string combined_script = "window.webviewId = " + std::to_string(webview_id_) + ";\n";
        std::lock_guard lock(preloadMutex);
        combined_script += electrobun_script_;
        if (!custom_script_.empty()) {
            combined_script += "\n" + custom_script_;
        }
        return combined_script;
    }

    void SetBrowser(CefRefPtr<CefBrowser> browser) {
        browser_ = browser;
        if (output) output->attach(browser);
        if (resources && browser) {
            resources->browserId = browser->GetIdentifier();
            resources->routes.attach(browser);
        }
        // Don't execute scripts here - they should execute on each navigation
    }

    // CEF popups can reuse the same client. Only the app-owned browser
    // should report events for this view, and only while attached.
    lifecycle::CefNavigation* navigationFor(CefBrowser* browser) {
        return browser_ && browser && browser_->IsSame(browser) ? &navigation_ : nullptr;
    }

    void MarkInitialBrowserCreationPending() {
        if (m_lifeSpanHandler) {
            m_lifeSpanHandler->MarkInitialBrowserCreationPending();
        }
    }

    void ResolveInitialBrowserCreationPending() {
        if (m_lifeSpanHandler) {
            m_lifeSpanHandler->ResolveInitialBrowserCreationPending();
        }
    }

    void SetBrowserCreatedCallback(
        std::function<void(CefRefPtr<CefBrowser>)> callback) {
        if (m_lifeSpanHandler) {
            m_lifeSpanHandler->SetBrowserCreatedCallback(
                std::move(callback));
        }
    }

    void ExecutePreloadScripts() {
        std::string script = GetCombinedScript();
        if (!script.empty() && browser_ && browser_->GetMainFrame()) {
            browser_->GetMainFrame()->ExecuteJavaScript(script, "", 0);
        }
    }

    // Track page title for DevTools target matching
    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
        if (browser && browser->GetMainFrame()) {
            last_title_ = title.ToString();
        }
    }

    bool CanCreateRemoteDevTools() const {
        return !devtools_stopping_.load() && !g_eventLoopStopping.load();
    }

    // Open remote DevTools frontend for a specific browser (including OOPIFs)
    void OpenRemoteDevToolsFrontend(CefRefPtr<CefBrowser> browser) {
        if (!CanCreateRemoteDevTools() || !browser || !browser->GetHost()) return;
        if (g_remoteDebugPort == 0) {
            std::cout << "[CEF] Remote DevTools unavailable because remote debugging is disabled"
                      << std::endl;
            return;
        }

        int target_id = browser->GetIdentifier();

        // If already open, bring to front
        auto it = devtools_hosts_.find(target_id);
        if (it != devtools_hosts_.end() && it->second.is_open && it->second.window) {
            ShowWindow(it->second.window, SW_SHOW);
            SetForegroundWindow(it->second.window);
            return;
        }

        // Get the browser's URL and title for matching against /json targets
        std::string targetUrl;
        if (browser->GetMainFrame()) {
            targetUrl = browser->GetMainFrame()->GetURL().ToString();
        }
        std::string targetTitle = last_title_;
        int port = g_remoteDebugPort;

        // Keep ref to self for the background thread
        CefRefPtr<ElectrobunCefClient> self(this);

        // Fetch /json on a tracked background thread. Shutdown joins these
        // workers before CEF references are released.
        trackRemoteDevToolsThread(std::thread(
            [self, target_id, targetUrl, targetTitle, port]() {
            // WinHTTP synchronous GET to http://127.0.0.1:{port}/json
            HINTERNET hSession = WinHttpOpen(L"Electrobun/DevTools",
                                              WINHTTP_ACCESS_TYPE_NO_PROXY,
                                              WINHTTP_NO_PROXY_NAME,
                                              WINHTTP_NO_PROXY_BYPASS, 0);
            if (!hSession) return;
            WinHttpSetTimeouts(hSession, 1000, 1000, 1000, 1000);

            wchar_t hostStr[64];
            swprintf_s(hostStr, L"127.0.0.1");
            HINTERNET hConnect = WinHttpConnect(hSession, hostStr, (INTERNET_PORT)port, 0);
            if (!hConnect) { WinHttpCloseHandle(hSession); return; }

            HINTERNET hRequest = WinHttpOpenRequest(hConnect, L"GET", L"/json",
                                                     nullptr, WINHTTP_NO_REFERER,
                                                     WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
            if (!hRequest) { WinHttpCloseHandle(hConnect); WinHttpCloseHandle(hSession); return; }

            BOOL bResults = WinHttpSendRequest(hRequest, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
                                                WINHTTP_NO_REQUEST_DATA, 0, 0, 0);
            if (!bResults) { WinHttpCloseHandle(hRequest); WinHttpCloseHandle(hConnect); WinHttpCloseHandle(hSession); return; }

            bResults = WinHttpReceiveResponse(hRequest, nullptr);
            if (!bResults) { WinHttpCloseHandle(hRequest); WinHttpCloseHandle(hConnect); WinHttpCloseHandle(hSession); return; }

            // Read full response body
            std::string jsonBody;
            DWORD dwSize = 0;
            DWORD dwDownloaded = 0;
            do {
                dwSize = 0;
                WinHttpQueryDataAvailable(hRequest, &dwSize);
                if (dwSize == 0) break;

                std::vector<char> buf(dwSize + 1, 0);
                WinHttpReadData(hRequest, buf.data(), dwSize, &dwDownloaded);
                jsonBody.append(buf.data(), dwDownloaded);
            } while (dwSize > 0);

            WinHttpCloseHandle(hRequest);
            WinHttpCloseHandle(hConnect);
            WinHttpCloseHandle(hSession);

            if (jsonBody.empty()) return;

            // Simple JSON parsing for the /json array response.
            // Each target object has "url", "title", "webSocketDebuggerUrl" fields.
            // Find the target matching our browser's URL or title.

            // Parse JSON array - find objects and extract fields
            struct JsonTarget {
                std::string url;
                std::string title;
                std::string wsUrl;
            };
            std::vector<JsonTarget> targets;

            // Simple parser: split by objects in the array
            size_t pos = 0;
            while ((pos = jsonBody.find('{', pos)) != std::string::npos) {
                size_t end = jsonBody.find('}', pos);
                if (end == std::string::npos) break;

                std::string obj = jsonBody.substr(pos, end - pos + 1);
                JsonTarget t;

                // Extract "url" field
                auto extractField = [&obj](const std::string& fieldName) -> std::string {
                    std::string key = "\"" + fieldName + "\"";
                    size_t kp = obj.find(key);
                    if (kp == std::string::npos) return "";
                    size_t colon = obj.find(':', kp + key.length());
                    if (colon == std::string::npos) return "";
                    size_t qStart = obj.find('"', colon + 1);
                    if (qStart == std::string::npos) return "";
                    size_t qEnd = obj.find('"', qStart + 1);
                    if (qEnd == std::string::npos) return "";
                    return obj.substr(qStart + 1, qEnd - qStart - 1);
                };

                t.url = extractField("url");
                t.title = extractField("title");
                t.wsUrl = extractField("webSocketDebuggerUrl");
                targets.push_back(t);

                pos = end + 1;
            }

            if (targets.empty()) return;

            // Match target by URL and/or title
            const JsonTarget* selected = nullptr;
            for (const auto& t : targets) {
                bool urlMatch = !targetUrl.empty() && t.url == targetUrl;
                bool titleMatch = !targetTitle.empty() && t.title == targetTitle;

                if ((!targetUrl.empty() && !targetTitle.empty() && urlMatch && titleMatch) ||
                    (!targetUrl.empty() && urlMatch) ||
                    (!targetTitle.empty() && titleMatch)) {
                    selected = &t;
                    break;
                }
            }
            if (!selected) {
                selected = &targets[0];
            }

            if (selected->wsUrl.empty()) return;

            // Build the DevTools frontend URL
            // Strip ws:// prefix from the WebSocket URL
            std::string wsParam = selected->wsUrl;
            if (wsParam.substr(0, 5) == "ws://") {
                wsParam = wsParam.substr(5);
            }

            std::string baseUrl = "http://127.0.0.1:" + std::to_string(port);
            std::string finalUrl = baseUrl + "/devtools/inspector.html?ws=" + wsParam + "&dockSide=undocked";

            // Post back to the UI thread via CefPostTask
            class CreateDevToolsTask : public CefTask {
            public:
                CreateDevToolsTask(CefRefPtr<ElectrobunCefClient> client, int tid, const std::string& url)
                    : client_(client), target_id_(tid), url_(url) {}
                void Execute() override {
                    if (client_->CanCreateRemoteDevTools()) {
                        client_->CreateRemoteDevToolsWindow(target_id_, url_);
                    }
                }
            private:
                CefRefPtr<ElectrobunCefClient> client_;
                int target_id_;
                std::string url_;
                IMPLEMENT_REFCOUNTING(CreateDevToolsTask);
            };
            if (self->CanCreateRemoteDevTools()) {
                CefPostTask(
                    TID_UI,
                    new CreateDevToolsTask(self, target_id, finalUrl));
            }

        }));
    }

    // Create or reuse a DevTools window for a specific target
    void CreateRemoteDevToolsWindow(int target_id, const std::string& url) {
        if (!CanCreateRemoteDevTools()) return;
        EnsureDevToolsWindowClassRegistered();

        DevToolsHost& host = devtools_hosts_[target_id];

        if (!host.window) {
            host.dt_ctx = new DevToolsWindowContext();
            host.dt_ctx->close_callback = RemoteDevToolsClosed;
            host.dt_ctx->ctx = this;
            host.dt_ctx->target_id = target_id;

            host.window = CreateWindowExW(
                0,
                DEVTOOLS_WINDOW_CLASS,
                L"DevTools",
                WS_OVERLAPPEDWINDOW,
                CW_USEDEFAULT, CW_USEDEFAULT, 1100, 800,
                nullptr,  // No parent - standalone window
                nullptr,
                g_hInstanceDll,
                host.dt_ctx);
        }

        ShowWindow(host.window, SW_SHOW);
        SetForegroundWindow(host.window);
        host.is_open = true;

        if (!host.client) {
            host.client = new RemoteDevToolsClient(RemoteDevToolsClosed, this, target_id);
        }

        if (host.browser) {
            // Reuse existing DevTools browser, just navigate to the new URL
            host.browser->GetMainFrame()->LoadURL(CefString(url));
            return;
        }

        // Create a new CEF browser inside the DevTools window
        RECT rect;
        GetClientRect(host.window, &rect);
        CefRect cefRect(0, 0, rect.right - rect.left, rect.bottom - rect.top);

        CefWindowInfo windowInfo;
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        windowInfo.SetAsChild((CefWindowHandle)host.window, cefRect);

        CefBrowserSettings settings;
        host.browser = CefBrowserHost::CreateBrowserSync(
            windowInfo,
            host.client,
            CefString(url),
            settings,
            nullptr,
            nullptr);

        // Store the browser on the window context for WM_SIZE handling
        if (host.dt_ctx) {
            host.dt_ctx->browser = host.browser;
        }

        host.is_open = true;
    }

    void OnRemoteDevToolsClosed(int target_id, bool browserClosed) {
        auto it = devtools_hosts_.find(target_id);
        if (it == devtools_hosts_.end()) return;
        DevToolsHost& host = it->second;
        host.is_open = false;
        if (host.window) {
            ShowWindow(host.window, SW_HIDE);
        }
        if (browserClosed) {
            host.browser = nullptr;
            host.window = nullptr;
            if (host.dt_ctx) {
                host.dt_ctx->browser = nullptr;
            }
            host.client = nullptr;
        }
    }

    bool IsDevToolsOpen(int target_id) {
        auto it = devtools_hosts_.find(target_id);
        return it != devtools_hosts_.end() && it->second.is_open;
    }

    void PrepareForBrowserClose() {
        if (output) output->retire();
        if (resources) resources->routes.revoke();
        devtools_stopping_.store(true);
        if (m_lifeSpanHandler) {
            m_lifeSpanHandler->DetachOwnerCallback();
        }
        ClearOSRWindow();
        browser_ = nullptr;
        if (m_loadHandler) {
            m_loadHandler->SetClient(nullptr);
        }
        if (m_requestHandler) {
            m_requestHandler->SetClient(nullptr);
            m_requestHandler->SetAbstractView(nullptr);
        }

        // DevTools browsers have their own life-span handler and are part of
        // the same shutdown barrier as application browsers.
        for (auto& [target_id, host] : devtools_hosts_) {
            (void)target_id;
            if (host.client) {
                host.client->DetachCallback();
            }
            if (host.dt_ctx) {
                host.dt_ctx->close_callback = nullptr;
                host.dt_ctx->ctx = nullptr;
            }
            if (host.browser && !g_eventLoopStopping.load()) {
                CefRefPtr<CefBrowserHost> browserHost = host.browser->GetHost();
                if (browserHost) {
                    browserHost->CloseBrowser(true);
                }
            }
            host.browser = nullptr;
            if (host.dt_ctx) {
                host.dt_ctx->browser = nullptr;
            }
            host.client = nullptr;
        }
    }

    // Set load-end callback for deferred operations (like applying transparency after page load)
    void SetLoadEndCallback(std::function<void()> callback) {
        load_end_callback_ = callback;
    }

    // Called by load handler when page load completes
    void OnLoadEnd() {
        if (load_end_callback_) {
            load_end_callback_();
        }
    }

private:
    lifecycle::CefNavigation navigation_;
    uint32_t webview_id_;
    HandlePostMessage event_bridge_handler_;
    HandlePostMessage bun_bridge_handler_;
    HandlePostMessage webview_tag_handler_;
    bool is_sandboxed_;
    mutable std::mutex preloadMutex;
    std::string electrobun_script_;
    std::string custom_script_;
    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<ElectrobunLoadHandler> m_loadHandler;
    CefRefPtr<ElectrobunLifeSpanHandler> m_lifeSpanHandler;
    CefRefPtr<ElectrobunRequestHandler> m_requestHandler;
    CefRefPtr<ElectrobunContextMenuHandler> m_contextMenuHandler;
    CefRefPtr<ElectrobunPermissionHandler> m_permissionHandler;
    CefRefPtr<ElectrobunDialogHandler> m_dialogHandler;
    CefRefPtr<ElectrobunDownloadHandler> m_downloadHandler;
    CefRefPtr<ElectrobunKeyboardHandler> m_keyboardHandler;
    CefRefPtr<ElectrobunRenderHandler> m_renderHandler;
    bool osr_enabled_;
    std::function<void()> load_end_callback_;  // Callback for page load completion

    // Remote DevTools state - tracked per CefBrowser (by identifier)
    struct DevToolsHost {
        HWND window = nullptr;
        CefRefPtr<CefBrowser> browser;
        CefRefPtr<RemoteDevToolsClient> client;
        DevToolsWindowContext* dt_ctx = nullptr;
        bool is_open = false;
    };
    std::map<int, DevToolsHost> devtools_hosts_;
    std::string last_title_;
    std::atomic<bool> devtools_stopping_{false};

    IMPLEMENT_REFCOUNTING(ElectrobunCefClient);
};

// Free function callback for RemoteDevToolsClient -> ElectrobunCefClient
void RemoteDevToolsClosed(void* ctx, int target_id, bool browserClosed) {
    if (!ctx) return;
    static_cast<ElectrobunCefClient*>(ctx)->OnRemoteDevToolsClosed(
        target_id, browserClosed);
}

// Out-of-line definitions for handlers that need ElectrobunCefClient to be fully defined

bool ElectrobunContextMenuHandler::OnContextMenuCommand(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    CefRefPtr<CefContextMenuParams> params,
    int command_id,
    EventFlags event_flags) {
    if (command_id == 26501) {
        // Open remote DevTools via the owning ElectrobunCefClient
        CefRefPtr<CefClient> client = browser->GetHost()->GetClient();
        ElectrobunCefClient* ebClient = static_cast<ElectrobunCefClient*>(client.get());
        if (ebClient) {
            ebClient->OpenRemoteDevToolsFrontend(browser);
        }
        return true;
    }
    return false;
}

bool ElectrobunKeyboardHandler::OnPreKeyEvent(
    CefRefPtr<CefBrowser> browser,
    const CefKeyEvent& event,
    CefEventHandle os_event,
    bool* is_keyboard_shortcut) {
    // Only handle key down events
    if (event.type != KEYEVENT_RAWKEYDOWN) {
        return false;
    }

    // F12 or Ctrl+Shift+I -> open DevTools
    bool isF12 = (event.windows_key_code == 123);
    bool isCtrlShiftI = (event.windows_key_code == 'I' &&
                         (event.modifiers & EVENTFLAG_CONTROL_DOWN) &&
                         (event.modifiers & EVENTFLAG_SHIFT_DOWN));
    if (isF12 || isCtrlShiftI) {
        CefRefPtr<CefClient> client = browser->GetHost()->GetClient();
        ElectrobunCefClient* ebClient = static_cast<ElectrobunCefClient*>(client.get());
        if (ebClient) {
            ebClient->OpenRemoteDevToolsFrontend(browser);
        }
        return true;
    }

    // Check if we have accelerator entries
    if (g_menuAccelerators.empty()) {
        return false;
    }

    // Build the current modifier state from CEF event
    BYTE modifiers = FVIRTKEY;
    if (event.modifiers & EVENTFLAG_CONTROL_DOWN) modifiers |= FCONTROL;
    if (event.modifiers & EVENTFLAG_ALT_DOWN) modifiers |= FALT;
    if (event.modifiers & EVENTFLAG_SHIFT_DOWN) modifiers |= FSHIFT;

    // Check if this key combination matches any accelerator
    WORD vkCode = (WORD)event.windows_key_code;

    for (const auto& accel : g_menuAccelerators) {
        if (accel.key == vkCode && accel.fVirt == modifiers) {
            // Found a match! Trigger the menu command directly
            handleApplicationMenuSelection(accel.cmd);
            return true;  // Prevent CEF from processing this key
        }
    }

    return false;
}

// ElectrobunRenderHandler::OnPaint implementation
void ElectrobunRenderHandler::OnPaint(CefRefPtr<CefBrowser> browser,
                                       PaintElementType type,
                                       const RectList& dirtyRects,
                                       const void* buffer,
                                       int width,
                                       int height) {
    if (osr_window_ && buffer && width > 0 && height > 0) {
        osr_window_->UpdateBuffer(buffer, width, height);
    }
}

// Helper function implementation (defined after ElectrobunCefClient class)
void SetBrowserOnClient(CefRefPtr<ElectrobunCefClient> client, CefRefPtr<CefBrowser> browser) {
    if (client && browser) {
        client->SetBrowser(browser);
        // Store preload scripts for this browser ID so load handler can access them
        std::string script = client->GetCombinedScript();
        if (!script.empty()) {
            g_preloadScripts[browser->GetIdentifier()] = script;
        }
    }
}

static lifecycle::CefNavigation* cefNavigation(ElectrobunCefClient* client, CefBrowser* browser) {
    return client && lifecycle::hasHandler() ? client->navigationFor(browser) : nullptr;
}

// ElectrobunLoadHandler method implementations (defined after ElectrobunCefClient class)
void ElectrobunLoadHandler::OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) {
    // NOTE: OnLoadStart is now a fallback - primary injection happens via GetResourceResponseFilter
    // This ensures preload scripts are in the HTML before parsing, guaranteeing execution order
    if (frame->IsMain()) {
        // Chromium can restore an origin's prior zoom on main-frame commit.
        if (client_ && client_->pageZoom && client_->navigationFor(browser.get()))
            client_->pageZoom->apply(browser);
        if (output) output->commit(browser, frame);
        if (resources) resources->routes.commit(browser, frame);
        auto* navigation = cefNavigation(client_.get(), browser.get());
        if (navigation || webview_event_handler_) {
            std::string url = frame->GetURL().ToString();
            if (navigation && (!resources || !resources->routes.ignoreBootstrap(url)))
                navigation->commit(webview_id_, url);
            if (webview_event_handler_) {
                webview_event_handler_(webview_id_, _strdup("did-commit-navigation"), _strdup(url.c_str()));
            }
        }
    }
}

void ElectrobunLoadHandler::OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) {
    // Fire did-navigate event
    if (frame->IsMain()) {
        if (output) output->loaded(browser, frame, httpStatusCode);
        auto* navigation = cefNavigation(client_.get(), browser.get());
        if (navigation || webview_event_handler_) {
            std::string url = frame->GetURL().ToString();
            if (navigation) navigation->finish(webview_id_, url, httpStatusCode);
            if (webview_event_handler_) {
                webview_event_handler_(webview_id_, _strdup("did-navigate"), _strdup(url.c_str()));
            }
        }
    }

    // Call load end callback for deferred operations (like transparency)
    if (frame->IsMain() && client_) {
        client_->OnLoadEnd();
    }
}

// ElectrobunResourceRequestHandler method implementations (defined after ElectrobunCefClient class)
CefRefPtr<CefResponseFilter> ElectrobunResourceRequestHandler::GetResourceResponseFilter(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    CefRefPtr<CefRequest> request,
    CefRefPtr<CefResponse> response) {

    std::string url = request->GetURL().ToString();
    std::string mimeType = response->GetMimeType().ToString();
    bool isMain = frame->IsMain();
    bool hasClient = client_ != nullptr;

    std::cout << "[CEF] GetResourceResponseFilter called: url=" << url
              << " mimeType=" << mimeType
              << " isMain=" << isMain
              << " hasClient=" << hasClient << std::endl;

    // Only filter main frame HTML responses
    if (isMain && hasClient && mimeType.find("html") != std::string::npos) {
        std::string combinedScript = client_->GetCombinedScript();
        std::cout << "[CEF] HTML response detected, scriptLength=" << combinedScript.length() << std::endl;

        if (!combinedScript.empty()) {
            std::cout << "[CEF] Installing response filter to inject preload scripts into HTML" << std::endl;
            return new ElectrobunResponseFilter(combinedScript);
        }
    }

    return nullptr;
}

// Runtime CEF availability detection - Windows equivalent of macOS isCEFAvailable()
bool isCEFAvailable() {
    std::wstring exePath = electrobun::getModuleFileNameWide();
    const size_t lastSlash = exePath.find_last_of(L"\\/");
    if (lastSlash == std::wstring::npos) {
        return false;
    }
    exePath.resize(lastSlash);
    
    // Check for essential CEF files
    const std::wstring cefLibPath = exePath + L"\\libcef.dll";
    const std::wstring icuDataPath = exePath + L"\\icudtl.dat";
    
    DWORD libAttributes = GetFileAttributesW(cefLibPath.c_str());
    DWORD icuAttributes = GetFileAttributesW(icuDataPath.c_str());
    
    bool libExists = (libAttributes != INVALID_FILE_ATTRIBUTES && !(libAttributes & FILE_ATTRIBUTE_DIRECTORY));
    bool icuExists = (icuAttributes != INVALID_FILE_ATTRIBUTES && !(icuAttributes & FILE_ATTRIBUTE_DIRECTORY));
    
    return libExists && icuExists;
}




// Forward declare helper functions
void setupViewsSchemeHandler(ICoreWebView2* webview, uint32_t webviewId);
void handleViewsSchemeRequest(ICoreWebView2WebResourceRequestedEventArgs* args, 
                             const std::wstring& uri, 
                             uint32_t webviewId);
void updateActiveWebviewForMousePosition(ContainerView* container, POINT mousePos);

void log(const std::string& message) {
    // Get current time
    std::time_t now = std::time(0);
    std::string timeStr = std::ctime(&now);
    timeStr.pop_back(); // Remove newline character
    
    // Print to console
    std::cout << "[" << timeStr << "] " << message << std::endl;
    
    // Optionally write to file
    std::ofstream logFile("app.log", std::ios::app);
    if (logFile.is_open()) {
        logFile << "[" << timeStr << "] " << message << std::endl;
        logFile.close();
    }
}

// Generic Bridge Handler COM Object - can be used for any bridge type
class BridgeHandler : public IDispatch {
private:
    long m_refCount;
    HandlePostMessage m_callback;
    uint32_t m_webviewId;
    std::string m_bridgeName;
    bool m_quiet;

public:
    // Read by the runtime bootstrap before any app preload. A synchronous
    // read avoids an async AddScript race on move followed by reload.
    std::atomic<uint32_t> currentWindow{0};

    BridgeHandler(const std::string& bridgeName, HandlePostMessage callback, uint32_t webviewId,
                  bool quiet = false)
        : m_refCount(1), m_callback(callback), m_webviewId(webviewId), m_bridgeName(bridgeName),
          m_quiet(quiet) {
        
    }

    // IUnknown implementation
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppvObject) override {
        if (riid == IID_IUnknown || riid == IID_IDispatch) {
            *ppvObject = static_cast<IDispatch*>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&m_refCount);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        long refCount = InterlockedDecrement(&m_refCount);
        if (refCount == 0) {
            delete this;
        }
        return refCount;
    }

    // IDispatch implementation
    HRESULT STDMETHODCALLTYPE GetTypeInfoCount(UINT* pctinfo) override {
        *pctinfo = 0;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetTypeInfo(UINT iTInfo, LCID lcid, ITypeInfo** ppTInfo) override {
        return E_NOTIMPL;
    }

    HRESULT STDMETHODCALLTYPE GetIDsOfNames(REFIID riid, LPOLESTR* rgszNames, UINT cNames, LCID lcid, DISPID* rgDispId) override {
        if (cNames == 1 && wcscmp(rgszNames[0], L"postMessage") == 0) {
            rgDispId[0] = 1; // DISPID for postMessage method
            return S_OK;
        }
        if (cNames == 1 && currentWindow.load() && wcscmp(rgszNames[0], L"getWindowId") == 0) {
            rgDispId[0] = 2;
            return S_OK;
        }
        return DISP_E_UNKNOWNNAME;
    }

    HRESULT STDMETHODCALLTYPE Invoke(DISPID dispIdMember, REFIID riid, LCID lcid, WORD wFlags, DISPPARAMS* pDispParams, VARIANT* pVarResult, EXCEPINFO* pExcepInfo, UINT* puArgErr) override {
        if (dispIdMember == 2 && currentWindow.load()) {
            if (!(wFlags & DISPATCH_METHOD)) return DISP_E_MEMBERNOTFOUND;
            if (!pVarResult || pDispParams->cArgs) return DISP_E_BADPARAMCOUNT;
            pVarResult->vt = VT_UI4;
            pVarResult->ulVal = currentWindow.load();
            return S_OK;
        }
        if (dispIdMember == 1 && !(wFlags & DISPATCH_METHOD)) {
            // WebView2 may probe a known method as a property before invoking it.
            return DISP_E_MEMBERNOTFOUND;
        }
        if (dispIdMember == 1) { // postMessage method
            if (pDispParams->cArgs == 1 && pDispParams->rgvarg[0].vt == VT_BSTR) {
                if (!m_quiet) {
                    printf("[Bridge:%s] Received message for webview %u\n", m_bridgeName.c_str(), m_webviewId);
                }
                return PostMessage(pDispParams->rgvarg[0].bstrVal);
            }
            printf("[Bridge:%s] Bad param count for webview %u\n", m_bridgeName.c_str(), m_webviewId);
            return DISP_E_BADPARAMCOUNT;
        }
        printf("[Bridge:%s] Unknown method DISPID=%ld for webview %u\n", m_bridgeName.c_str(), (long)dispIdMember, m_webviewId);
        return DISP_E_MEMBERNOTFOUND;
    }

    // Bridge-specific method for posting messages
    HRESULT PostMessage(BSTR message) {
        if (!m_callback) {
            ::log("ERROR: Bridge callback is null");
            return E_FAIL;
        }

        std::string messageUtf8;
        if (!message || !electrobun::wideToUtf8(
                std::wstring_view(message, SysStringLen(message)), messageUtf8)) {
            ::log("ERROR: Bridge message is not valid UTF-16");
            return E_FAIL;
        }

        try {
            m_callback(m_webviewId, messageUtf8.c_str());
        } catch (...) {
            ::log("ERROR: Exception in bridge callback");
            return E_FAIL;
        }
        return S_OK;
    }
};

// Dispatch IDs for the bridge methods
#define DISPID_POSTMESSAGE 1

// Dispatch interface for BunBridge
class BunBridgeDispatch : public IDispatch {
private:
    long m_refCount;
    ComPtr<BridgeHandler> m_bridgeHandler;

public:
    BunBridgeDispatch(ComPtr<BridgeHandler> bridgeHandler) 
        : m_refCount(1), m_bridgeHandler(bridgeHandler) {}

    // IUnknown implementation
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppvObject) override {
        if (riid == IID_IUnknown || riid == IID_IDispatch) {
            *ppvObject = static_cast<IDispatch*>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&m_refCount);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        long refCount = InterlockedDecrement(&m_refCount);
        if (refCount == 0) {
            delete this;
        }
        return refCount;
    }

    // IDispatch implementation
    HRESULT STDMETHODCALLTYPE GetTypeInfoCount(UINT* pctinfo) override {
        *pctinfo = 0;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetTypeInfo(UINT iTInfo, LCID lcid, ITypeInfo** ppTInfo) override {
        return E_NOTIMPL;
    }

    HRESULT STDMETHODCALLTYPE GetIDsOfNames(REFIID riid, LPOLESTR* rgszNames, UINT cNames, LCID lcid, DISPID* rgDispId) override {
        if (cNames != 1) return E_INVALIDARG;
        
        std::wstring name(rgszNames[0]);
        if (name == L"postMessage") {
            rgDispId[0] = DISPID_POSTMESSAGE;
            return S_OK;
        }
        
        return DISP_E_UNKNOWNNAME;
    }

    HRESULT STDMETHODCALLTYPE Invoke(DISPID dispIdMember, REFIID riid, LCID lcid, WORD wFlags, 
                                   DISPPARAMS* pDispParams, VARIANT* pVarResult, 
                                   EXCEPINFO* pExcepInfo, UINT* puArgErr) override {
        if (dispIdMember == DISPID_POSTMESSAGE) {
            if (pDispParams->cArgs != 1) {
                return DISP_E_BADPARAMCOUNT;
            }
            
            VARIANT* arg = &pDispParams->rgvarg[0];
            if (arg->vt != VT_BSTR) {
                return DISP_E_TYPEMISMATCH;
            }
            
            return m_bridgeHandler->PostMessage(arg->bstrVal);
        }
        
        return DISP_E_MEMBERNOTFOUND;
    }
};

// Dispatch interface for InternalBridge (same implementation, different name for clarity)
class InternalBridgeDispatch : public IDispatch {
private:
    long m_refCount;
    ComPtr<BridgeHandler> m_bridgeHandler;

public:
    InternalBridgeDispatch(ComPtr<BridgeHandler> bridgeHandler) 
        : m_refCount(1), m_bridgeHandler(bridgeHandler) {}

    // IUnknown implementation
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppvObject) override {
        if (riid == IID_IUnknown || riid == IID_IDispatch) {
            *ppvObject = static_cast<IDispatch*>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&m_refCount);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        long refCount = InterlockedDecrement(&m_refCount);
        if (refCount == 0) {
            delete this;
        }
        return refCount;
    }

    // IDispatch implementation (identical to BunBridgeDispatch)
    HRESULT STDMETHODCALLTYPE GetTypeInfoCount(UINT* pctinfo) override {
        *pctinfo = 0;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetTypeInfo(UINT iTInfo, LCID lcid, ITypeInfo** ppTInfo) override {
        return E_NOTIMPL;
    }

    HRESULT STDMETHODCALLTYPE GetIDsOfNames(REFIID riid, LPOLESTR* rgszNames, UINT cNames, LCID lcid, DISPID* rgDispId) override {
        if (cNames != 1) return E_INVALIDARG;
        
        std::wstring name(rgszNames[0]);
        if (name == L"postMessage") {
            rgDispId[0] = DISPID_POSTMESSAGE;
            return S_OK;
        }
        
        return DISP_E_UNKNOWNNAME;
    }

    HRESULT STDMETHODCALLTYPE Invoke(DISPID dispIdMember, REFIID riid, LCID lcid, WORD wFlags, 
                                   DISPPARAMS* pDispParams, VARIANT* pVarResult, 
                                   EXCEPINFO* pExcepInfo, UINT* puArgErr) override {
        if (dispIdMember == DISPID_POSTMESSAGE) {
            if (pDispParams->cArgs != 1) {
                return DISP_E_BADPARAMCOUNT;
            }
            
            VARIANT* arg = &pDispParams->rgvarg[0];
            if (arg->vt != VT_BSTR) {
                return DISP_E_TYPEMISMATCH;
            }
            
            return m_bridgeHandler->PostMessage(arg->bstrVal);
        }
        
        return DISP_E_MEMBERNOTFOUND;
    }
};





// EBUI_HOST_DEBUG=1 logs the view's keyboard/IME messages to stderr.
static bool uiHostDebug() {
    static const bool on = getenv("EBUI_HOST_DEBUG") != nullptr;
    return on;
}

static double uiMonotonicSeconds() {
    static const LARGE_INTEGER freq = [] {
        LARGE_INTEGER value = {};
        QueryPerformanceFrequency(&value);
        return value;
    }();
    LARGE_INTEGER counter;
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart / (double)freq.QuadPart;
}

static void uiLogInputDispatch(const MSG& message) {
    if (!uiHostDebug() ||
        !((message.message >= WM_MOUSEFIRST && message.message <= WM_MOUSELAST) ||
          (message.message >= WM_KEYFIRST && message.message <= WM_KEYLAST))) return;
    // MSG.time and GetTickCount share the wrapping 32-bit system clock.
    const DWORD queuedMs = GetTickCount() - message.time;
    fprintf(stderr, "[ebui host] input msg=0x%04x queue=%lu ms time=%lu thread=%lu\n",
            message.message, queuedMs, message.time, GetCurrentThreadId());
}


// Opt-in diagnostics separate time waiting for the native message loop from
// time spent executing a synchronous UI operation on that loop.
class UIDispatchTiming {
    double started = 0;
public:
    explicit UIDispatchTiming(double queued) {
        if (queued == 0) return;
        started = uiMonotonicSeconds();
        const double waitMs = (started - queued) * 1000.0;
        if (waitMs >= 10) {
            fprintf(stderr, "[ebui host] dispatch_sync queue %.1f ms thread=%lu\n",
                    waitMs, GetCurrentThreadId());
        }
    }
    ~UIDispatchTiming() {
        if (started == 0) return;
        const double elapsedMs = (uiMonotonicSeconds() - started) * 1000.0;
        if (elapsedMs >= 10) {
            fprintf(stderr, "[ebui host] dispatch_sync execution %.1f ms thread=%lu\n",
                    elapsedMs, GetCurrentThreadId());
        }
    }
};

class MainThreadDispatcher {
private:
    inline static std::atomic<HWND> g_messageWindow{nullptr};

public:
    static void initialize(HWND hwnd) {
        g_mainThreadId.store(GetCurrentThreadId());
        g_messageWindow.store(hwnd, std::memory_order_release);
    }

    static bool is_main_thread() {
        return GetCurrentThreadId() == g_mainThreadId.load();
    }

    static HWND message_window() {
        return g_messageWindow.load(std::memory_order_acquire);
    }
    
    template<typename Func>
    static auto dispatch_sync(Func&& func) -> decltype(func()) {
        using ReturnType = decltype(func());

        const HWND window = message_window();
        if (!window || is_main_thread()) {
            return func();
        }
        const double queuedAt = uiHostDebug() ? uiMonotonicSeconds() : 0;
        
        if constexpr (std::is_void_v<ReturnType>) {
            auto promise = std::make_shared<std::promise<void>>();
            auto future = promise->get_future();
            
            auto task = new std::function<void()>([func = std::forward<Func>(func), promise, queuedAt]() {
                UIDispatchTiming timing(queuedAt);
                try {
                    func();
                    promise->set_value();
                } catch (...) {
                    promise->set_exception(std::current_exception());
                }
            });
            
            if (!PostMessage(
                    window,
                    WM_EXECUTE_SYNC_BLOCK,
                    0,
                    reinterpret_cast<LPARAM>(task))) {
                delete task;
                return;
            }
            future.get(); // Will re-throw any exceptions
        } else {
            auto promise = std::make_shared<std::promise<ReturnType>>();
            auto future = promise->get_future();
            
            auto task = new std::function<void()>([func = std::forward<Func>(func), promise, queuedAt]() {
                UIDispatchTiming timing(queuedAt);
                try {
                    promise->set_value(func());
                } catch (...) {
                    promise->set_exception(std::current_exception());
                }
            });
            
            if (!PostMessage(
                    window,
                    WM_EXECUTE_SYNC_BLOCK,
                    0,
                    reinterpret_cast<LPARAM>(task))) {
                delete task;
                return ReturnType{};
            }
            return future.get();
        }
    }
    
    static void handleSyncTask(LPARAM lParam) {
        auto task = (std::function<void()>*)lParam;
        (*task)();
        delete task;
    }
    
    template<typename Func>
    static bool dispatch_async(Func&& func) {
        const HWND window = message_window();
        if (!window) {
            func();
            return true;
        }
        auto task = new std::function<void()>(std::forward<Func>(func));
        if (!PostMessage(
                window,
                WM_EXECUTE_ASYNC_BLOCK,
                0,
                reinterpret_cast<LPARAM>(task))) {
            delete task;
            return false;
        }
        return true;
    }
};

static void destroyClosingCEFBrowserWindow(CefRefPtr<CefBrowser> browser) {
    const HWND child = browser->GetHost()->GetWindowHandle();
    MainThreadDispatcher::dispatch_async([browser, child] {
        // Defer until DoClose has returned. Keep the CEF object alive and check
        // its window identity so a stale HWND cannot destroy another view.
        if (browser->IsValid() && child &&
            browser->GetHost()->GetWindowHandle() == child && IsWindow(child)) {
            DestroyWindow(child);
        }
    });
}

static void closeCreatedCEFBrowser(CefRefPtr<CefBrowser> browser) {
    // Creation has not unwound when OnAfterCreated runs. An OSR close can
    // synchronously destroy the browser, so finish creation before closing it.
    MainThreadDispatcher::dispatch_async([browser] {
        if (browser->IsValid()) browser->GetHost()->CloseBrowser(true);
    });
}

// AbstractView base class - Windows implementation matching Mac pattern
class AbstractView {
public:
    uint32_t webviewId;
    HWND hwnd = NULL;
    HWND parentWindow = NULL;
    bool isMousePassthroughEnabled = false;
    bool mirrorModeEnabled = false;
    bool fullSize = false;
    bool pendingStartTransparent = false;
    bool pendingStartPassthrough = false;

    // Common state
    bool isReceivingInput = true;
    std::string maskJSON;
    RECT visualBounds = {};
    bool creationFailed = false;
    std::shared_ptr<electrobun::CefAssetOwner> assetOwner;
    std::shared_ptr<CefWebviewOutput> cefOutput;
    bool isViewHidden = false;

    // Public view frames are DIPs. Keep the canonical logical rectangle so
    // non-full-size views can be re-rasterized when their parent crosses to a
    // monitor with a different DPI; visualBounds remains Win32 client pixels.
    std::mutex logicalFrameMutex;
    double logicalFrameX = 0;
    double logicalFrameY = 0;
    double logicalFrameWidth = 0;
    double logicalFrameHeight = 0;
    bool hasLogicalFrame = false;

    // Pending resize state (cross-thread)
    std::mutex pendingResizeMutex;
    std::atomic<uint64_t> pendingResizeGeneration{0};
    uint64_t appliedResizeGeneration = 0;
    bool hasPendingResize = false;
    RECT pendingResizeFrame = {};
    std::string pendingResizeMasks;

    // Navigation rules for URL filtering
    std::vector<std::string> navigationRules;

    // Bridge handlers
    ComPtr<BridgeHandler> eventBridgeHandler;  // Event-only bridge (always available)
    ComPtr<BridgeHandler> bunBridgeHandler;
    ComPtr<BridgeHandler> internalBridgeHandler;
    ComPtr<BridgeHandler> consoleBridgeHandler;
    ComPtr<BunBridgeDispatch> bunBridgeDispatch;
    ComPtr<InternalBridgeDispatch> internalBridgeDispatch;

    virtual ~AbstractView() = default;
    
    // Pure virtual methods - must be implemented by subclasses
    virtual void loadURL(const char* urlString) = 0;
    virtual void loadHTML(const char* htmlString) = 0;
    virtual void goBack() = 0;
    virtual void goForward() = 0;
    virtual void reload() = 0;
    virtual void remove() = 0;
    virtual bool canGoBack() = 0;
    virtual bool canGoForward() = 0;
    virtual void evaluateJavaScriptWithNoCompletion(const char* jsString) = 0;
    virtual void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) = 0;
    virtual void addPreloadScriptToWebView(const char* jsString) = 0;
    virtual void updateCustomPreloadScript(const char* jsString) = 0;
    virtual void resize(const RECT& frame, const char* masksJson) = 0;
    virtual void notifyParentWindowPositionChanged() {}
    virtual void focus() {
        if (hwnd) ::SetFocus(hwnd);
    }
    
    // Common implementations
    virtual void setTransparent(bool transparent) {
        // Default implementation - can be overridden
    }
    
    virtual void setPassthrough(bool enable) {
        isMousePassthroughEnabled = enable;
    }
    
    virtual void setHidden(bool hidden) {
        isViewHidden = hidden;
        if (hwnd) {
            ShowWindow(hwnd, hidden ? SW_HIDE : SW_SHOWNOACTIVATE);
        }
    }

    virtual bool isHidden() const { return isViewHidden; }

    virtual void setNavigationRulesFromJSON(const char* rulesJson) {
        electrobun::setSerializedNavigationRules(navigationRules, rulesJson);
    }

    bool shouldAllowNavigationToURL(const std::string& url) {
        return electrobun::checkNavigationRulesForUrl(navigationRules, url);
    }

    virtual void setCreationFailed(bool failed) {
        creationFailed = failed;
    }
    
    virtual bool hasCreationFailed() const {
        return creationFailed;
    }

    void setLogicalFrame(double x, double y, double width, double height) {
        std::lock_guard<std::mutex> lock(logicalFrameMutex);
        logicalFrameX = x;
        logicalFrameY = y;
        logicalFrameWidth = width;
        logicalFrameHeight = height;
        hasLogicalFrame = true;
    }

    bool physicalFrameForDpi(UINT dpi, RECT& frame) {
        std::lock_guard<std::mutex> lock(logicalFrameMutex);
        if (!hasLogicalFrame) return false;
        frame = electrobun::logicalToPhysicalRect(
            logicalFrameX,
            logicalFrameY,
            logicalFrameWidth,
            logicalFrameHeight,
            dpi);
        return true;
    }

    UINT parentDpi() const {
        return electrobun::windowsDpiForWindow(parentWindow);
    }
    
    std::vector<RECT> appliedHoles;
    bool isPointInMask(POINT localPoint) {
        for (const auto& hole : appliedHoles) {
            if (PtInRect(&hole, localPoint)) return true;
        }
        return false;
    }

    // Virtual methods for subclass-specific functionality
    virtual void applyVisualMask() = 0;
    virtual void removeMasks() = 0;
    virtual void toggleMirrorMode(bool enable) = 0;

    // Find in page methods
    virtual void findInPage(const char* searchText, bool forward, bool matchCase) = 0;
    virtual void stopFindInPage() = 0;

    // Developer tools methods
    virtual void openDevTools() = 0;
    virtual void closeDevTools() = 0;
    virtual void toggleDevTools() = 0;

    // A mask or a combined layout opts this WebView2 into clipping. Existing
    // controllers that never request it retain their shared parent HWND.
    std::atomic<bool> clipRequested{false};
    bool pendingMaskOnly = false;

    void storePendingMask(const char* masksJson) {
        std::lock_guard<std::mutex> lock(pendingResizeMutex);
        clipRequested.store(true);
        if (!hasPendingResize) pendingMaskOnly = true;
        pendingResizeMasks = masksJson;
        hasPendingResize = true;
        pendingResizeGeneration++;
    }

    void storePendingResize(const RECT& frame, const char* masksJson) {
        std::lock_guard<std::mutex> lock(pendingResizeMutex);
        pendingMaskOnly = false;
        pendingResizeFrame = frame;
        pendingResizeMasks = masksJson ? masksJson : "";
        hasPendingResize = true;
        pendingResizeGeneration++;
    }

    bool consumePendingResize(RECT& outFrame, std::string& outMasks) {
        std::lock_guard<std::mutex> lock(pendingResizeMutex);
        if (!hasPendingResize) return false;
        uint64_t gen = pendingResizeGeneration.load();
        if (gen == appliedResizeGeneration) return false;
        outFrame = pendingMaskOnly ? visualBounds : pendingResizeFrame;
        pendingMaskOnly = false;
        outMasks = pendingResizeMasks;
        appliedResizeGeneration = gen;
        hasPendingResize = false;
        return true;
    }
};

// Keep the two core ID namespaces separate in native ownership as well.
static std::map<uint32_t, std::shared_ptr<AbstractView>> g_retainedAbstractViews;
static std::mutex g_retainedAbstractViewsMutex;
static std::map<uint32_t, std::shared_ptr<AbstractView>> g_retainedWGPUViews;
static std::mutex g_retainedWGPUViewsMutex;

static void retainAbstractView(std::shared_ptr<AbstractView> view) {
    if (!view) return;

    // Release a displaced owner after unlocking. Destruction can call CEF.
    std::shared_ptr<AbstractView> previous;
    std::unique_lock<std::mutex> lock(g_retainedAbstractViewsMutex);
    auto& slot = g_retainedAbstractViews[view->webviewId];
    previous = std::move(slot);
    if (previous && previous->assetOwner) previous->assetOwner->retire();
    if (view->assetOwner || view->hasCreationFailed()) {
        std::lock_guard<std::mutex> protocolsLock(g_allowedProtocolsMutex);
        if (view->assetOwner) {
            g_allowedProtocols[view->webviewId] = {view->assetOwner->views, view->assetOwner->appData};
        } else {
            g_allowedProtocols.erase(view->webviewId);
        }
    }
    webviewHTML.attach(view->webviewId, view.get());
    g_pendingResizeQueue.track(view, previous);
    slot = view;
    if (view->assetOwner) view->assetOwner->activate();
    lock.unlock();
    // Completion can reenter the registry. Only retire the displaced owner.
    if (previous && previous != view && previous->cefOutput) previous->cefOutput->retire();
}

static std::shared_ptr<AbstractView> retainedWebviewById(uint32_t id) {
    std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
    const auto it = g_retainedAbstractViews.find(id);
    return it == g_retainedAbstractViews.end() ? nullptr : it->second;
}

static std::shared_ptr<AbstractView> findRetainedAbstractView(AbstractView* handle) {
    // The core can race a window close before reaching the native dispatcher.
    // Compare opaque addresses without dereferencing a possibly retired handle.
    std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
    for (const auto& [id, view] : g_retainedAbstractViews) {
        if (view.get() == handle) return view;
    }
    return nullptr;
}

template <typename Operation, typename OnRemoved>
static auto retainedWebviewCallback(AbstractView* handle, Operation operation,
                                   OnRemoved onRemoved) {
    return electrobun::retainedViewCallback(
        findRetainedAbstractView(handle),
        [](AbstractView* view) { return findRetainedAbstractView(view) != nullptr; },
        std::move(operation), std::move(onRemoved));
}

template <typename Operation, typename OnRemoved>
static auto dispatchWebviewOperation(AbstractView* handle, Operation operation,
                                    OnRemoved onRemoved) {
    return MainThreadDispatcher::dispatch_sync(retainedWebviewCallback(
        handle, std::move(operation), std::move(onRemoved)));
}

template <typename Operation>
static void dispatchWebviewOperation(AbstractView* handle, Operation operation) {
    dispatchWebviewOperation(handle, std::move(operation), []() {});
}

static void releaseRetainedAbstractView(AbstractView* view) {
    if (!view) return;

    std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
    auto it = g_retainedAbstractViews.find(view->webviewId);
    if (it != g_retainedAbstractViews.end() && it->second.get() == view) {
        if (view->assetOwner) view->assetOwner->retire();
        {
            std::lock_guard<std::mutex> protocolsLock(g_allowedProtocolsMutex);
            g_allowedProtocols.erase(view->webviewId);
        }
        webviewHTML.retire(view->webviewId, view);
        g_retainedAbstractViews.erase(it);
    }
}

extern "C" {
static void stopWgpuCube(const AbstractView* view = nullptr, HWND parent = nullptr);
}

static std::shared_ptr<AbstractView> retainWGPUView(const std::shared_ptr<AbstractView>& view) {
    std::shared_ptr<AbstractView> previous;
    {
        std::lock_guard<std::mutex> lock(g_retainedWGPUViewsMutex);
        auto& slot = g_retainedWGPUViews[view->webviewId];
        g_pendingResizeQueue.track(view, slot);
        previous = std::move(slot);
        slot = view;
    }
    return previous;
}

static std::shared_ptr<AbstractView> findRetainedWGPUView(const void* handle, HWND* window = nullptr) {
    // Pin the view before dispatch without dereferencing a retired FFI handle.
    if (!handle) return nullptr;
    std::lock_guard<std::mutex> lock(g_retainedWGPUViewsMutex);
    for (const auto& entry : g_retainedWGPUViews) {
        if (entry.second.get() == handle) {
            if (window) *window = entry.second->hwnd;
            return entry.second;
        }
    }
    return nullptr;
}

// The caller holds the owner. A stale request must not retire a replacement
// registered with the same public ID.
static bool releaseRetainedWGPUView(AbstractView* view) {
    std::lock_guard<std::mutex> lock(g_retainedWGPUViewsMutex);
    auto it = g_retainedWGPUViews.find(view->webviewId);
    if (it == g_retainedWGPUViews.end() || it->second.get() != view) return false;
    g_retainedWGPUViews.erase(it);
    return true;
}

// Pending resize queue (cross-thread)
static std::atomic<bool> g_pendingResizeScheduled{false};

static void drainPendingResizes() {
    g_pendingResizeScheduled.store(false);
    g_pendingResizeQueue.drain([](AbstractView& view) {
        RECT frame = {};
        std::string masks;
        if (view.consumePendingResize(frame, masks)) {
            view.resize(frame, masks.c_str());
        }
    });
}

static void schedulePendingResizeDrain() {
    if (g_pendingResizeScheduled.exchange(true)) return;
    MainThreadDispatcher::dispatch_async([]() {
        drainPendingResizes();
    });
}

// Helper function to check navigation rules
// This is defined here (after AbstractView) so it can call methods on AbstractView
bool checkNavigationRules(AbstractView* view, const std::string& url) {
    if (!view) {
        return true; // Allow navigation if no view
    }
    return view->shouldAllowNavigationToURL(url);
}

// Existing automatic destination selection for unguarded views with preloads.
static HRESULT saveWebView2Download(ICoreWebView2DownloadStartingEventArgs* args) {
    printf("WebView2: Download starting\n");

    // Get the download operation
    Microsoft::WRL::ComPtr<ICoreWebView2DownloadOperation> downloadOp;
    args->get_DownloadOperation(&downloadOp);

    if (downloadOp) {
        // Get suggested filename from URI
        wchar_t* uriWStr = nullptr;
        downloadOp->get_Uri(&uriWStr);

        // Get the content disposition filename if available
        wchar_t* contentDisp = nullptr;
        downloadOp->get_ContentDisposition(&contentDisp);

        // Get Downloads folder path
        wchar_t* downloadsPath = nullptr;
        HRESULT hr = SHGetKnownFolderPath(FOLDERID_Downloads, 0, NULL, &downloadsPath);

        if (SUCCEEDED(hr) && downloadsPath) {
            // Get the suggested filename from the args
            wchar_t* resultFilePath = nullptr;
            args->get_ResultFilePath(&resultFilePath);

            std::wstring suggestedName;
            if (resultFilePath) {
                // Extract just the filename from the full path
                std::wstring fullPath(resultFilePath);
                size_t lastSlash = fullPath.find_last_of(L"\\/");
                if (lastSlash != std::wstring::npos) {
                    suggestedName = fullPath.substr(lastSlash + 1);
                } else {
                    suggestedName = fullPath;
                }
                CoTaskMemFree(resultFilePath);
            } else if (uriWStr) {
                // Extract filename from URI
                std::wstring uri(uriWStr);
                size_t lastSlash = uri.find_last_of(L'/');
                size_t queryStart = uri.find(L'?');
                if (lastSlash != std::wstring::npos) {
                    if (queryStart != std::wstring::npos && queryStart > lastSlash) {
                        suggestedName = uri.substr(lastSlash + 1, queryStart - lastSlash - 1);
                    } else {
                        suggestedName = uri.substr(lastSlash + 1);
                    }
                } else {
                    suggestedName = L"download";
                }
            } else {
                suggestedName = L"download";
            }

            // Build full destination path
            std::wstring destPath = downloadsPath;
            destPath += L"\\";
            destPath += suggestedName;

            // Handle duplicate filenames
            std::wstring basePath = destPath;
            std::wstring extension;
            size_t dotPos = destPath.find_last_of(L'.');
            size_t slashPos = destPath.find_last_of(L"\\/");
            if (dotPos != std::wstring::npos && (slashPos == std::wstring::npos || dotPos > slashPos)) {
                basePath = destPath.substr(0, dotPos);
                extension = destPath.substr(dotPos);
            }

            int counter = 1;
            while (GetFileAttributesW(destPath.c_str()) != INVALID_FILE_ATTRIBUTES) {
                destPath = basePath + L" (" + std::to_wstring(counter) + L")" + extension;
                counter++;
            }

            // Set the download destination
            args->put_ResultFilePath(destPath.c_str());

            // Hide the default download dialog
            args->put_Handled(TRUE);

            std::string utf8Path;
            if (electrobun::wideToUtf8(destPath, utf8Path)) {
                printf("WebView2: Downloading to %s\n", utf8Path.c_str());
            }

            CoTaskMemFree(downloadsPath);
        } else {
            printf("WebView2: Could not get Downloads folder, using default behavior\n");
        }

        if (uriWStr) CoTaskMemFree(uriWStr);
        if (contentDisp) CoTaskMemFree(contentDisp);
    }

    return S_OK;
}

// WebView2View class - implements AbstractView for WebView2
// Internal Kitchen regression controls. Only used on the native thread and
// explicitly armed by a dev/test process; ordinary view creation never waits.
static bool g_webview2TestHoldNextController = false;
static std::map<uint32_t, std::function<void()>> g_webview2TestHeldControllers;

class WebView2View : public AbstractView {
private:
    ComPtr<ICoreWebView2Controller> controller;
    ComPtr<ICoreWebView2CompositionController> compositionController;
    ComPtr<ICoreWebView2> webview;
    HandlePostMessage eventBridgeCallbackHandler;
    HandlePostMessage bunBridgeCallbackHandler;
    HandlePostMessage internalBridgeCallbackHandler;
    bool isSandboxed;
    HWND containerHwnd = nullptr;  // Container window for masking
    EventRegistrationToken gotFocusToken{}, lostFocusToken{};
    bool observingGotFocus = false;
    bool observingLostFocus = false;
    electrobun::WebView2Window nativeWindow;
    electrobun::WebView2Clip clip;
    double pageZoomFactor = 1.0;
    bool removed = false;
    bool canInstallGuard = true;
    DecideNavigationCallback guard = nullptr;

public:
    uint32_t installGuard(const char* rules, DecideNavigationCallback callback) {
        if (removed || creationFailed) return 6;
        if (!isSandboxed || guard || !canInstallGuard || pendingNavigation.has_value()) return 2;
        guard = callback;
        setNavigationRulesFromJSON(rules);
        if (creationFailed) return 6;
        if (downloads) downloads->shutdown();
        return 0;
    }

    bool allowsMenuContributions() const { return !isSandboxed; }
    bool guarded() const { return guard != nullptr; }

    bool documentFilters = false;

    // NavigationStarting cancels the commit, but a GET may run in parallel.
    // Only intercept HTTP documents for views opting into navigation policy.
    bool ensureDocumentFilters() {
        if (!webview || !navigation || documentFilters || (navigationRules.empty() && !guard)) return true;
        std::weak_ptr<WebView2Navigation> weak = navigation;
        const auto frameStart = webview->add_FrameNavigationStarting(
            Callback<ICoreWebView2NavigationStartingEventHandler>(
                [weak](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
                    auto current = weak.lock();
                    LPWSTR uri = nullptr;
                    if (current && SUCCEEDED(args->get_Uri(&uri)) && uri) {
                        current->track(args, WStringToString(uri), true, true);
                        CoTaskMemFree(uri);
                    }
                    return S_OK;
                }).Get(), nullptr);
        const auto frameEnd = webview->add_FrameNavigationCompleted(
            Callback<ICoreWebView2NavigationCompletedEventHandler>(
                [weak](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
                    UINT64 id;
                    if (auto current = weak.lock(); current && SUCCEEDED(args->get_NavigationId(&id)))
                        current->documents.erase(id);
                    return S_OK;
                }).Get(), nullptr);
        documentFilters = SUCCEEDED(frameStart) && SUCCEEDED(frameEnd) &&
            SUCCEEDED(webview->AddWebResourceRequestedFilter(L"http://*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT)) &&
            SUCCEEDED(webview->AddWebResourceRequestedFilter(L"https://*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT));
        return documentFilters;
    }

    void setNavigationRulesFromJSON(const char* rules) override {
        AbstractView::setNavigationRulesFromJSON(rules);
        if (!ensureDocumentFilters()) {
            setCreationFailed(true);
            remove();
        }
    }

    bool allowNavigation(const std::string& url) {
        canInstallGuard = false;
        return (!guard || (!url.empty() && guard(webviewId, url.c_str()) != 0)) &&
            shouldAllowNavigationToURL(url);
    }

    bool allowDocumentRequest(LPCWSTR uri) {
        if (!documentFilters) return true;
        std::string url;
        if (!navigation || !electrobun::wideToUtf8(uri, url)) return false;
        const auto key = webView2RequestKey(url);
        bool matched = false;
        // Recheck current rules against the original URL (including any
        // credentials or fragment). Never invoke the host guard twice.
        // For concurrent requests with identical network URLs, denial wins.
        for (const auto& [id, document] : navigation->documents) {
            if (document.key != key) continue;
            if (!document.frame && (!document.allowed || !shouldAllowNavigationToURL(document.url))) return false;
            matched = true;
        }
        return matched;
    }

    bool guardHooksReady(bool success) {
        if (success) return true;
        canInstallGuard = false;
        if (!guard) return true;
        // Configuration can precede asynchronous controller creation. Never
        // replay a pending URL when a required handler couldn't be attached.
        setCreationFailed(true);
        remove();
        return false;
    }

    std::shared_ptr<WebView2Downloads> downloads;
    EventRegistrationToken downloadToken{};
    bool hasDownloadHook = false;

    std::shared_ptr<WebView2Navigation> navigation;
    std::string partitionIdentifier;
    const WebView2Network* network = nullptr;
    std::wstring networkFolder;
    struct NavigationRequest {
        bool html;
        std::string content;
    };
    std::optional<NavigationRequest> pendingNavigation;
    std::optional<bool> pendingStatusBar;
    std::wstring nativePopupURL;
    bool popupHookFailed = false;
    bool canAcceptNativePopup() const {
        // A browser-managed popup has no Electrobun controller on which
        // to install WebResourceRequested filters or verify profile isolation.
        // Refuse configured partitions both at setup and at dispatch.
        return isSandboxed && !network && !guarded() && !popupHookFailed;
    }

    void navigate(const NavigationRequest& request) {
        std::wstring content;
        if (!electrobun::utf8ToWide(request.content, content)) {
            ::log("[WebView2] Refusing navigation that is not valid UTF-8");
            return;
        }
        if (request.html) webview->NavigateToString(content.c_str());
        else webview->Navigate(content.c_str());
    }
    std::string electrobunScript;
    std::string customScript;
    bool isCreationComplete = false;
    WebviewEventHandler webviewEventHandler = nullptr;

    WebView2View(uint32_t webviewId, HandlePostMessage eventBridgeHandler, HandlePostMessage bunBridgeHandler, HandlePostMessage internalBridgeHandler, bool sandbox)
        : eventBridgeCallbackHandler(eventBridgeHandler), bunBridgeCallbackHandler(bunBridgeHandler), internalBridgeCallbackHandler(internalBridgeHandler), isSandboxed(sandbox) {
        this->webviewId = webviewId;
    }
    
    // Setter methods for COM objects (called from async creation callbacks)
    void setController(ComPtr<ICoreWebView2Controller> ctrl) {
        controller = ctrl;
    }
    
    void setCompositionController(ComPtr<ICoreWebView2CompositionController> compCtrl) {
        compositionController = compCtrl;
    }
    
    void setWebView(ComPtr<ICoreWebView2> wv) {
        webview = wv;
    }

    ContainerView* focusContainer = nullptr;
    bool moveController(HWND parent) {
        if (HWND host = clip.host()) return SetParent(host, parent) != nullptr;
        return controller && SUCCEEDED(controller->put_ParentWindow(parent));
    }

    void setContainerHwnd(HWND hwnd) {
        containerHwnd = hwnd;
    }

    HRESULT bindNativeChildWindow() {
        return nativeWindow.bind(controller.Get(), containerHwnd);
    }

    HWND getNativeChildWindow() const {
        return nativeWindow.get(clip.host() ? clip.host() : containerHwnd);
    }

    void bringNativeChildWindowToFront() {
        if (HWND host = clip.host()) {
            SetWindowPos(host, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        } else {
            nativeWindow.bringToFront(containerHwnd);
        }
    }

    ComPtr<ICoreWebView2> getWebView() const {
        return webview;
    }

    bool isHidden() const override { return pendingStartTransparent; }

    void notifyParentWindowPositionChanged() override {
        if (controller) controller->NotifyParentWindowPositionChanged();
    }

    void observeKeyboardFocus(std::weak_ptr<WebView2View> owner, ContainerView* container);

    bool pendingKeyboardFocus = false;

    void focus() override {
        if (removed || isHidden()) return;
        if (!controller || !isCreationComplete) {
            pendingKeyboardFocus = true;
            return;
        }
        controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
    }

    void setPageZoom(double zoomFactor) {
        pageZoomFactor = zoomFactor;
        applyPageZoom();
    }

    void applyPageZoom() {
        if (controller) {
            controller->put_ZoomFactor(pageZoomFactor);
        }
    }

    double getPageZoom() {
        if (controller) {
            double zoomFactor = pageZoomFactor;
            if (SUCCEEDED(controller->get_ZoomFactor(&zoomFactor))) {
                pageZoomFactor = zoomFactor;
            }
        }
        return pageZoomFactor;
    }

    void setCreationComplete(bool complete) {
        isCreationComplete = complete;
    }
    
    bool isReady() const {
        return isCreationComplete && !creationFailed && !removed;
    }

    bool isRemoved() const { return removed; }
    
    // Set up the JavaScript bridge objects in the WebView2 context using hostObjects
    void setupJavaScriptBridges() {
        if (!webview) return;

        if (shouldForwardWebviewConsole(g_electrobunChannel)) {
            consoleBridgeHandler = ComPtr<BridgeHandler>(new BridgeHandler(
                "electrobunConsole",
                printWebviewConsoleMessage,
                webviewId,
                true));
            VARIANT consoleBridgeVariant = {};
            VariantInit(&consoleBridgeVariant);
            consoleBridgeVariant.vt = VT_DISPATCH;
            consoleBridgeVariant.pdispVal = static_cast<IDispatch*>(consoleBridgeHandler.Get());
            HRESULT bridgeResult = webview->AddHostObjectToScript(
                L"electrobunConsole",
                &consoleBridgeVariant);
            VariantClear(&consoleBridgeVariant);

            if (SUCCEEDED(bridgeResult)) {
                const char* source = webviewConsoleForwardingScript();
                std::wstring script(source, source + strlen(source));
                webview->AddScriptToExecuteOnDocumentCreated(script.c_str(), nullptr);
            }
        }

        // eventBridge - event-only bridge (always set up for all webviews, including sandboxed)
        eventBridgeHandler = ComPtr<BridgeHandler>(new BridgeHandler("eventBridge", eventBridgeCallbackHandler, webviewId));
        VARIANT eventBridgeVariant = {};
        VariantInit(&eventBridgeVariant);
        eventBridgeVariant.vt = VT_DISPATCH;
        eventBridgeVariant.pdispVal = static_cast<IDispatch*>(eventBridgeHandler.Get());
        webview->AddHostObjectToScript(L"eventBridge", &eventBridgeVariant);
        VariantClear(&eventBridgeVariant);

        // hostBridge/bunBridge aliases and internalBridge - RPC bridges (only for non-sandboxed webviews)
        if (!isSandboxed) {
            // RPC bridges may carry thousands of packets in a burst. Synchronous
            // per-packet console output blocks WebView2's UI thread and delays the
            // packets behind it, so keep routine traffic quiet.
            bunBridgeHandler = ComPtr<BridgeHandler>(new BridgeHandler(
                "bunBridge", bunBridgeCallbackHandler, webviewId, true));
            internalBridgeHandler = ComPtr<BridgeHandler>(new BridgeHandler(
                "internalBridge", internalBridgeCallbackHandler, webviewId, true));

            // Convert COM objects to VARIANT for AddHostObjectToScript
            VARIANT bunBridgeVariant = {};
            VariantInit(&bunBridgeVariant);
            bunBridgeVariant.vt = VT_DISPATCH;
            bunBridgeVariant.pdispVal = static_cast<IDispatch*>(bunBridgeHandler.Get());

            VARIANT internalBridgeVariant = {};
            VariantInit(&internalBridgeVariant);
            internalBridgeVariant.vt = VT_DISPATCH;
            internalBridgeVariant.pdispVal = static_cast<IDispatch*>(internalBridgeHandler.Get());

            // Add the bridge objects to hostObjects
            webview->AddHostObjectToScript(L"hostBridge", &bunBridgeVariant);
            webview->AddHostObjectToScript(L"bunBridge", &bunBridgeVariant);
            webview->AddHostObjectToScript(L"internalBridge", &internalBridgeVariant);

            // Clean up VARIANTs
            VariantClear(&bunBridgeVariant);
            VariantClear(&internalBridgeVariant);
        }
    }
    
    void requestNavigation(const char* content, bool html) {
        if (!content) return;
        canInstallGuard = false;
        MainThreadDispatcher::dispatch_async(retainedWebviewCallback(this,
            [request = NavigationRequest{html, content}](AbstractView* target) {
                auto* view = static_cast<WebView2View*>(target);
                if (view->removed) return;
                if (view->webview) view->navigate(request);
                else view->pendingNavigation = request;
            }, []() {}));
    }

    void loadURL(const char* urlString) override { requestNavigation(urlString, false); }
    void loadHTML(const char* htmlString) override { requestNavigation(htmlString, true); }

    void goBack() override {
        if (webview) {
            webview->GoBack();
        }
    }
    
    void goForward() override {
        if (webview) {
            webview->GoForward();
        }
    }
    
    void reload() override {
        if (webview) {
            webview->Reload();
        }
    }
    
    void remove() override {
        // Creation failure and event-loop shutdown can bypass container removal.
        webviewHTML.retire(webviewId, this);
        removed = true;
        if (navigation) navigation->output.invalidate();
        if (downloads) downloads->shutdown();
        if (webview && hasDownloadHook) {
            ComPtr<ICoreWebView2_4> engine;
            if (SUCCEEDED(webview.As(&engine))) engine->remove_DownloadStarting(downloadToken);
            hasDownloadHook = false;
        }
        navigation.reset();
        isCreationComplete = false;
        nativeWindow.reset();
        g_pendingResizeQueue.remove(this);
        g_webview2TestHeldControllers.erase(webviewId);
        for (auto it = g_webview2Views.begin(); it != g_webview2Views.end();) {
            if (it->second == this) {
                it = g_webview2Views.erase(it);
            } else {
                ++it;
            }
        }

        if (controller) {
            // Close may dispatch focus changes synchronously. The view has
            // already been retired, so it must no longer address the host.
            if (observingGotFocus) controller->remove_GotFocus(gotFocusToken);
            if (observingLostFocus) controller->remove_LostFocus(lostFocusToken);
            controller->Close();
            controller = nullptr;
        }
        clip.reset();
        compositionController = nullptr;
        webview = nullptr;
    }

    // Override transparency implementation for WebView2
    void setTransparent(bool transparent) override {
        if (removed) return;
        // This is the latest requested state, not just a creation-time flag.
        // In particular, a reveal before the asynchronous controller exists
        // must replace startTransparent=true rather than being discarded.
        pendingStartTransparent = transparent;
        if (transparent) pendingKeyboardFocus = false;
        if (!controller || !isCreationComplete) {
            return;
        }

        // Revealing a previously hidden tab must restore its own stacking
        // position without raising a sibling that happens to share its bounds.
        if (!transparent) bringNativeChildWindowToFront();
        // Use WebView2's built-in visibility control
        controller->put_IsVisible(transparent ? FALSE : TRUE);
        if (HWND host = clip.host()) ShowWindow(host, transparent ? SW_HIDE : SW_SHOWNA);
    }

    // Override passthrough implementation for WebView2
    void setPassthrough(bool enable) override {
        if (removed) return;
        pendingStartPassthrough = enable;
        AbstractView::setPassthrough(enable); // Call base implementation to set the flag

        if (!controller || !containerHwnd) {
            return;
        }

        clip.passthrough(enable);
        nativeWindow.setPassthrough(clip.host() ? clip.host() : containerHwnd, enable);
    }

    bool canGoBack() override {
        if (webview) {
            BOOL canGoBack = FALSE;
            webview->get_CanGoBack(&canGoBack);
            return canGoBack;
        }
        return false;
    }
    
    bool canGoForward() override {
        if (webview) {
            BOOL canGoForward = FALSE;
            webview->get_CanGoForward(&canGoForward);
            return canGoForward;
        }
        return false;
    }
    
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {
        if (webview && jsString) {
            // Copy string to avoid lifetime issues in lambda
            std::string jsStringCopy = jsString;
            MainThreadDispatcher::dispatch_sync([this, jsStringCopy]() {
                std::wstring js;
                if (!electrobun::utf8ToWide(jsStringCopy, js)) {
                    ::log("[WebView2] Refusing to execute JavaScript that is not valid UTF-8");
                    return;
                }
                webview->ExecuteScript(js.c_str(), nullptr);
            });
        }
    }
    
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {
        if (webview && jsString) {
            std::wstring js;
            if (!electrobun::utf8ToWide(jsString, js)) {
                ::log("[WebView2] Refusing async JavaScript that is not valid UTF-8");
                return;
            }
            webview->ExecuteScript(js.c_str(), (ICoreWebView2ExecuteScriptCompletedHandler*)completionHandler);
        }
    }
    
    void addPreloadScriptToWebView(const char* jsString) override {
        if (webview && jsString) {
            std::wstring js;
            if (!electrobun::utf8ToWide(jsString, js)) {
                ::log("[WebView2] Refusing preload JavaScript that is not valid UTF-8");
                return;
            }
            webview->AddScriptToExecuteOnDocumentCreated(js.c_str(), nullptr);
            std::cout << "[WebView2] Added preload script to execute on document created (length: " << strlen(jsString) << ")" << std::endl;
        }
    }
    
    void updateCustomPreloadScript(const char* jsString) override {
        if (!jsString || !webview) return;

        std::string scriptContent;

        // Check if this is a views:// URL for a script file
        if (strncmp(jsString, "views://", 8) == 0) {
            scriptContent = loadViewsFile(normalizeViewsRelativePath(jsString));
            if (scriptContent.empty()) {
                std::cout << "[WebView2] Could not read preload script from: " << jsString << std::endl;
                return;
            }
        } else {
            // Inline JavaScript
            scriptContent = jsString;
        }

        // WebView2 accepts UTF-16. Byte-wise widening corrupts any non-ASCII
        // source, including the JSON RPC fallback used on Windows.
        std::wstring wScript;
        if (!electrobun::utf8ToWide(scriptContent, wScript)) {
            ::log("[WebView2] Refusing custom preload that is not valid UTF-8");
            return;
        }

        // Add as a script to execute on document creation for future navigations
        webview->AddScriptToExecuteOnDocumentCreated(wScript.c_str(), nullptr);

        // Also execute immediately if the page is already loaded
        webview->ExecuteScript(wScript.c_str(), nullptr);
    }

    void resize(const RECT& frame, const char* masksJson) override {
        if (removed) return;
        // All callers (the pending-resize drain, WM_SIZE, and DPI handling)
        // run on the native thread. Retain updates even before controller
        // creation, and apply COM bounds here, not in a second queued task
        // that could restore stale geometry or outlive removal.
        visualBounds = frame;
        // Null is a native WM_SIZE refit, [] explicitly clears cutouts.
        if (masksJson) {
            const std::string next = masksJson;
            maskJSON = next == "[]" ? "" : next;
            if (!maskJSON.empty()) clipRequested.store(true);
        }
        if (!controller) return;

        HRESULT result = controller->put_Bounds(frame);
        if (FAILED(result)) {
            char errorLog[256];
            sprintf_s(errorLog, "[WebView2] put_Bounds failed for webview %u, HRESULT: 0x%08X", webviewId, result);
            ::log(errorLog);
        }
        if (clipRequested.load()) applyVisualMask();
    }

    ComPtr<ICoreWebView2Controller> getController() {
        return controller;
    }
    
    ComPtr<ICoreWebView2> getWebView() {
        return webview;
    }
    
    void applyVisualMask() override {
        if (!controller || !containerHwnd || !clipRequested.load()) return;
        if (!clip.host() && maskJSON.empty()) return;
        auto localHoles = electrobun::overlayPixels(maskJSON, visualBounds.right - visualBounds.left,
                                                      visualBounds.bottom - visualBounds.top, parentDpi());
        auto holes = localHoles;
        for (auto& hole : holes) OffsetRect(&hole, visualBounds.left, visualBounds.top);
        if (!clip.attach(controller.Get(), containerHwnd, nativeWindow) ||
            !clip.update(visualBounds, holes)) {
            ::log("[WebView2] Could not clip controller");
            return;
        }
        appliedHoles = std::move(localHoles);
        clip.passthrough(isMousePassthroughEnabled);
        ShowWindow(clip.host(), pendingStartTransparent ? SW_HIDE : SW_SHOWNA);
        controller->NotifyParentWindowPositionChanged();
    }

    void removeMasks() override {
        maskJSON.clear();
        if (clip.host()) applyVisualMask();
    }

    void toggleMirrorMode(bool enable) override {
        if (!controller) return;

        if (enable && !mirrorModeEnabled) {
            mirrorModeEnabled = true;
            // Disable input for WebView2
        } else if (!enable && mirrorModeEnabled) {
            mirrorModeEnabled = false;
            controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
    }

    void findInPage(const char* searchText, bool forward, bool matchCase) override {
        if (!webview) return;

        if (!searchText || strlen(searchText) == 0) {
            stopFindInPage();
            return;
        }

        // WebView2 doesn't have a native Find API in older versions
        // Use JavaScript window.find() instead
        std::string text(searchText);
        // Escape special characters for JavaScript string
        std::string escaped;
        for (char c : text) {
            if (c == '\\') escaped += "\\\\";
            else if (c == '\'') escaped += "\\'";
            else if (c == '\n') escaped += "\\n";
            else if (c == '\r') escaped += "\\r";
            else escaped += c;
        }

        // window.find(string, caseSensitive, backwards, wrapAround)
        std::string js = "window.find('" + escaped + "', " +
            (matchCase ? "true" : "false") + ", " +
            (forward ? "false" : "true") + ", true, false, false, false)";

        std::wstring wjs;
        if (!electrobun::utf8ToWide(js, wjs)) {
            ::log("[WebView2] Refusing find text that is not valid UTF-8");
            return;
        }
        webview->ExecuteScript(wjs.c_str(), nullptr);
    }

    void stopFindInPage() override {
        if (!webview) return;

        // Clear selection to remove find highlighting
        webview->ExecuteScript(L"window.getSelection().removeAllRanges();", nullptr);
    }

    void openDevTools() override {
        if (!webview) return;
        webview->OpenDevToolsWindow();
    }

    void closeDevTools() override {
        if (!webview) return;
        // WebView2 doesn't expose a CloseDevToolsWindow API.
        // The DevTools window is user-managed; opening it again is a no-op if already open.
    }

    void toggleDevTools() override {
        if (!webview) return;
        // WebView2 handles toggle behavior internally - opening when already open is a no-op
        webview->OpenDevToolsWindow();
    }
};

// Initialize static debounce timestamp for ctrl+click handling

// Private test seam: defer real browser creation while normal view operations
// continue, so pre-ready state and out-of-order completion can be tested.
static bool g_cefTestHoldNextCreation = false;
static std::map<uint32_t, std::function<void()>> g_cefTestHeldCreations;

// CEFView class - implements AbstractView for CEF
class CEFView : public AbstractView {
private:
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<ElectrobunCefClient> client;
    OSRWindow* osr_window;
    bool is_osr_mode;
    CefFindSession findSession;
    std::string pending_url;
    std::string pending_html;
    bool has_pending_url = false;
    bool has_pending_html = false;

public:
    const std::shared_ptr<electrobun::CefPageZoom> pageZoom = std::make_shared<electrobun::CefPageZoom>();

    CEFView(uint32_t webviewId) : osr_window(nullptr), is_osr_mode(false) {
        this->webviewId = webviewId;
    }

    ~CEFView() {
        if (assetOwner) assetOwner->retire();
        // If remove() wasn't called (e.g. window destroyed directly via WM_DESTROY
        // without explicit webview removal), clean up the browser properly.
        if (browser) {
            // Invalidate render handler's OSR pointer before we delete it
            if (client) {
                client->ClearOSRWindow();
                client->PrepareForBrowserClose();
            }

            CefRefPtr<CefBrowserHost> host = browser->GetHost();
            browser = nullptr;
            client = nullptr;

            if (host) {
                host->CloseBrowser(true);
            }
        } else if (client) {
            // remove() was called (browser is null) but client might still be set
            // in older code paths - clear the OSR pointer just in case
            client->ClearOSRWindow();
            client->PrepareForBrowserClose();
            client = nullptr;
        }

        // Clean up global maps that hold raw pointers to this object
        for (auto it = g_cefViews.begin(); it != g_cefViews.end(); ++it) {
            if (it->second == this) {
                g_cefViews.erase(it);
                break;
            }
        }

        if (osr_window) {
            delete osr_window;
            osr_window = nullptr;
        }
    }

    void setOSRWindow(OSRWindow* window) {
        osr_window = window;
        is_osr_mode = true;
    }

    bool isOSRMode() const {
        return is_osr_mode;
    }

    void ReleaseCEFReferencesForShutdown() {
        if (assetOwner) assetOwner->retire();
        g_cefTestHeldCreations.erase(webviewId);
        findSession.reset();
        if (client) {
            client->PrepareForBrowserClose();
        }
        if (osr_window) {
            osr_window->SetBrowser(nullptr);
        }
        browser = nullptr;
        client = nullptr;
    }
    
    void loadURL(const char* urlString) override {
        if (client && client->resources) client->resources->fresh = false;
        const std::string url = urlString ? urlString : "";
        if (!browser) {
            pending_html.clear();
            has_pending_html = false;
            pending_url = url;
            has_pending_url = true;
            return;
        }
        browser->GetMainFrame()->LoadURL(CefString(url));
    }
    
    void loadHTML(const char* htmlString) override {
        if (client && client->resources) client->resources->fresh = false;
        if (!htmlString) return;
        if (!browser) {
            pending_url.clear();
            has_pending_url = false;
            pending_html = htmlString;
            has_pending_html = true;
            return;
        }

        // Create a data URI for the HTML content.
        std::string dataUri = "data:text/html;charset=utf-8,";
        dataUri += htmlString;
        browser->GetMainFrame()->LoadURL(CefString(dataUri));
    }
    
    void goBack() override {
        if (browser) {
            browser->GoBack();
        }
    }
    
    void goForward() override {
        if (browser) {
            browser->GoForward();
        }
    }
    
    void reload() override {
        if (browser) {
            browser->Reload();
        }
    }
    
    void remove() override {
        if (cefOutput) cefOutput->retire();
        if (assetOwner) assetOwner->retire();
        g_cefTestHeldCreations.erase(webviewId);
        if (browser) {
            std::cout << "[CEF] CEFView::remove() called for browser ID " << browser->GetIdentifier() << std::endl;

            // Get the browser host before we clear the reference
            CefRefPtr<CefBrowserHost> host = browser->GetHost();

            // First, hide the browser window to make removal appear instant
            HWND browserHwnd = host->GetWindowHandle();
            if (browserHwnd) {
                ShowWindow(browserHwnd, SW_HIDE);
            }

            // Invalidate the render handler's OSR window pointer BEFORE async close.
            // CEF may still fire OnPaint() callbacks during the close sequence, and
            // the OSRWindow will be deleted when this CEFView is destroyed.
            if (client) {
                client->ClearOSRWindow();
                client->PrepareForBrowserClose();
            }

            // Clean up global maps to prevent stale pointer access from window messages
            for (auto it = g_cefViews.begin(); it != g_cefViews.end(); ++it) {
                if (it->second == this) {
                    g_cefViews.erase(it);
                    break;
                }
            }
            for (auto it = g_cefClients.begin(); it != g_cefClients.end();) {
                if (it->second == client) {
                    it = g_cefClients.erase(it);
                } else {
                    ++it;
                }
            }

            // Clear our references
            browser = nullptr;
            client = nullptr;

            // Defer the actual browser close to avoid synchronous window message issues
            // Skip beforeunload prompts. DoClose destroys only this browser's
            // native child and preserves the application's top-level window.
            MainThreadDispatcher::dispatch_async([host]() {
                std::cout << "[CEF] Calling CloseBrowser(true) from dispatch_async" << std::endl;
                host->CloseBrowser(true);
            });
        } else if (client) {
            // Async CreateBrowser may still be pending. Detaching the owner
            // callback makes OnAfterCreated close that browser immediately
            // instead of attaching it to a view that has already been removed.
            CefRefPtr<ElectrobunCefClient> pendingClient = client;
            pendingClient->PrepareForBrowserClose();
            client = nullptr;

            for (auto it = g_cefViews.begin(); it != g_cefViews.end();) {
                if (it->second == this) {
                    it = g_cefViews.erase(it);
                } else {
                    ++it;
                }
            }
            for (auto it = g_cefClients.begin(); it != g_cefClients.end();) {
                if (it->second == pendingClient) {
                    it = g_cefClients.erase(it);
                } else {
                    ++it;
                }
            }
        }
    }
    
    bool canGoBack() override {
        if (browser) {
            return browser->CanGoBack();
        }
        return false;
    }
    
    bool canGoForward() override {
        if (browser) {
            return browser->CanGoForward();
        }
        return false;
    }
    
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {
        if (browser) {
            // Copy string to avoid lifetime issues in lambda
            std::string jsStringCopy = jsString;
            MainThreadDispatcher::dispatch_sync([this, jsStringCopy]() {
                browser->GetMainFrame()->ExecuteJavaScript(jsStringCopy.c_str(), "", 0);
            });
        }
    }
    
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {
        if (browser) {
            // CEF async JavaScript execution would need additional implementation
            browser->GetMainFrame()->ExecuteJavaScript(jsString, "", 0);
        }
    }
    
    void addPreloadScriptToWebView(const char* jsString) override {
        if (!jsString) return;
        if (client && client->resources) client->resources->routes.revoke();
        
        // For CEF, preload scripts are typically handled via CefClient::OnContextCreated
        // For now, store the script to be injected when the context is created
        if (browser) {
            browser->GetMainFrame()->ExecuteJavaScript(jsString, browser->GetMainFrame()->GetURL(), 0);
        }
    }
    
    void updateCustomPreloadScript(const char* jsString) override {
        if (!jsString || !client) return;
        
        // Check if this is a views:// URL for a script file
        if (strncmp(jsString, "views://", 8) == 0) {
            // Read the script file using existing WebView2 logic
            std::string scriptContent = loadViewsFile(normalizeViewsRelativePath(jsString));
            if (!scriptContent.empty()) {
                client->UpdateCustomPreloadScript(scriptContent);
            } else {
                log(std::string("CEFView: Could not read preload script from: ") + std::string(jsString));
            }
        } else {
            // Replacement applies to future documents through the same
            // main-frame response filter as the initial custom preload.
            client->UpdateCustomPreloadScript(std::string(jsString));
        }
    }
    
    // CEF-specific methods
    void setBrowser(CefRefPtr<CefBrowser> br) {
        findSession.reset();
        browser = br;
        pageZoom->apply(browser);
        // If OSR mode, also set the browser on the OSR window for event handling
        if (osr_window) {
            osr_window->SetBrowser(br);
        }
        // Honor the latest visibility request even if it arrived before
        // asynchronous browser creation completed.
        setTransparent(pendingStartTransparent);

        // Async creation may take longer than constructor-adjacent calls such
        // as BrowserView's deferred HTML load. Apply only the latest queued
        // navigation after OnAfterCreated has installed all browser mappings.
        if (browser && has_pending_html) {
            std::string html = std::move(pending_html);
            pending_html.clear();
            has_pending_html = false;
            loadHTML(html.c_str());
        } else if (browser && has_pending_url) {
            std::string url = std::move(pending_url);
            pending_url.clear();
            has_pending_url = false;
            loadURL(url.c_str());
        }
    }
    
    void setClient(CefRefPtr<ElectrobunCefClient> cl) {
        client = cl;
        if (client) client->pageZoom = pageZoom;
    }
    
    CefRefPtr<CefBrowser> getBrowser() {
        return browser;
    }
    
    CefRefPtr<ElectrobunCefClient> getClient() {
        return client;
    }

    void notifyParentWindowPositionChanged() override {
        if (!browser) return;
        browser->GetHost()->NotifyScreenInfoChanged();
        browser->GetHost()->NotifyMoveOrResizeStarted();
    }

    void focus() override {
        if (browser) {
            browser->GetHost()->SetFocus(true);
        } else {
            AbstractView::focus();
        }
    }
    
    void resize(const RECT& frame, const char* masksJson) override {
        // The resize queue can drain before asynchronous CEF creation finishes.
        // Keep that state even when there is no native child to apply it to yet.
        const bool sizeChanged = frame.right - frame.left != visualBounds.right - visualBounds.left ||
            frame.bottom - frame.top != visualBounds.bottom - visualBounds.top;
        visualBounds = frame;
        const std::string nextMasks = masksJson && strcmp(masksJson, "[]") != 0
            ? masksJson : "";
        const bool maskChanged = nextMasks != maskJSON;
        maskJSON = nextMasks;
        if (browser) {
            int width = frame.right - frame.left;
            int height = frame.bottom - frame.top;

            if (is_osr_mode) {
                // Windowless CEF has no child HWND to resize. Its render handler
                // owns a physical-pixel surface but exposes a DIP viewport to
                // CEF. Refresh screen info before repainting so a monitor move
                // updates devicePixelRatio as well as the buffer dimensions.
                if (client) client->SetOSRViewSize(width, height);
                browser->GetHost()->NotifyScreenInfoChanged();
            } else {
                // Get the CEF browser's window handle and update its position/size
                HWND browserHwnd = browser->GetHost()->GetWindowHandle();
                if (browserHwnd) {
                    SetWindowPos(browserHwnd, nullptr, frame.left, frame.top, width, height,
                               SWP_NOACTIVATE | SWP_NOZORDER);
                }
            }

            // Notify CEF that the browser was resized
            browser->GetHost()->WasResized();

            // Regions use the native surface's dimensions as well as its holes.
            if (maskChanged || sizeChanged) {
                applyVisualMask();
            }
        }
    }

    // CEF-specific implementation of mask functionality
    void applyVisualMask() override {
        // Windowless CEF returns the application owner HWND. Regions here
        // belong only to windowed browser children; applying a client-sized
        // region to that owner would cut off its frame and non-client chrome.
        if (!browser || is_osr_mode) {
            return;
        }
        
        HWND browserHwnd = browser->GetHost()->GetWindowHandle();
        if (!browserHwnd) {
            return;
        }
        
        electrobun::applyOverlayPixels(browserHwnd, maskJSON, parentDpi(), appliedHoles);
    }

    void removeMasks() override {
        maskJSON.clear();
        applyVisualMask();
    }

    void toggleMirrorMode(bool enable) override {
        if (enable && !mirrorModeEnabled) {
            mirrorModeEnabled = true;
            // CEF-specific input disabling
            if (browser) {
                HWND browserHwnd = browser->GetHost()->GetWindowHandle();
                if (browserHwnd) {
                    // Disable input by making the window non-interactive
                    EnableWindow(browserHwnd, FALSE);
                    // char logMsg[128];
                    // sprintf_s(logMsg, "CEF mirror mode: Disabled input for browser HWND=%p", browserHwnd);
                    // ::log(logMsg);
                }
            }
        } else if (!enable && mirrorModeEnabled) {
            mirrorModeEnabled = false;
            // CEF-specific input enabling
            if (browser) {
                HWND browserHwnd = browser->GetHost()->GetWindowHandle();
                if (browserHwnd) {
                    // Enable input by making the window interactive again
                    EnableWindow(browserHwnd, TRUE);
                    // char logMsg[128];
                    // sprintf_s(logMsg, "CEF mirror mode: Enabled input for browser HWND=%p", browserHwnd);
                    // ::log(logMsg);
                }
            }
        }
    }
    
    // Override transparency implementation for CEF
    // On Windows, transparency for CEF is implemented as hiding/showing since SetLayeredWindowAttributes often fails on child windows
    void setTransparent(bool transparent) override {
        isViewHidden = transparent;
        pendingStartTransparent = transparent;
        if (!browser) {
            return;
        }
        
        HWND browserHwnd = browser->GetHost()->GetWindowHandle();
        if (!browserHwnd) {
            return;
        }
        
        if (transparent) {
            // For transparency, hide the window completely
            ShowWindow(browserHwnd, SW_HIDE);
        } else {
            // For opacity, show the window
            ShowWindow(browserHwnd, SW_SHOWNOACTIVATE);
        }
    }
    
    // Override passthrough implementation for CEF
    void setPassthrough(bool enable) override {
        AbstractView::setPassthrough(enable); // Call base implementation to set the flag

        if (!browser) {
            return;
        }

        HWND browserHwnd = browser->GetHost()->GetWindowHandle();
        if (!browserHwnd) {
            return;
        }

        // Why: WS_EX_TRANSPARENT only suppresses hit-testing for layered
        // top-level windows. The CEF browser HWND is a non-layered child of
        // the container, so the OS ignores that bit and clicks still land on
        // the browser. Disabling the HWND instead causes the OS to skip its
        // entire subtree during input dispatch, so clicks fall up to the
        // container — which matches the WGPUView passthrough behavior.
        EnableWindow(browserHwnd, enable ? FALSE : TRUE);
    }
    
    // Override hidden implementation for CEF
    // On Windows, setHidden is an alias for setTransparent since transparency provides the desired hide + passthrough behavior
    void setHidden(bool hidden) override {
        // CEF's hwnd is its parent; hide only the browser's owned child.
        setTransparent(hidden);
    }

    // Forward window messages to OSR window for event handling
    void HandleWindowMessage(UINT message, WPARAM wParam, LPARAM lParam) {
        if (osr_window) {
            if (message >= WM_MOUSEFIRST && message <= WM_MOUSELAST) {
                osr_window->HandleMouseEvent(message, wParam, lParam);
            } else if (message >= WM_KEYFIRST && message <= WM_KEYLAST) {
                osr_window->HandleKeyEvent(message, wParam, lParam);
            }
        }
    }

    void findInPage(const char* searchText, bool forward, bool matchCase) override {
        if (!searchText || strlen(searchText) == 0) {
            findSession.reset();
            if (!browser) return;

            CefRefPtr<CefBrowserHost> host = browser->GetHost();
            if (host) {
                host->StopFinding(true);
            }
            return;
        }

        if (!browser) return;

        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (!host) return;

        const bool findNext = findSession.begin(searchText, matchCase);
        if (!findNext) {
            host->StopFinding(true);
        }

        host->Find(CefString(searchText), forward, matchCase, findNext);
    }

    void stopFindInPage() override {
        findSession.reset();
        if (!browser) return;

        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (host) {
            host->StopFinding(true);
        }
    }

    void openDevTools() override {
        if (!browser || !client) return;
        client->OpenRemoteDevToolsFrontend(browser);
    }

    void closeDevTools() override {
        if (!browser || !client) return;
        int target_id = browser->GetIdentifier();
        client->OnRemoteDevToolsClosed(target_id, false);
    }

    void toggleDevTools() override {
        if (!browser || !client) return;
        int target_id = browser->GetIdentifier();
        if (client->IsDevToolsOpen(target_id)) {
            client->OnRemoteDevToolsClosed(target_id, false);
        } else {
            client->OpenRemoteDevToolsFrontend(browser);
        }
    }
};

// Per-view hooks used by the native UI core (ElectrobunUI ebui_*). Callback
// typedefs and semantics match the macOS wrapper ("Per-view hooks used by the
// native UI core"); see "Native UI core host" below for the Windows side.
typedef void (*UIViewPointerCallback)(void* ctx, uint32_t eventType, double x, double y,
                                      double buttonOrDx, double dy, uint32_t modifiers);
typedef uint32_t (*UIViewKeyCallback)(void* ctx, uint32_t keyCode, uint32_t modifiers,
                                      uint32_t isDown, uint32_t isRepeat, const char* characters,
                                      const char* charactersIgnoringModifiers);
typedef void (*UIViewTextCallback)(void* ctx, uint32_t kind, const char* text, uint32_t selLoc);
typedef void (*UIViewFrameCallback)(void* ctx, double timestamp);
typedef void (*UIViewDestroyCallback)(void* ctx);
typedef void (*UIViewA11yRequestCallback)(void* ctx);
typedef void (*UIViewA11yActionCallback)(void* ctx, uint32_t nodeId, uint32_t action,
                                         const char* value);

using UIFileDropCallback = bool (*)(void*, double, double, const char*);
struct UIViewHandlers {
    uint64_t attachment = 0;
    UIFileDropCallback fileDrop = nullptr;
    void* ctx = nullptr;
    UIViewPointerCallback pointer = nullptr;
    UIViewKeyCallback key = nullptr;
    UIViewTextCallback text = nullptr;
    UIViewFrameCallback frame = nullptr;
    void* a11yCtx = nullptr;
    UIViewA11yRequestCallback a11yRequest = nullptr;
    UIViewA11yActionCallback a11yAction = nullptr;
};

struct UIHostState {
    // handlers are set from the app thread; everything else is main-thread only
    std::mutex mutex;
    UIViewHandlers handlers;
    UIMotionSubscription motion;
    void* destroyCtx = nullptr;
    UIViewDestroyCallback destroy = nullptr;
    bool installed = false;
    WNDPROC originalProc = nullptr;
    uint64_t inputAttachment = 0;
    bool pointerInside = false;
    bool inFrame = false;
    uint64_t frameAttachment = 0;
    electrobun::UIDelayedFrame delayedFrame;
    bool exposed = false;
    // the view takes keyboard focus with its window, as on macOS, until the
    // user focuses another view of the same window
    bool wantsFocus = true;
    // the WM_CHARs of a key the UI consumed (shortcuts) are not text
    bool suppressChar = false;
    bool sceneShiftDown = false;
    wchar_t highSurrogate = 0;
    bool composing = false;
    electrobun::ime::ResultEcho imeEcho;
    double imeX = 0, imeY = 0, imeW = 0, imeH = 0;
    void* a11y = nullptr;  // UIA provider root (see uiA11y*)
};

class WGPUView;
// defined in the "Native UI core host" section (inside extern "C")
extern "C" {
static void uiBeginViewRemoval(WGPUView* view);
static void uiHostViewRemoved(WGPUView* view);
// Give keyboard focus to a UI view of this top-level window that wants it.
static bool uiHostRedirectFocus(HWND topLevel);
}

// WGPUView class - simple native child window surface
class WGPUView : public AbstractView {
public:
    UIHostState ui;
    // A frame or input callback can replace its own view, including from a
    // nested Win32 message loop. Unpublish immediately, but keep the HWND
    // and the native callback context until the outermost call returns.
    std::weak_ptr<WGPUView> self;
    std::atomic<bool> retired{false};
    unsigned callbackDepth = 0;
    bool finalized = false;
    struct Activity {
        std::shared_ptr<WGPUView> owner;
        explicit Activity(WGPUView* view) : owner(view->self.lock()) { ++owner->callbackDepth; }
        Activity(const Activity&) = delete;
        Activity& operator=(const Activity&) = delete;
        ~Activity() {
            if (--owner->callbackDepth || !owner->retired || owner->finalized) return;
            owner->finalized = true;
            uiHostViewRemoved(owner.get());
            const HWND child = std::exchange(owner->hwnd, nullptr);
            if (child && IsChild(owner->parentWindow, child)) DestroyWindow(child);
        }
    };
    ComPtr<file_drag::Target> dropTarget; // main thread, separate from legacy UI handlers

    WGPUView(uint32_t webviewId) {
        this->webviewId = webviewId;
    }

    void loadURL(const char* urlString) override {}
    void loadHTML(const char* htmlString) override {}
    void goBack() override {}
    void goForward() override {}
    void reload() override {}
    bool canGoBack() override { return false; }
    bool canGoForward() override { return false; }
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {}
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {}
    void addPreloadScriptToWebView(const char* jsString) override {}
    void updateCustomPreloadScript(const char* jsString) override {}

    void resize(const RECT& frame, const char* masksJson) override {
        if (hwnd) {
            int width = frame.right - frame.left;
            int height = frame.bottom - frame.top;
            // Layout-driven moves and WM_SIZE updates must not promote this
            // child above sibling native layers. In particular, resizing a
            // full-size UIWindow surface must leave embedded webviews above
            // it. AddAbstractView/BringViewToFront owns explicit z-ordering.
            SetWindowPos(hwnd, nullptr, frame.left, frame.top, width, height,
                        SWP_NOACTIVATE | SWP_NOZORDER);
        }
        const bool sizeChanged = frame.right - frame.left != visualBounds.right - visualBounds.left ||
            frame.bottom - frame.top != visualBounds.bottom - visualBounds.top;
        visualBounds = frame;
        bool maskChanged = false;
        if (masksJson && strlen(masksJson) > 0 && strcmp(masksJson, "[]") != 0) {
            std::string newMaskJSON = masksJson;
            if (newMaskJSON != maskJSON) {
                maskJSON = newMaskJSON;
                maskChanged = true;
            }
        } else if (!maskJSON.empty()) {
            maskJSON = "";
            maskChanged = true;
        }

        if (maskChanged || (sizeChanged && !maskJSON.empty())) {
            applyVisualMask();
        }
    }

    void setTransparent(bool transparent) override {
        if (!hwnd) return;
        LONG exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        SetWindowLong(hwnd, GWL_EXSTYLE, exStyle | WS_EX_LAYERED);
        BYTE alpha = transparent ? 0 : 255;
        SetLayeredWindowAttributes(hwnd, 0, alpha, LWA_ALPHA);
    }

    void setPassthrough(bool enable) override {
        AbstractView::setPassthrough(enable);
        if (hwnd) {
            EnableWindow(hwnd, enable ? FALSE : TRUE);
        }
    }

    void setHidden(bool hidden) override {
        AbstractView::setHidden(hidden);
    }

    void applyVisualMask() override {
        if (hwnd) electrobun::applyOverlayPixels(hwnd, maskJSON, parentDpi(), appliedHoles);
    }

    void removeMasks() override {
        maskJSON.clear();
        applyVisualMask();
    }

    void toggleMirrorMode(bool enable) override {}

    void findInPage(const char* searchText, bool forward, bool matchCase) override {}
    void stopFindInPage() override {}
    void openDevTools() override {}
    void closeDevTools() override {}
    void toggleDevTools() override {}

    void remove() override {
        if (retired.exchange(true)) return;
        Activity active(this);
        uiBeginViewRemoval(this);
        stopWgpuCube(this);
    }
};

static std::shared_ptr<WGPUView> liveWGPUView(const void* handle) {
    return std::static_pointer_cast<WGPUView>(findRetainedWGPUView(handle));
}

// Helper function to set browser on CEFView (defined after CEFView class)
void SetBrowserOnCEFView(HWND parentWindow, CefRefPtr<CefBrowser> browser) {
    auto viewIt = g_cefViews.find(parentWindow);
    if (viewIt != g_cefViews.end()) {
        auto view = static_cast<CEFView*>(viewIt->second);
        if (view) {
            view->setBrowser(browser);
            
            // Trigger an immediate resize to bring CEF browser to front
            // The resize method will handle the z-ordering
            RECT currentBounds = view->visualBounds;
            view->resize(currentBounds, nullptr);
        }
    }
}

// Helper function to set webview on WebView2View (defined after WebView2View class)
void SetWebViewOnWebView2View(HWND containerWindow, void* webview) {
    std::cout << "[WebView2] Looking for WebView2View with containerWindow: " << containerWindow << std::endl;
    auto viewIt = g_webview2Views.find(containerWindow);
    if (viewIt != g_webview2Views.end()) {
        auto view = static_cast<WebView2View*>(viewIt->second);
        if (view) {
            // WebView2 is already set in the controller creation callback
            std::cout << "[WebView2] Found WebView2View for webview ID: " << view->webviewId << std::endl;
        } else {
            std::cout << "[WebView2] Found WebView2View entry but view is null" << std::endl;
        }
    } else {
        std::cout << "[WebView2] No WebView2View found for containerWindow: " << containerWindow << std::endl;
    }
}

// ContainerView class definition
class ContainerView {
private:
    HWND m_hwnd;
    HWND m_parentWindow;
    std::vector<std::shared_ptr<AbstractView>> m_abstractViews;
    
    // Input management
    AbstractView* m_activeWebView = nullptr;  // Currently active webview for input
    AbstractView* m_focusedWebView = nullptr; // Last view to receive keyboard focus
    
    // Window procedure for the container
    static LRESULT CALLBACK ContainerWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        ContainerView* container = nullptr;
        
        if (msg == WM_NCCREATE) {
            CREATESTRUCTW* cs = reinterpret_cast<CREATESTRUCTW*>(lParam);
            container = (ContainerView*)cs->lpCreateParams;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)container);
            // CreateWindowExW sends WM_NCCREATE before it returns, so bind the
            // HWND now. HandleMessage's DefWindowProcW call must receive this
            // real handle or window creation returns FALSE and falls back to
            // the STATIC class. See #458.
            if (container) {
                container->m_hwnd = hwnd;
            }
        } else {
            container = (ContainerView*)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
        }
        
        if (container) {
            return container->HandleMessage(msg, wParam, lParam);
        }
        
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
    
    LRESULT HandleMessage(UINT msg, WPARAM wParam, LPARAM lParam) {
        const HWND window = m_hwnd;
        switch (msg) {
            case WM_SIZE: {
                // // Resize all full-size webviews when container resizes
                // int width = LOWORD(lParam);
                // int height = HIWORD(lParam);
                
                // for (auto& view : m_abstractViews) {
                //     if (view->fullSize) {
                //         // Resize the webview to match container
                //         if (view->controller) {
                //             RECT bounds = {0, 0, width, height};
                //             view->controller->put_Bounds(bounds);
                //         }
                //     }
                // }
                int width = LOWORD(lParam);
                int height = HIWORD(lParam);
                
                ResizeAutoSizingViews(width, height);
                
                break;
            }
            
            case WM_MOUSEMOVE: {
                POINT mousePos = {GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
                UpdateActiveWebviewForMousePosition(mousePos);
                break;
            }
            
            case WM_PAINT: {
                PAINTSTRUCT ps;
                HDC hdc = BeginPaint(m_hwnd, &ps);
                // Don't draw anything - let child windows handle their own painting
                EndPaint(m_hwnd, &ps);
                return 0;
            }
        }
        
        return DefWindowProcW(window, msg, wParam, lParam);
    }
    
    void UpdateActiveWebviewForMousePosition(POINT mousePos) {
        AbstractView* newActiveView = nullptr;
        
        // Iterate through webviews in reverse order (top-most first)
        for (auto it = m_abstractViews.rbegin(); it != m_abstractViews.rend(); ++it) {
            auto& view = *it;
            if (view->isHidden()) continue;
            
            if (view->isMousePassthroughEnabled) {
                // Skip passthrough webviews
                view->toggleMirrorMode(true);
                continue;
            }
            
            if (!newActiveView) {
                // Check if mouse is over this webview's bounds
                RECT viewBounds = view->visualBounds;
                
                // For WebView2, try to get actual bounds
                auto webview2 = std::dynamic_pointer_cast<WebView2View>(view);
                auto cefView = std::dynamic_pointer_cast<CEFView>(view);
                
                if (webview2 && webview2->getController()) {
                    webview2->getController()->get_Bounds(&viewBounds);
                } else if (cefView && cefView->getBrowser()) {
                    // For CEF, use the visualBounds which are set by resize
                    viewBounds = view->visualBounds;
                }
                
                if (PtInRect(&viewBounds, mousePos)) {
                    // Convert to local coordinates for mask checking
                    POINT localPoint = {
                        mousePos.x - viewBounds.left,
                        mousePos.y - viewBounds.top
                    };
                    
                    // Check if point is in a masked (cut-out) area
                    if (view->isPointInMask(localPoint)) {
                        // Point is in masked area, don't make this webview active
                        // Continue to check lower webviews
                        view->toggleMirrorMode(true);
                        continue;
                    }
                    
                    // Point is in unmasked area, make this webview active
                    newActiveView = view.get();
                    view->toggleMirrorMode(false);
                    continue;
                }
            }
            
            // All other webviews are non-interactive
            view->toggleMirrorMode(true);
        }
        
        // Update active webview for input routing
        m_activeWebView = newActiveView;
    }
    

    void BringWebView2ChildWindowToFront(AbstractView* view) {
        auto webview2 = dynamic_cast<WebView2View*>(view);
        if (webview2) webview2->bringNativeChildWindowToFront();
    }
    
    void BringCEFChildWindowToFront(AbstractView* view) {
        // Cast to CEFView to access browser
        auto cefView = dynamic_cast<CEFView*>(view);
        if (!cefView || cefView->isHidden() || !cefView->getBrowser()) return;
        
        CefRefPtr<CefBrowser> browser = cefView->getBrowser();
        if (!browser) return;
        
        // Get the CEF browser's window handle
        HWND browserHwnd = browser->GetHost()->GetWindowHandle();
        if (!browserHwnd) return;
        
        // char logMsg[256];
        // sprintf_s(logMsg, "BringCEFChildWindowToFront: Bringing CEF browser HWND=%p to front", browserHwnd);
        // ::log(logMsg);
        
        // Bring the CEF browser window to front
        SetWindowPos(browserHwnd, HWND_TOP, 0, 0, 0, 0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

public:
    ContainerView(HWND parentWindow) : m_parentWindow(parentWindow), m_hwnd(NULL) {
        // Double-check parent window is valid
        if (!IsWindow(parentWindow)) {
            ::log("ERROR: Parent window handle is invalid in ContainerView constructor");
            return;
        }
        
        // Get parent window client area
        RECT clientRect;
        if (!GetClientRect(parentWindow, &clientRect)) {
            DWORD error = GetLastError();
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Failed to get parent window client rect, error: %lu", error);
            ::log(errorMsg);
            return;
        }
        
        // Validate that we have a reasonable client area
        int width = clientRect.right - clientRect.left;
        int height = clientRect.bottom - clientRect.top;
        
        if (width <= 0 || height <= 0) {
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Parent window has invalid client area: %dx%d", width, height);
            ::log(errorMsg);
            return;
        }
        
        // Register our custom window class for proper event handling
        static bool classRegistered = false;
        bool useStaticClass = false;
        if (!classRegistered) {
            WNDCLASSW wc = {0};
            wc.lpfnWndProc = ContainerWndProc;
            wc.hInstance = g_hInstanceDll;
            wc.lpszClassName = L"ContainerViewClass";
            wc.hbrBackground = NULL; // Transparent background
            wc.hCursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
            wc.style = CS_HREDRAW | CS_VREDRAW | CS_GLOBALCLASS;
            
            if (!RegisterClassW(&wc)) {
                DWORD error = GetLastError();
                if (error != ERROR_CLASS_ALREADY_EXISTS) {
                    char errorMsg[256];
                    sprintf_s(errorMsg, "ERROR: Failed to register ContainerViewClass, error: %lu", error);
                    ::log(errorMsg);
                    useStaticClass = true;
                }
            }
            if (!useStaticClass) {
                classRegistered = true;
            }
        }
        
        // Try creating with our custom class first
        if (!useStaticClass) {
            m_hwnd = CreateWindowExW(
                0,
                L"ContainerViewClass",
                L"",  // No title text
                WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                0, 0, width, height,
                parentWindow,
                NULL,
                g_hInstanceDll,
                this   // Pass this pointer for message handling
            );
        }
        
        if (!m_hwnd) {
            if (!useStaticClass) {
                DWORD error = GetLastError();
                char errorMsg[256];
                sprintf_s(errorMsg, "Custom class failed (error: %lu), falling back to STATIC class", error);
                ::log(errorMsg);
            }

            // Fallback to STATIC class
            m_hwnd = CreateWindowExW(
                0,
                L"STATIC",
                L"",  // No title text
                WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                0, 0, width, height,
                parentWindow,
                NULL,
                g_hInstanceDll,
                NULL
            );
            
            if (!m_hwnd) {
                DWORD error = GetLastError();
                char errorMsg[256];
                sprintf_s(errorMsg, "ERROR: Failed to create container window even with STATIC class, error: %lu", error);
                ::log(errorMsg);
                return;
            } else {
            }
        } else {
        }
        
        if (m_hwnd) {
            // Verify the container window is valid
            if (!IsWindow(m_hwnd)) {
                ::log("ERROR: Container window creation returned handle but window is not valid");
                m_hwnd = NULL;
                return;
            }
            
            char successMsg[256];
        }
    }

    // Resizing can run a frame synchronously. A frame can remove itself,
    // replace a sibling or close the whole container. Pin the current batch
    // without allocating in the common single-view case.
    template<class Visit> void VisitLayoutViews(Visit visit) {
        if (m_abstractViews.size() == 1) {
            auto view = m_abstractViews.front();
            visit(view);
            return;
        }
        const auto batch = m_abstractViews;
        for (const auto& view : batch) visit(view);
    }

    void ResizeAutoSizingViews(int width, int height) {
        VisitLayoutViews([=](const auto& view) {
            if (view->fullSize) {
                RECT bounds = {0, 0, width, height};
                view->resize(bounds, nullptr);
            }
        });
    }

    void ResizeFixedViewsForDpi(UINT dpi) {
        VisitLayoutViews([=](const auto& view) {
            if (view->fullSize) return;
            RECT bounds = {};
            if (!view->physicalFrameForDpi(dpi, bounds)) return;
            view->resize(bounds, view->maskJSON.c_str());
            // A DPI transition changes the pixel edges of an unchanged DIP
            // mask, so force region reconstruction even when the JSON itself
            // did not change.
            view->applyVisualMask();
        });
    }

    void NotifyParentWindowPositionChanged() {
        VisitLayoutViews([](const auto& view) { view->notifyParentWindowPositionChanged(); });
    }

    void ReleaseCEFReferencesForShutdown() {
        for (auto& view : m_abstractViews) {
            if (auto cefView = std::dynamic_pointer_cast<CEFView>(view)) {
                cefView->ReleaseCEFReferencesForShutdown();
            }
        }
    }

    static bool CanFocusView(AbstractView* view) {
        if (!view || view->isHidden() || view->isMousePassthroughEnabled) return false;
        auto webview2 = dynamic_cast<WebView2View*>(view);
        return !webview2 || webview2->isReady();
    }

    void RememberFocusedView(AbstractView* view) {
        if (CanFocusView(view) && std::any_of(m_abstractViews.begin(), m_abstractViews.end(),
            [view](const auto& candidate) { return candidate.get() == view; })) {
            m_focusedWebView = view;
        }
    }

    void FocusActiveView() {
        AbstractView* target = CanFocusView(m_focusedWebView) ? m_focusedWebView : m_activeWebView;
        if (!CanFocusView(target)) target = nullptr;
        if (!target) {
            auto fullSizeView = std::find_if(
                m_abstractViews.begin(),
                m_abstractViews.end(),
                [](const std::shared_ptr<AbstractView>& view) {
                    return view->fullSize && CanFocusView(view.get());
                });
            if (fullSizeView != m_abstractViews.end()) {
                target = fullSizeView->get();
            } else {
                auto visible = std::find_if(m_abstractViews.begin(), m_abstractViews.end(),
                    [](const std::shared_ptr<AbstractView>& view) { return CanFocusView(view.get()); });
                if (visible != m_abstractViews.end()) target = visible->get();
            }
        }
        if (target) target->focus();
    }

    void RestoreFocusIfNeeded() {
        const HWND owner = GetAncestor(m_hwnd, GA_ROOT);
        if (!owner || owner != GetForegroundWindow() || !IsWindowVisible(owner) || IsIconic(owner)) return;
        const HWND focused = GetFocus();
        // Keep focus in an existing browser, native UI control, or popup.
        // Repair only focus left on the host while its controller was absent
        // or assigned there by DefWindowProc during window activation.
        if (!focused || focused == owner || focused == m_hwnd) FocusActiveView();
    }

    void BringViewToFront(AbstractView* targetView) {
        auto it = std::find_if(m_abstractViews.begin(), m_abstractViews.end(),
            [targetView](const std::shared_ptr<AbstractView>& view) {
                return view.get() == targetView;
            });
        
        if (it != m_abstractViews.end()) {
            auto view = *it;
            // Move to front of vector (most recent first)
            m_abstractViews.erase(it);
            m_abstractViews.insert(m_abstractViews.begin(), view);
            
            // Bring the appropriate child window to front
            auto webview2 = dynamic_cast<WebView2View*>(view.get());
            auto cefView = dynamic_cast<CEFView*>(view.get());
            
            if (webview2) {
                BringWebView2ChildWindowToFront(view.get());
            } else if (cefView) {
                BringCEFChildWindowToFront(view.get());
            } else if (view->hwnd && !view->isHidden()) {
                SetWindowPos(view->hwnd, HWND_TOP, 0, 0, 0, 0,
                            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            }
        }
    }

    void RestoreNativeViewOrder() {
        // Creation completion order is independent of logical insertion order.
        // Replay bottom-to-top without moving entries in m_abstractViews, so a
        // late host cannot cover an OOPIF that was requested after it.
        for (auto it = m_abstractViews.rbegin(); it != m_abstractViews.rend(); ++it) {
            AbstractView* view = it->get();
            if (view->isHidden()) continue;
            if (dynamic_cast<WebView2View*>(view)) {
                BringWebView2ChildWindowToFront(view);
            } else if (auto cefView = dynamic_cast<CEFView*>(view)) {
                // OSR draws into the parent itself, not a sibling child HWND.
                if (!cefView->isOSRMode()) BringCEFChildWindowToFront(view);
            } else if (view->hwnd) {
                SetWindowPos(view->hwnd, HWND_TOP, 0, 0, 0, 0,
                             SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            }
        }
    }
    
    ~ContainerView() {
        // Explicitly remove each view before destroying HWNDs.
        // This lets CEFView::remove() defer CloseBrowser via dispatch_async
        // instead of ~CEFView() calling CloseBrowser(true) synchronously
        // on an already-destroyed HWND (which would crash).
        // A destroy callback can synchronously remove another child.
        auto closing = std::move(m_abstractViews);
        m_activeWebView = m_focusedWebView = nullptr;
        for (auto& view : closing) {
            g_pendingResizeQueue.remove(view.get());
            // Retire handles before Close() can pump another queued operation.
            // The container keeps each object alive throughout teardown.
            if (dynamic_cast<WGPUView*>(view.get())) {
                releaseRetainedWGPUView(view.get());
            } else {
                releaseRetainedAbstractView(view.get());
            }
            if (g_eventLoopStopping.load()) {
                if (auto cefView = std::dynamic_pointer_cast<CEFView>(view)) {
                    // The parent hierarchy is already being destroyed by the
                    // CEF close handshake. Drop app-owned references without
                    // scheduling another CloseBrowser call after OnBeforeClose.
                    cefView->ReleaseCEFReferencesForShutdown();
                } else {
                    view->remove();
                }
            } else {
                view->remove();
            }
        }
        if (m_hwnd) {
            DestroyWindow(m_hwnd);
        }
    }
    
    HWND GetHwnd() const { return m_hwnd; }
    
    void AddAbstractView(std::shared_ptr<AbstractView> view) {
    
        // Add to front of vector so it's top-most first
        m_abstractViews.insert(m_abstractViews.begin(), view); 
        BringViewToFront(view.get());
        
        // TODO: Temporarily disable mirror mode for CEF testing
        // Start new webviews in mirror mode (input disabled)
        // They will be made interactive when mouse hovers over them
        // view->toggleMirrorMode(true);
    }
    
    void RemoveAbstractView(AbstractView* targetView) {
        if (m_focusedWebView == targetView) {
            m_focusedWebView = nullptr;
        }
        if (m_activeWebView == targetView) {
            m_activeWebView = nullptr;
        }
        m_abstractViews.erase(
            std::remove_if(m_abstractViews.begin(), m_abstractViews.end(),
                [targetView](const std::shared_ptr<AbstractView>& view) {
                    return view.get() == targetView;
                }),
            m_abstractViews.end());
    }
};

// UI thread only. Unlink before calling the host, whose destroy hook can
// close the parent or create another view with this same ID.
static void retireWGPUView(const std::shared_ptr<AbstractView>& owner) {
    g_pendingResizeQueue.remove(owner.get());
    auto container = g_containerViews.find(owner->parentWindow);
    if (container != g_containerViews.end()) container->second->RemoveAbstractView(owner.get());
    owner->remove();
}

// Helper function to get or create container for a window
static void updateCaptionClip(HWND hwnd);

ContainerView* GetOrCreateContainer(HWND parentWindow) {
    // Validate the parent window handle
    if (!IsWindow(parentWindow)) {
        ::log("ERROR: Parent window handle is invalid");
        return nullptr;
    }
    
    auto it = g_containerViews.find(parentWindow);
    if (it == g_containerViews.end()) {
        
        auto container = std::make_unique<ContainerView>(parentWindow);
        ContainerView* containerPtr = container.get();
        
        // Only store if creation was successful
        if (containerPtr->GetHwnd() != NULL) {
            g_containerViews[parentWindow] = std::move(container);
            updateCaptionClip(parentWindow);
            return containerPtr;
        } else {
            ::log("ERROR: Container creation failed, not storing");
            return nullptr;
        }
    }
    
    // log("Using existing container for window");
    return it->second.get();
}

// Stub classes for compatibility
class NSWindow {
public:
    void* contentView;
};



class MyScriptMessageHandlerWithReply {
public:
    HandlePostMessageWithReply zigCallback;
    uint32_t webviewId;
};

class WKWebView {
public:
    void* configuration;
};

struct NSRect {
    double x;
    double y;
    double width;
    double height;
};

struct createNSWindowWithFrameAndStyleParams {
    NSRect frame;
    uint32_t styleMask;
    const char *titleBarStyle;
};

// Define a struct to store window data
typedef struct {
    uint32_t windowId;
    WindowCloseHandler closeHandler;
    WindowShouldCloseHandler shouldCloseHandler;
    WindowMoveHandler moveHandler;
    WindowResizeHandler resizeHandler;
    WindowFocusHandler focusHandler;
    WindowBlurHandler blurHandler;
    WindowKeyHandler keyHandler;
    ChromeStyle chromeStyle;
    bool captionOverlay;
    bool acceptsMenu;
    bool altPressed;
    bool ownsLayeredStyle;
    bool hasOpacity;
    LONG_PTR taskbarStyles;
    HICON largeIcon;
    HICON smallIcon;
    bool bypassShouldClose;
    wchar_t pendingHighSurrogate;
    WindowControls controls;
    bool closing;
} WindowData;

static DisplayObserver displayObserver;
static PowerObserver powerObserver;
static WindowsPowerRequests powerRequests({PowerCreateRequest, PowerSetRequest, PowerClearRequest, CloseHandle});
static AppearanceObserver appearanceObserver;
LRESULT CALLBACK WindowProc(HWND, UINT, WPARAM, LPARAM);

// HWNDs can be reused while a worker is waiting for the UI dispatcher.
// Check the owning thread and class before touching GWLP_USERDATA.
static WindowData* appWindowData(HWND hwnd) {
    if (!hwnd || GetWindowThreadProcessId(hwnd, nullptr) != GetCurrentThreadId() ||
        GetClassLongPtrW(hwnd, GCLP_WNDPROC) != reinterpret_cast<ULONG_PTR>(WindowProc)) return nullptr;
    return reinterpret_cast<WindowData*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
}

static electrobun::WindowsSaveAs g_saveAs;

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeSaveAs(
    void* window, uint32_t windowId, const char* folder, const char* filename,
    const char* extensions, uint64_t token, electrobun::WindowsSaveAs::Done done) {
    if (g_eventLoopStopping.load()) return 9;
    return g_saveAs.start(static_cast<HWND>(window), windowId, folder, filename,
                          extensions, token, done);
}

extern "C" ELECTROBUN_EXPORT void electrobunNativeCancelSaveAs(uint64_t token) {
    g_saveAs.cancel(token);
}

static WindowData* checkedWindow(HWND hwnd, uint32_t id) {
    auto* data = appWindowData(hwnd);
    return data && !data->closing && data->windowId == id ? data : nullptr;
}

// Keep ownership separate from WM_SETICON's return value. A host can
// replace either icon independently and may supply a shared handle.
static void setWindowIcons(HWND hwnd, WindowData* data, const wchar_t* path = nullptr) {
    const auto exe = electrobun::getModuleFileNameWide();
    const auto bundled = std::filesystem::path(exe).parent_path() / L".." / L"Resources" / L"app.ico";
    const UINT dpi = electrobun::windowsDpiForWindow(hwnd);
    auto load = [&](int x, int y) {
        return static_cast<HICON>(LoadImageW(nullptr, path ? path : bundled.c_str(), IMAGE_ICON,
            GetSystemMetricsForDpi(x, dpi), GetSystemMetricsForDpi(y, dpi), LR_LOADFROMFILE));
    };
    HICON big = load(SM_CXICON, SM_CYICON);
    HICON smallHandle = load(SM_CXSMICON, SM_CYSMICON);
    if (!path && !big && !smallHandle && !exe.empty()) ExtractIconExW(exe.c_str(), 0, &big, &smallHandle, 1);
    if (!big && !smallHandle) return;
    const auto previousLarge = std::exchange(data->largeIcon, big);
    const auto previousSmall = std::exchange(data->smallIcon, smallHandle);
    SendMessageW(hwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(big ? big : smallHandle));
    SendMessageW(hwnd, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(smallHandle ? smallHandle : big));
    if (previousLarge) DestroyIcon(previousLarge);
    if (previousSmall) DestroyIcon(previousSmall);
}

static void extendCaptionFrame(HWND hwnd) {
    const UINT dpi = electrobun::windowsDpiForWindow(hwnd);
    const int height = GetSystemMetricsForDpi(SM_CYCAPTION, dpi) +
        GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
    MARGINS margins{0, 0, height, 0};
    DwmExtendFrameIntoClientArea(hwnd, &margins);
}

// WM_GETTITLEBARINFOEX returns screen pixels. The view container and
// BrowserWindow query must use the same rectangle, even after a DPI move.
static bool captionBounds(HWND hwnd, RECT& buttons) {
    auto* data = appWindowData(hwnd);
    if (!data || !data->captionOverlay || data->controls.fullscreen || IsIconic(hwnd)) return false;
    TITLEBARINFOEX info{sizeof(info)};
    SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, reinterpret_cast<LPARAM>(&info));
    if (!UnionRect(&buttons, &info.rgrect[2], &info.rgrect[5])) return false;
    MapWindowPoints(nullptr, hwnd, reinterpret_cast<POINT*>(&buttons), 2);
    RECT client{};
    return GetClientRect(hwnd, &client) && IntersectRect(&buttons, &buttons, &client);
}

extern "C" ELECTROBUN_EXPORT bool getWindowCaptionBounds(HWND hwnd, uint32_t id, LONG* output) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        RECT rect{};
        if (!output || !checkedWindow(hwnd, id) || !captionBounds(hwnd, rect)) return false;
        output[0] = rect.left;
        output[1] = rect.top;
        output[2] = rect.right - rect.left;
        output[3] = rect.bottom - rect.top;
        return true;
    });
}

// The shared container itself receives input, so clip it along with its
// children. It fills the parent client area and shares its origin.
static void updateCaptionClip(HWND hwnd) {
    auto* data = appWindowData(hwnd);
    if (!data || !data->captionOverlay || IsIconic(hwnd)) return;
    auto it = g_containerViews.find(hwnd);
    if (it == g_containerViews.end()) return;
    HWND container = it->second->GetHwnd();
    RECT buttons{}, bounds{};
    if (!GetClientRect(container, &bounds)) return;
    if (!captionBounds(hwnd, buttons)) {
        SetWindowRgn(container, nullptr, TRUE);
        return;
    }
    HRGN visible = CreateRectRgnIndirect(&bounds);
    HRGN cutout = CreateRectRgnIndirect(&buttons);
    if (visible && cutout && CombineRgn(visible, visible, cutout, RGN_DIFF) != ERROR &&
        SetWindowRgn(container, visible, TRUE)) {
        visible = nullptr; // Windows owns the region after a successful call.
    }
    if (visible) DeleteObject(visible);
    if (cutout) DeleteObject(cutout);
}

// Native callbacks can reenter the wrapper during EnableWindow. Record
// ownership first and never re-enable a window disabled by another dialog.
static void updateModalOwner(WindowControls& controls, bool visible) {
    if (!controls.modal || !checkedWindow(controls.owner, controls.ownerId)) return;
    if (visible && !controls.disabledOwner && IsWindowEnabled(controls.owner)) {
        controls.disabledOwner = true;
        EnableWindow(controls.owner, FALSE);
    } else if (!visible && controls.disabledOwner) {
        controls.disabledOwner = false;
        EnableWindow(controls.owner, TRUE);
    }
}

static BOOL CALLBACK detachOwnedWindow(HWND child, LPARAM context) {
    HWND owner = reinterpret_cast<HWND>(context);
    if (GetWindow(child, GW_OWNER) != owner) return TRUE;
    auto* data = appWindowData(child);
    if (data && data->controls.owner == owner) {
        data->controls.owner = nullptr;
        data->controls.ownerId = 0;
        data->controls.modal = data->controls.disabledOwner = false;
        SetWindowLongPtrW(child, GWLP_HWNDPARENT, 0);
    }
    return TRUE;
}

static void prepareWindowClose(HWND hwnd, WindowData* data) {
    data->closing = true;
    const auto closingId = data->windowId;
    // DestroyWindow would otherwise recursively destroy owned top-level
    // windows without routing their close notifications through Core.
    EnumThreadWindows(GetCurrentThreadId(), detachOwnedWindow, reinterpret_cast<LPARAM>(hwnd));
    const auto controls = data->controls;
    const bool restore = controls.owner && GetForegroundWindow() == hwnd;
    updateModalOwner(data->controls, false);
    if (restore && checkedWindow(controls.owner, controls.ownerId) &&
        IsWindowVisible(controls.owner) && IsWindowEnabled(controls.owner)) {
        SetActiveWindow(controls.owner);
        SetFocus(controls.owner);
    }
    g_saveAs.closeOwner(hwnd, closingId);
    stopWgpuCube(nullptr, hwnd);
}

// A failed PostMessage otherwise returns a zero-initialized value from
// dispatch_sync, which would be indistinguishable from a successful status.
template<class Action>
static uint32_t dispatchWindowOperation(Action action) {
    if (g_eventLoopStopping.load()) return 9;
    if (!MainThreadDispatcher::message_window()) return 1;
    uint32_t status = 4;
    MainThreadDispatcher::dispatch_sync([&] {
        status = g_eventLoopStopping.load() ? 9 : action();
    });
    return status;
}

// Text produced by TranslateMessage/WM_CHAR, after Windows has applied the
// active keyboard layout, dead keys, and IME composition. The value is one
// Unicode scalar; UTF-16 surrogate pairs are coalesced per window below.
typedef void (*WindowTextHandler)(uint32_t windowId, uint32_t codePoint);
static std::atomic<WindowTextHandler> g_windowTextHandler{nullptr};

extern "C" ELECTROBUN_EXPORT void setWindowTextHandler(WindowTextHandler handler) {
    g_windowTextHandler.store(handler, std::memory_order_release);
}

static void dispatchWindowText(WindowData* data, wchar_t codeUnit) {
    if (!data) return;
    WindowTextHandler handler =
        g_windowTextHandler.load(std::memory_order_acquire);
    if (!handler) return;

    const uint32_t value = static_cast<uint32_t>(codeUnit);
    if (value < 0x20 || value == 0x7f) {
        data->pendingHighSurrogate = 0;
        return;
    }
    if (value >= 0xd800 && value <= 0xdbff) {
        data->pendingHighSurrogate = codeUnit;
        return;
    }

    uint32_t codePoint = value;
    if (value >= 0xdc00 && value <= 0xdfff) {
        const uint32_t high =
            static_cast<uint32_t>(data->pendingHighSurrogate);
        data->pendingHighSurrogate = 0;
        if (high < 0xd800 || high > 0xdbff) return;
        codePoint = 0x10000 + ((high - 0xd800) << 10) + (value - 0xdc00);
    } else {
        // Drop an unmatched high surrogate rather than forwarding invalid
        // Unicode if a different character interrupted the pair.
        data->pendingHighSurrogate = 0;
    }

    handler(data->windowId, codePoint);
}

static void updateWindowTheme(HWND hwnd) {
    using DwmSetWindowAttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);
    static HMODULE dwmApi = LoadLibraryW(L"dwmapi.dll");
    static auto setWindowAttribute = dwmApi
        ? reinterpret_cast<DwmSetWindowAttributeFn>(
              GetProcAddress(dwmApi, "DwmSetWindowAttribute"))
        : nullptr;
    if (!setWindowAttribute) return;

    BOOL useDarkTheme = FALSE;
    if (!readAppsUseDarkTheme(&useDarkTheme)) return;

    // Attribute 20 is DWMWA_USE_IMMERSIVE_DARK_MODE on current Windows SDKs.
    // Windows 10 1809 used the same behavior under attribute 19.
    HRESULT result = setWindowAttribute(
        hwnd, 20, &useDarkTheme, sizeof(useDarkTheme));
    if (FAILED(result)) {
        setWindowAttribute(hwnd, 19, &useDarkTheme, sizeof(useDarkTheme));
    }
}


// Handle application menu item selection
void handleApplicationMenuSelection(UINT menuId, std::shared_ptr<NativeMenuResources> resources) {
    const auto selected = resources ? resources->commands.find(menuId) : nullptr;
    if (selected) {
        const std::string action = *selected;
        
        // char logMsg[256];
        // sprintf_s(logMsg, "Application menu action: %s", action.c_str());
        // ::log(logMsg);
        
        if (resources->handler) {
            if (action == "__quit__") {
                if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
                    g_quitRequestedHandler();
                } else {
                    PostQuitMessage(0);
                }
            } else if (action == "__undo__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, WM_UNDO, 0, 0);
                }
            } else if (action == "__redo__") {
                // Windows doesn't have a standard WM_REDO message
                // Use Ctrl+Y keypress simulation or application-specific handling
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    // Try sending Ctrl+Y keystroke
                    keybd_event(VK_CONTROL, 0, 0, 0);
                    keybd_event('Y', 0, 0, 0);
                    keybd_event('Y', 0, KEYEVENTF_KEYUP, 0);
                    keybd_event(VK_CONTROL, 0, KEYEVENTF_KEYUP, 0);
                }
            } else if (action == "__cut__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, WM_CUT, 0, 0);
                }
            } else if (action == "__copy__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, WM_COPY, 0, 0);
                }
            } else if (action == "__paste__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, WM_PASTE, 0, 0);
                }
            } else if (action == "__pasteAndMatchStyle__") {
                // Paste as plain text: get clipboard text and paste it without formatting
                HWND focusedWindow = GetFocus();
                if (focusedWindow && OpenClipboard(NULL)) {
                    HANDLE hData = GetClipboardData(CF_UNICODETEXT);
                    if (hData) {
                        wchar_t* pszText = static_cast<wchar_t*>(GlobalLock(hData));
                        if (pszText) {
                            // Clear clipboard and set as plain text
                            std::wstring text(pszText);
                            GlobalUnlock(hData);
                            EmptyClipboard();

                            HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, (text.length() + 1) * sizeof(wchar_t));
                            if (hMem) {
                                wchar_t* pMem = static_cast<wchar_t*>(GlobalLock(hMem));
                                if (pMem) {
                                    wcscpy(pMem, text.c_str());
                                    GlobalUnlock(hMem);
                                    SetClipboardData(CF_UNICODETEXT, hMem);
                                }
                            }
                        }
                    }
                    CloseClipboard();
                    // Now paste the plain text
                    SendMessage(focusedWindow, WM_PASTE, 0, 0);
                }
            } else if (action == "__delete__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, WM_CLEAR, 0, 0);
                }
            } else if (action == "__selectAll__") {
                HWND focusedWindow = GetFocus();
                if (focusedWindow) {
                    SendMessage(focusedWindow, EM_SETSEL, 0, -1);
                }
            } else if (action == "__minimize__") {
                HWND activeWindow = GetActiveWindow();
                if (activeWindow) {
                    ShowWindow(activeWindow, SW_MINIMIZE);
                }
            } else if (action == "__toggleFullScreen__") {
                HWND activeWindow = GetActiveWindow();
                if (activeWindow) {
                    // Toggle between maximized and normal state
                    WINDOWPLACEMENT wp = { sizeof(WINDOWPLACEMENT) };
                    GetWindowPlacement(activeWindow, &wp);
                    if (wp.showCmd == SW_MAXIMIZE) {
                        ShowWindow(activeWindow, SW_RESTORE);
                    } else {
                        ShowWindow(activeWindow, SW_MAXIMIZE);
                    }
                }
            } else if (action == "__zoom__") {
                HWND activeWindow = GetActiveWindow();
                if (activeWindow) {
                    // Zoom toggles between maximized and normal (same as toggleFullScreen on Windows)
                    WINDOWPLACEMENT wp = { sizeof(WINDOWPLACEMENT) };
                    GetWindowPlacement(activeWindow, &wp);
                    if (wp.showCmd == SW_MAXIMIZE) {
                        ShowWindow(activeWindow, SW_RESTORE);
                    } else {
                        ShowWindow(activeWindow, SW_MAXIMIZE);
                    }
                }
            } else if (action == "__close__") {
                HWND activeWindow = GetActiveWindow();
                if (activeWindow) {
                    PostMessage(activeWindow, WM_CLOSE, 0, 0);
                }
            } else {
                dispatchMenuCallback(resources->handler, resources->ownerId, action.c_str());
            }
        }
    }
}


static void uiPublishMotion(WGPUView* view, std::optional<bool> reduced) {
    UIMotionSubscription::Callback callback;
    void* ctx;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        if (view->retired) return;
        callback = view->ui.motion.update(reduced);
        ctx = view->ui.handlers.ctx;
    }
    if (callback) {
        WGPUView::Activity active(view);
        callback(ctx, *reduced);
    }
}

// Window procedure that will handle events and call your handlers
static void refreshMenuBars() {
    EnumThreadWindows(GetCurrentThreadId(), [](HWND hwnd, LPARAM) -> BOOL {
        const auto* data = appWindowData(hwnd);
        if (!data || !data->acceptsMenu || data->closing) return TRUE;
        const HMENU bar = autoHideApplicationMenu ? nullptr : g_applicationMenu;
        if (GetMenu(hwnd) != bar && SetMenu(hwnd, bar)) DrawMenuBar(hwnd);
        return TRUE;
    }, 0);
}

extern "C" ELECTROBUN_EXPORT void setApplicationMenuAutoHide(bool enabled) {
    MainThreadDispatcher::dispatch_sync([=]() {
        autoHideApplicationMenu = enabled;
        refreshMenuBars();
    });
}

// WebView2 owns keyboard focus in a separate child. Forward a bare Alt
// release asynchronously so no modal loop runs inside the COM callback.
static HRESULT forwardMenuKey(ICoreWebView2Controller* controller,
                              ICoreWebView2AcceleratorKeyPressedEventArgs* args) {
    HWND parent{};
    if (!autoHideApplicationMenu || !g_applicationMenu || FAILED(controller->get_ParentWindow(&parent))) return S_OK;
    HWND hwnd = GetAncestor(parent, GA_ROOT);
    auto* data = appWindowData(hwnd);
    if (!data || !data->acceptsMenu) return S_OK;
    UINT key{};
    COREWEBVIEW2_KEY_EVENT_KIND kind{};
    if (FAILED(args->get_VirtualKey(&key)) || FAILED(args->get_KeyEventKind(&kind))) return S_OK;
    if (kind == COREWEBVIEW2_KEY_EVENT_KIND_SYSTEM_KEY_DOWN || kind == COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN) {
        data->altPressed = key == VK_MENU && !(GetKeyState(VK_CONTROL) & 0x8000);
    } else if (key == VK_MENU && std::exchange(data->altPressed, false)) {
        if (PostMessageW(hwnd, WM_SYSCOMMAND, SC_KEYMENU, 0)) args->put_Handled(TRUE);
    }
    return S_OK;
}

static electrobun::WindowsPointerLock pointerLock;

LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    pointerLock.message(hwnd, msg, wParam, lParam);
    // Get our custom data
    WindowData* data = (WindowData*)GetWindowLongPtr(hwnd, GWLP_USERDATA);
    
    if (data && data->captionOverlay) {
        LRESULT result = 0;
        if (!data->controls.fullscreen && DwmDefWindowProc(hwnd, msg, wParam, lParam, &result)) return result;
        if (msg == WM_THEMECHANGED || msg == WM_SETTINGCHANGE || msg == WM_DWMCOMPOSITIONCHANGED) {
            extendCaptionFrame(hwnd);
            updateCaptionClip(hwnd);
        }
        if (msg == WM_NCHITTEST && IsZoomed(hwnd) && !data->controls.fullscreen) {
            TITLEBARINFOEX info{sizeof(info)};
            SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, reinterpret_cast<LPARAM>(&info));
            POINT pt{GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
            if (PtInRect(&info.rgrect[2], pt)) return HTMINBUTTON;
            if (PtInRect(&info.rgrect[3], pt)) return HTMAXBUTTON;
            if (PtInRect(&info.rgrect[5], pt)) return HTCLOSE;
        }
    }

    switch (msg) {
        case WM_GETMINMAXINFO: {
            if (data && data->controls.fullscreen) break;
            auto* minMaxInfo = reinterpret_cast<MINMAXINFO*>(lParam);
            bool adjusted = false;
            // WS_POPUP is used for hidden/custom chrome and otherwise maximizes
            // to rcMonitor, covering the taskbar. Clamp it to this monitor's
            // work area, including monitors with negative desktop coordinates.
            LONG_PTR style = GetWindowLongPtr(hwnd, GWL_STYLE);
            if ((style & WS_POPUP) != 0) {
                HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
                MONITORINFO monitorInfo = { sizeof(MONITORINFO) };
                if (GetMonitorInfoW(monitor, &monitorInfo)) {
                    minMaxInfo->ptMaxPosition.x =
                        monitorInfo.rcWork.left - monitorInfo.rcMonitor.left;
                    minMaxInfo->ptMaxPosition.y =
                        monitorInfo.rcWork.top - monitorInfo.rcMonitor.top;
                    minMaxInfo->ptMaxSize.x =
                        monitorInfo.rcWork.right - monitorInfo.rcWork.left;
                    minMaxInfo->ptMaxSize.y =
                        monitorInfo.rcWork.bottom - monitorInfo.rcWork.top;
                    adjusted = true;
                }
            }
            if (data && data->controls.limits.active())
                adjusted |= data->controls.limits.applyToWindow(hwnd, *minMaxInfo);
            if (adjusted) return 0;
            break;
        }

        case WM_WINDOWPOSCHANGED: {
            const auto flags = reinterpret_cast<WINDOWPOS*>(lParam)->flags;
            if (data && (flags & (SWP_SHOWWINDOW | SWP_HIDEWINDOW)))
                updateModalOwner(data->controls, (flags & SWP_SHOWWINDOW) != 0);
            if (flags & (SWP_FRAMECHANGED | SWP_SHOWWINDOW)) updateCaptionClip(hwnd);
            break;
        }

        case WM_DPICHANGED: {
            displayObserver.schedule();
            if (data && data->captionOverlay) extendCaptionFrame(hwnd);
            // Windows supplies a physical-pixel rectangle that preserves the
            // window's logical size on the destination monitor.
            const RECT* suggested = reinterpret_cast<const RECT*>(lParam);
            if (suggested) {
                SetWindowPos(
                    hwnd,
                    nullptr,
                    suggested->left,
                    suggested->top,
                    suggested->right - suggested->left,
                    suggested->bottom - suggested->top,
                    SWP_NOACTIVATE | SWP_NOZORDER);
            }
            updateCaptionClip(hwnd);
            auto containerIt = g_containerViews.find(hwnd);
            if (containerIt != g_containerViews.end()) {
                containerIt->second->ResizeFixedViewsForDpi(
                    HIWORD(wParam));
                containerIt = g_containerViews.find(hwnd);
                if (containerIt != g_containerViews.end())
                    containerIt->second->NotifyParentWindowPositionChanged();
            }
            return 0;
        }

        case WM_SETTINGCHANGE: {
            // Windows broadcasts ImmersiveColorSet when the app color mode
            // changes. Re-reading for every settings broadcast is cheap and
            // also covers shell versions that use a different lParam string.
            updateWindowTheme(hwnd);
            auto container = g_containerViews.find(hwnd);
            if (container == g_containerViews.end()) break;
            // WM_SETTINGCHANGE goes to top-level windows. Pin each child
            // before notifying it, even if a sibling closes the window.
            bool sampled = false;
            std::optional<bool> reduced;
            container->second->VisitLayoutViews([&](const auto& child) {
                auto* view = dynamic_cast<WGPUView*>(child.get());
                if (!view || view->retired) return;
                if (!sampled) {
                    reduced = readReducedMotion();
                    sampled = true;
                }
                uiPublishMotion(view, reduced);
            });
            break;
        }

        case WM_NCCALCSIZE:
            if (wParam == TRUE && data && data->chromeStyle == ChromeStyle::HiddenInset) {
                NCCALCSIZE_PARAMS* p = (NCCALCSIZE_PARAMS*)lParam;
                RECT original = p->rgrc[0];
                LRESULT ret = DefWindowProcW(hwnd, msg, wParam, lParam);
                if (IsZoomed(hwnd)) {
                    // Maximized: clip client area to monitor work area so
                    // we still strip the caption bar without pushing content
                    // above the visible screen.
                    MONITORINFO mi = { sizeof(MONITORINFO) };
                    // The HWND may still be on the source display. Use the
                    // proposed outer bounds saved before DefWindowProc.
                    HMONITOR hmon = MonitorFromRect(&original, MONITOR_DEFAULTTONEAREST);
                    if (GetMonitorInfo(hmon, &mi)) {
                        p->rgrc[0].top = mi.rcWork.top;
                    }
                } else {
                    p->rgrc[0].top = original.top;
                }
                return ret;
            }
            break;

        case WM_INPUT: {
            if (g_isMovingWindow && g_targetWindow) {
                UINT dwSize = 0;
                GetRawInputData((HRAWINPUT)lParam, RID_INPUT, NULL, &dwSize, sizeof(RAWINPUTHEADER));
                
                LPBYTE lpb = new BYTE[dwSize];
                if (GetRawInputData((HRAWINPUT)lParam, RID_INPUT, lpb, &dwSize, sizeof(RAWINPUTHEADER)) == dwSize) {
                    RAWINPUT* raw = (RAWINPUT*)lpb;
                    
                    if (raw->header.dwType == RIM_TYPEMOUSE) {
                        // Check for mouse button release
                        if (raw->data.mouse.usButtonFlags & RI_MOUSE_LEFT_BUTTON_UP) {
                            // Stop window move
                            RAWINPUTDEVICE rid;
                            rid.usUsagePage = 0x01;
                            rid.usUsage = 0x02;
                            rid.dwFlags = RIDEV_REMOVE;
                            rid.hwndTarget = NULL;
                            
                            RegisterRawInputDevices(&rid, 1, sizeof(RAWINPUTDEVICE));
                            g_isMovingWindow = FALSE;
                            g_targetWindow = NULL;
                        }
                        
                        // Handle mouse movement using cursor position tracking
                        else if (raw->data.mouse.lLastX != 0 || raw->data.mouse.lLastY != 0) {
                            POINT currentCursor;
                            GetCursorPos(&currentCursor);
                            
                            // Calculate delta from initial cursor position when drag started
                            int deltaX = currentCursor.x - g_initialCursorPos.x;
                            int deltaY = currentCursor.y - g_initialCursorPos.y;
                            
                            // Calculate new window position
                            int newX = g_initialWindowPos.x + deltaX;
                            int newY = g_initialWindowPos.y + deltaY;
                            
                            SetWindowPos(g_targetWindow, NULL, newX, newY, 0, 0, 
                                       SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                        }
                    }
                }
                delete[] lpb;
            }
            break;
        }
        case WM_NCHITTEST:
            {
                // For layered windows, we need to handle hit testing to receive mouse events
                // Check if this is a CEF OSR window
                auto viewIt = g_cefViews.find(hwnd);
                if (viewIt != g_cefViews.end()) {
                    auto cefView = static_cast<CEFView*>(viewIt->second);
                    if (cefView && cefView->isOSRMode()) {
                        // Return HTCLIENT to indicate this is the client area and should receive mouse events
                        return HTCLIENT;
                    }
                }
            }
            break;

        case WM_SYSCOMMAND:
            // Let Windows track the menu until a command, Escape, Alt or
            // focus loss. Alt+Space still belongs to the system menu.
            if ((wParam & 0xfff0) == SC_KEYMENU && lParam != VK_SPACE &&
                data && data->acceptsMenu && autoHideApplicationMenu &&
                g_applicationMenu && !GetMenu(hwnd) && SetMenu(hwnd, g_applicationMenu)) {
                const auto id = data->windowId;
                DrawMenuBar(hwnd);
                const auto result = DefWindowProcW(hwnd, msg, wParam, lParam);
                if (checkedWindow(hwnd, id) && autoHideApplicationMenu && SetMenu(hwnd, nullptr))
                    DrawMenuBar(hwnd);
                return result;
            }
            break;
        case WM_ENTERMENULOOP:
            g_openApplicationMenus[hwnd].push_back(g_applicationMenuResources);
            break;
        case WM_EXITMENULOOP: {
            const auto open = g_openApplicationMenus.find(hwnd);
            if (open != g_openApplicationMenus.end() && !open->second.empty()) {
                auto retained = std::move(open->second.back());
                open->second.pop_back();
                if (open->second.empty()) g_openApplicationMenus.erase(open);
                // Keep retired handles alive through the command sent as the
                // modal loop returns, including reentrant setApplicationMenu.
                MainThreadDispatcher::dispatch_async([retained]() {});
            }
            break;
        }
        case WM_MENUCOMMAND: {
            const auto menu = reinterpret_cast<HMENU>(lParam);
            const auto owner = g_menuResourcesByHandle.find(menu);
            if (owner != g_menuResourcesByHandle.end()) {
                if (auto resources = owner->second.lock()) {
                    handleApplicationMenuSelection(GetMenuItemID(menu, static_cast<int>(wParam)), resources);
                }
            }
            return 0;
        }
        case WM_COMMAND:
            // TranslateAccelerator dispatches synchronously using the current
            // menu's 16-bit IDs. Mouse menu commands use WM_MENUCOMMAND above.
            if (HIWORD(wParam) == 1 && lParam == 0) {
                UINT menuId = LOWORD(wParam);
                handleApplicationMenuSelection(menuId);
                return 0;
            }
            break;

        // Forward mouse and keyboard events to CEF OSR view if present
        case WM_MOUSEMOVE:
        case WM_LBUTTONDOWN:
        case WM_LBUTTONUP:
        case WM_RBUTTONDOWN:
        case WM_RBUTTONUP:
        case WM_MBUTTONDOWN:
        case WM_MBUTTONUP:
        case WM_MOUSEWHEEL:
        case WM_KEYDOWN:
        case WM_KEYUP:
        case WM_CHAR:
        case WM_SYSKEYDOWN:
        case WM_SYSKEYUP:
        case WM_SYSCHAR:
            {
                // Check if this window has a CEF OSR view
                auto viewIt = g_cefViews.find(hwnd);
                if (viewIt != g_cefViews.end()) {
                    auto cefView = static_cast<CEFView*>(viewIt->second);
                    if (cefView && cefView->isOSRMode()) {
                        if (msg == WM_LBUTTONDOWN) {
                            printf("WindowProc: WM_LBUTTONDOWN received for OSR window\n");
                        }
                        cefView->HandleWindowMessage(msg, wParam, lParam);
                    }
                }

                // Dispatch keyboard events to keyHandler callback
                if (data && data->keyHandler &&
                    (msg == WM_KEYDOWN || msg == WM_KEYUP || msg == WM_SYSKEYDOWN || msg == WM_SYSKEYUP)) {
                    uint32_t keyCode = (uint32_t)wParam;
                    uint32_t modifiers = 0;
                    if (GetKeyState(VK_SHIFT) & 0x8000) modifiers |= 1 << 0;
                    if (GetKeyState(VK_CONTROL) & 0x8000) modifiers |= 1 << 1;
                    if (GetKeyState(VK_MENU) & 0x8000) modifiers |= 1 << 2;
                    uint32_t isDown = (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) ? 1 : 0;
                    uint32_t isRepeat = (lParam & (1 << 30)) ? 1 : 0;
                    data->keyHandler(data->windowId, keyCode, modifiers, isDown, isRepeat);
                }

                // WM_KEYDOWN identifies editing/navigation keys; WM_CHAR is
                // the authoritative text stream. Ignore its control codes so
                // Backspace/Return are handled exactly once by keyDown.
                if (data && msg == WM_CHAR) {
                    dispatchWindowText(data, static_cast<wchar_t>(wParam));
                }
            }
            break;

        case WM_CLOSE:
            if (g_eventLoopStopping.load()) {
                DestroyWindow(hwnd);
                return 0;
            }
            if (data && data->shouldCloseHandler && !data->bypassShouldClose) {
                data->shouldCloseHandler(data->windowId);
                return 0;
            }
            if (data) {
                if (data->closing) return 0;
                prepareWindowClose(hwnd, data);
                if (appWindowData(hwnd) != data) return 0;
            }
            if (data && data->closeHandler) {
                data->bypassShouldClose = false;
                data->closeHandler(data->windowId);
            }
            break;
            
        case WM_MOVE: {
            auto containerIt = g_containerViews.find(hwnd);
            if (containerIt != g_containerViews.end()) {
                containerIt->second->NotifyParentWindowPositionChanged();
            }
            if (data && data->moveHandler) {
                RECT physicalFrame = {};
                if (GetWindowRect(hwnd, &physicalFrame)) {
                    const auto monitor = electrobun::windowsMonitorForHandle(
                        MonitorFromRect(
                            &physicalFrame, MONITOR_DEFAULTTONEAREST));
                    const POINT logicalOrigin =
                        electrobun::physicalScreenPointToLogical(
                            physicalFrame.left,
                            physicalFrame.top,
                            monitor);
                    data->moveHandler(
                        data->windowId,
                        logicalOrigin.x,
                        logicalOrigin.y);
                }
            }
            break;
        }
            
        case WM_SIZE:
            {
                // Resize container to match window client area
                auto containerIt = g_containerViews.find(hwnd);
                if (containerIt != g_containerViews.end()) {
                    RECT clientRect;
                    GetClientRect(hwnd, &clientRect);
                    int width = clientRect.right - clientRect.left;
                    int height = clientRect.bottom - clientRect.top;
                    
                    // Resize the container window itself
                    SetWindowPos(containerIt->second->GetHwnd(), NULL, 
                        0, 0, width, height,
                        SWP_NOZORDER | SWP_NOACTIVATE);
                    
                    if (data && appWindowData(hwnd) == data && data->captionOverlay) updateCaptionClip(hwnd);
                    // SetWindowPos and the frame callbacks can destroy the parent.
                    containerIt = g_containerViews.find(hwnd);
                    if (containerIt != g_containerViews.end())
                        containerIt->second->ResizeAutoSizingViews(width, height);
                    if (appWindowData(hwnd) != data) return 0;
                }
                
                if (data && data->resizeHandler) {
                    int width = LOWORD(lParam);
                    int height = HIWORD(lParam);
                    const UINT dpi = electrobun::windowsDpiForWindow(hwnd);
                    RECT physicalFrame = {};
                    POINT logicalOrigin = {};
                    if (GetWindowRect(hwnd, &physicalFrame)) {
                        const auto monitor =
                            electrobun::windowsMonitorForHandle(
                                MonitorFromRect(
                                    &physicalFrame,
                                    MONITOR_DEFAULTTONEAREST));
                        logicalOrigin =
                            electrobun::physicalScreenPointToLogical(
                                physicalFrame.left,
                                physicalFrame.top,
                                monitor);
                    }
                    data->resizeHandler(
                        data->windowId,
                        logicalOrigin.x,
                        logicalOrigin.y,
                        electrobun::physicalToLogicalCoordinate(width, dpi),
                        electrobun::physicalToLogicalCoordinate(height, dpi));
                }
            }
            break;

        case WM_SETFOCUS:
            // DefWindowProc gives an activated window the focus itself; a
            // native UI view in it takes it instead (first responder)
            if (uiHostRedirectFocus(hwnd)) return 0;
            break;

        case WM_ACTIVATE:
            // Window activation - WA_ACTIVE or WA_CLICKACTIVE means window is being activated
            if (LOWORD(wParam) == WA_INACTIVE) {
                if (data) {
                    data->pendingHighSurrogate = 0;
                    data->altPressed = false;
                }
                if (data && data->blurHandler) {
                    data->blurHandler(data->windowId);
                }
            } else {
                // Default activation focuses the top-level HWND. Restore the
                // embedded view afterward, before notifying app listeners.
                const LRESULT result = DefWindowProcW(hwnd, msg, wParam, lParam);
                if (!HIWORD(wParam)) {
                    const auto container = g_containerViews.find(hwnd);
                    if (container != g_containerViews.end()) container->second->RestoreFocusIfNeeded();
                }
                if (data && data->focusHandler) {
                    data->focusHandler(data->windowId);
                }
                return result;
            }
            break;

        case WM_PAINT:
            {
                PAINTSTRUCT ps;
                HDC hdc = BeginPaint(hwnd, &ps);
                if (data && data->captionOverlay)
                    FillRect(hdc, &ps.rcPaint, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
                EndPaint(hwnd, &ps);
            }
            return 0;
            
        case WM_TIMER:
            if (wParam == 1) {
                KillTimer(hwnd, 1);
                ::log("Timer fired - forcing window refresh");
                InvalidateRect(hwnd, NULL, TRUE);
                UpdateWindow(hwnd);
            }
            return 0;
            
        case WM_DESTROY:
            clearWindowRelaunch(hwnd);
            if (data && !data->closing) prepareWindowClose(hwnd, data);
            // The application menu is shared by other windows and owns its
            // handle. Detach it so window destruction cannot destroy it twice.
            if (g_menuResourcesByHandle.count(GetMenu(hwnd))) SetMenu(hwnd, NULL);
            g_openApplicationMenus.erase(hwnd);
            {
                std::lock_guard<std::mutex> lock(g_visibleOnAllWorkspacesMutex);
                g_visibleOnAllWorkspaces.erase(hwnd);
            }
            
            // Detach from the registry before child destroy hooks reenter.
            if (auto it = g_containerViews.find(hwnd); it != g_containerViews.end()) {
                auto closing = std::move(it->second);
                g_containerViews.erase(hwnd);
            }
            
            // Clean up window data
            if (data) {
                if (data->largeIcon) DestroyIcon(data->largeIcon);
                if (data->smallIcon) DestroyIcon(data->smallIcon);
                free(data);
                SetWindowLongPtr(hwnd, GWLP_USERDATA, 0);
            }
            break;
    }
    
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

static void removeTransientNotificationIcon(HWND hwnd, UINT notificationId, bool clicked = false) {
    std::string payload;
    if (!g_notifications.finish(notificationId, payload)) return;
    KillTimer(hwnd, notificationId);
    NOTIFYICONDATAW nid = {};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = notificationId;
    Shell_NotifyIconW(NIM_DELETE, &nid);
    if (clicked && !payload.empty()) {
        if (auto handler = g_notificationHandler.load()) handler(payload.c_str());
    }
}

static VOID CALLBACK transientNotificationTimerProc(
    HWND hwnd,
    UINT,
    UINT_PTR timerId,
    DWORD
) {
    removeTransientNotificationIcon(hwnd, static_cast<UINT>(timerId));
}

// handles window things on Windows
LRESULT CALLBACK MessageWindowProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
        case WM_EXECUTE_SYNC_BLOCK:
            MainThreadDispatcher::handleSyncTask(lParam);
            return 0;
        case electrobun::WindowsSaveAs::message:
            g_saveAs.dispatch(wParam, [](HWND owner, uint32_t id) {
                return !g_eventLoopStopping.load() && checkedWindow(owner, id) != nullptr;
            });
            return 0;
        case WM_EXECUTE_ASYNC_BLOCK:
            MainThreadDispatcher::handleSyncTask(lParam);
            return 0;
        case WM_ELECTROBUN_NOTIFICATION: {
            // NOTIFYICON_VERSION_4 places the event in LOWORD(lParam) and the
            // icon ID in HIWORD(lParam). Fall back to the legacy layout if the
            // shell rejected the version request.
            UINT eventCode = LOWORD(lParam);
            UINT notificationId = HIWORD(lParam);
            if (notificationId == 0) {
                eventCode = static_cast<UINT>(lParam);
                notificationId = static_cast<UINT>(wParam);
            }
            if (eventCode == NIN_BALLOONHIDE ||
                eventCode == NIN_BALLOONTIMEOUT ||
                eventCode == NIN_BALLOONUSERCLICK) {
                removeTransientNotificationIcon(hwnd, notificationId, eventCode == NIN_BALLOONUSERCLICK);
            }
            return 0;
        }
        default:
            return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}


class NSStatusItem {
public:
    NOTIFYICONDATAW nid{};
    HWND hwnd = nullptr;
    uint32_t trayId = 0;
    ZigStatusItemHandler handler = nullptr;
    WindowsTray controls;
    std::shared_ptr<NativeMenuResources> menuResources;
    std::string title;
    std::string imagePath;

    ~NSStatusItem() {
        if (nid.hWnd) Shell_NotifyIconW(NIM_DELETE, &nid);
        if (nid.hIcon && nid.hIcon != LoadIcon(NULL, IDI_APPLICATION)) DestroyIcon(nid.hIcon);
        if (hwnd) DestroyWindow(hwnd);
    }
};

// UI thread only. Retain across callbacks and nested popup message loops.
static std::map<HWND, std::shared_ptr<NSStatusItem>> g_trayItems;
static constexpr UINT g_trayMessageId = WM_USER + 100;
static WindowsTrayParser trayParser;
static constexpr UINT trayPopupMessage = WM_APP + 100;
static constexpr UINT trayLegacyClickMessage = WM_APP + 101;

template<class Action>
static uint32_t dispatchTray(void* handle, Action action) {
    return dispatchWindowOperation([=]() -> uint32_t {
        for (const auto& [hwnd, item] : g_trayItems) {
            if (item.get() == handle) {
                auto retained = item;
                return action(*retained);
            }
        }
        return 6;
    });
}

// Simple JSON parsing functions
std::string trimWhitespace(const std::string& str) {
    size_t start = str.find_first_not_of(" \t\n\r");
    if (start == std::string::npos) return "";
    size_t end = str.find_last_not_of(" \t\n\r");
    return str.substr(start, end - start + 1);
}

std::string extractQuotedString(const std::string& json, size_t& pos) {
    if (pos >= json.length() || json[pos] != '"') return "";
    pos++; // Skip opening quote
    
    std::string result;
    while (pos < json.length() && json[pos] != '"') {
        if (json[pos] == '\\' && pos + 1 < json.length()) {
            pos++; // Skip escape character
            switch (json[pos]) {
                case 'n': result += '\n'; break;
                case 't': result += '\t'; break;
                case 'r': result += '\r'; break;
                case '\\': result += '\\'; break;
                case '"': result += '"'; break;
                default: result += json[pos]; break;
            }
        } else {
            result += json[pos];
        }
        pos++;
    }
    
    if (pos < json.length() && json[pos] == '"') {
        pos++; // Skip closing quote
    }
    
    return result;
}

SimpleJsonValue parseJsonValue(const std::string& json, size_t& pos);

SimpleJsonValue parseJsonObject(const std::string& json, size_t& pos) {
    SimpleJsonValue obj;
    obj.type = SimpleJsonValue::OBJECT;
    
    if (pos >= json.length() || json[pos] != '{') return obj;
    pos++; // Skip '{'
    
    while (pos < json.length()) {
        // Skip whitespace
        while (pos < json.length() && isspace(json[pos])) pos++;
        
        if (pos >= json.length()) break;
        if (json[pos] == '}') {
            pos++; // Skip '}'
            break;
        }
        
        // Parse key
        std::string key = extractQuotedString(json, pos);
        
        // Skip whitespace and ':'
        while (pos < json.length() && (isspace(json[pos]) || json[pos] == ':')) pos++;
        
        // Parse value
        SimpleJsonValue value = parseJsonValue(json, pos);
        obj.objectValue[key] = value;
        
        // Skip whitespace and optional ','
        while (pos < json.length() && (isspace(json[pos]) || json[pos] == ',')) pos++;
    }
    
    return obj;
}

SimpleJsonValue parseJsonArray(const std::string& json, size_t& pos) {
    SimpleJsonValue arr;
    arr.type = SimpleJsonValue::ARRAY;
    
    if (pos >= json.length() || json[pos] != '[') return arr;
    pos++; // Skip '['
    
    while (pos < json.length()) {
        // Skip whitespace
        while (pos < json.length() && isspace(json[pos])) pos++;
        
        if (pos >= json.length()) break;
        if (json[pos] == ']') {
            pos++; // Skip ']'
            break;
        }
        
        // Parse value
        SimpleJsonValue value = parseJsonValue(json, pos);
        arr.arrayValue.push_back(value);
        
        // Skip whitespace and optional ','
        while (pos < json.length() && (isspace(json[pos]) || json[pos] == ',')) pos++;
    }
    
    return arr;
}

SimpleJsonValue parseJsonValue(const std::string& json, size_t& pos) {
    SimpleJsonValue value;
    
    // Skip whitespace
    while (pos < json.length() && isspace(json[pos])) pos++;
    
    if (pos >= json.length()) return value;
    
    if (json[pos] == '"') {
        // String value
        value.type = SimpleJsonValue::STRING;
        value.stringValue = extractQuotedString(json, pos);
    } else if (json[pos] == '{') {
        // Object value
        value = parseJsonObject(json, pos);
    } else if (json[pos] == '[') {
        // Array value
        value = parseJsonArray(json, pos);
    } else if (json.substr(pos, 4) == "true") {
        // Boolean true
        value.type = SimpleJsonValue::BOOL;
        value.boolValue = true;
        pos += 4;
    } else if (json.substr(pos, 5) == "false") {
        // Boolean false
        value.type = SimpleJsonValue::BOOL;
        value.boolValue = false;
        pos += 5;
    } else {
        // Skip unknown values
        while (pos < json.length() && json[pos] != ',' && json[pos] != '}' && json[pos] != ']') pos++;
    }
    
    return value;
}

SimpleJsonValue parseJson(const std::string& json) {
    size_t pos = 0;
    return parseJsonValue(json, pos);
}

// Helper to parse virtual key code from key string for menu accelerators
static UINT getMenuVirtualKeyCode(const std::string& key) {
    std::string lowerKey = key;
    std::transform(lowerKey.begin(), lowerKey.end(), lowerKey.begin(), ::tolower);

    // Letters
    if (lowerKey.length() == 1 && lowerKey[0] >= 'a' && lowerKey[0] <= 'z') {
        return 'A' + (lowerKey[0] - 'a');
    }
    // Numbers
    if (lowerKey.length() == 1 && lowerKey[0] >= '0' && lowerKey[0] <= '9') {
        return '0' + (lowerKey[0] - '0');
    }
    // Function keys
    if (lowerKey[0] == 'f' && lowerKey.length() >= 2) {
        try {
            int fNum = std::stoi(lowerKey.substr(1));
            if (fNum >= 1 && fNum <= 24) return VK_F1 + (fNum - 1);
        } catch (...) {}
    }
    // Special keys
    if (lowerKey == "space" || lowerKey == " ") return VK_SPACE;
    if (lowerKey == "return" || lowerKey == "enter") return VK_RETURN;
    if (lowerKey == "tab") return VK_TAB;
    if (lowerKey == "escape" || lowerKey == "esc") return VK_ESCAPE;
    if (lowerKey == "backspace") return VK_BACK;
    if (lowerKey == "delete" || lowerKey == "del") return VK_DELETE;
    if (lowerKey == "insert") return VK_INSERT;
    if (lowerKey == "up") return VK_UP;
    if (lowerKey == "down") return VK_DOWN;
    if (lowerKey == "left") return VK_LEFT;
    if (lowerKey == "right") return VK_RIGHT;
    if (lowerKey == "home") return VK_HOME;
    if (lowerKey == "end") return VK_END;
    if (lowerKey == "pageup") return VK_PRIOR;
    if (lowerKey == "pagedown") return VK_NEXT;
    // Symbols
    if (lowerKey == "plus") return VK_OEM_PLUS;
    if (lowerKey == "minus") return VK_OEM_MINUS;
    if (lowerKey == "-") return VK_OEM_MINUS;
    if (lowerKey == "=" || lowerKey == "+") return VK_OEM_PLUS;
    if (lowerKey == "[") return VK_OEM_4;
    if (lowerKey == "]") return VK_OEM_6;
    if (lowerKey == "\\") return VK_OEM_5;
    if (lowerKey == ";") return VK_OEM_1;
    if (lowerKey == "'") return VK_OEM_7;
    if (lowerKey == ",") return VK_OEM_COMMA;
    if (lowerKey == ".") return VK_OEM_PERIOD;
    if (lowerKey == "/") return VK_OEM_2;
    if (lowerKey == "`") return VK_OEM_3;

    return 0;
}

// Parse modifiers from accelerator string for menu accelerators using the
// shared cross-platform parser. Returns FCONTROL, FALT, FSHIFT flags.
static BYTE parseMenuModifiers(const std::string& accelerator, std::string& outKey) {
    auto parts = electrobun::parseAccelerator(accelerator);
    outKey = parts.key;

    BYTE modifiers = FVIRTKEY;
    if (parts.commandOrControl || parts.command || parts.control) modifiers |= FCONTROL;
    if (parts.alt)                                                modifiers |= FALT;
    if (parts.shift)                                              modifiers |= FSHIFT;
    return modifiers;
}

// Build display string for accelerator (e.g., "Ctrl+S", "Ctrl+Shift+N")
static std::string buildAcceleratorDisplayString(const std::string& accelerator) {
    std::string keyPart;
    BYTE modifiers = parseMenuModifiers(accelerator, keyPart);

    std::string display;
    if (modifiers & FCONTROL) {
        display += "Ctrl+";
    }
    if (modifiers & FALT) {
        display += "Alt+";
    }
    if (modifiers & FSHIFT) {
        display += "Shift+";
    }

    // Capitalize the key for display
    std::string upperKey = keyPart;
    if (!upperKey.empty()) {
        upperKey[0] = toupper(upperKey[0]);
    }

    // Handle special key display names
    std::string lowerKey = keyPart;
    std::transform(lowerKey.begin(), lowerKey.end(), lowerKey.begin(), ::tolower);
    if (lowerKey == "return" || lowerKey == "enter") {
        upperKey = "Enter";
    } else if (lowerKey == "escape" || lowerKey == "esc") {
        upperKey = "Esc";
    } else if (lowerKey == "delete" || lowerKey == "del") {
        upperKey = "Del";
    } else if (lowerKey == "backspace") {
        upperKey = "Backspace";
    } else if (lowerKey == "space") {
        upperKey = "Space";
    } else if (lowerKey == "pageup") {
        upperKey = "PgUp";
    } else if (lowerKey == "pagedown") {
        upperKey = "PgDn";
    } else if (lowerKey == "plus") {
        upperKey = "+";
    } else if (lowerKey == "minus") {
        upperKey = "-";
    }

    display += upperKey;
    return display;
}

// Function to create Windows menu from JSON config (equivalent to createMenuFromConfig)
HMENU createMenuFromConfig(const SimpleJsonValue& menuConfig, const std::shared_ptr<NativeMenuResources>& resources) {
    HMENU menu = CreatePopupMenu();
    if (!menu) {
        resources->valid = false;
        ::log("ERROR: Failed to create popup menu");
        return NULL;
    }
    registerNativeMenu(menu, resources);
    
    if (menuConfig.type != SimpleJsonValue::ARRAY) {
        ::log("ERROR: Menu config is not an array");
        return menu;
    }
    
    for (const auto& itemValue : menuConfig.arrayValue) {
        if (itemValue.type != SimpleJsonValue::OBJECT) continue;
        
        const auto& itemData = itemValue.objectValue;
        
        // Helper lambda to get string value
        auto getString = [&](const std::string& key, const std::string& defaultVal = "") -> std::string {
            auto it = itemData.find(key);
            if (it != itemData.end() && it->second.type == SimpleJsonValue::STRING) {
                return it->second.stringValue;
            }
            return defaultVal;
        };
        
        // Helper lambda to get bool value
        auto getBool = [&](const std::string& key, bool defaultVal = false) -> bool {
            auto it = itemData.find(key);
            if (it != itemData.end() && it->second.type == SimpleJsonValue::BOOL) {
                return it->second.boolValue;
            }
            return defaultVal;
        };
        
        std::string type = getString("type");
        std::string label = getString("label");
        std::string action = getString("action");
        std::string role = getString("role");
        std::string accelerator = getString("accelerator");

        bool enabled = getBool("enabled", true);
        bool checked = getBool("checked", false);
        bool hidden = getBool("hidden", false);
        std::string tooltip = getString("tooltip");

        if (hidden) {
            continue;
        } else if (type == "divider") {
            if (!AppendMenuW(menu, MF_SEPARATOR, 0, NULL)) resources->valid = false;
        } else {
            UINT flags = MF_STRING;
            if (!enabled) flags |= MF_GRAYED;

            UINT menuId = resources->commands.allocate();
            if (!menuId) { resources->valid = false; ::log("Menu exceeds the 16-bit command limit; skipping item"); continue; }

            // Store the action for this menu ID
            if (!action.empty()) {
                resources->commands.set(menuId, action);
            }

            // Handle system roles (similar to macOS implementation)
            if (!role.empty()) {
                if (role == "quit") {
                    // For quit, we'll handle it specially in the menu callback
                    resources->commands.set(menuId, "__quit__");
                }

                // Set default accelerators for common roles if not specified
                if (accelerator.empty()) {
                    if (role == "undo") {
                        accelerator = "z";
                    } else if (role == "redo") {
                        accelerator = "y";
                    } else if (role == "cut") {
                        accelerator = "x";
                    } else if (role == "copy") {
                        accelerator = "c";
                    } else if (role == "paste") {
                        accelerator = "v";
                    } else if (role == "selectAll") {
                        accelerator = "a";
                    }
                }
            }

            // Build the label with accelerator display for context menus
            // On Windows, context menus use mnemonic keys (just the letter, not Ctrl+Letter)
            std::string displayLabel = label;
            if (!accelerator.empty()) {
                // For context menus, display just the letter (mnemonic key)
                // The user presses just the letter while the menu is open
                if (accelerator.length() == 1 && isalpha(accelerator[0])) {
                    displayLabel += "\t" + std::string(1, (char)toupper(accelerator[0]));
                } else {
                    // For complex accelerators, extract just the key part
                    std::string accelDisplay = buildAcceleratorDisplayString(accelerator);
                    // Remove "Ctrl+" prefix for context menus since they use mnemonics
                    size_t ctrlPos = accelDisplay.find("Ctrl+");
                    if (ctrlPos != std::string::npos) {
                        accelDisplay = accelDisplay.substr(ctrlPos + 5); // Skip "Ctrl+"
                    }
                    if (!accelDisplay.empty()) {
                        displayLabel += "\t" + accelDisplay;
                    }
                }
            }

            // Append the menu item
            if (!electrobun::appendMenuUtf8(menu, flags, menuId, displayLabel)) resources->valid = false;

            if (checked) {
                if (CheckMenuItem(menu, menuId, MF_BYCOMMAND | MF_CHECKED) == DWORD(-1)) resources->valid = false;
            }

            // Handle submenus
            auto submenuIt = itemData.find("submenu");
            if (submenuIt != itemData.end() && submenuIt->second.type == SimpleJsonValue::ARRAY) {
                HMENU submenu = createMenuFromConfig(submenuIt->second, resources);
                if (submenu) {
                    if (!electrobun::modifyMenuUtf8(
                        menu,
                        menuId,
                        MF_BYCOMMAND | MF_POPUP,
                        (UINT_PTR)submenu,
                        displayLabel)) {
                        resources->valid = false;
                        DestroyMenu(submenu); // not attached to the root
                    }
                }
            }
        }
    }
    
    return menu;
}

// Function to handle menu item selection
void handleMenuItemSelection(UINT menuId, std::shared_ptr<NativeMenuResources> resources) {
    const auto selected = resources ? resources->commands.find(menuId) : nullptr;
    if (selected) {
        const std::string action = *selected;

        if (resources->handler) {
            if (action == "__quit__") {
                if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
                    g_quitRequestedHandler();
                } else {
                    PostQuitMessage(0);
                }
            } else {
                dispatchMenuCallback(resources->handler, resources->ownerId, action.c_str());
            }
        }
    }
}

// Rebuild the accelerator table from collected accelerators
static void rebuildAcceleratorTable() {
    if (g_hAccelTable) {
        DestroyAcceleratorTable(g_hAccelTable);
        g_hAccelTable = NULL;
    }

    if (!g_menuAccelerators.empty()) {
        g_hAccelTable = CreateAcceleratorTableW(g_menuAccelerators.data(), (int)g_menuAccelerators.size());
        if (g_hAccelTable) {
            // ::log("Created accelerator table with " + std::to_string(g_menuAccelerators.size()) + " entries");
        }
    }
}

// Clear all menu accelerators (call before rebuilding menu)
static void clearMenuAccelerators() {
    g_menuAccelerators.clear();
    if (g_hAccelTable) {
        DestroyAcceleratorTable(g_hAccelTable);
        g_hAccelTable = NULL;
    }
}

// Function to set accelerator keys for menu items
// Returns the display string to append to the menu label
std::string setMenuItemAccelerator(HMENU menu, UINT menuId, const std::string& accelerator, UINT modifierMask = 0) {
    if (accelerator.empty()) return "";

    std::string keyPart;
    BYTE modifiers;
    UINT vkCode;

    // Check if this is a simple single-letter accelerator (for role defaults)
    if (accelerator.length() == 1 && isalpha(accelerator[0])) {
        // Single letter with Ctrl modifier (from role defaults)
        vkCode = toupper(accelerator[0]);
        modifiers = FVIRTKEY | FCONTROL;
        keyPart = accelerator;
    } else {
        // Parse the full accelerator string
        modifiers = parseMenuModifiers(accelerator, keyPart);
        vkCode = getMenuVirtualKeyCode(keyPart);
    }

    // Apply modifierMask override if specified
    if (modifierMask > 0) {
        modifiers = FVIRTKEY;
        if (modifierMask & 1) modifiers |= FCONTROL;
        if (modifierMask & 2) modifiers |= FSHIFT;
        if (modifierMask & 4) modifiers |= FALT;
    }

    if (vkCode == 0) {
        // ::log("Failed to parse accelerator key: " + accelerator);
        return "";
    }

    // Add to accelerator table
    ACCEL accel;
    accel.fVirt = modifiers;
    accel.key = (WORD)vkCode;
    accel.cmd = (WORD)menuId;
    g_menuAccelerators.push_back(accel);

    // Build and return the display string
    if (accelerator.length() == 1 && isalpha(accelerator[0])) {
        return "Ctrl+" + std::string(1, (char)toupper(accelerator[0]));
    }
    return buildAcceleratorDisplayString(accelerator);
}

// Enhanced createMenuFromConfig for application menu
HMENU createApplicationMenuFromConfig(const SimpleJsonValue& menuConfig, const std::shared_ptr<NativeMenuResources>& resources) {
    HMENU menuBar = CreateMenu();
    if (!menuBar) {
        ::log("ERROR: Failed to create menu bar");
        return NULL;
    }
    registerNativeMenu(menuBar, resources);
    
    if (menuConfig.type != SimpleJsonValue::ARRAY) {
        ::log("ERROR: Application menu config is not an array");
        return NULL;
    }
    
    for (const auto& topLevelItem : menuConfig.arrayValue) {
        if (topLevelItem.type != SimpleJsonValue::OBJECT) continue;
        
        const auto& itemData = topLevelItem.objectValue;
        
        // Helper lambda to get string value
        auto getString = [&](const std::string& key, const std::string& defaultVal = "") -> std::string {
            auto it = itemData.find(key);
            if (it != itemData.end() && it->second.type == SimpleJsonValue::STRING) {
                return it->second.stringValue;
            }
            return defaultVal;
        };
        
        // Helper lambda to get bool value
        auto getBool = [&](const std::string& key, bool defaultVal = false) -> bool {
            auto it = itemData.find(key);
            if (it != itemData.end() && it->second.type == SimpleJsonValue::BOOL) {
                return it->second.boolValue;
            }
            return defaultVal;
        };
        
        std::string label = getString("label");
        bool hidden = getBool("hidden", false);
        
        if (hidden) continue;
        
        // Check if this has a submenu
        auto submenuIt = itemData.find("submenu");
        if (submenuIt != itemData.end() && submenuIt->second.type == SimpleJsonValue::ARRAY) {
            HMENU popupMenu = CreatePopupMenu();
            if (!popupMenu) continue;
            registerNativeMenu(popupMenu, resources);
            
            // Process submenu items
            for (const auto& subItemValue : submenuIt->second.arrayValue) {
                if (subItemValue.type != SimpleJsonValue::OBJECT) continue;
                
                const auto& subItemData = subItemValue.objectValue;
                
                // Helper lambdas for subitem data
                auto getSubString = [&](const std::string& key, const std::string& defaultVal = "") -> std::string {
                    auto it = subItemData.find(key);
                    if (it != subItemData.end() && it->second.type == SimpleJsonValue::STRING) {
                        return it->second.stringValue;
                    }
                    return defaultVal;
                };
                
                auto getSubBool = [&](const std::string& key, bool defaultVal = false) -> bool {
                    auto it = subItemData.find(key);
                    if (it != subItemData.end() && it->second.type == SimpleJsonValue::BOOL) {
                        return it->second.boolValue;
                    }
                    return defaultVal;
                };
                
                std::string subType = getSubString("type");
                std::string subLabel = getSubString("label");
                std::string subAction = getSubString("action");
                std::string subRole = getSubString("role");
                std::string subAccelerator = getSubString("accelerator");
                
                bool subEnabled = getSubBool("enabled", true);
                bool subChecked = getSubBool("checked", false);
                bool subHidden = getSubBool("hidden", false);
                
                if (subHidden) {
                    continue;
                } else if (subType == "divider") {
                    AppendMenuW(popupMenu, MF_SEPARATOR, 0, NULL);
                } else {
                    UINT flags = MF_STRING;
                    if (!subEnabled) flags |= MF_GRAYED;
                    
                    UINT menuId = resources->commands.allocate();
                    if (!menuId) { ::log("Menu exceeds the 16-bit command limit; skipping item"); continue; }
                    
                    // Store the action for this menu ID
                    if (!subAction.empty()) {
                        resources->commands.set(menuId, subAction);
                    }
                    
                    // Handle system roles
                    if (!subRole.empty()) {
                        if (subRole == "quit") {
                            resources->commands.set(menuId, "__quit__");
                        } else if (subRole == "undo") {
                            resources->commands.set(menuId, "__undo__");
                        } else if (subRole == "redo") {
                            resources->commands.set(menuId, "__redo__");
                        } else if (subRole == "cut") {
                            resources->commands.set(menuId, "__cut__");
                        } else if (subRole == "copy") {
                            resources->commands.set(menuId, "__copy__");
                        } else if (subRole == "paste") {
                            resources->commands.set(menuId, "__paste__");
                        } else if (subRole == "pasteAndMatchStyle") {
                            resources->commands.set(menuId, "__pasteAndMatchStyle__");
                        } else if (subRole == "delete") {
                            resources->commands.set(menuId, "__delete__");
                        } else if (subRole == "selectAll") {
                            resources->commands.set(menuId, "__selectAll__");
                        } else if (subRole == "minimize") {
                            resources->commands.set(menuId, "__minimize__");
                        } else if (subRole == "toggleFullScreen" || subRole == "togglefullscreen") {
                            resources->commands.set(menuId, "__toggleFullScreen__");
                        } else if (subRole == "zoom") {
                            resources->commands.set(menuId, "__zoom__");
                        } else if (subRole == "close") {
                            resources->commands.set(menuId, "__close__");
                        }
                        // Note: The following roles are macOS-only and not implemented on Windows:
                        // hide, hideOthers, showAll, startSpeaking, stopSpeaking, bringAllToFront

                        // Set default accelerators for common roles if not specified
                        if (subAccelerator.empty()) {
                            if (subRole == "undo") {
                                subAccelerator = "z";
                            } else if (subRole == "redo") {
                                subAccelerator = "y";
                            } else if (subRole == "cut") {
                                subAccelerator = "x";
                            } else if (subRole == "copy") {
                                subAccelerator = "c";
                            } else if (subRole == "paste" || subRole == "pasteAndMatchStyle") {
                                subAccelerator = "v";
                            } else if (subRole == "delete") {
                                subAccelerator = "Delete";
                            } else if (subRole == "selectAll") {
                                subAccelerator = "a";
                            } else if (subRole == "toggleFullScreen" || subRole == "togglefullscreen") {
                                subAccelerator = "F11";
                            }
                        }
                    }
                    
                    // Build the label with accelerator display
                    std::string displayLabel = subLabel;
                    if (!subAccelerator.empty()) {
                        std::string accelDisplay = setMenuItemAccelerator(popupMenu, menuId, subAccelerator, 0);
                        if (!accelDisplay.empty()) {
                            displayLabel += "\t" + accelDisplay;
                        }
                    }

                    // Append the menu item
                    electrobun::appendMenuUtf8(popupMenu, flags, menuId, displayLabel);

                    if (subChecked) {
                        CheckMenuItem(popupMenu, menuId, MF_BYCOMMAND | MF_CHECKED);
                    }
                    
                    // Handle nested submenus
                    auto nestedSubmenuIt = subItemData.find("submenu");
                    if (nestedSubmenuIt != subItemData.end() && nestedSubmenuIt->second.type == SimpleJsonValue::ARRAY) {
                        HMENU nestedSubmenu = createMenuFromConfig(nestedSubmenuIt->second, resources);
                        if (nestedSubmenu) {
                            electrobun::modifyMenuUtf8(
                                popupMenu,
                                menuId,
                                MF_BYCOMMAND | MF_POPUP,
                                (UINT_PTR)nestedSubmenu,
                                subLabel);
                        }
                    }
                }
            }
            
            // Add the popup menu to the menu bar
            electrobun::appendMenuUtf8(
                menuBar, MF_POPUP, (UINT_PTR)popupMenu, label);
        } else {
            // Top-level item without submenu
            UINT menuId = resources->commands.allocate();
            if (!menuId) { ::log("Menu exceeds the 16-bit command limit; skipping item"); continue; }
            std::string action = getString("action");
            
            if (!action.empty()) {
                resources->commands.set(menuId, action);
            }
            
            UINT flags = MF_STRING;
            if (!getBool("enabled", true)) flags |= MF_GRAYED;
            
            electrobun::appendMenuUtf8(menuBar, flags, menuId, label);
        }
    }
    
    return menuBar;
}


















ELECTROBUN_EXPORT bool initCEF() {
    if (g_cef_initialized.load()) {
        return true; // Already initialized
    }
    
    // Create a job object to track all child processes
    if (!g_job_object) {
        g_job_object = CreateJobObject(nullptr, nullptr);
        if (g_job_object) {
            // Configure the job object to terminate all child processes when the main process exits
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli = {0};
            jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(g_job_object, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
            
            // Assign the current process to the job object
            // This ensures all child processes (CEF helpers) are part of this job
            AssignProcessToJobObject(g_job_object, GetCurrentProcess());
            std::cout << "[CEF] Created job object for process tracking" << std::endl;
        }
    }

    // Keep startup filesystem paths in UTF-16. Windows' ANSI APIs cannot
    // represent every valid profile or installation directory.
    const std::wstring executablePath = electrobun::getModuleFileNameWide();
    const size_t lastSlash = executablePath.find_last_of(L"\\/");
    if (executablePath.empty() || lastSlash == std::wstring::npos) {
        ::log("Failed to resolve the executable path for CEF");
        return false;
    }
    const std::wstring executableDir = executablePath.substr(0, lastSlash);

    std::wstring helperBaseName = L"bun";
    {
        std::wstring exeName = executablePath.substr(lastSlash + 1);
        const size_t dot = exeName.find_last_of(L'.');
        if (dot != std::wstring::npos) {
            exeName = exeName.substr(0, dot);
        }
        if (!exeName.empty()) {
            helperBaseName = exeName;
        }
    }

    // Set up CEF paths (resources are in ./cef relative to executable)
    const std::wstring cefResourceDir = executableDir + L"\\cef";

    std::wstring identifier;
    std::wstring channel;
    if (!electrobun::utf8ToWide(g_electrobunIdentifier, identifier) ||
        !electrobun::utf8ToWide(g_electrobunChannel, channel)) {
        ::log("Failed to decode the Electrobun identifier or channel as UTF-8");
        return false;
    }

    // Build cache path with identifier/channel structure (consistent with CLI and updater)
    // Use %LOCALAPPDATA%\{identifier}\{channel}\CEF
    std::wstring userDataDir;
    const std::wstring localAppData =
        electrobun::getEnvironmentVariableWide(L"LOCALAPPDATA");
    if (!localAppData.empty()) {
        userDataDir = buildAppDataPath(
            localAppData, identifier, channel, electrobun::windowsCefDirectory(), L'\\');
        std::cout << "[CEF] Using path: " << WStringToString(userDataDir)
                  << std::endl;
    } else {
        // Fallback to executable directory if LOCALAPPDATA not available
        userDataDir = buildAppDataPath(
            executableDir, identifier, channel, electrobun::windowsCefDirectory(L"cef_cache"), L'\\');
    }

    // Create every missing parent without narrowing the path.
    SHCreateDirectoryExW(nullptr, userDataDir.c_str(), nullptr);

    // One-shot wipe if Electrobun's cache format version has been bumped
    // since the user's last launch. See cache_migration.h.
    if (!electrobun::migrateCacheFolderIfNeeded(
            std::filesystem::path(userDataDir),
            electrobun::WINDOWS_CEF_CACHE_FORMAT_VERSION)) {
        ::log("Failed to prepare the Windows CEF cache format safely");
        return false;
    }

    // Initialize CEF
    CefMainArgs main_args(GetModuleHandle(NULL));
    
    // Create the app
    g_cef_app = new ElectrobunCefApp();

    // Read user-defined chromium flags from build.json
    const std::filesystem::path buildJsonPath =
        std::filesystem::path(executableDir) / L".." / L"Resources" /
        L"build.json";
    std::string buildJsonContent = electrobun::readFileToString(buildJsonPath);
    if (!buildJsonContent.empty()) {
        g_userChromiumFlags = electrobun::parseChromiumFlags(buildJsonContent);
    }

    // CEF settings
    CefSettings settings;
    settings.no_sandbox = true;
    settings.multi_threaded_message_loop = false;
    settings.external_message_pump = true; // We pump CEF via OnScheduleMessagePumpWork
    settings.windowless_rendering_enabled = true; // Required for OSR/transparent windows

    const auto remoteDebugging = electrobun::resolveRemoteDebugging(
        buildJsonContent,
        g_userChromiumFlags,
        getenv(electrobun::kRemoteDebuggingPortEnvironment));
    const int selectedPort = electrobun::selectRemoteDebuggingPort(
        remoteDebugging,
        [](int port) { return port != g_webView2Options.debugPort && IsPortAvailable(port); });
    // An explicit CEF port takes precedence over a conflicting WebView2 request.
    if (selectedPort && selectedPort == g_webView2Options.debugPort) {
        g_webView2Options.debugPort = 0;
        ::log("[WebView2] Debug port already reserved by CEF");
    }
    g_remoteDebugPort = selectedPort;
    if (selectedPort != 0) {
        settings.remote_debugging_port = selectedPort;
        std::cout << "[CEF] Remote debugging enabled on 127.0.0.1:"
                  << selectedPort << " ("
                  << electrobun::remoteDebuggingSourceName(remoteDebugging.source)
                  << ")" << std::endl;
    } else if (remoteDebugging.enabled()) {
        std::cout << "[CEF] Remote debugging disabled: no free port in "
                  << electrobun::kDefaultRemoteDebuggingPort << "-"
                  << electrobun::kLastAutomaticRemoteDebuggingPort << std::endl;
    } else if (remoteDebugging.source == electrobun::RemoteDebuggingSource::invalid_configuration ||
               remoteDebugging.source == electrobun::RemoteDebuggingSource::invalid_environment) {
        std::cout << "[CEF] Remote debugging disabled: "
                  << electrobun::remoteDebuggingSourceName(remoteDebugging.source)
                  << std::endl;
    }

    // Set the subprocess path to the helper executable
    CefString(&settings.browser_subprocess_path) =
        executableDir + L"\\" + helperBaseName + L" Helper.exe";
    
    // Set paths - icudtl.dat and .pak files are in cef directory root
    CefString(&settings.resources_dir_path) = cefResourceDir;
    CefString(&settings.locales_dir_path) = cefResourceDir + L"\\Resources\\locales";
    CefString(&settings.root_cache_path) = userDataDir;
    CefString(&settings.cache_path) = userDataDir;
    
    // Add language settings like macOS
    CefString(&settings.accept_language_list) = "en-US,en";
    
    // Set minimal logging
    settings.log_severity = LOGSEVERITY_ERROR;
    CefString(&settings.log_file) = "";
    
    
    bool success = CefInitialize(main_args, settings, g_cef_app.get(), nullptr);
    if (success) {
        g_cef_initialized.store(true);
        // Register the views:// scheme handler factory
        CefRegisterSchemeHandlerFactory("views", "", new ElectrobunSchemeHandlerFactory());
        CefRegisterSchemeHandlerFactory("appdata", "", new ElectrobunSchemeHandlerFactory());
        
        // We'll start the message pump timer when we create the first browser
    } else {
        ::log("Failed to initialize CEF");
    }
    
    return success;
}

static RECT initialWebView2Bounds(
    HWND containerHwnd,
    WebView2View* view) {
    RECT bounds = view->visualBounds;
    // Fixed-size views may have moved/resized while WebView2 was starting.
    // Resolve the latest logical frame at the current DPI, not the rectangle
    // captured by the asynchronous creation callback.
    view->physicalFrameForDpi(
        electrobun::windowsDpiForWindow(containerHwnd), bounds);

    // The window's first WM_SIZE can run before the asynchronous WebView2
    // controller exists. Read the container's current client area here so a
    // full-size view starts with the same bounds used by later WM_SIZE events.
    if (view->fullSize) {
        RECT clientBounds = {};
        if (GetClientRect(containerHwnd, &clientBounds)) {
            bounds = clientBounds;
        }
    }

    return bounds;
}

static bool isCurrentWebView2Container(WebView2View* view, ContainerView* container) {
    if (view->isRemoved() || view->creationFailed || g_eventLoopStopping.load() ||
        !IsWindow(view->parentWindow)) return false;
    // Pending views are not yet owned by ContainerView. The parent may have
    // been destroyed before either asynchronous WebView2 callback arrives.
    const auto current = g_containerViews.find(view->parentWindow);
    return current != g_containerViews.end() && current->second.get() == container;
}

void WebView2View::observeKeyboardFocus(std::weak_ptr<WebView2View> owner, ContainerView* container) {
    // A controller owns the handlers. Retain neither it nor the view, and
    // ignore queued callbacks from a replaced or disposed controller.
    focusContainer = container;
    const auto changed = [owner](ICoreWebView2Controller* sender, bool focused) {
        const auto view = owner.lock();
        auto* container = view ? view->focusContainer : nullptr;
        if (!view || sender != view->controller.Get() || !isCurrentWebView2Container(view.get(), container) ||
            !findRetainedAbstractView(view.get())) return;
        // Remember the last sibling even when leaving the window. Native
        // keyboard restoration is independent of host event subscriptions.
        if (focused) container->RememberFocusedView(view.get());
        if (view->webviewEventHandler) {
            view->webviewEventHandler(view->webviewId, focused ? "webview-focus" : "webview-blur", "");
        }
    };
    observingGotFocus = SUCCEEDED(controller->add_GotFocus(Callback<ICoreWebView2FocusChangedEventHandler>(
        [changed](ICoreWebView2Controller* sender, IUnknown*) -> HRESULT {
            changed(sender, true);
            return S_OK;
        }).Get(), &gotFocusToken));
    observingLostFocus = SUCCEEDED(controller->add_LostFocus(Callback<ICoreWebView2FocusChangedEventHandler>(
        [changed](ICoreWebView2Controller* sender, IUnknown*) -> HRESULT {
            changed(sender, false);
            return S_OK;
        }).Get(), &lostFocusToken));
}

// Private native regression seam, not an SDK API. Holding exactly one selected
// controller lets Kitchen prove pre-ready updates without depending on VM speed.
// Stable apps cannot arm it accidentally; release test processes must opt in.
static bool webview2KitchenTestsEnabled() {
    return g_electrobunChannel == "dev" ||
        electrobun::getEnvironmentVariableWide(L"ELECTROBUN_KITCHEN_WEBVIEW2_TEST") == L"1";
}

static bool cefKitchenTestsEnabled() {
    return g_electrobunChannel == "dev" ||
        electrobun::getEnvironmentVariableWide(L"ELECTROBUN_KITCHEN_CEF_TEST") == L"1";
}

extern "C" ELECTROBUN_EXPORT bool cefTestHoldNextCreation() {
    return MainThreadDispatcher::dispatch_sync([]() -> bool {
        if (!cefKitchenTestsEnabled() || g_cefTestHoldNextCreation ||
            !g_cefTestHeldCreations.empty()) return false;
        g_cefTestHoldNextCreation = true;
        return true;
    });
}

extern "C" ELECTROBUN_EXPORT bool cefTestReleaseCreation(uint32_t webviewId) {
    return MainThreadDispatcher::dispatch_sync([webviewId]() -> bool {
        if (!cefKitchenTestsEnabled()) return false;
        if (webviewId == 0) {
            const bool armed = g_cefTestHoldNextCreation;
            g_cefTestHoldNextCreation = false;
            return armed;
        }
        const auto found = g_cefTestHeldCreations.find(webviewId);
        if (found == g_cefTestHeldCreations.end()) return false;
        auto create = std::move(found->second);
        g_cefTestHeldCreations.erase(found);
        create();
        return true;
    });
}

// Private regression seam: inspect real CEF lifecycle state on its UI thread.
extern "C" ELECTROBUN_EXPORT bool cefTestGetState(uint32_t webviewId, char* output, uint32_t capacity) {
    if (!output || capacity == 0) return false;
    output[0] = '\0';
    return MainThreadDispatcher::dispatch_sync([webviewId, output, capacity]() -> bool {
        if (!cefKitchenTestsEnabled()) return false;
        std::shared_ptr<CEFView> view;
        {
            std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
            const auto found = g_retainedAbstractViews.find(webviewId);
            if (found != g_retainedAbstractViews.end()) view = std::dynamic_pointer_cast<CEFView>(found->second);
        }
        CefRefPtr<CefBrowser> browser = view ? view->getBrowser() : nullptr;
        bool resizeQueued = false;
        if (view) {
            std::lock_guard<std::mutex> lock(view->pendingResizeMutex);
            resizeQueued = view->hasPendingResize;
        }
        std::ostringstream json;
        json << "{\"browsers\":" << g_browser_count
             << ",\"pending\":" << g_pendingCefBrowserCreations.load()
             << ",\"held\":" << (g_cefTestHeldCreations.count(webviewId) ? "true" : "false")
             << ",\"ready\":" << (browser ? "true" : "false")
             << ",\"resizeQueued\":" << (resizeQueued ? "true" : "false")
             << ",\"hwnd\":" << (browser ? reinterpret_cast<uintptr_t>(browser->GetHost()->GetWindowHandle()) : 0) << "}";
        const std::string result = json.str();
        if (result.size() >= capacity) return false;
        memcpy(output, result.c_str(), result.size() + 1);
        return true;
    });
}

extern "C" ELECTROBUN_EXPORT bool webview2TestHoldNextController() {
    return MainThreadDispatcher::dispatch_sync([]() -> bool {
        if (!webview2KitchenTestsEnabled() || g_webview2TestHoldNextController ||
            !g_webview2TestHeldControllers.empty()) return false;
        g_webview2TestHoldNextController = true;
        return true;
    });
}

extern "C" ELECTROBUN_EXPORT bool webview2TestReleaseController(uint32_t webviewId) {
    return MainThreadDispatcher::dispatch_sync([webviewId]() -> bool {
        if (!webview2KitchenTestsEnabled()) return false;
        if (webviewId == 0) {
            const bool armed = g_webview2TestHoldNextController;
            g_webview2TestHoldNextController = false;
            return armed;
        }
        const auto held = g_webview2TestHeldControllers.find(webviewId);
        if (held == g_webview2TestHeldControllers.end() || !held->second) return false;
        auto createController = std::move(held->second);
        g_webview2TestHeldControllers.erase(held);
        createController();
        return true;
    });
}

template<class Native, class Cef>
static uint32_t withOutputDocument(uint32_t viewId, Native native, Cef cef, uint32_t unstable = 1) {
    // Retain before queuing so ID reuse cannot retarget an approved output.
    auto owner = retainedWebviewById(viewId);
    if (!owner) return 6;
    return dispatchWindowOperation([=]() -> uint32_t {
        if (retainedWebviewById(viewId) != owner) return 6;
        if (auto* view = dynamic_cast<WebView2View*>(owner.get())) {
            if (view->isRemoved()) return 6;
            auto navigation = view->navigation;
            const auto browser = view->getWebView();
            if (!navigation || navigation->gone || !browser) return unstable;
            if (!navigation->output.observing) return 1;
            return native(navigation->output, browser.Get());
        }
        auto* view = dynamic_cast<CEFView*>(owner.get());
        if (!view || !view->cefOutput || view->isOSRMode() || view->isHidden()) return 1;
        if (view->hasCreationFailed()) return 6;
        const auto browser = view->getBrowser();
        if (auto status = view->cefOutput->available(browser)) return status;
        const auto host = browser->GetHost();
        const HWND window = host ? host->GetWindowHandle() : nullptr;
        RECT bounds{};
        // A covered child still owns a compositor surface. Never inspect the
        // desktop or use a parent HWND as a substitute for a hidden/OSR view.
        if (!window || !IsChild(view->parentWindow, window) || !IsWindowVisible(window) ||
            IsIconic(GetAncestor(window, GA_ROOT)) || !GetClientRect(window, &bounds) ||
            bounds.right <= 0 || bounds.bottom <= 0) return 1;
        return cef(*view->cefOutput, browser, bounds);
    });
}

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeWebviewOutputCapabilities(
    uint32_t viewId, uint32_t* flags) {
    if (!flags) return 5;
    *flags = 0;
    return withOutputDocument(viewId, [=](wvoutput::Document&, ICoreWebView2* browser) -> uint32_t {
        *flags = wvoutput::capabilities(browser);
        return 0;
    }, [=](CefWebviewOutput&, CefRefPtr<CefBrowser>, const RECT&) -> uint32_t {
        *flags = CefWebviewOutput::capabilities;
        return 0;
    });
}

static uint32_t startWebviewOutput(uint32_t viewId, uint64_t expected, uint32_t kind,
    const EBPageSettings* settings, uint64_t token, EBWebviewOutputDone done) {
    return withOutputDocument(viewId, [=](wvoutput::Document& document, ICoreWebView2* browser) {
        return document.start(browser, kind, settings, token, done, expected);
    }, [=](CefWebviewOutput& output, CefRefPtr<CefBrowser> browser, const RECT& bounds) {
        return output.start(browser, kind, settings, token, done, expected, bounds.right, bounds.bottom);
    }, expected ? 3 : 1);
}

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeStartWebviewOutput(
    uint32_t viewId, uint32_t kind, const EBPageSettings* settings, uint64_t token,
    EBWebviewOutputDone done) {
    return startWebviewOutput(viewId, 0, kind, settings, token, done);
}

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeGetWebviewOutputDocument(
    uint32_t viewId, uint64_t* ticket) {
    if (!ticket) return 5;
    *ticket = 0;
    return withOutputDocument(viewId, [=](wvoutput::Document& document, ICoreWebView2*) {
        return document.capture(ticket);
    }, [=](CefWebviewOutput& output, CefRefPtr<CefBrowser> browser, const RECT&) {
        return output.document(browser, ticket);
    }, 8);
}

extern "C" ELECTROBUN_EXPORT uint32_t electrobunNativeStartWebviewOutputForDocument(
    uint32_t viewId, uint64_t expected, uint32_t kind, const EBPageSettings* settings,
    uint64_t token, EBWebviewOutputDone done) {
    if (!expected) return 5;
    return startWebviewOutput(viewId, expected, kind, settings, token, done);
}

extern "C" ELECTROBUN_EXPORT void electrobunNativeCancelWebviewOutput(uint64_t token) {
    wvoutput::Operation::cancel(token);
    CefWebviewOutput::cancel(token);
}

extern "C" ELECTROBUN_EXPORT bool webview2TestGetState(uint32_t webviewId, char* output, uint32_t capacity) {
    if (!output || capacity == 0) return false;
    output[0] = '\0';
    return MainThreadDispatcher::dispatch_sync([webviewId, output, capacity]() -> bool {
        if (!webview2KitchenTestsEnabled()) return false;
        std::shared_ptr<WebView2View> view;
        {
            std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
            const auto found = g_retainedAbstractViews.find(webviewId);
            if (found == g_retainedAbstractViews.end()) return false;
            view = std::dynamic_pointer_cast<WebView2View>(found->second);
        }
        if (!view || view->isRemoved()) return false;

        // Barrier for already-requested resizes, not an injected layout update.
        // This deterministically exercises the pre-controller queue drain.
        RECT pendingFrame = {};
        std::string pendingMasks;
        if (view->consumePendingResize(pendingFrame, pendingMasks)) {
            view->resize(pendingFrame, pendingMasks.c_str());
        }
        auto rectJSON = [](const RECT& frame) {
            std::ostringstream result;
            result << "{\"x\":" << frame.left << ",\"y\":" << frame.top
                << ",\"width\":" << frame.right - frame.left
                << ",\"height\":" << frame.bottom - frame.top << "}";
            return result.str();
        };
        auto stringJSON = [](const std::string& value) {
            std::string result = "\"";
            constexpr char hex[] = "0123456789abcdef";
            for (unsigned char character : value) {
                if (character == '"' || character == '\\') {
                    result += '\\';
                    result += character;
                } else if (character < 0x20) {
                    result += "\\u00";
                    result += hex[character >> 4];
                    result += hex[character & 15];
                } else {
                    result += character;
                }
            }
            return result + '"';
        };
        RECT requestedBounds = {};
        view->physicalFrameForDpi(view->parentDpi(), requestedBounds);
        auto controller = view->getController();
        const auto& pending = view->pendingNavigation;
        std::ostringstream state;
        state << std::boolalpha
            << "{\"held\":" << (g_webview2TestHeldControllers.count(webviewId) != 0)
            << ",\"ready\":" << view->isReady()
            << ",\"pendingNavigation\":" << stringJSON(!pending ? "none" :
                pending->html ? (pending->content.empty() ? "empty-html" : "html") : "url")
            << ",\"desiredTransparent\":" << view->pendingStartTransparent
            << ",\"passthrough\":" << view->isMousePassthroughEnabled
            << ",\"desiredPassthrough\":" << view->pendingStartPassthrough
            << ",\"resizeRequests\":" << view->pendingResizeGeneration.load()
            << ",\"dpi\":" << view->parentDpi()
            << ",\"maskJSON\":" << stringJSON(view->maskJSON)
            << ",\"requestedBounds\":" << rectJSON(requestedBounds)
            << ",\"controllerPresent\":" << (controller != nullptr);
        if (const auto webview = view->getWebView()) {
            ComPtr<ICoreWebView2Settings> settings;
            if (SUCCEEDED(webview->get_Settings(&settings)) && settings) {
                BOOL enabled = FALSE;
                if (SUCCEEDED(settings->get_IsStatusBarEnabled(&enabled)))
                    state << ",\"statusBar\":" << (enabled != FALSE);
                ComPtr<ICoreWebView2Settings4> passwords;
                if (SUCCEEDED(settings.As(&passwords)) &&
                    SUCCEEDED(passwords->get_IsPasswordAutosaveEnabled(&enabled)))
                    state << ",\"passwordAutosave\":" << (enabled != FALSE);
            }
            LPWSTR source = nullptr;
            if (SUCCEEDED(webview->get_Source(&source)) && source)
                state << ",\"lastURLLoaded\":" << std::wstring_view(source).ends_with(L"/index.html?last");
            CoTaskMemFree(source);
        }
        if (controller) {
            RECT bounds = {};
            BOOL visible = FALSE;
            if (FAILED(controller->get_Bounds(&bounds)) || FAILED(controller->get_IsVisible(&visible))) return false;
            state << ",\"bounds\":" << rectJSON(bounds) << ",\"visible\":" << (visible != FALSE);
        } else {
            state << ",\"bounds\":null,\"visible\":null";
        }
        const HWND child = view->getNativeChildWindow();
        state << ",\"childOwned\":" << (child != nullptr);
        if (child) {
            const HWND parent = GetParent(child);
            auto handleJSON = [](HWND handle) {
                std::ostringstream result;
                result << "\"0x" << std::hex << reinterpret_cast<uintptr_t>(handle) << "\"";
                return result.str();
            };
            int siblingIndex = 0;
            HWND sibling = GetWindow(parent, GW_CHILD);
            while (sibling && sibling != child) {
                ++siblingIndex;
                sibling = GetWindow(sibling, GW_HWNDNEXT);
            }
            state << ",\"childHwnd\":" << handleJSON(child)
                << ",\"childParentHwnd\":" << handleJSON(parent)
                << ",\"childVisible\":" << (IsWindowVisible(child) != FALSE)
                << ",\"childExStyle\":" << static_cast<uint32_t>(GetWindowLongPtrW(child, GWL_EXSTYLE))
                << ",\"childSiblingIndex\":" << (sibling == child ? siblingIndex : -1);
            // Observe actual desktop composition, including sibling occlusion.
            // CapturePreview/PrintWindow could report a rendered but covered
            // guest as visible and would miss this regression.
            RECT bounds = {};
            COLORREF pixel = CLR_INVALID;
            if (controller && SUCCEEDED(controller->get_Bounds(&bounds)) &&
                bounds.right > bounds.left && bounds.bottom > bounds.top) {
                POINT center = {bounds.left + (bounds.right - bounds.left) / 2,
                    bounds.top + (bounds.bottom - bounds.top) / 2};
                if (ClientToScreen(parent, &center)) {
                    const HDC desktop = GetDC(nullptr);
                    if (desktop) {
                        pixel = GetPixel(desktop, center.x, center.y);
                        ReleaseDC(nullptr, desktop);
                    }
                }
            }
            if (pixel == CLR_INVALID) {
                state << ",\"screenPixel\":null";
            } else {
                state << ",\"screenPixel\":{\"r\":" << static_cast<unsigned>(GetRValue(pixel))
                    << ",\"g\":" << static_cast<unsigned>(GetGValue(pixel))
                    << ",\"b\":" << static_cast<unsigned>(GetBValue(pixel)) << "}";
            }
        } else {
            state << ",\"childHwnd\":null,\"childParentHwnd\":null,\"childVisible\":null"
                << ",\"childExStyle\":null,\"childSiblingIndex\":null,\"screenPixel\":null";
        }
        state << "}";
        const std::string json = state.str();
        if (json.size() + 1 > capacity) return false;
        memcpy(output, json.c_str(), json.size() + 1);
        return true;
    });
}

static WebView2NetworkProfiles networkProfiles;

// Select an app-local Microsoft Fixed Version runtime consistently for live
// views and offline sessions. Some loaders ignore the environment override.
// Resolve from the executable only, never the working directory or PATH.
static PCWSTR bundledWebView2Folder() {
    static const std::wstring folder = []() -> std::wstring {
        std::wstring exe(32768, L'\0');
        const DWORD length = GetModuleFileNameW(nullptr, exe.data(), static_cast<DWORD>(exe.size()));
        if (!length || length >= exe.size()) return {};
        exe.resize(length);
        const auto path = std::filesystem::path(exe).parent_path() / L"WebView2Runtime";
        std::error_code error;
        if (!std::filesystem::is_regular_file(path / L"msedgewebview2.exe", error)) return {};
        return path.wstring();
    }();
    return folder.empty() ? nullptr : folder.c_str();
}

// The NuGet SDK version doesn't identify the runtime installed on a desktop.
// Capture the selected environment and actual Win32 classes before navigation
// so a fatal mixed-engine startup still leaves useful evidence in the log.
static bool traceWindowsRenderers() {
    static const bool enabled = [] {
        const auto value = getenv("ELECTROBUN_TRACE_WINDOWS_RENDERERS");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

static void traceRendererWindow(const char* engine, uint32_t id, HWND child) {
    if (!traceWindowsRenderers()) return;
    char name[256] = {};
    DWORD pid = 0;
    const auto thread = GetWindowThreadProcessId(child, &pid);
    const auto parent = GetParent(child);
    GetClassNameA(child, name, sizeof(name));
    fprintf(stderr, "[Windows renderer] engine=%s id=%u hwnd=%p class=%s parent=%p "
                    "parentValid=%d ownerPid=%lu ownerTid=%lu callerTid=%lu\n",
            engine, id, child, name, parent, IsWindow(parent), pid, thread, GetCurrentThreadId());
    fflush(stderr);
}

static ComPtr<CoreWebView2EnvironmentOptions> createWebView2EnvironmentOptions(
    const WebView2Network* network, const std::string& partition) {
            if (network && WebView2NetworkProfiles::overridden()) return {};
            auto options = Microsoft::WRL::Make<CoreWebView2EnvironmentOptions>();
            // The first environment can be an offline cookie controller.
            // Decide once from the bundle, before either engine creates a view.
            static const bool bundledCEF = isCEFAvailable();
            const auto arguments = g_webView2Options.arguments(
                network ? &network->arguments : nullptr, partition, bundledCEF);
            if (!options || FAILED(options->put_AdditionalBrowserArguments(arguments.c_str()))) return {};

            // Get the interface that supports custom scheme registration
            Microsoft::WRL::ComPtr<ICoreWebView2EnvironmentOptions4> options4;
            if (SUCCEEDED(options.As(&options4))) {
                // ::log("Setting up views:// custom scheme registration");

                // Set allowed origins for the custom scheme
                const WCHAR* allowedOrigins[1] = {L"*"};

                // Register both schemes globally; access is enforced per webview.
                auto viewsSchemeRegistration = Microsoft::WRL::Make<CoreWebView2CustomSchemeRegistration>(L"views");
                viewsSchemeRegistration->put_TreatAsSecure(TRUE);
                viewsSchemeRegistration->put_HasAuthorityComponent(TRUE); // This allows views://host/path format
                viewsSchemeRegistration->SetAllowedOrigins(1, allowedOrigins);
                auto appDataSchemeRegistration = Microsoft::WRL::Make<CoreWebView2CustomSchemeRegistration>(L"appdata");
                appDataSchemeRegistration->put_TreatAsSecure(TRUE);
                appDataSchemeRegistration->put_HasAuthorityComponent(TRUE);
                appDataSchemeRegistration->SetAllowedOrigins(1, allowedOrigins);

                // Set the custom scheme registrations
                ICoreWebView2CustomSchemeRegistration* registrations[2] = {
                    viewsSchemeRegistration.Get(), appDataSchemeRegistration.Get()
                };

                HRESULT schemeResult = options4->SetCustomSchemeRegistrations(2, registrations);

                if (SUCCEEDED(schemeResult)) {
                    // ::log("views:// custom scheme registration set successfully");
                } else {
                    char errorMsg[256];
                    sprintf_s(errorMsg, "Failed to set views:// custom scheme registration: 0x%lx", schemeResult);
                    ::log(errorMsg);
                }
            } else {
                ::log("ERROR: Failed to get ICoreWebView2EnvironmentOptions4 interface for custom scheme registration");
            }

    return options;
}

// Internal factory method for creating WebView2 instances
static std::shared_ptr<WebView2View> createWebView2View(uint32_t webviewId,
                                                 HWND hwnd,
                                                 const char *url,
                                                 double x, double y,
                                                 double width, double height,
                                                 bool autoResize,
                                                 const char *partitionIdentifier,
                                                 DecideNavigationCallback navigationCallback,
                                                 WebviewEventHandler webviewEventHandler,
                                                 HandlePostMessage eventBridgeHandler,
                                                 HandlePostMessage bunBridgeHandler,
                                                 HandlePostMessage internalBridgeHandler,
                                                 const char *electrobunPreloadScript,
                                                 const char *customPreloadScript,
                                                 bool startTransparent,
                                                 bool startPassthrough,
                                                 bool transparent,
                                                 bool sandbox) {
    // Check if WebView2 runtime is available
    LPWSTR versionInfo = nullptr;
    HRESULT result = GetAvailableCoreWebView2BrowserVersionString(nullptr, &versionInfo);
    if (FAILED(result)) {
        ::log("ERROR: WebView2 runtime is not available. Please install Microsoft Edge WebView2 Runtime");
        auto view = std::make_shared<WebView2View>(webviewId, eventBridgeHandler, bunBridgeHandler, internalBridgeHandler, sandbox);
        view->pendingStartTransparent = startTransparent;
        view->pendingStartPassthrough = startPassthrough;
        view->setCreationFailed(true);
        retainAbstractView(view);
        return view;
    }
    if (versionInfo) {
        CoTaskMemFree(versionInfo);
    }
    
    
    // Make safe copies of string parameters to avoid memory corruption in lambda captures
    std::string urlString = url ? std::string(url) : "";
    std::string electrobunScript = electrobunPreloadScript ? std::string(electrobunPreloadScript) : "";
    std::string customScript = customPreloadScript ? std::string(customPreloadScript) : "";
    std::string partitionStr = partitionIdentifier ? std::string(partitionIdentifier) : "";

    auto view = std::make_shared<WebView2View>(webviewId, eventBridgeHandler, bunBridgeHandler, internalBridgeHandler, sandbox);
    view->partitionIdentifier = partitionStr;
    view->network = networkProfiles.begin(partitionStr);
    view->hwnd = hwnd;
    view->parentWindow = hwnd;
    view->fullSize = autoResize;
    view->pendingStartTransparent = startTransparent;
    view->pendingStartPassthrough = startPassthrough;
    view->setLogicalFrame(x, y, width, height);
    view->webviewEventHandler = webviewEventHandler;

    // Store URL and scripts in view to survive async callbacks
    if (!urlString.empty()) view->pendingNavigation = WebView2View::NavigationRequest{false, urlString};
    view->electrobunScript = electrobunScript;
    view->customScript = customScript;

    // A controller callback may run before the creating FFI thread resumes.
    // Register before scheduling it so its initial navigation has an owner.
    retainAbstractView(view);

    // Create WebView2 on main thread
    MainThreadDispatcher::dispatch_sync([view, urlString, x, y, width, height, hwnd, partitionStr, transparent]() {
        if (g_webview2TestHoldNextController) {
            g_webview2TestHoldNextController = false;
            g_webview2TestHeldControllers.emplace(view->webviewId, nullptr);
        }
        // Initialize COM for this thread
        HRESULT comResult = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
        if (FAILED(comResult) && comResult != RPC_E_CHANGED_MODE) {
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Failed to initialize COM, HRESULT: 0x%08X", comResult);
            ::log(errorMsg);
            view->setCreationFailed(true);
            return;
        }
        
        // Get or create container
        auto container = GetOrCreateContainer(hwnd);
        if (!container) {
            ::log("ERROR: Failed to create container");
            view->setCreationFailed(true);
            return;
        }
        
        HWND containerHwnd = container->GetHwnd();
        // char debugMsg[256];
        // sprintf_s(debugMsg, "[WebView2] Creating controller for container HWND: %p, parent HWND: %p", containerHwnd, hwnd);
        // ::log(debugMsg);
        
        // Verify the container window is valid
        if (!IsWindow(containerHwnd)) {
            ::log("ERROR: Container window handle is invalid");
            view->setCreationFailed(true);
            return;
        }
        
        // Get window info for debugging
        RECT windowRect;
        GetWindowRect(containerHwnd, &windowRect);
        DWORD windowStyle = GetWindowLong(containerHwnd, GWL_STYLE);
        // char windowDebug[512];
        // sprintf_s(windowDebug, "[WebView2] Container window - Rect: (%d,%d,%d,%d), Style: 0x%08X", 
        //          windowRect.left, windowRect.top, windowRect.right, windowRect.bottom, windowStyle);
        // ::log(windowDebug);
        
        // Make sure the window is visible (WebView2 requirement)
        ShowWindow(containerHwnd, SW_SHOW);
        UpdateWindow(containerHwnd);
        
        // Create WebView2 environment
        // Store values to avoid complex object captures in lambda
        uint32_t webviewId = view->webviewId;
        HWND parentHwnd = hwnd;
        
        auto environmentCompletedHandler = Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [view, container, x, y, width, height, transparent](HRESULT result, ICoreWebView2Environment* env) -> HRESULT {
                if (!isCurrentWebView2Container(view.get(), container)) {
                    g_webview2TestHeldControllers.erase(view->webviewId);
                    return S_OK;
                }
                if (FAILED(result)) {
                    char errorMsg[256];
                    sprintf_s(errorMsg, "ERROR: Failed to create WebView2 environment, HRESULT: 0x%08X", result);
                    ::log(errorMsg);
                    view->setCreationFailed(true);
                    return result;
                }
                
                if (traceWindowsRenderers()) {
                    LPWSTR runtime = nullptr;
                    const HRESULT status = env->get_BrowserVersionString(&runtime);
                    fprintf(stderr, "[Windows renderer] WebView2 runtime=%ls hr=0x%08lX "
                                    "cefInitialized=%d bundledRuntime=%d argumentsOverride=%d\n",
                            runtime ? runtime : L"unknown", static_cast<unsigned long>(status),
                            g_cef_initialized.load(),
                            bundledWebView2Folder() != nullptr,
                            GetEnvironmentVariableW(L"WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS", nullptr, 0) != 0);
                    fflush(stderr);
                    CoTaskMemFree(runtime);
                }

                // Create WebView2 controller
                // When DComp is active, use CreateCoreWebView2CompositionController
                // so WebView2 renders into a DComp visual (enabling GPU layering).
                // Otherwise, use standard CreateCoreWebView2Controller.
                HWND targetHwnd = container->GetHwnd();

                if (!IsWindow(targetHwnd)) {
                    ::log("ERROR: Target window is no longer valid");
                    view->setCreationFailed(true);
                    return S_OK;
                }

                auto controllerCompletedHandler =
                    Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                        [view, container, x, y, width, height, env = ComPtr<ICoreWebView2Environment>(env), transparent](HRESULT result, ICoreWebView2Controller* controller) -> HRESULT {
                            if (!isCurrentWebView2Container(view.get(), container)) {
                                if (controller) controller->Close();
                                return S_OK;
                            }
                            if (FAILED(result)) {
                                char errorMsg[256];
                                sprintf_s(errorMsg, "ERROR: Failed to create WebView2 controller, HRESULT: 0x%08X", result);
                                ::log(errorMsg);
                                view->setCreationFailed(true);
                                return result;
                            }
                            
                            
                            // Controller setup with composition fallback
                            ComPtr<ICoreWebView2Controller> ctrl(controller);
                            // Do not expose the controller until its current
                            // bounds, input state, and visibility are reconciled.
                            ctrl->put_IsVisible(FALSE);
                            ComPtr<ICoreWebView2> webview;
                            if (FAILED(ctrl->get_CoreWebView2(&webview)) || !webview ||
                                (view->network && !view->network->attach(webview.Get(), env.Get(), view->networkFolder))) {
                                ctrl->Close();
                                view->setCreationFailed(true);
                                return E_FAIL;
                            }
                            
                            view->setController(ctrl);
                            view->setWebView(webview);
                            EventRegistrationToken menuKeyToken{};
                            ctrl->add_AcceleratorKeyPressed(
                                Callback<ICoreWebView2AcceleratorKeyPressedEventHandler>(
                                    forwardMenuKey).Get(), &menuKeyToken);

                            // Keep WebView2's rasterization scale and popup/OOPIF
                            // screen origin synchronized when the host crosses
                            // monitors with different DPI/origin values.
                            ComPtr<ICoreWebView2Controller3> ctrl3;
                            if (SUCCEEDED(ctrl.As(&ctrl3)) && ctrl3) {
                                ctrl3->put_ShouldDetectMonitorScaleChanges(TRUE);
                                ctrl3->put_BoundsMode(COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS);
                            }

                            // Let WebView2 participate in Win32 non-client hit
                            // testing for CSS app-region elements. Older runtimes
                            // simply fail QueryInterface and retain the JS fallback.
                            ComPtr<ICoreWebView2Settings> settings;
                            if (webview && SUCCEEDED(webview->get_Settings(&settings)) && settings) {
                                if (view->pendingStatusBar.has_value())
                                    settings->put_IsStatusBarEnabled(*view->pendingStatusBar ? TRUE : FALSE);
                                ComPtr<ICoreWebView2Settings4> passwords;
                                const bool save = electrobun::webView2PasswordAutosave(
                                    g_webView2Options.passwordAutosave, view->partitionIdentifier);
                                if (FAILED(settings.As(&passwords)) ||
                                    FAILED(passwords->put_IsPasswordAutosaveEnabled(save ? TRUE : FALSE))) {
                                    if (save) ::log("[WebView2] Password autosave is unavailable");
                                }
                                ComPtr<ICoreWebView2Settings9> settings9;
                                if (SUCCEEDED(settings.As(&settings9)) && settings9) {
                                    settings9->put_IsNonClientRegionSupportEnabled(TRUE);
                                }
                            }

                            // Try to get composition controller interface if available
                            ComPtr<ICoreWebView2CompositionController> compCtrl;
                            HRESULT compResult = ctrl->QueryInterface(IID_PPV_ARGS(&compCtrl));
                            if (SUCCEEDED(compResult) && compCtrl) {
                                view->setCompositionController(compCtrl);
                                // ::log("[WebView2] Composition controller interface available");
                            } else {
                            }

                            // Store container HWND for masking support
                            view->setContainerHwnd(container->GetHwnd());

                            // Associate this controller with its own native
                            // child before any stacking or input changes.
                            const HRESULT nativeWindowResult = view->bindNativeChildWindow();
                            if (FAILED(nativeWindowResult)) {
                                char errorLog[256];
                                sprintf_s(errorLog,
                                    "[WebView2] Native child ownership failed for webview %u, HRESULT: 0x%08X",
                                    view->webviewId, nativeWindowResult);
                                ::log(errorLog);
                                view->setCreationFailed(true);
                                view->remove();
                                return nativeWindowResult;
                            }

                            traceRendererWindow("WebView2", view->webviewId, view->getNativeChildWindow());

                            // Set up JavaScript bridge objects
                            view->setupJavaScriptBridges();
                            if (auto* window = appWindowData(view->parentWindow)) {
                                const auto assignment = electrobun::windowAssignment(window->windowId);
                                auto& script = view->electrobunScript;
                                auto pos = script.find(assignment);
                                view->eventBridgeHandler->currentWindow.store(window->windowId);
                                if (pos != std::string::npos) {
                                    script.replace(pos, assignment.size(),
                                        "window.__electrobunWindowId = window.chrome.webview.hostObjects.sync.eventBridge.getWindowId();");
                                }
                            }
                            
                            // Set initial bounds from the latest requested state.
                            // Full-size views retain the live client-area path.
                            RECT bounds = initialWebView2Bounds(
                                container->GetHwnd(),
                                view.get());
                            HRESULT boundsResult = ctrl->put_Bounds(bounds);
                            if (FAILED(boundsResult)) {
                                char errorLog[256];
                                sprintf_s(
                                    errorLog,
                                    "[WebView2] Initial put_Bounds failed for webview %u, HRESULT: 0x%08X",
                                    view->webviewId,
                                    boundsResult);
                                ::log(errorLog);
                            }
                            view->visualBounds = bounds;

                            view->applyPageZoom();

                            // Set transparent background if requested
                            if (transparent) {
                                ComPtr<ICoreWebView2Controller2> ctrl2;
                                HRESULT hr = ctrl->QueryInterface(IID_PPV_ARGS(&ctrl2));
                                if (SUCCEEDED(hr) && ctrl2) {
                                    // Set background color to transparent (0x00000000 = ARGB fully transparent)
                                    COREWEBVIEW2_COLOR transparentColor = {0, 0, 0, 0}; // A, R, G, B
                                    ctrl2->put_DefaultBackgroundColor(transparentColor);
                                }
                            }

                            // Capture webviewId and handler for event handlers
                            uint32_t capturedWebviewId = view->webviewId;
                            WebviewEventHandler capturedHandler = view->webviewEventHandler;
                            view->navigation = std::make_shared<WebView2Navigation>(capturedWebviewId);
                            std::weak_ptr<WebView2Navigation> navigation = view->navigation;
                            std::weak_ptr<WebView2View> owner = view;

                            // Add views:// scheme support - TEST ADDITION
                            webview->AddWebResourceRequestedFilter(L"views://*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
                            webview->AddWebResourceRequestedFilter(L"appdata://*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);

                            const HRESULT resourceHook = webview->add_WebResourceRequested(
                                Callback<ICoreWebView2WebResourceRequestedEventHandler>(
                                    [env, capturedWebviewId, capturedHandler, owner](ICoreWebView2* sender, ICoreWebView2WebResourceRequestedEventArgs* args) -> HRESULT {
                                        // 204 preserves the current document even if
                                        // cancellation has not yet reached Chromium.
                                        const auto deny = [&]() -> HRESULT {
                                            ComPtr<ICoreWebView2WebResourceResponse> denied;
                                            HRESULT hr = env->CreateWebResourceResponse(nullptr, 204,
                                                L"No Content", L"Cache-Control: no-store", &denied);
                                            if (SUCCEEDED(hr)) hr = args->put_Response(denied.Get());
                                            if (FAILED(hr)) sender->Stop();
                                            return hr;
                                        };
                                        ComPtr<ICoreWebView2WebResourceRequest> request;
                                        if (FAILED(args->get_Request(&request)) || !request) return deny();
                                        LPWSTR uri = nullptr;
                                        if (FAILED(request->get_Uri(&uri)) || !uri) return deny();
                                        // An opted-in network rule has its own handler. Do not copy
                                        // HTTP requests through the bundled file path.
                                        if (std::wstring_view(uri).starts_with(L"http:") ||
                                            std::wstring_view(uri).starts_with(L"https:")) {
                                            COREWEBVIEW2_WEB_RESOURCE_CONTEXT context{};
                                            const auto active = owner.lock();
                                            const bool allowed = active && !active->isRemoved() &&
                                                SUCCEEDED(args->get_ResourceContext(&context)) &&
                                                (context != COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT ||
                                                 active->allowDocumentRequest(uri));
                                            CoTaskMemFree(uri);
                                            return allowed ? S_OK : deny();
                                        }

                                        std::string uriStr;
                                        if (uri && !electrobun::wideToUtf8(uri, uriStr)) {
                                            ::log("[WebView2] Request URI is not valid UTF-16");
                                            CoTaskMemFree(uri);
                                            return E_INVALIDARG;
                                        }
                                        
                                        CoTaskMemFree(uri);
                                        
                                        const bool isAppData = uriStr.rfind("appdata://", 0) == 0;
                                        const bool isViews = uriStr.rfind("views://", 0) == 0;
                                        if ((isViews || isAppData) && protocolAllowed(capturedWebviewId, isAppData)) {
                                            std::string filePath = normalizeViewsRelativePath(uriStr);
                                            std::string content;
                                            ComPtr<IStream> contentStream;

                                            // Check for internal/index.html (inline HTML content)
                                            if (isAppData) {
                                                content = loadAppDataFile(uriStr);
                                            } else if (filePath == "internal/index.html") {
                                                content = *inlineHTMLForWebview(capturedWebviewId);
                                            } else {
                                                content = loadViewsFile(filePath, contentStream.GetAddressOf());
                                            }

                                            if (contentStream || !content.empty()) {
                                                // ::log("[WebView2] Loaded views file content, creating response");

                                                // Create response (simplified)
                                                const std::string mimeType = electrobun::mimeTypeForPath(filePath);
                                                const bool isDocument =
                                                    mimeType == "text/html";

                                                // For HTML documents (main frame navigation), fire navigation events manually
                                                // since WebResourceRequested bypasses NavigationStarting/NavigationCompleted
                                                // These events are already fired in loadURL, so we don't need to fire them here
                                                // This block can be removed if we want to clean up
                                                if (isDocument && capturedHandler) {
                                                    // Events are now fired in loadURL() for consistency
                                                    // This avoids duplicate events and ensures proper timing
                                                }

                                                std::wstring wMimeType;
                                                if (!electrobun::utf8ToWide(mimeType, wMimeType)) {
                                                    wMimeType = L"application/octet-stream";
                                                }

                                                if (!contentStream) {
                                                    contentStream.Attach(electrobun::WindowsAssetStream::copy(content));
                                                    if (!contentStream) return E_OUTOFMEMORY;
                                                }

                                                std::wstring headers = L"Content-Type: " + wMimeType + L"\r\nAccess-Control-Allow-Origin: *";
                                                if (auto active = owner.lock(); active && active->guarded()) {
                                                    headers += L"\r\nPermissions-Policy: camera=(), microphone=(), geolocation=()";
                                                }

                                                ComPtr<ICoreWebView2WebResourceResponse> response;
                                                const HRESULT result = env->CreateWebResourceResponse(
                                                    contentStream.Get(),
                                                    200,
                                                    L"OK",
                                                    headers.c_str(),
                                                    &response);

                                                if (FAILED(result) || !response) return FAILED(result) ? result : E_FAIL;
                                                return args->put_Response(response.Get());
                                            }
                                        }
                                        
                                        return S_OK;
                                    }).Get(),
                                nullptr);
                            
                            
                            // Add preload scripts
                            std::string combinedScript;
                            if (!view->electrobunScript.empty()) {
                                combinedScript += view->electrobunScript;
                            }
                            if (!view->customScript.empty()) {
                                if (!combinedScript.empty()) {
                                    combinedScript += "\n";
                                }
                                // Resolve views:// URLs to file content (matching macOS behavior)
                                if (view->customScript.substr(0, 8) == "views://") {
                                    std::string fileContent = loadViewsFile(normalizeViewsRelativePath(view->customScript));
                                    if (!fileContent.empty()) {
                                        combinedScript += fileContent;
                                    } else {
                                        std::cout << "[WebView2] Could not read custom preload script from: " << view->customScript << std::endl;
                                    }
                                } else {
                                    combinedScript += view->customScript;
                                }
                            }

                            // Only a real browser popup request may open another view.
                            // A host navigation can occur while Ctrl is still held and
                            // must never be mistaken for the original link click.
                            const HRESULT popupHook = webview->add_NewWindowRequested(
                                Callback<ICoreWebView2NewWindowRequestedEventHandler>(
                                    [capturedWebviewId, capturedHandler, owner](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) -> HRESULT {
                                        const HRESULT handled = args->put_Handled(TRUE);
                                        auto active = owner.lock();
                                        if (!active || active->isRemoved() || active->guarded() || !capturedHandler) return handled;
                                        LPWSTR uri = nullptr;
                                        if (FAILED(args->get_Uri(&uri))) return S_OK;
                                        BOOL userInitiated = FALSE;
                                        args->get_IsUserInitiated(&userInitiated);
                                        // Leave the request to WebView2's native popup. No
                                        // second navigation or URL-only event for this target.
                                        if (uri && userInitiated && active->canAcceptNativePopup() &&
                                            !active->nativePopupURL.empty() &&
                                            active->nativePopupURL == uri &&
                                            active->shouldAllowNavigationToURL(WStringToString(uri))) {
                                            CoTaskMemFree(uri);
                                            return args->put_Handled(FALSE);
                                        }
                                        winrt::Windows::Data::Json::JsonObject event;
                                        using winrt::Windows::Data::Json::JsonValue;
                                        event.SetNamedValue(L"url", JsonValue::CreateStringValue(uri ? uri : L""));
                                        CoTaskMemFree(uri);
                                        event.SetNamedValue(L"isCmdClick", JsonValue::CreateBooleanValue(
                                            userInitiated && (GetKeyState(VK_CONTROL) & 0x8000) != 0));
                                        event.SetNamedValue(L"modifierFlags", JsonValue::CreateNumberValue(0));
                                        event.SetNamedValue(L"userGesture", JsonValue::CreateBooleanValue(userInitiated != FALSE));
                                        const auto json = winrt::to_string(event.Stringify());
                                        capturedHandler(capturedWebviewId, _strdup("new-window-open"), _strdup(json.c_str()));
                                        return S_OK;
                                    }).Get(), nullptr);

                            // Ordinary navigation only applies navigation policy.
                            const HRESULT navigationHook = webview->add_NavigationStarting(
                                Callback<ICoreWebView2NavigationStartingEventHandler>(
                                    [capturedWebviewId, capturedHandler, navigation, owner](ICoreWebView2* sender, ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
                                        printf("[WebView2] NavigationStarting fired for webview %u\n", capturedWebviewId);
                                        auto current = navigation.lock();
                                        auto active = owner.lock();
                                        if (!current || !active || active->isRemoved()) return args->put_Cancel(TRUE);
                                        current->output.ticket = 0;
                                        // Read the target URL for navigation rules
                                        wchar_t* uriWStr = nullptr;
                                        args->get_Uri(&uriWStr);
                                        std::string uri;
                                        if (uriWStr) {
                                            if (!electrobun::wideToUtf8(uriWStr, uri)) {
                                                ::log("[WebView2] Navigation URI is not valid UTF-16");
                                            }
                                            CoTaskMemFree(uriWStr);
                                        }

                                        // NavigationStarting covers redirects too. The guard
                                        // cannot be replaced by updating ordinary URL rules.
                                        const bool shouldAllow = active->allowNavigation(uri);
                                        if (!shouldAllow) args->put_Cancel(TRUE);
                                        if (active->documentFilters) current->track(args, uri, false, shouldAllow);
                                        current->begin(args, uri, shouldAllow);

                                        // Fire will-navigate event with allowed status
                                        if (capturedHandler) {
                                            // Escape URL for JSON
                                            std::string escapedUrl;
                                            for (char c : uri) {
                                                switch (c) {
                                                    case '"': escapedUrl += "\\\""; break;
                                                    case '\\': escapedUrl += "\\\\"; break;
                                                    default: escapedUrl += c; break;
                                                }
                                            }
                                            std::string eventData = "{\"url\":\"" + escapedUrl + "\",\"allowed\":" +
                                                                   (shouldAllow ? "true" : "false") + "}";
                                            capturedHandler(capturedWebviewId, _strdup("will-navigate"), _strdup(eventData.c_str()));
                                        }

                                        return S_OK;
                                    }).Get(),
                                nullptr);

                            // ContentLoading identifies the navigation and distinguishes
                            // browser error pages. Keep SourceChanged for legacy events.
                            const HRESULT outputContentLoading = webview->add_ContentLoading(
                                Callback<ICoreWebView2ContentLoadingEventHandler>(
                                    [navigation](ICoreWebView2*, ICoreWebView2ContentLoadingEventArgs* args) -> HRESULT {
                                        if (auto current = navigation.lock()) current->commit(args);
                                        return S_OK;
                                    }).Get(), nullptr);
                            const HRESULT outputProcessFailed = webview->add_ProcessFailed(
                                Callback<ICoreWebView2ProcessFailedEventHandler>(
                                    [navigation, owner](ICoreWebView2*, ICoreWebView2ProcessFailedEventArgs* args) -> HRESULT {
                                        if (auto active = owner.lock(); active && active->downloads) {
                                            COREWEBVIEW2_PROCESS_FAILED_KIND kind;
                                            if (SUCCEEDED(args->get_ProcessFailedKind(&kind)) &&
                                                kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED)
                                                active->downloads->shutdown();
                                        }
                                        if (auto current = navigation.lock()) current->processFailed(args);
                                        return S_OK;
                                    }).Get(), nullptr);

                            // SourceChanged with IsNewDocument is WebView2's commit point:
                            // the main-frame URL has changed, but loading has not completed.
                            webview->add_SourceChanged(
                                Callback<ICoreWebView2SourceChangedEventHandler>(
                                    [capturedWebviewId, capturedHandler](ICoreWebView2* sender, ICoreWebView2SourceChangedEventArgs* args) -> HRESULT {
                                        BOOL isNewDocument = FALSE;
                                        if (FAILED(args->get_IsNewDocument(&isNewDocument)) || !isNewDocument) {
                                            return S_OK;
                                        }

                                        wchar_t* uriWStr = nullptr;
                                        sender->get_Source(&uriWStr);
                                        std::string uri;
                                        if (uriWStr) {
                                            if (!electrobun::wideToUtf8(uriWStr, uri)) {
                                                ::log("[WebView2] Source URI is not valid UTF-16");
                                            }
                                            CoTaskMemFree(uriWStr);
                                        }

                                        if (capturedHandler && !uri.empty()) {
                                            // Like WebKit and CEF, send the URL itself. Only will-navigate carries a decision.
                                            capturedHandler(capturedWebviewId, _strdup("did-commit-navigation"), _strdup(uri.c_str()));
                                        }

                                        return S_OK;
                                    }).Get(),
                                nullptr);

                            // Legacy did-navigate still fires only on successful navigations.
                            const HRESULT outputNavigationCompleted = webview->add_NavigationCompleted(
                                Callback<ICoreWebView2NavigationCompletedEventHandler>(
                                    [capturedWebviewId, capturedHandler, navigation](ICoreWebView2* sender, ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
                                        printf("[WebView2] NavigationCompleted fired for webview %u\n", capturedWebviewId);
                                        UINT64 navigationId = 0;
                                        auto current = navigation.lock();
                                        if (!current) return S_OK;
                                        if (FAILED(args->get_NavigationId(&navigationId))) {
                                            current->output.invalidate();
                                            return S_OK;
                                        }
                                        current->documents.erase(navigationId);
                                        if (navigationId != current->latestId) return S_OK;
                                        BOOL isSuccess = FALSE;
                                        if (FAILED(args->get_IsSuccess(&isSuccess))) {
                                            current->output.invalidate();
                                            return S_OK;
                                        }
                                        current->complete(args, isSuccess != FALSE);
                                        if (!isSuccess) return S_OK;

                                        // Get current URL
                                        wchar_t* uriWStr = nullptr;
                                        sender->get_Source(&uriWStr);
                                        std::string uri;
                                        if (uriWStr) {
                                            if (!electrobun::wideToUtf8(uriWStr, uri)) {
                                                ::log("[WebView2] Source URI is not valid UTF-16");
                                            }
                                            CoTaskMemFree(uriWStr);
                                        }

                                        // Fire did-navigate event
                                        if (capturedHandler && !uri.empty()) {
                                            // Like WebKit and CEF, send the URL itself. Only will-navigate carries a decision.
                                            capturedHandler(capturedWebviewId, _strdup("did-navigate"), _strdup(uri.c_str()));
                                        }

                                        return S_OK;
                                    }).Get(),
                                nullptr);

                            if (auto current = navigation.lock()) {
                                current->output.observing = SUCCEEDED(navigationHook) &&
                                    SUCCEEDED(outputContentLoading) && SUCCEEDED(outputNavigationCompleted) &&
                                    SUCCEEDED(outputProcessFailed);
                            }

                            if (view->allowsMenuContributions() && view->navigation->output.observing)
                                electrobun::webview2_menu::install(webview.Get(), env.Get(), owner);

                            if (!combinedScript.empty()) {
                                std::wstring wScript;
                                if (electrobun::utf8ToWide(combinedScript, wScript)) {
                                    webview->AddScriptToExecuteOnDocumentCreated(wScript.c_str(), nullptr);
                                } else {
                                    ::log("[WebView2] Refusing initial preload that is not valid UTF-8");
                                }

                                // NOTE: Do NOT re-run the preload via NavigationStarting + ExecuteScript.
                                // AddScriptToExecuteOnDocumentCreated already handles this correctly.
                                // Re-running the preload after NavigationCompleted (when queued ExecuteScript
                                // fires) would replace handlers and reset pendingRequests, breaking
                                // any in-flight internal bridge requests.

                            }

                            // A guarded view can have no preload. Intercept requests
                            // before the legacy cache, configured grants or UI. Saved
                            // profile grants can bypass this event entirely, so this
                            // is not a replacement for a fresh profile or V2 policy.
                            const HRESULT permissionHook = webview->add_PermissionRequested(
                                    Callback<ICoreWebView2PermissionRequestedEventHandler>(
                                        [owner, legacy = !combinedScript.empty()](ICoreWebView2*, ICoreWebView2PermissionRequestedEventArgs* args) -> HRESULT {
                                            auto active = owner.lock();
                                            COREWEBVIEW2_PERMISSION_KIND kind;
                                            if (!active || active->isRemoved() || FAILED(args->get_PermissionKind(&kind))) {
                                                return args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
                                            }
                                            if (active->guarded() && (kind == COREWEBVIEW2_PERMISSION_KIND_CAMERA ||
                                                kind == COREWEBVIEW2_PERMISSION_KIND_MICROPHONE ||
                                                kind == COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION)) {
                                                ComPtr<ICoreWebView2PermissionRequestedEventArgs3> extended;
                                                if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&extended)))) {
                                                    extended->put_SavesInProfile(FALSE);
                                                }
                                                return args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
                                            }
                                            if (!legacy) return S_OK;
                                            
                                            wchar_t* uriWStr = nullptr;
                                            args->get_Uri(&uriWStr);
                                            
                                            std::string uri;
                                            if (uriWStr) {
                                                if (!electrobun::wideToUtf8(uriWStr, uri)) {
                                                    ::log("[WebView2] Permission URI is not valid UTF-16");
                                                }
                                                CoTaskMemFree(uriWStr);
                                            }
                                            
                                            std::string origin = getOriginFromUrl(uri);
                                            PermissionType permType = PermissionType::OTHER;
                                            std::string permissionName = "Permission";
                                            
                                            // Determine permission type
                                            switch (kind) {
                                                case COREWEBVIEW2_PERMISSION_KIND_CAMERA:
                                                case COREWEBVIEW2_PERMISSION_KIND_MICROPHONE:
                                                    permType = PermissionType::USER_MEDIA;
                                                    permissionName = "Camera & Microphone Access";
                                                    break;
                                                case COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION:
                                                    permType = PermissionType::GEOLOCATION;
                                                    permissionName = "Location Access";
                                                    break;
                                                case COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS:
                                                    permType = PermissionType::NOTIFICATIONS;
                                                    permissionName = "Notification Permission";
                                                    break;
                                                default:
                                                    permType = PermissionType::OTHER;
                                                    permissionName = "Permission Request";
                                                    break;
                                            }
                                            
                                            printf("WebView2: %s requested for %s\n", permissionName.c_str(), origin.c_str());

                                            // Explicit developer policy takes precedence over cached user
                                            // decisions and dialogs. Do not cache this result: keeping it
                                            // kind-specific means granting camera never implicitly grants
                                            // microphone (both otherwise share the USER_MEDIA cache bucket).
                                            if (shouldAutoGrantWebView2Permission(kind)) {
                                                printf("WebView2: Auto-granting configured %s for %s\n", permissionName.c_str(), origin.c_str());
                                                args->put_State(COREWEBVIEW2_PERMISSION_STATE_ALLOW);
                                                return S_OK;
                                            }

                                            // Check cache first
                                            PermissionStatus cachedStatus = getPermissionFromCache(origin, permType);
                                            
                                            if (cachedStatus == PermissionStatus::ALLOWED) {
                                                printf("WebView2: Using cached permission: User previously allowed %s for %s\n", permissionName.c_str(), origin.c_str());
                                                args->put_State(COREWEBVIEW2_PERMISSION_STATE_ALLOW);
                                                return S_OK;
                                            } else if (cachedStatus == PermissionStatus::DENIED) {
                                                printf("WebView2: Using cached permission: User previously blocked %s for %s\n", permissionName.c_str(), origin.c_str());
                                                args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
                                                return S_OK;
                                            }
                                            
                                            // No cached permission, show dialog
                                            printf("WebView2: No cached permission found for %s, showing dialog\n", origin.c_str());
                                            
                                            std::string message = "This page wants to access ";
                                            switch (kind) {
                                                case COREWEBVIEW2_PERMISSION_KIND_CAMERA:
                                                    message += "your camera.\n\nDo you want to allow this?";
                                                    break;
                                                case COREWEBVIEW2_PERMISSION_KIND_MICROPHONE:
                                                    message += "your microphone.\n\nDo you want to allow this?";
                                                    break;
                                                case COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION:
                                                    message += "your location.\n\nDo you want to allow this?";
                                                    break;
                                                case COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS:
                                                    message += "show notifications.\n\nDo you want to allow this?";
                                                    break;
                                                default:
                                                    message += "additional permissions.\n\nDo you want to allow this?";
                                                    break;
                                            }
                                            
                                            // Show Windows message box
                                            int result = electrobun::messageBoxUtf8(
                                                nullptr,
                                                message,
                                                permissionName,
                                                MB_YESNO | MB_ICONQUESTION | MB_TOPMOST
                                            );
                                            
                                            // Handle response and cache the decision
                                            if (result == IDYES) {
                                                args->put_State(COREWEBVIEW2_PERMISSION_STATE_ALLOW);
                                                cachePermission(origin, permType, PermissionStatus::ALLOWED);
                                                printf("WebView2: User allowed %s for %s (cached)\n", permissionName.c_str(), origin.c_str());
                                            } else {
                                                args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
                                                cachePermission(origin, permType, PermissionStatus::DENIED);
                                                printf("WebView2: User blocked %s for %s (cached)\n", permissionName.c_str(), origin.c_str());
                                            }
                                            
                                            return S_OK;
                                        }).Get(),
                                    nullptr);
                                
                            // Add file dialog handlers only for custom behavior. Standard
                            // <input type="file"> dialogs remain WebView2's responsibility.
                            const HRESULT downloadHook = electrobun::installWebView2DownloadHook(
                                webview.Get(), owner, combinedScript.empty() ? nullptr : saveWebView2Download, &view->downloadToken);
                            view->hasDownloadHook = SUCCEEDED(downloadHook);
                            if (view->downloads && !view->hasDownloadHook) {
                                // Opt-in can precede asynchronous controller creation.
                                // Never replay a queued URL without its preflight.
                                view->setCreationFailed(true);
                                view->remove();
                                return E_FAIL;
                            }
                            if (FAILED(resourceHook) || FAILED(navigationHook) || FAILED(outputNavigationCompleted) ||
                                !view->ensureDocumentFilters()) {
                                view->setCreationFailed(true);
                                view->remove();
                                return E_FAIL;
                            }
                            view->popupHookFailed = FAILED(popupHook);
                            if ((view->network || !view->nativePopupURL.empty()) && view->popupHookFailed) {
                                view->setCreationFailed(true);
                                view->remove();
                                return E_FAIL;
                            }
                            if (!view->guardHooksReady(SUCCEEDED(popupHook) && SUCCEEDED(navigationHook) &&
                                    SUCCEEDED(permissionHook) && SUCCEEDED(downloadHook))) return E_FAIL;

                            // Consume once, on this UI turn. Reposting the URL here
                            // could put it behind a newer navigation.
                            if (auto request = std::exchange(view->pendingNavigation, std::nullopt)) {
                                view->navigate(*request);
                            }

                            // The resize queue can have been drained before the
                            // controller existed, or still contain an update.
                            // Preserve masks in either case and resolve geometry
                            // once more from the latest logical frame/current DPI.
                            RECT pendingFrame = {};
                            std::string pendingMasks;
                            if (view->consumePendingResize(pendingFrame, pendingMasks)) {
                                view->resize(pendingFrame, pendingMasks.c_str());
                            }
                            bounds = initialWebView2Bounds(container->GetHwnd(), view.get());
                            view->resize(bounds, view->maskJSON.c_str());
                            view->applyVisualMask();
                            container->AddAbstractView(view);
                            view->setPassthrough(view->pendingStartPassthrough);
                            ctrl->put_IsVisible(view->pendingStartTransparent ? FALSE : TRUE);
                            view->setCreationComplete(true);

                            view->observeKeyboardFocus(view, container);
                            if (view->pendingKeyboardFocus) {
                                view->pendingKeyboardFocus = false;
                                view->focus();
                                // The host can remove the view from its focus callback.
                                if (!isCurrentWebView2Container(view.get(), container)) return S_OK;
                            }

                            // Store WebView2View in global map for JavaScript execution
                            HWND containerHwnd = container->GetHwnd();
                            g_webview2Views[containerHwnd] = view.get();

                            // The user may have activated the host before this
                            // asynchronous controller existed. Never steal from
                            // another window or an already-focused sibling.
                            container->RestoreFocusIfNeeded();


                            return S_OK;
                        });

                const auto held = g_webview2TestHeldControllers.find(view->webviewId);
                if (held != g_webview2TestHeldControllers.end()) {
                    ComPtr<ICoreWebView2Environment> environment(env);
                    held->second = [view, container, targetHwnd, environment, controllerCompletedHandler]() {
                        if (!isCurrentWebView2Container(view.get(), container)) return;
                        const HRESULT hr = environment->CreateCoreWebView2Controller(
                            targetHwnd, controllerCompletedHandler.Get());
                        if (FAILED(hr)) view->setCreationFailed(true);
                    };
                    return S_OK;
                }
                return env->CreateCoreWebView2Controller(targetHwnd, controllerCompletedHandler.Get());
            });
        
        
        
        // Create WebView2 environment with custom scheme support
        try {
            auto options = createWebView2EnvironmentOptions(view->network, partitionStr);
            if (!options) {
                view->setCreationFailed(true);
                return;
            }

            // Create user data folder path based on partition
            // Build path with identifier/channel structure (consistent with CLI and updater)
            std::wstring userDataFolder;
            const std::wstring localAppData =
                electrobun::getEnvironmentVariableWide(L"LOCALAPPDATA");
            if (!localAppData.empty()) {
                std::wstring identifier;
                std::wstring channel;
                std::wstring partition;
                if (electrobun::utf8ToWide(g_electrobunIdentifier, identifier) &&
                    electrobun::utf8ToWide(g_electrobunChannel, channel) &&
                    electrobun::utf8ToWide(partitionStr, partition)) {
                    userDataFolder = electrobun::buildWebView2UserDataPath(
                        localAppData,
                        identifier,
                        channel,
                        partition,
                        view->webviewId);
                    // Legacy ephemeral directories use a numeric view ID alone.
                    // Never share one with a configured profile of another name.
                    if (view->network && !partition.starts_with(L"persist:"))
                        userDataFolder += L"-network-" + partition;
                    if (!electrobun::canPersistWebView2UserDataPath(userDataFolder)) {
                        ::log("ERROR: WebView2 profile path leaves insufficient room for Chromium's atomic preference writes");
                        view->setCreationFailed(true);
                        return;
                    }
                    SHCreateDirectoryExW(
                        nullptr, userDataFolder.c_str(), nullptr);
                } else {
                    ::log("ERROR: WebView2 profile path contains invalid UTF-8");
                }
            }

            if (view->network) {
                if (userDataFolder.empty()) {
                    view->setCreationFailed(true);
                    return;
                }
                view->networkFolder = userDataFolder;
            }
            // Use partition-specific user data folder (nullptr if empty for default behavior)
            LPCWSTR userDataFolderPtr = userDataFolder.empty() ? nullptr : userDataFolder.c_str();

            HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(bundledWebView2Folder(), userDataFolderPtr, options.Get(), environmentCompletedHandler.Get());
            
            
            if (FAILED(hr)) {
                char errorMsg[256];
                sprintf_s(errorMsg, "ERROR: CreateCoreWebView2EnvironmentWithOptions failed with HRESULT: 0x%08X", hr);
                ::log(errorMsg);
                view->setCreationFailed(true);
            } else {
                // ::log("[WebView2] CreateCoreWebView2EnvironmentWithOptions succeeded");
            }
        } catch (const std::exception& e) {
            std::cout << "[WebView2] Exception in WebView2 creation: " << e.what() << std::endl;
        } catch (...) {
            std::cout << "[WebView2] Unknown exception in WebView2 creation" << std::endl;
        }
    });
    
    return view;
}

// Utility function for creating CEF request contexts with partition support
// Platform implementation for partition_context.h — builds the on-disk
// cache_path for a persistent partition under %LOCALAPPDATA%, creating any
// missing parent directories. Returns "" when a safe persistent path cannot
// be built, which makes the caller fail closed instead of merging storage.
namespace electrobun {
std::string buildAndEnsurePartitionCachePath(const std::string& partitionName) {
    const std::wstring localAppData =
        getEnvironmentVariableWide(L"LOCALAPPDATA");
    if (localAppData.empty()) {
        printf("ERROR CEF: LOCALAPPDATA not found for partition '%s'\n", partitionName.c_str());
        return "";
    }

    std::wstring identifier;
    std::wstring channel;
    const auto partition =
        buildWindowsCEFPartitionDirectoryName(partitionName);
    if (!partition) {
        printf("ERROR CEF: persistent partition name is not supported on Windows\n");
        return "";
    }
    if (!utf8ToWide(g_electrobunIdentifier, identifier) ||
        !utf8ToWide(g_electrobunChannel, channel)) {
        printf("ERROR CEF: invalid UTF-8 in partition cache path\n");
        return "";
    }

    const std::wstring cachePath = buildCEFPartitionPath(
        localAppData, identifier, channel, windowsCefDirectory(), *partition, L'\\');
    const int createResult =
        SHCreateDirectoryExW(nullptr, cachePath.c_str(), nullptr);
    if (createResult != ERROR_SUCCESS &&
        createResult != ERROR_ALREADY_EXISTS &&
        createResult != ERROR_FILE_EXISTS) {
        printf(
            "ERROR CEF: failed to create persistent partition directory (%d)\n",
            createResult);
        return "";
    }

    const DWORD attributes = GetFileAttributesW(cachePath.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES ||
        (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        printf("ERROR CEF: persistent partition path is not a directory\n");
        return "";
    }

    // partition_context.h accepts UTF-8 at the CEF boundary. Keep all Windows
    // filesystem work above in UTF-16 and convert exactly once here.
    std::string utf8CachePath;
    if (!wideToUtf8(cachePath, utf8CachePath)) {
        printf("ERROR CEF: failed to encode partition cache path as UTF-8\n");
        return "";
    }
    return utf8CachePath;
}
} // namespace electrobun

static CefRefPtr<ElectrobunSchemeHandlerFactory> g_partitionSchemeFactory;

CefRefPtr<CefRequestContext> CreateRequestContextForPartition(const char* partitionIdentifier,
                                                               uint32_t webviewId) {
    if (!g_partitionSchemeFactory) {
        g_partitionSchemeFactory = new ElectrobunSchemeHandlerFactory();
    }
    return electrobun::getOrCreateRequestContextForPartition(
        partitionIdentifier,
        webviewId,
        g_partitionSchemeFactory);
}

static void beginCEFShutdownOnMainThread() {
    if (g_cefShutdownStartedOnUI) {
        quitCEFMessageLoopWhenDrained();
        return;
    }
    g_cefShutdownStartedOnUI = true;

    // No background DevTools fetch may retain a client or enqueue new CEF work
    // once browser teardown begins.
    joinRemoteDevToolsThreads();

    std::vector<CefRefPtr<CefBrowser>> browsers;
    browsers.reserve(g_cefBrowsers.size());
    for (const auto& [browserId, browser] : g_cefBrowsers) {
        (void)browserId;
        if (browser) {
            browsers.push_back(browser);
        }
    }

    if (!browsers.empty() || g_pendingCefBrowserCreations.load() != 0) {
        const HWND pumpWindow = g_cefPump.window();
        if (pumpWindow) {
            SetTimer(
                pumpWindow,
                CEF_SHUTDOWN_TIMER_ID,
                CEF_SHUTDOWN_TIMEOUT_MS,
                nullptr);
        }
    }

    // Force-close is appropriate during application shutdown: beforeunload
    // handlers must not keep the native event-loop thread alive indefinitely.
    // OnBeforeClose removes each browser from g_cefBrowsers and posts WM_QUIT
    // only after the final browser has completed CEF teardown.
    for (const auto& browser : browsers) {
        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (host) {
            host->CloseBrowser(true);
        }
    }

    quitCEFMessageLoopWhenDrained();
}

static bool drainCEFForShutdownOnMainThread(int timeoutMs) {
    beginCEFShutdownOnMainThread();
    if (g_cefShutdownTimedOut.load()) {
        return false;
    }
    const auto deadline = std::chrono::steady_clock::now() +
        std::chrono::milliseconds(timeoutMs);

    while ((!g_cefBrowsers.empty() ||
            g_pendingCefBrowserCreations.load() != 0) &&
           std::chrono::steady_clock::now() < deadline) {
        runCEFMessagePump();

        MSG message;
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            if (message.message == WM_QUIT) {
                continue;
            }
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        Sleep(1);
    }

    return g_cefBrowsers.empty() &&
        g_pendingCefBrowserCreations.load() == 0 &&
        !g_cefShutdownTimedOut.load();
}

static void releaseCEFReferencesBeforeShutdown() {
    // A failed asynchronous creation can be retained by the FFI owner without
    // ever reaching a ContainerView. Release every retained CEF view as well as
    // the container-owned views so no CefRefPtr survives CefShutdown.
    std::vector<std::shared_ptr<CEFView>> retainedCefViews;
    {
        std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
        for (const auto& [webviewId, view] : g_retainedAbstractViews) {
            (void)webviewId;
            if (auto cefView = std::dynamic_pointer_cast<CEFView>(view)) {
                retainedCefViews.push_back(std::move(cefView));
            }
        }
    }
    for (const auto& cefView : retainedCefViews) {
        cefView->ReleaseCEFReferencesForShutdown();
    }

    for (const auto& [window, container] : g_containerViews) {
        (void)window;
        if (container) {
            container->ReleaseCEFReferencesForShutdown();
        }
    }

    g_cefViews.clear();
    g_cefClients.clear();
    g_cefBrowsers.clear();
    {
        std::lock_guard<std::mutex> lock(
            electrobun::partitionContextMutex_());
        electrobun::partitionContextMap_().clear();
    }
    g_partitionSchemeFactory = nullptr;
    g_cef_app = nullptr;
}

// Internal factory method for creating CEF instances
static std::shared_ptr<CEFView> createCEFView(uint32_t webviewId,
                                       HWND hwnd,
                                       const char *url,
                                       double x, double y,
                                       double width, double height,
                                       bool autoResize,
                                       const char *partitionIdentifier,
                                       DecideNavigationCallback navigationCallback,
                                       WebviewEventHandler webviewEventHandler,
                                       HandlePostMessage eventBridgeHandler,
                                       HandlePostMessage bunBridgeHandler,
                                       HandlePostMessage internalBridgeHandler,
                                       const char *electrobunPreloadScript,
                                       const char *customPreloadScript,
                                       bool startTransparent,
                                       bool startPassthrough,
                                       bool transparent,
                                       bool sandbox,
                                       AllowedProtocols policy) {
    
    auto view = std::make_shared<CEFView>(webviewId);
    if (g_eventLoopStopping.load()) {
        view->setCreationFailed(true);
        return view;
    }
    view->hwnd = hwnd;
    view->parentWindow = hwnd;
    view->fullSize = autoResize;
    view->pendingStartTransparent = startTransparent;
    view->pendingStartPassthrough = startPassthrough;
    view->setLogicalFrame(x, y, width, height);
    
    // Initialize CEF on main thread
    bool cefInitResult = MainThreadDispatcher::dispatch_sync([=]() -> bool {
        return initCEF();
    });
    
    if (!cefInitResult) {
        ::log("ERROR: Failed to initialize CEF");
        view->setCreationFailed(true);
        return view;
    }
    
    // CEF browser creation logic
    MainThreadDispatcher::dispatch_sync([=]() {
        if (g_eventLoopStopping.load()) {
            view->setCreationFailed(true);
            return;
        }
        auto container = GetOrCreateContainer(hwnd);
        if (!container) {
            ::log("ERROR: Failed to create container");
            view->setCreationFailed(true);
            return;
        }
        
        // Create CEF browser info
        CefWindowInfo windowInfo;
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        const RECT physicalBounds = electrobun::logicalToPhysicalRect(
            x,
            y,
            width,
            height,
            electrobun::windowsDpiForWindow(hwnd));
        CefRect cefBounds(
            physicalBounds.left,
            physicalBounds.top,
            physicalBounds.right - physicalBounds.left,
            physicalBounds.bottom - physicalBounds.top);

        CefBrowserSettings browserSettings;
        // Note: web_security setting for CEF would need correct API

        // Set transparent background if requested
        if (transparent) {
            // CEF uses ARGB format: 0x00000000 = fully transparent
            browserSettings.background_color = 0;
        }

        // Create CEF client with bridge handlers
        if (!transparent) view->cefOutput = std::make_shared<CefWebviewOutput>();
        auto client = new ElectrobunCefClient(webviewId, eventBridgeHandler, bunBridgeHandler,
                                              internalBridgeHandler, sandbox, view->cefOutput);

        // Configure OSR mode for transparent windows
        if (transparent) {
            int osrWidthPixels = physicalBounds.right - physicalBounds.left;
            int osrHeightPixels = physicalBounds.bottom - physicalBounds.top;
            if (autoResize) {
                RECT clientBounds = {};
                if (GetClientRect(hwnd, &clientBounds)) {
                    osrWidthPixels = clientBounds.right - clientBounds.left;
                    osrHeightPixels = clientBounds.bottom - clientBounds.top;
                }
            }

            // Enable OSR mode
            client->EnableOSR(osrWidthPixels, osrHeightPixels);

            // Create OSR window for rendering
            // For OSR, the window should fill the parent window's client area (0, 0)
            OSRWindow* osrWindow = new OSRWindow(
                hwnd, 0, 0, osrWidthPixels, osrHeightPixels);
            view->setOSRWindow(osrWindow);
            client->SetOSRWindow(osrWindow);

            // Use windowless (off-screen) rendering
            windowInfo.SetAsWindowless(hwnd);
        } else {
            // Use windowed mode
            windowInfo.SetAsChild(container->GetHwnd(), cefBounds);
        }
        
        // Set up preload scripts
        if (electrobunPreloadScript && strlen(electrobunPreloadScript) > 0) {
            client->AddPreloadScript(std::string(electrobunPreloadScript));
        }
        if (customPreloadScript && strlen(customPreloadScript) > 0) {
            client->UpdateCustomPreloadScript(std::string(customPreloadScript));
        }
        
        // Set the webview event handler for ctrl+click handling
        client->SetWebviewEventHandler(webviewEventHandler);

        // Set the abstract view pointer for navigation rules
        client->SetAbstractView(view.get());

        view->setClient(client);

        // Set up load-end callback for deferred transparency/passthrough
        // application. Use a weak reference because browser close can outlive
        // removal of the app-owned view.
        std::weak_ptr<CEFView> weakView = view;
        client->SetLoadEndCallback([weakView]() {
            auto readyView = weakView.lock();
            if (!readyView) return;

            if (readyView->pendingStartTransparent) {
                readyView->setTransparent(true);
            }
            if (readyView->pendingStartPassthrough) {
                readyView->setPassthrough(true);
                readyView->pendingStartPassthrough = false;
            }
            // Re-apply passthrough if it was already set (in case navigation
            // reset it).
            if (readyView->isMousePassthroughEnabled &&
                !readyView->pendingStartPassthrough) {
                readyView->setPassthrough(true);
            }
        });

        // Create request context for partition isolation
        CefRefPtr<CefRequestContext> requestContext = CreateRequestContextForPartition(
            partitionIdentifier,
            webviewId
        );
        if (!requestContext) {
            ::log("ERROR: Failed to initialize the CEF request context");
            client->PrepareForBrowserClose();
            view->setClient(nullptr);
            view->setCreationFailed(true);
            return;
        }

        // Pass sandbox flag to renderer process via extra_info
        CefRefPtr<CefDictionaryValue> extra_info = CefDictionaryValue::Create();
        extra_info->SetBool("sandbox", sandbox);

        // Install app-owned state before requesting creation. CreateBrowser is
        // intentionally asynchronous: CEF may need to initialize a newly
        // created named request context, and manually pumping that initialization
        // from this synchronous FFI call re-enters Bun before initWebview has
        // returned and installed the native view pointer.
        const HWND containerHwnd = container->GetHwnd();
        const HWND mapKey = transparent ? hwnd : containerHwnd;
        const RECT initialBounds = physicalBounds;
        view->visualBounds = initialBounds;
        container->AddAbstractView(view);

        g_cefClients[mapKey] = client;
        g_cefViews[mapKey] = view.get();

        if (url && url[0] != '\0') {
            view->loadURL(url);
        }

        ElectrobunCefClient* clientPtr = client;
        client->SetBrowserCreatedCallback(
            [weakView, clientPtr, mapKey, transparent, container](
                CefRefPtr<CefBrowser> browser) {
                auto readyView = weakView.lock();
                if (!readyView ||
                    readyView->getClient().get() != clientPtr ||
                    g_eventLoopStopping.load()) {
                    closeCreatedCEFBrowser(browser);
                    return;
                }
                const auto currentContainer = g_containerViews.find(readyView->parentWindow);
                if (currentContainer == g_containerViews.end() ||
                    currentContainer->second.get() != container) {
                    closeCreatedCEFBrowser(browser);
                    return;
                }

                if (!browserAssets.publish(browser->GetIdentifier(), readyView->assetOwner)) {
                    closeCreatedCEFBrowser(browser);
                    return;
                }
                if (!transparent && traceWindowsRenderers()) {
                    traceRendererWindow("CEF", readyView->webviewId, browser->GetHost()->GetWindowHandle());
                }
                SetBrowserOnClient(clientPtr, browser);
                readyView->setBrowser(browser);

                printf(
                    "CEF: Registered view with hwnd=%p (transparent=%d)\n",
                    mapKey,
                    transparent);

                // A resize may already have drained while browser was null, or
                // still be queued. Reconcile both, then rasterize the canonical
                // frame at the current DPI rather than replaying stale bounds.
                RECT bounds = readyView->visualBounds;
                std::string pendingMasks;
                if (readyView->consumePendingResize(bounds, pendingMasks)) {
                    readyView->resize(bounds, pendingMasks.c_str());
                }
                if (readyView->fullSize) {
                    GetClientRect(container->GetHwnd(), &bounds);
                } else {
                    readyView->physicalFrameForDpi(readyView->parentDpi(), bounds);
                }
                readyView->resize(bounds, readyView->maskJSON.c_str());
                // The saved mask may compare equal, but this native HWND has
                // never received a region before.
                readyView->applyVisualMask();
                if (readyView->pendingStartTransparent) {
                    readyView->setTransparent(true);
                }
                if (readyView->pendingStartPassthrough) {
                    readyView->setPassthrough(true);
                }
                // AddAbstractView ran before CEF had a child HWND. Restore all
                // siblings in request order, including a host completing last.
                container->RestoreNativeViewOrder();
            });

        const auto startCreation = [weakView, client = CefRefPtr<ElectrobunCefClient>(client),
                                    windowInfo, browserSettings, extra_info, requestContext, mapKey]() {
            const auto owner = weakView.lock();
            if (!owner || owner->getClient().get() != client.get() || g_eventLoopStopping.load()) return;
            client->MarkInitialBrowserCreationPending();
            const bool browserCreationStarted = CefBrowserHost::CreateBrowser(
                windowInfo, client, "about:blank", browserSettings, extra_info, requestContext);
            if (!browserCreationStarted) {
                client->ResolveInitialBrowserCreationPending();
                client->PrepareForBrowserClose();
                owner->setClient(nullptr);
                owner->assetOwner->retire();
                owner->setCreationFailed(true);
                if (auto it = g_cefViews.find(mapKey);
                    it != g_cefViews.end() && it->second == owner.get()) {
                    g_cefViews.erase(it);
                }
                if (auto it = g_cefClients.find(mapKey);
                    it != g_cefClients.end() && it->second.get() == client.get()) {
                    g_cefClients.erase(it);
                }
                ::log("ERROR: CefBrowserHost::CreateBrowser returned false");
                quitCEFMessageLoopWhenDrained();
            }
        };
        // Publish the owner before scheduling creation. CEF can complete
        // on this thread before the FFI caller resumes.
        view->assetOwner = std::make_shared<electrobun::CefAssetOwner>(
            webviewId, policy.views, policy.appData);
        retainAbstractView(view);
        if (g_cefTestHoldNextCreation) {
            g_cefTestHoldNextCreation = false;
            g_cefTestHeldCreations.emplace(webviewId, startCreation);
        } else {
            startCreation();
        }
    });

    return view;
}

// Console control handler for graceful shutdown
BOOL WINAPI ConsoleControlHandler(DWORD dwCtrlType) {
    switch (dwCtrlType) {
        case CTRL_C_EVENT:
        case CTRL_BREAK_EVENT:
        case CTRL_CLOSE_EVENT:
        case CTRL_LOGOFF_EVENT:
        case CTRL_SHUTDOWN_EVENT:
            std::cout << "[shutdown] Received console shutdown signal" << std::endl;

            if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
                // Route through bun's quit sequence for proper beforeQuit handling
                g_quitRequestedHandler();
                // Wait for orderly shutdown (Windows gives ~5s for CTRL_CLOSE_EVENT)
                int waited = 0;
                while (!g_shutdownComplete.load() && waited < 4000) {
                    Sleep(10);
                    waited += 10;
                }
            } else {
                // Fallback: direct shutdown - post WM_QUIT to exit the message loop
                if (g_mainThreadId != 0) {
                    PostThreadMessage(g_mainThreadId, WM_QUIT, 0, 0);
                }
            }
            return TRUE;
        default:
            return FALSE;
    }
}

extern "C" {

// The JS host must publish the dispatcher before spawning its app worker.
// An HWND created inline on a worker cannot receive synchronous messages
// from the UI thread while that worker is waiting for dispatch_sync.
ELECTROBUN_EXPORT bool prepareMainThreadDispatcher() {
    static std::once_flag once;
    std::call_once(once, [] {
        configurePerMonitorDpiAwareness();
        WNDCLASSW wc = {};
        wc.lpfnWndProc = MessageWindowProc;
        wc.hInstance = g_hInstanceDll;
        wc.lpszClassName = L"MessageWindowClass";
        if (!RegisterClassW(&wc)) {
            WNDCLASSW existing = {};
            if (GetLastError() != ERROR_CLASS_ALREADY_EXISTS ||
                !GetClassInfoW(wc.hInstance, wc.lpszClassName, &existing) ||
                existing.lpfnWndProc != wc.lpfnWndProc) return;
        }
        const HWND window = CreateWindowW(wc.lpszClassName, L"", 0, 0, 0, 0, 0,
                                          HWND_MESSAGE, nullptr, wc.hInstance, nullptr);
        if (!window) return;
        g_saveAs.initialize(window);
        MainThreadDispatcher::initialize(window);
    });
    return MainThreadDispatcher::message_window() && MainThreadDispatcher::is_main_thread();
}

ELECTROBUN_EXPORT void startEventLoop(const char* identifier, const char* name, const char* channel) {
    // Native SDKs may enter the loop directly, without the JS bootstrap.
    if (!prepareMainThreadDispatcher()) {
        std::cerr << "Could not initialize the Windows UI dispatcher on the event loop thread" << std::endl;
        _exit(EXIT_FAILURE);
    }

    // Store identifier, name, and channel globally for use in CEF initialization
    if (identifier && identifier[0]) {
        g_electrobunIdentifier = std::string(identifier);
    }
    if (name && name[0]) {
        g_electrobunName = std::string(name);
    }
    if (channel && channel[0]) {
        g_electrobunChannel = std::string(channel);
    }

    // Packaged apps receive their shell identity from the MSIX manifest.
    UINT32 packageLength = 0;
    if (g_electrobunChannel != "dev" &&
        GetCurrentPackageFullName(&packageLength, nullptr) == APPMODEL_ERROR_NO_PACKAGE &&
        electrobun_app_id(g_electrobunIdentifier.c_str(), g_electrobunChannel.c_str(), g_shellAppId)) {
        SetCurrentProcessExplicitAppUserModelID(g_shellAppId);
    }
    loadWebView2PermissionPolicy();

    // Set up console control handler for graceful shutdown on Ctrl+C
    if (!SetConsoleCtrlHandler(ConsoleControlHandler, TRUE)) {
        std::cout << "[CEF] Warning: Failed to set console control handler" << std::endl;
    }
    
    // Initialize CEF if available
    if (isCEFAvailable()) {
        if (initCEF()) {
            // With external_message_pump=true, CefDoMessageLoopWork does NOT
            // internally pump Windows messages. This prevents CEF from stealing
            // WebView2 messages while still processing CEF work on a timer.
            //
            // Immediate work is posted. Explicit delays are one-shot and
            // separate from the baseline, which also services browser teardown.
            WNDCLASSW cefPumpWc = {0};
            cefPumpWc.lpfnWndProc = [](HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) -> LRESULT {
                if (msg == WM_TIMER && wParam == CEF_SHUTDOWN_TIMER_ID) {
                    KillTimer(hwnd, CEF_SHUTDOWN_TIMER_ID);
                    if (g_eventLoopStopping.load() &&
                        (!g_cefBrowsers.empty() ||
                         g_pendingCefBrowserCreations.load() != 0)) {
                        g_cefShutdownTimedOut.store(true);
                        std::cerr
                            << "[CEF] Timed out waiting for browser teardown"
                            << std::endl;
                        PostQuitMessage(0);
                    }
                    return 0;
                }
                if (msg == WM_NCDESTROY) g_cefPump.detach(hwnd);
                if (msg == electrobun::WindowsCefPump::message || msg == WM_TIMER) {
                    if ((msg == WM_TIMER && wParam == 2) || g_cefPump.take(hwnd, msg, wParam))
                        runCEFMessagePump();
                    return 0;
                }
                return DefWindowProcW(hwnd, msg, wParam, lParam);
            };
            cefPumpWc.hInstance = g_hInstanceDll;
            cefPumpWc.lpszClassName = L"CefPumpWindowClass";
            RegisterClassW(&cefPumpWc);
            const HWND cefPumpWindow = CreateWindowW(
                L"CefPumpWindowClass", L"", 0, 0, 0, 0, 0,
                HWND_MESSAGE, NULL, g_hInstanceDll, NULL);
            g_cefPump.attach(cefPumpWindow);

            // Baseline timer ensures CEF always gets serviced even if
            // OnScheduleMessagePumpWork misses a beat. A null HWND would
            // create a thread timer with no pump window to dispatch it.
            if (cefPumpWindow) SetTimer(cefPumpWindow, 2, 16, nullptr);

            // Kick off initial CEF work
            runCEFMessagePump();

            // Standard Windows message loop
            MSG msg;
            while (GetMessageW(&msg, NULL, 0, 0)) {
                uiLogInputDispatch(msg);
                if (g_hAccelTable && TranslateAcceleratorW(msg.hwnd, g_hAccelTable, &msg)) {
                    continue;
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            // Clean up after shutdown
            std::cout << "[CEF] CEF message loop ended, performing cleanup..." << std::endl;
            const bool browsersDrained =
                drainCEFForShutdownOnMainThread(CEF_SHUTDOWN_TIMEOUT_MS);

            if (const HWND pumpWindow = g_cefPump.window()) {
                g_cefPump.detach(pumpWindow);
                KillTimer(pumpWindow, 2);
                KillTimer(pumpWindow, CEF_SHUTDOWN_TIMER_ID);
                DestroyWindow(pumpWindow);
            }

            if (browsersDrained) {
                releaseCEFReferencesBeforeShutdown();
                std::cout << "[CEF] Calling CefShutdown" << std::endl;
                CefShutdown();
                std::cout << "[CEF] CefShutdown complete" << std::endl;
                g_cef_initialized.store(false);
            } else {
                std::cerr << "[CEF] Timed out waiting for OnBeforeClose; "
                             "skipping CefShutdown before forced process exit"
                          << std::endl;
            }
        } else {
            // Fall back to Windows message loop if CEF init fails
            MSG msg;
            while (GetMessageW(&msg, NULL, 0, 0)) {
                uiLogInputDispatch(msg);
                // Check for menu accelerators first
                if (g_hAccelTable && TranslateAcceleratorW(msg.hwnd, g_hAccelTable, &msg)) {
                    continue;
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    } else {
        // Use Windows message loop if CEF is not available
        MSG msg;
        while (GetMessageW(&msg, NULL, 0, 0)) {
            uiLogInputDispatch(msg);
            // Check for menu accelerators first
            if (g_hAccelTable && TranslateAcceleratorW(msg.hwnd, g_hAccelTable, &msg)) {
                continue;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    stopWgpuCube();
    g_saveAs.shutdown();
    appearanceObserver.set(g_hInstanceDll, nullptr);
    powerObserver.set(g_hInstanceDll, nullptr);
    displayObserver.set(g_hInstanceDll, nullptr);
    trayParser.shutdown();
    g_hotkeys.join();
    g_shutdownComplete.store(true);
}


static void closeWebView2ViewsOnMainThread() {
    electrobun::OfflineWebView2Sessions::current().shutdown();
    // The native owner and event handlers retain controllers until process
    // exit. WebView2 documents explicit Close to release resources and break
    // controller/event-handler reference cycles before the message loop ends.
    std::vector<std::shared_ptr<WebView2View>> views;
    {
        std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
        for (const auto& [webviewId, view] : g_retainedAbstractViews) {
            (void)webviewId;
            if (auto webview = std::dynamic_pointer_cast<WebView2View>(view)) {
                views.push_back(std::move(webview));
            }
        }
    }
    for (const auto& view : views) {
        g_pendingResizeQueue.remove(view.get());
        view->remove();
    }
}

ELECTROBUN_EXPORT void stopEventLoop() {
    if (g_eventLoopStopping.exchange(true)) {
        return;
    }

    CefWebviewOutput::stop();
    g_hotkeys.stop();
    std::cout << "[stopEventLoop] Initiating clean event loop exit" << std::endl;

    if (isCEFAvailable() && g_cef_initialized.load()) {
        MainThreadDispatcher::dispatch_async([]() {
            // An app can contain WebView2 views even when CEF is available.
            stopWgpuCube();
            g_saveAs.shutdown();
            closeWebView2ViewsOnMainThread();
            beginCEFShutdownOnMainThread();
        });
    } else {
        MainThreadDispatcher::dispatch_async([]() {
            stopWgpuCube();
            g_saveAs.shutdown();
            closeWebView2ViewsOnMainThread();
            if (g_mainThreadId != 0) {
                PostThreadMessage(g_mainThreadId, WM_QUIT, 0, 0);
            }
        });
    }
}

ELECTROBUN_EXPORT void killApp() {
    // Deprecated - delegates to stopEventLoop for backward compatibility
    stopEventLoop();
}

ELECTROBUN_EXPORT void waitForShutdownComplete(int timeoutMs) {
    const int effectiveTimeoutMs = g_cef_initialized.load()
        ? (std::max)(timeoutMs, CEF_GRACEFUL_SHUTDOWN_WAIT_MS)
        : timeoutMs;
    int waited = 0;
    while (!g_shutdownComplete.load() && waited < effectiveTimeoutMs) {
        Sleep(10);
        waited += 10;
    }
}

ELECTROBUN_EXPORT void forceExit(int code) {
    _exit(code);
}

ELECTROBUN_EXPORT void setQuitRequestedHandler(QuitRequestedHandler handler) {
    g_quitRequestedHandler = handler;
}

ELECTROBUN_EXPORT void shutdownApplication() {
    // Deprecated - use stopEventLoop() instead
    stopEventLoop();
}

ELECTROBUN_EXPORT void setNextWebviewFlags(bool startTransparent, bool startPassthrough) {
    electrobun::nextWebviewInit.startTransparent = startTransparent;
    electrobun::nextWebviewInit.startPassthrough = startPassthrough;
}

ELECTROBUN_EXPORT void setNextWebviewAllowedProtocols(bool allowViews, bool allowAppData) {
    electrobun::nextWebviewInit.views = allowViews;
    electrobun::nextWebviewInit.appData = allowAppData;
}

// Clean, elegant initWebview function - Windows version matching Mac pattern
ELECTROBUN_EXPORT AbstractView* initWebview(uint32_t webviewId,
                         NSWindow *window,  // Actually HWND on Windows
                         const char *renderer,
                         const char *url,
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         const char *partitionIdentifier,
                         DecideNavigationCallback navigationCallback,
                         WebviewEventHandler webviewEventHandler,
                         HandlePostMessage eventBridgeHandler,
                         HandlePostMessage bunBridgeHandler,
                         HandlePostMessage internalBridgeHandler,
                         const char *electrobunPreloadScript,
                         const char *customPreloadScript,
                         const char *viewsRoot,
                         bool transparent,
                         bool sandbox) {

    const auto options = electrobun::takeWebviewInit();
    const bool startTransparent = options.startTransparent;
    const bool startPassthrough = options.startPassthrough;
    const AllowedProtocols allowedProtocols{options.views, options.appData};
    if (renderer && strcmp(renderer, "cef") == 0 && partitionIdentifier &&
        networkProfiles.begin(partitionIdentifier)) return nullptr;

    // Serialize webview creation to avoid CEF/WebView2 conflicts
    std::lock_guard<std::mutex> lock(g_webviewCreationMutex);


    HWND hwnd = reinterpret_cast<HWND>(window);

    // Factory pattern - choose implementation based on renderer
    AbstractView* view = nullptr;

    if (renderer && strcmp(renderer, "cef") == 0 && isCEFAvailable()) {
        auto cefView = createCEFView(webviewId, hwnd, url, x, y, width, height, autoResize,
                                    partitionIdentifier, navigationCallback, webviewEventHandler,
                                    eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                                    electrobunPreloadScript, customPreloadScript,
                                    startTransparent, startPassthrough,
                                    transparent, sandbox, allowedProtocols);
        // Keep the existing failed-view handle contract for failures before
        // registration, but never grant it access to assets.
        if (!cefView->assetOwner) retainAbstractView(cefView);
        view = cefView.get();
    } else {
        {
            std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
            g_allowedProtocols[webviewId] = allowedProtocols;
        }
        auto webview2View = createWebView2View(webviewId, hwnd, url, x, y, width, height, autoResize,
                                              partitionIdentifier, navigationCallback, webviewEventHandler,
                                              eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                                              electrobunPreloadScript, customPreloadScript,
                                              startTransparent, startPassthrough,
                                              transparent, sandbox);
        view = webview2View.get();
    }

    // Note: Object lifetime is managed by the ContainerView which holds shared_ptr references
    // The factories add the views to containers, so they remain alive after this function returns

    if (!view) {
        std::lock_guard<std::mutex> protocolsLock(g_allowedProtocolsMutex);
        g_allowedProtocols.erase(webviewId);
    }
    return view;

}

ELECTROBUN_EXPORT AbstractView* initWGPUView(uint32_t webviewId,
                         NSWindow *window,  // Actually HWND on Windows
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         bool startTransparent,
                         bool startPassthrough) {

    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) {
        ::log("ERROR: initWGPUView called with invalid window handle");
        return nullptr;
    }

    auto view = std::make_shared<WGPUView>(webviewId);
    view->self = view;
    view->parentWindow = hwnd;
    view->fullSize = autoResize;
    view->setLogicalFrame(x, y, width, height);

    // Create both container and WGPUView child on the main thread to avoid
    // cross-thread child window deadlock (container on FFI thread + child on
    // main thread would deadlock because CreateWindowExW sends messages to
    // the parent's thread which is blocked on dispatch_sync).
    ContainerView* container = nullptr;
    bool initialized = false;
    MainThreadDispatcher::dispatch_sync([&container, &initialized, view, hwnd, x, y, width, height, startTransparent, startPassthrough]() {
        const auto* parent = appWindowData(hwnd);
        if (g_eventLoopStopping.load() || (parent && parent->closing)) return;
        // Get or create container on main thread
        container = GetOrCreateContainer(hwnd);
        if (!container) {
            ::log("ERROR: Failed to create container for WGPUView");
            return;
        }

        HWND containerHwnd = container->GetHwnd();
        if (!IsWindow(containerHwnd)) {
            ::log("ERROR: Container window handle invalid for WGPUView");
            return;
        }

        RECT physicalBounds = electrobun::logicalToPhysicalRect(
            x,
            y,
            width,
            height,
            electrobun::windowsDpiForWindow(hwnd));
        if (view->fullSize) {
            // The public window frame includes Win32 non-client chrome. A
            // full-size WGPU view fills the drawable client area instead.
            GetClientRect(containerHwnd, &physicalBounds);
        }
        view->hwnd = CreateWindowExW(
            0,
            L"STATIC",
            L"",
            WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
            physicalBounds.left,
            physicalBounds.top,
            physicalBounds.right - physicalBounds.left,
            physicalBounds.bottom - physicalBounds.top,
            containerHwnd,
            NULL,
            GetModuleHandle(NULL),
            NULL
        );

        if (!view->hwnd) {
            ::log("ERROR: Failed to create WGPUView child window");
            return;
        }

        view->visualBounds = physicalBounds;

        if (startTransparent) {
            view->setTransparent(true);
        }
        if (startPassthrough) {
            view->setPassthrough(true);
        }

        // ContainerView and its child list belong to the Windows UI thread.
        // Register the view here as part of the same operation that creates
        // its HWND so message handling and z-order updates cannot race the
        // Cottontail/FFI thread.
        const auto previous = retainWGPUView(view);
        container->AddAbstractView(view);
        if (previous && previous != view) retireWGPUView(previous);
        // Teardown can reenter creation or close the parent.
        initialized = !view->retired && view->hwnd && IsWindow(view->hwnd);
    });

    if (!initialized) {
        ::log("ERROR: initWGPUView dispatch_sync failed to create a native view");
        return nullptr;
    }

    return view.get();
}

ELECTROBUN_EXPORT MyScriptMessageHandlerWithReply* addScriptMessageHandlerWithReply(WKWebView *webView,
                                                              uint32_t webviewId,
                                                              const char *name,
                                                              HandlePostMessageWithReply callback) {
    // Stub implementation
    MyScriptMessageHandlerWithReply* handler = new MyScriptMessageHandlerWithReply();
    handler->zigCallback = callback;
    handler->webviewId = webviewId;
    return handler;
}
ELECTROBUN_EXPORT void loadURLInWebView(AbstractView *abstractView, const char *urlString) {
    if (!abstractView || !urlString) {
        ::log("ERROR: Invalid parameters passed to loadURLInWebView");
        return;
    }
    
    const std::string url(urlString);
    dispatchWebviewOperation(abstractView, [url](AbstractView* abstractView) {
        abstractView->loadURL(url.c_str());
    });
}

static void queueResize(AbstractView*, double, double, double, double, const char*);

ELECTROBUN_EXPORT void wgpuViewSetFrame(AbstractView *abstractView, double x, double y, double width, double height) {
    if (!abstractView) return;
    queueResize(abstractView, x, y, width, height, "");
}

ELECTROBUN_EXPORT void wgpuViewSetTransparent(AbstractView *abstractView, BOOL transparent) {
    auto owner = liveWGPUView(abstractView);
    if (!owner) return;
    MainThreadDispatcher::dispatch_sync([owner, transparent]() {
        if (!owner->retired) owner->setTransparent(transparent);
    });
}

ELECTROBUN_EXPORT void wgpuViewSetPassthrough(AbstractView *abstractView, BOOL enablePassthrough) {
    auto owner = liveWGPUView(abstractView);
    if (!owner) return;
    MainThreadDispatcher::dispatch_sync([owner, enablePassthrough]() {
        if (!owner->retired) owner->setPassthrough(enablePassthrough);
    });
}

ELECTROBUN_EXPORT void wgpuViewSetHidden(AbstractView *abstractView, BOOL hidden) {
    auto owner = liveWGPUView(abstractView);
    if (!owner) return;
    MainThreadDispatcher::dispatch_sync([owner, hidden]() {
        if (!owner->retired) owner->setHidden(hidden);
    });
}

ELECTROBUN_EXPORT void wgpuViewRemove(AbstractView *abstractView) {
    const auto owner = findRetainedWGPUView(abstractView);
    if (!owner) return;
    MainThreadDispatcher::dispatch_sync([owner]() {
        if (releaseRetainedWGPUView(owner.get())) retireWGPUView(owner);
    });
}

ELECTROBUN_EXPORT void* wgpuViewGetNativeHandle(AbstractView *abstractView) {
    HWND hwnd = nullptr;
    findRetainedWGPUView(abstractView, &hwnd);
    return hwnd;
}

// ----------------------- Native UI core host -----------------------
//
// A UI view is a WGPUView whose child HWND is subclassed while the UI core's
// handlers are installed: pointer, keyboard, IMM32 composition, cursor and
// focus messages go to the handlers, and frames are paced by a helper thread
// that waits for DWM composition (DwmFlush) and requests an internal paint.
// Windows services native input before the actual frame's WM_PAINT work.
// Everything here runs on the main thread unless noted.

static const wchar_t* kUIViewProp = L"ElectrobunUIView";

// The retained WGPU view for an id; main thread (views are removed there).
static WGPUView* uiViewById(uint32_t webviewId, std::shared_ptr<AbstractView>* owner = nullptr) {
    std::lock_guard<std::mutex> lock(g_retainedWGPUViewsMutex);
    auto it = g_retainedWGPUViews.find(webviewId);
    if (it == g_retainedWGPUViews.end()) return nullptr;
    if (owner) *owner = it->second;
    return dynamic_cast<WGPUView*>(it->second.get());
}

static UIViewHandlers uiHandlersOf(WGPUView* view) {
    std::lock_guard<std::mutex> lock(view->ui.mutex);
    return view->retired ? UIViewHandlers{} : view->ui.handlers;
}

// Publication can precede the UI thread's input reset. A resize may already
// draw the new UI, but messages from the old input session must not reach it.
static UIViewHandlers uiInputHandlersOf(WGPUView* view) {
    const auto h = uiHandlersOf(view);
    return h.attachment && h.attachment == view->ui.inputAttachment ? h : UIViewHandlers{};
}

static double uiScaleOf(WGPUView* view) {
    return view->hwnd ? electrobun::windowsDpiForWindow(view->hwnd) / 96.0 : 1.0;
}

static uint32_t uiModifiers() {
    uint32_t mods = 0;
    if (GetKeyState(VK_SHIFT) & 0x8000) mods |= 1;
    if (GetKeyState(VK_CONTROL) & 0x8000) mods |= 2;
    if (GetKeyState(VK_MENU) & 0x8000) mods |= 4;
    if ((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) mods |= 8;
    return mods;
}

static std::string uiUtf8(const std::wstring& s) {
    std::string out;
    if (!electrobun::wideToUtf8(s, out)) out.clear();
    return out;
}

// ---- frames ----
//
// wgpuViewRequestFrame marks the view; the pacing thread waits for the next
// DWM composition and posts one short paint request per marked view. Heavy
// rendering runs from OS-generated WM_PAINT, below real mouse/keyboard input
// in Windows' queue ordering. A low-priority timer completes frames when
// Windows suppresses painting (including never-shown child windows). Keeping
// the flight through actual rendering prevents an animation from continually
// posting work ahead of input.
static std::mutex g_uiFrameMutex;
static std::condition_variable g_uiFrameCv;
static std::map<uint32_t, electrobun::UIFrameSchedule> g_uiFrames;
// Protected by g_uiFrameMutex. A child HWND uses this sequence for both
// the immediate watchdog and delayed frame, never for a callback pointer.
static UINT_PTR uiNextFrameTicket() {
    static UINT_PTR next = 1;
    const UINT_PTR ticket = next++;
    if (!next) ++next;
    return ticket;
}

// Main thread. KillTimer does not remove an already-generated WM_TIMER;
// unique flight IDs also prevent that stale message from rendering a new UI.
static void uiRetireFrameSchedule(WGPUView* view, HWND window,
                                  const electrobun::UIHandlerChange* change = nullptr,
                                  bool removing = false) {
    // A deferred uninstall must not erase a new schedule for a reused ID.
    if (view->retired && !removing) return;
    uint64_t flight = 0;
    {
        std::scoped_lock lock(view->ui.mutex, g_uiFrameMutex);
        if (change && !change->current(view->ui.handlers.attachment)) return;
        auto it = g_uiFrames.find(view->webviewId);
        if (it != g_uiFrames.end()) {
            flight = it->second.activeFlight();
            g_uiFrames.erase(it);
        }
    }
    if (window && flight != 0) KillTimer(window, static_cast<UINT_PTR>(flight));
    g_uiFrameCv.notify_one();
}

// An old wakeup must not cancel a newly attached UI on the same WGPU view.
static void uiRetireFrameFlight(uint32_t id, uint64_t flight) {
    {
        std::lock_guard<std::mutex> lock(g_uiFrameMutex);
        auto it = g_uiFrames.find(id);
        if (it == g_uiFrames.end() || !it->second.cancel(flight)) return;
        g_uiFrames.erase(it);
    }
    g_uiFrameCv.notify_one();
}

static double uiRefreshInterval() {
    DEVMODEW mode = {};
    mode.dmSize = sizeof(mode);
    if (EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &mode) && mode.dmDisplayFrequency > 1 &&
        mode.dmDisplayFrequency <= 500) {
        return 1.0 / mode.dmDisplayFrequency;
    }
    return 1.0 / 60.0;
}

static void uiRunFrame(WGPUView* view) {
    if (view->ui.inFrame || !view->ui.installed) return;
    // Any intervening paint or resize recomputes the next deadline.
    view->ui.delayedFrame.cancel(view->hwnd);
    UIViewHandlers h = uiHandlersOf(view);
    if (!h.frame) return;
    view->ui.frameAttachment = h.attachment;
    view->ui.inFrame = true;
    const double start = uiMonotonicSeconds();
    h.frame(h.ctx, start);
    if (uiHostDebug()) fprintf(stderr, "[ebui host] frame %.1f ms\n", (uiMonotonicSeconds() - start) * 1000.0);
    view->ui.inFrame = false;
}

static void uiFrameThread() {
    const double interval = uiRefreshInterval();
    double lastTick = 0;
    for (;;) {
        {
            std::unique_lock<std::mutex> lock(g_uiFrameMutex);
            g_uiFrameCv.wait(lock, [] {
                for (auto& [id, state] : g_uiFrames) {
                    if (state.ready()) return true;
                }
                return false;
            });
        }
        // DwmFlush returns at the next composition; never tick faster than
        // half the refresh interval if it returns early (DWM off, RDP)
        const double before = uiMonotonicSeconds();
        if (FAILED(DwmFlush()) || before - lastTick < interval * 0.5) {
            const double wait = lastTick + interval - uiMonotonicSeconds();
            if (wait > 0) Sleep((DWORD)std::ceil(wait * 1000.0));
        }
        lastTick = uiMonotonicSeconds();
        std::vector<std::pair<uint32_t, uint64_t>> frames;
        {
            std::lock_guard<std::mutex> lock(g_uiFrameMutex);
            for (auto& [id, state] : g_uiFrames) {
                if (!state.ready()) continue;
                const uint64_t flight = uiNextFrameTicket();
                if (state.queue(flight)) frames.emplace_back(id, flight);
            }
        }
        if (frames.empty()) continue;
        if (!MainThreadDispatcher::message_window()) {
            for (auto [id, flight] : frames) uiRetireFrameFlight(id, flight);
            continue;
        }
        MainThreadDispatcher::dispatch_async([frames]() {
            for (auto [id, flight] : frames) {
                WGPUView* view = uiViewById(id);
                if (!view || !view->hwnd || !IsWindow(view->hwnd) ||
                    !view->ui.installed || !uiHandlersOf(view).frame) {
                    uiRetireFrameFlight(id, flight);
                    continue;
                }
                {
                    std::lock_guard<std::mutex> lock(g_uiFrameMutex);
                    auto it = g_uiFrames.find(id);
                    if (it == g_uiFrames.end() || !it->second.acceptWake(flight)) continue;
                }
                if (!electrobun::requestLowPriorityUIFrame(view->hwnd, flight)) {
                    uiRetireFrameFlight(id, flight);
                }
            }
        });
    }
}

// Any thread.
static void uiScheduleFrame(WGPUView* view) {
    static std::once_flag started;
    std::call_once(started, [] { std::thread(uiFrameThread).detach(); });
    {
        std::lock_guard<std::mutex> lock(g_uiFrameMutex);
        if (view->retired) return;
        g_uiFrames[view->webviewId].request();
    }
    g_uiFrameCv.notify_one();
}

// A zero timerFlight means an ordinary WM_PAINT. Timer delivery must claim
// the exact pending flight before it may render or cancel that flight's timer.
static bool uiPaintFrame(WGPUView* view, uint64_t timerFlight = 0) {
    const uint32_t id = view->webviewId;
    const HWND window = view->hwnd;
    const bool defer = view->ui.inFrame;
    uint64_t flight = 0;
    uint64_t timerToCancel = 0;
    {
        std::lock_guard<std::mutex> lock(g_uiFrameMutex);
        auto it = g_uiFrames.find(id);
        if (timerFlight != 0) {
            if (it == g_uiFrames.end() || !it->second.beginTimer(timerFlight)) return false;
            flight = timerToCancel = timerFlight;
            if (defer) {
                // Another (unscheduled) resize frame can run a nested message
                // loop. Release this claimed flight and request a later one.
                it->second.finishPaint(flight);
                it->second.request();
            }
        } else if (defer) {
            // A native nested message loop may consume a paint while a GPU
            // frame is active. Preserve the request instead of losing it.
            if (it != g_uiFrames.end()) timerToCancel = it->second.activeFlight();
            g_uiFrames[id].deferPaint();
        } else if (it != g_uiFrames.end()) {
            timerToCancel = it->second.activeFlight();
            flight = it->second.beginPaint();
        }
    }
    // Cancel before entering renderer callbacks, which can pump nested native
    // messages. A visible paint is never delayed until the timer expires.
    if (timerToCancel != 0) KillTimer(window, static_cast<UINT_PTR>(timerToCancel));
    if (defer) {
        g_uiFrameCv.notify_one();
        return true;
    }
    uiRunFrame(view);
    if (flight != 0) {
        std::lock_guard<std::mutex> lock(g_uiFrameMutex);
        auto it = g_uiFrames.find(id);
        if (it != g_uiFrames.end()) it->second.finishPaint(flight);
    }
    g_uiFrameCv.notify_one();
    return true;
}

// ---- input method (IMM32) ----

// Place the composition and candidate windows at the caret.
static void uiUpdateImeWindow(WGPUView* view) {
    if (!view->hwnd || !view->ui.installed) return;
    HIMC imc = ImmGetContext(view->hwnd);
    if (!imc) return;
    const double s = uiScaleOf(view);
    const LONG x = (LONG)std::lround(view->ui.imeX * s);
    const LONG y = (LONG)std::lround(view->ui.imeY * s);
    const LONG bottom = (LONG)std::lround((view->ui.imeY + view->ui.imeH) * s);
    const LONG right = (LONG)std::lround((view->ui.imeX + std::max(1.0, view->ui.imeW)) * s);
    COMPOSITIONFORM composition = {};
    composition.dwStyle = CFS_POINT;
    composition.ptCurrentPos = {x, y};
    ImmSetCompositionWindow(imc, &composition);
    CANDIDATEFORM candidate = {};
    candidate.dwIndex = 0;
    candidate.dwStyle = CFS_EXCLUDE;
    candidate.ptCurrentPos = {x, bottom};
    candidate.rcArea = {x, y, right, bottom};
    ImmSetCandidateWindow(imc, &candidate);
    ImmReleaseContext(view->hwnd, imc);
}

static std::wstring uiImeString(HIMC imc, DWORD kind) {
    const LONG bytes = ImmGetCompositionStringW(imc, kind, nullptr, 0);
    if (bytes <= 0) return L"";
    std::wstring s(bytes / sizeof(wchar_t), L'\0');
    ImmGetCompositionStringW(imc, kind, s.data(), bytes);
    return s;
}

static void uiSetMarkedText(WGPUView* view, const std::wstring& text, size_t caret) {
    UIViewHandlers h = uiInputHandlersOf(view);
    if (!h.text) return;
    const std::string utf8 = uiUtf8(text);
    const std::string prefix = uiUtf8(text.substr(0, electrobun::ime::cursor(text, caret)));
    h.text(h.ctx, 1, utf8.c_str(), (uint32_t)prefix.size());
}

// Queue a boundary after messages already posted for this result. Do not
// suppress an identical character produced by a later key or composition.
static constexpr UINT kUIImeEndResult = WM_APP + 0x326;

static void uiImeComposition(WGPUView* view, LPARAM flags) {
    const HWND hwnd = view->hwnd;
    HIMC imc = ImmGetContext(hwnd);
    if (!imc) return;
    const bool resultReady = (flags & GCS_RESULTSTR) != 0;
    // Attribute-only updates do not cancel the preedit. A cursor-only
    // change refers to the current string, which remains readable in IMM.
    const bool update = (flags & GCS_COMPSTR) || (!resultReady && (flags & GCS_CURSORPOS));
    const std::wstring result = resultReady ? uiImeString(imc, GCS_RESULTSTR) : L"";
    const std::wstring comp = update ? uiImeString(imc, GCS_COMPSTR) : L"";
    const LONG cursor = update ? ImmGetCompositionStringW(imc, GCS_CURSORPOS, nullptr, 0) : -1;
    ImmReleaseContext(hwnd, imc);

    if (resultReady) {
        const bool marked = view->ui.composing;
        view->ui.composing = false;
        view->ui.highSurrogate = 0;
        if (!result.empty()) {
            const auto token = view->ui.imeEcho.begin(result);
            if (!PostMessageW(hwnd, kUIImeEndResult, token, 0)) view->ui.imeEcho.reset();
            UIViewHandlers h = uiInputHandlersOf(view);
            // The optional hint in selLoc distinguishes an IME result from
            // ordinary typing. Older engines ignore it on insertion.
            if (h.text) h.text(h.ctx, 0, uiUtf8(result).c_str(), 1);
        } else if (marked) {
            uiSetMarkedText(view, L"", 0);
        }
    }
    if (update && !comp.empty()) {
        view->ui.composing = true;
        uiSetMarkedText(view, comp, cursor < 0 ? comp.size() : (size_t)cursor);
    } else if ((update || !flags) && view->ui.composing) {
        view->ui.composing = false;
        uiSetMarkedText(view, L"", 0);
    }
    uiUpdateImeWindow(view);
}

// Finish an active composition, e.g. when the view loses focus.
static void uiCompleteComposition(WGPUView* view) {
    if (!view->ui.composing || !view->hwnd) return;
    if (HIMC imc = ImmGetContext(view->hwnd)) {
        ImmNotifyIME(imc, NI_COMPOSITIONSTR, CPS_COMPLETE, 0);
        ImmReleaseContext(view->hwnd, imc);
    }
    if (view->ui.composing) {
        view->ui.composing = false;
        uiSetMarkedText(view, L"", 0);
    }
}

// ---- keyboard ----

// DOM `key` values of virtual keys that do not produce text.
static const char* uiNamedKey(UINT vk) {
    static const char* fkeys[] = {"F1",  "F2",  "F3",  "F4",  "F5",  "F6",  "F7",  "F8",
                                  "F9",  "F10", "F11", "F12", "F13", "F14", "F15", "F16",
                                  "F17", "F18", "F19", "F20", "F21", "F22", "F23", "F24"};
    if (vk >= VK_F1 && vk <= VK_F24) return fkeys[vk - VK_F1];
    switch (vk) {
    case VK_RETURN: return "Enter";
    case VK_TAB: return "Tab";
    case VK_BACK: return "Backspace";
    case VK_ESCAPE: return "Escape";
    case VK_DELETE: return "Delete";
    case VK_INSERT: return "Insert";
    case VK_HOME: return "Home";
    case VK_END: return "End";
    case VK_PRIOR: return "PageUp";
    case VK_NEXT: return "PageDown";
    case VK_LEFT: return "ArrowLeft";
    case VK_RIGHT: return "ArrowRight";
    case VK_UP: return "ArrowUp";
    case VK_DOWN: return "ArrowDown";
    case VK_APPS: return "ContextMenu";
    case VK_CLEAR: return "Clear";
    case VK_PAUSE: return "Pause";
    case VK_SNAPSHOT: return "PrintScreen";
    default: return nullptr;
    }
}

static bool uiIsModifierKey(UINT vk) {
    switch (vk) {
    case VK_SHIFT: case VK_LSHIFT: case VK_RSHIFT:
    case VK_CONTROL: case VK_LCONTROL: case VK_RCONTROL:
    case VK_MENU: case VK_LMENU: case VK_RMENU:
    case VK_LWIN: case VK_RWIN:
    case VK_CAPITAL: case VK_NUMLOCK: case VK_SCROLL:
        return true;
    default:
        return false;
    }
}

// The text a key produces with the given keyboard state, without touching
// the layout's dead-key state (flag 0x4). Dead keys report "Dead".
static std::string uiKeyText(UINT vk, UINT scanCode, BYTE* state) {
    wchar_t buf[8] = {};
    const int n = ToUnicodeEx(vk, scanCode, state, buf, 8, 0x4, GetKeyboardLayout(0));
    if (n < 0) return "Dead";
    if (n == 0) return "";
    std::wstring text(buf, (size_t)n);
    for (wchar_t c : text) {
        if (c < 0x20 || c == 0x7f) return "";
    }
    return uiUtf8(text);
}

static void uiReleaseSceneShift(WGPUView* view) {
    if (!view->ui.sceneShiftDown) return;
    view->ui.sceneShiftDown = false;
    const auto h = uiInputHandlersOf(view);
    if (h.key) h.key(h.ctx, 0, uiModifiers() & ~1u, 0, 0, "", "Shift");
}

static void uiHandleKey(WGPUView* view, UINT msg, WPARAM wParam, LPARAM lParam) {
    const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
    UINT vk = (UINT)wParam;
    // A scene can hold Shift independently of a text-producing key. Keep
    // its edges out of WM_CHAR suppression and IME commit bookkeeping.
    if (vk == VK_SHIFT || vk == VK_LSHIFT || vk == VK_RSHIFT) {
        const uint32_t mods = uiModifiers();
        if (!down) {
            if (!(mods & 1)) uiReleaseSceneShift(view); // Both sides are up.
        } else if (!view->ui.sceneShiftDown && !(mods & 14) && !(lParam & (1 << 30)) &&
                   !view->ui.composing) {
            const auto h = uiInputHandlersOf(view);
            if (h.key) {
                view->ui.sceneShiftDown = true;
                h.key(h.ctx, 0, mods, 1, 0, "", "Shift");
            }
        }
        return;
    }
    // TranslateMessage posts a key's WM_CHARs before the next key-down is
    // read, so every key-down ends the previous key's suppression
    if (down) {
        view->ui.suppressChar = false;
        view->ui.imeEcho.reset();
    }
    // VK_PROCESSKEY: the input method consumed the key (composition).
    // VK_PACKET: text injected without a key (SendInput, on-screen keyboards,
    // some IMEs); it arrives as WM_CHAR, like an input method's insertText.
    if (vk == VK_PROCESSKEY || vk == VK_PACKET || uiIsModifierKey(vk)) return;
    UIViewHandlers h = uiInputHandlersOf(view);
    if (!h.key) return;
    const UINT scanCode = (lParam >> 16) & 0xff;
    uint32_t mods = uiModifiers();
    std::string text;
    std::string key;
    if (const char* named = uiNamedKey(vk)) {
        key = named;
    } else {
        BYTE state[256];
        GetKeyboardState(state);
        text = uiKeyText(vk, scanCode, state);
        // DOM key: Shift (and caps lock) applied, Ctrl/Alt ignored
        BYTE plain[256];
        memcpy(plain, state, sizeof(plain));
        plain[VK_CONTROL] = plain[VK_LCONTROL] = plain[VK_RCONTROL] = 0;
        plain[VK_MENU] = plain[VK_LMENU] = plain[VK_RMENU] = 0;
        key = uiKeyText(vk, scanCode, plain);
        if (text == "Dead") text.clear();
        // AltGr arrives as Ctrl+Alt; when it types a character it is text,
        // not a shortcut
        if ((mods & 6) == 6 && !text.empty() && text != key) {
            mods &= ~6u;
            key = text;
        }
        // a key whose base character is unknown still types its text; never
        // report it as a named key (the UI consumes those)
        if (key.empty()) key = text.empty() ? "Unidentified" : text;
    }
    const bool repeat = down && (lParam & (1 << 30));
    const uint32_t handled = h.key(h.ctx, 0, mods, down ? 1 : 0, repeat ? 1 : 0, down ? text.c_str() : "",
                                   key.c_str());
    if (uiHostDebug()) fprintf(stderr, "[ebui host] key %s text=%s mods=%u down=%d handled=%u\n", key.c_str(), text.c_str(), mods, down, handled);
    if (down && handled) view->ui.suppressChar = true;
}

static void uiHandleChar(WGPUView* view, wchar_t c) {
    if (view->ui.suppressChar) return;
    if (c >= 0xd800 && c <= 0xdbff) {
        view->ui.highSurrogate = c;
        return;
    }
    std::wstring text;
    if (c >= 0xdc00 && c <= 0xdfff) {
        if (!view->ui.highSurrogate) return;
        text = {view->ui.highSurrogate, c};
    } else {
        text = c;
    }
    view->ui.highSurrogate = 0;
    if (c < 0x20 || c == 0x7f) return;
    UIViewHandlers h = uiInputHandlersOf(view);
    if (h.text) h.text(h.ctx, 0, uiUtf8(text).c_str(), 0);
}

// An edit command routed to the focused window (application menu roles):
// deliver it as its keyboard shortcut.
static void uiShortcut(WGPUView* view, const char* key, uint32_t mods) {
    UIViewHandlers h = uiInputHandlersOf(view);
    if (!h.key) return;
    h.key(h.ctx, 0, mods, 1, 0, "", key);
    h.key(h.ctx, 0, mods, 0, 0, "", key);
}

// ---- pointer ----

// One wheel notch, in logical px (positive = towards the top/left, as on macOS).
static const double kUIWheelStep = 48.0;

static void uiPointer(WGPUView* view, uint32_t kind, LONG x, LONG y, double a, double b) {
    UIViewHandlers h = uiInputHandlersOf(view);
    if (!h.pointer) return;
    const double s = uiScaleOf(view);
    h.pointer(h.ctx, kind, x / s, y / s, a, b, uiModifiers());
}

static void uiWheel(WGPUView* view, WPARAM wParam, LPARAM lParam, bool horizontal) {
    POINT pt = {GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
    ScreenToClient(view->hwnd, &pt);
    UINT lines = 3;
    SystemParametersInfoW(horizontal ? SPI_GETWHEELSCROLLCHARS : SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
    if (lines == WHEEL_PAGESCROLL || lines == 0) lines = 3;
    const double notches = (double)GET_WHEEL_DELTA_WPARAM(wParam) / WHEEL_DELTA;
    const double px = notches * kUIWheelStep * lines / 3.0;
    // WM_MOUSEHWHEEL is positive to the right
    uiPointer(view, 3, pt.x, pt.y, horizontal ? -px : 0, horizontal ? 0 : px);
}

// ---- cursor ----

static std::atomic<HCURSOR> g_uiCursor{nullptr};
static std::atomic<bool> g_uiCursorHidden{false};

static bool uiIsInstalledView(HWND hwnd) {
    return hwnd && GetPropW(hwnd, kUIViewProp) != nullptr;
}

static void uiApplyCursor() {
    POINT pt;
    if (!GetCursorPos(&pt)) return;
    if (!uiIsInstalledView(WindowFromPoint(pt))) return;
    SetCursor(g_uiCursorHidden.load() ? nullptr : g_uiCursor.load());
}

// ---- focus ----

static bool uiTakeFocus(WGPUView* view) {
    if (!view->hwnd || !view->ui.installed || !IsWindowVisible(view->hwnd)) return false;
    if (GetFocus() != view->hwnd) SetFocus(view->hwnd);
    return GetFocus() == view->hwnd;
}

static bool uiHostRedirectFocus(HWND topLevel) {
    std::vector<std::shared_ptr<WGPUView>> candidates;
    {
        std::lock_guard<std::mutex> lock(g_retainedWGPUViewsMutex);
        for (auto& [id, abstractView] : g_retainedWGPUViews) {
            auto* view = dynamic_cast<WGPUView*>(abstractView.get());
            if (view && view->ui.installed && view->ui.wantsFocus && view->hwnd &&
                GetAncestor(view->hwnd, GA_ROOT) == topLevel) {
                candidates.push_back(std::static_pointer_cast<WGPUView>(abstractView));
            }
        }
    }
    for (const auto& view : candidates) {
        if (!view->retired && uiTakeFocus(view.get())) return true;
    }
    return false;
}


// ---- accessibility (UI Automation) ----
//
// The UI core serializes its semantic tree (ui-core a11y.serialize) on
// request; the view's HWND answers WM_GETOBJECT with a fragment root whose
// fragments are the tree's nodes. Providers use COM threading, so UIA calls
// them on the main thread, where the tree is updated. Actions go back to the
// UI core: 0 press, 1 focus, 2 increment, 3 decrement, 4 set value.

#ifndef UIA_LandmarkTypePropertyId
#define UIA_LandmarkTypePropertyId 30157
#endif
#ifndef UIA_HeadingLevelPropertyId
#define UIA_HeadingLevelPropertyId 30173
#endif
#ifndef UIA_IsDialogPropertyId
#define UIA_IsDialogPropertyId 30174
#endif

struct UIA11yNode {
    uint32_t id = 0;
    uint32_t parent = UINT32_MAX;  // index into nodes
    uint8_t role = 0;
    uint8_t level = 0;
    uint16_t state = 0;
    float x = 0, y = 0, w = 0, h = 0;
    float min = 0, max = 0, now = 0;
    std::wstring name, value, description;
    std::vector<uint32_t> kids;  // indices
};

enum : uint16_t {
    kA11yFocused = 1 << 0,
    kA11yDisabled = 1 << 1,
    kA11yToggleButton = 1 << 10,
    kA11yChecked = 1 << 2,
    kA11yMixed = 1 << 3,
    kA11yExpanded = 1 << 4,
    kA11yCollapsed = 1 << 5,
    kA11ySelected = 1 << 6,
    kA11yReadonly = 1 << 8,
    kA11yFocusable = 1 << 9,
};

enum UIA11yRole : uint8_t {
    kRoleGroup = 0, kRoleButton, kRoleLink, kRoleCheckbox, kRoleRadio, kRoleTextField, kRoleTextArea,
    kRoleStaticText, kRoleHeading, kRoleImage, kRoleList, kRoleListItem, kRoleSlider, kRoleProgress,
    kRoleComboBox, kRoleTab, kRoleTabList, kRoleDialog, kRoleMenu, kRoleMenuItem, kRoleSwitch,
    kRoleTable, kRoleRow, kRoleCell, kRoleToolbar, kRoleNavigation, kRoleMain, kRoleForm,
    kRoleSeparator, kRoleStatus, kRoleAlert,
};

class UIARoot;

struct UIA11yState {
    std::vector<UIA11yNode> nodes;
    std::vector<uint32_t> roots;
    std::map<uint32_t, uint32_t> index;  // node id -> index
    UIARoot* root = nullptr;  // owned reference
};

// main thread only
static std::map<uint32_t, UIA11yState> g_uiA11y;

static UIA11yState* uiA11yStateOf(uint32_t viewId) {
    auto it = g_uiA11y.find(viewId);
    return it == g_uiA11y.end() ? nullptr : &it->second;
}

static const UIA11yNode* uiA11yNode(uint32_t viewId, uint32_t nodeId) {
    UIA11yState* st = uiA11yStateOf(viewId);
    if (!st) return nullptr;
    auto it = st->index.find(nodeId);
    return it == st->index.end() ? nullptr : &st->nodes[it->second];
}

static void uiA11yAction(uint32_t viewId, uint32_t nodeId, uint32_t action, const std::string& value) {
    WGPUView* view = uiViewById(viewId);
    if (!view) return;
    UIViewHandlers h = uiHandlersOf(view);
    WGPUView::Activity active(view);
    if (h.a11yAction) h.a11yAction(h.a11yCtx, nodeId, action, value.c_str());
}

static long uiA11yControlType(uint8_t role) {
    switch (role) {
    case kRoleButton: return UIA_ButtonControlTypeId;
    case kRoleLink: return UIA_HyperlinkControlTypeId;
    case kRoleCheckbox: return UIA_CheckBoxControlTypeId;
    case kRoleRadio: return UIA_RadioButtonControlTypeId;
    case kRoleTextField: case kRoleTextArea: return UIA_EditControlTypeId;
    case kRoleStaticText: case kRoleHeading: return UIA_TextControlTypeId;
    case kRoleImage: return UIA_ImageControlTypeId;
    case kRoleList: return UIA_ListControlTypeId;
    case kRoleListItem: return UIA_ListItemControlTypeId;
    case kRoleSlider: return UIA_SliderControlTypeId;
    case kRoleProgress: return UIA_ProgressBarControlTypeId;
    case kRoleComboBox: return UIA_ComboBoxControlTypeId;
    case kRoleTab: return UIA_TabItemControlTypeId;
    case kRoleTabList: return UIA_TabControlTypeId;
    case kRoleDialog: return UIA_PaneControlTypeId;
    case kRoleMenu: return UIA_MenuControlTypeId;
    case kRoleMenuItem: return UIA_MenuItemControlTypeId;
    case kRoleSwitch: return UIA_ButtonControlTypeId;  // toggle switch, as WinUI reports it
    case kRoleTable: return UIA_TableControlTypeId;
    case kRoleRow: return UIA_DataItemControlTypeId;
    case kRoleCell: return UIA_TextControlTypeId;
    case kRoleToolbar: return UIA_ToolBarControlTypeId;
    case kRoleSeparator: return UIA_SeparatorControlTypeId;
    case kRoleStatus: return UIA_StatusBarControlTypeId;
    case kRoleAlert: return UIA_GroupControlTypeId;
    default: return UIA_GroupControlTypeId;
    }
}

static bool uiA11ySupports(uint8_t role, PATTERNID pattern, uint16_t state) {
    if (role == kRoleButton && (state & kA11yToggleButton)) return pattern == UIA_TogglePatternId;
    switch (pattern) {
    case UIA_InvokePatternId:
        return role == kRoleButton || role == kRoleLink || role == kRoleMenuItem;
    case UIA_TogglePatternId:
        return role == kRoleCheckbox || role == kRoleSwitch;
    case UIA_SelectionItemPatternId:
        return role == kRoleRadio || role == kRoleTab;
    case UIA_ValuePatternId:
        return role == kRoleTextField || role == kRoleTextArea || role == kRoleComboBox;
    case UIA_RangeValuePatternId:
        return role == kRoleSlider || role == kRoleProgress;
    default:
        return false;
    }
}

static HRESULT uiBstr(const std::wstring& s, BSTR* out) {
    if (!out) return E_INVALIDARG;
    *out = SysAllocStringLen(s.data(), (UINT)s.size());
    return *out ? S_OK : E_OUTOFMEMORY;
}

static RECT uiA11yScreenRect(uint32_t viewId, float x, float y, float w, float h) {
    WGPUView* view = uiViewById(viewId);
    if (!view || !view->hwnd) return {};
    const double s = uiScaleOf(view);
    POINT origin = {0, 0};
    ClientToScreen(view->hwnd, &origin);
    return {origin.x + (LONG)std::lround(x * s), origin.y + (LONG)std::lround(y * s),
            origin.x + (LONG)std::lround((x + w) * s), origin.y + (LONG)std::lround((y + h) * s)};
}

class UIANode : public IRawElementProviderSimple,
                public IRawElementProviderFragment,
                public IInvokeProvider,
                public IToggleProvider,
                public ISelectionItemProvider,
                public IValueProvider,
                public IRangeValueProvider {
public:
    UIANode(uint32_t viewId, uint32_t nodeId) : viewId_(viewId), nodeId_(nodeId) {}

    // IUnknown
    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&refs_); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const LONG n = InterlockedDecrement(&refs_);
        if (!n) delete this;
        return n;
    }
    IFACEMETHODIMP QueryInterface(REFIID riid, void** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IRawElementProviderSimple)) {
            *out = static_cast<IRawElementProviderSimple*>(this);
        } else if (riid == __uuidof(IRawElementProviderFragment)) {
            *out = static_cast<IRawElementProviderFragment*>(this);
        } else if (riid == __uuidof(IInvokeProvider)) {
            *out = static_cast<IInvokeProvider*>(this);
        } else if (riid == __uuidof(IToggleProvider)) {
            *out = static_cast<IToggleProvider*>(this);
        } else if (riid == __uuidof(ISelectionItemProvider)) {
            *out = static_cast<ISelectionItemProvider*>(this);
        } else if (riid == __uuidof(IValueProvider)) {
            *out = static_cast<IValueProvider*>(this);
        } else if (riid == __uuidof(IRangeValueProvider)) {
            *out = static_cast<IRangeValueProvider*>(this);
        } else {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }

    // IRawElementProviderSimple
    IFACEMETHODIMP get_ProviderOptions(ProviderOptions* out) override {
        if (!out) return E_INVALIDARG;
        *out = (ProviderOptions)(ProviderOptions_ServerSideProvider | ProviderOptions_UseComThreading);
        return S_OK;
    }
    IFACEMETHODIMP GetPatternProvider(PATTERNID pattern, IUnknown** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        if (uiA11ySupports(n->role, pattern, n->state)) {
            *out = static_cast<IRawElementProviderSimple*>(this);
            AddRef();
        }
        return S_OK;
    }
    IFACEMETHODIMP GetPropertyValue(PROPERTYID property, VARIANT* out) override {
        if (!out) return E_INVALIDARG;
        VariantInit(out);
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        auto setBool = [out](bool v) {
            out->vt = VT_BOOL;
            out->boolVal = v ? VARIANT_TRUE : VARIANT_FALSE;
        };
        auto setI4 = [out](long v) {
            out->vt = VT_I4;
            out->lVal = v;
        };
        switch (property) {
        case UIA_ControlTypePropertyId: setI4(uiA11yControlType(n->role)); break;
        case UIA_LiveSettingPropertyId:
            if (n->role == kRoleStatus) setI4(LiveSetting::Polite);
            if (n->role == kRoleAlert) setI4(LiveSetting::Assertive);
            break;
        case UIA_NamePropertyId:
            if (!n->name.empty()) {
                out->vt = VT_BSTR;
                uiBstr(n->name, &out->bstrVal);
            }
            break;
        case UIA_HelpTextPropertyId:
            if (!n->description.empty()) {
                out->vt = VT_BSTR;
                uiBstr(n->description, &out->bstrVal);
            }
            break;
        case UIA_AutomationIdPropertyId: {
            out->vt = VT_BSTR;
            uiBstr(L"ebui-" + std::to_wstring(n->id), &out->bstrVal);
            break;
        }
        case UIA_IsEnabledPropertyId: setBool(!(n->state & kA11yDisabled)); break;
        case UIA_HasKeyboardFocusPropertyId: setBool((n->state & kA11yFocused) != 0); break;
        case UIA_IsKeyboardFocusablePropertyId: setBool((n->state & kA11yFocusable) != 0); break;
        case UIA_IsControlElementPropertyId:
        case UIA_IsContentElementPropertyId:
            setBool(true);
            break;
        case UIA_IsOffscreenPropertyId: setBool(n->w <= 0 || n->h <= 0); break;
        case UIA_IsRequiredForFormPropertyId: setBool((n->state & (1 << 7)) != 0); break;
        case UIA_LocalizedControlTypePropertyId:
            if (n->role == kRoleSwitch) {
                out->vt = VT_BSTR;
                uiBstr(L"toggle switch", &out->bstrVal);
            } else if (n->role == kRoleDialog) {
                out->vt = VT_BSTR;
                uiBstr(L"dialog", &out->bstrVal);
            }
            break;
        case UIA_HeadingLevelPropertyId:
            // HeadingLevel1..9 = 80051..80059, HeadingLevel_None = 80050
            if (n->role == kRoleHeading) setI4(80050 + std::min<long>(9, std::max<long>(1, n->level)));
            break;
        case UIA_LandmarkTypePropertyId:
            // Form 80001, Main 80002, Navigation 80003
            if (n->role == kRoleForm) setI4(80001);
            else if (n->role == kRoleMain) setI4(80002);
            else if (n->role == kRoleNavigation) setI4(80003);
            break;
        case UIA_IsDialogPropertyId:
            if (n->role == kRoleDialog) setBool(true);
            break;
        case UIA_ExpandCollapseExpandCollapseStatePropertyId:
            break;
        default:
            break;
        }
        return S_OK;
    }
    IFACEMETHODIMP get_HostRawElementProvider(IRawElementProviderSimple** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }

    // IRawElementProviderFragment
    IFACEMETHODIMP Navigate(NavigateDirection direction, IRawElementProviderFragment** out) override;
    IFACEMETHODIMP GetRuntimeId(SAFEARRAY** out) override {
        if (!out) return E_INVALIDARG;
        int ids[] = {UiaAppendRuntimeId, (int)nodeId_};
        *out = SafeArrayCreateVector(VT_I4, 0, 2);
        if (!*out) return E_OUTOFMEMORY;
        for (LONG i = 0; i < 2; i++) SafeArrayPutElement(*out, &i, &ids[i]);
        return S_OK;
    }
    IFACEMETHODIMP get_BoundingRectangle(UiaRect* out) override {
        if (!out) return E_INVALIDARG;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        const RECT r = uiA11yScreenRect(viewId_, n->x, n->y, n->w, n->h);
        *out = {(double)r.left, (double)r.top, (double)(r.right - r.left), (double)(r.bottom - r.top)};
        return S_OK;
    }
    IFACEMETHODIMP GetEmbeddedFragmentRoots(SAFEARRAY** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP SetFocus() override { return act(1); }
    IFACEMETHODIMP get_FragmentRoot(IRawElementProviderFragmentRoot** out) override;

    // IInvokeProvider
    IFACEMETHODIMP Invoke() override { return act(0); }

    // IToggleProvider
    IFACEMETHODIMP Toggle() override { return act(0); }
    IFACEMETHODIMP get_ToggleState(ToggleState* out) override {
        if (!out) return E_INVALIDARG;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        *out = (n->state & kA11yMixed)     ? ToggleState_Indeterminate
               : (n->state & kA11yChecked) ? ToggleState_On
                                           : ToggleState_Off;
        return S_OK;
    }

    // ISelectionItemProvider
    IFACEMETHODIMP Select() override { return act(0); }
    IFACEMETHODIMP AddToSelection() override { return act(0); }
    IFACEMETHODIMP RemoveFromSelection() override { return S_OK; }
    IFACEMETHODIMP get_IsSelected(BOOL* out) override {
        if (!out) return E_INVALIDARG;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        *out = (n->state & (kA11yChecked | kA11ySelected)) ? TRUE : FALSE;
        return S_OK;
    }
    IFACEMETHODIMP get_SelectionContainer(IRawElementProviderSimple** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }

    // IValueProvider
    IFACEMETHODIMP SetValue(LPCWSTR value) override {
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        if (n->state & (kA11yReadonly | kA11yDisabled)) return UIA_E_ELEMENTNOTENABLED;
        return act(4, uiUtf8(value ? value : L""));
    }
    IFACEMETHODIMP get_Value(BSTR* out) override {
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        return uiBstr(n->value, out);
    }
    IFACEMETHODIMP get_IsReadOnly(BOOL* out) override {
        if (!out) return E_INVALIDARG;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        *out = (n->role == kRoleProgress || (n->state & (kA11yReadonly | kA11yDisabled))) ? TRUE : FALSE;
        return S_OK;
    }

    // IRangeValueProvider
    IFACEMETHODIMP SetValue(double value) override {
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        if (n->role == kRoleProgress || (n->state & (kA11yReadonly | kA11yDisabled)))
            return UIA_E_ELEMENTNOTENABLED;
        if (value < n->min || value > n->max) return E_INVALIDARG;
        char buf[64];
        snprintf(buf, sizeof(buf), "%g", value);
        return act(4, buf);
    }
    IFACEMETHODIMP get_Value(double* out) override { return number(out, &UIA11yNode::now); }
    IFACEMETHODIMP get_Maximum(double* out) override { return number(out, &UIA11yNode::max); }
    IFACEMETHODIMP get_Minimum(double* out) override { return number(out, &UIA11yNode::min); }
    IFACEMETHODIMP get_LargeChange(double* out) override {
        if (!out) return E_INVALIDARG;
        *out = 10;
        return S_OK;
    }
    IFACEMETHODIMP get_SmallChange(double* out) override {
        if (!out) return E_INVALIDARG;
        *out = 1;
        return S_OK;
    }

    uint32_t nodeId() const { return nodeId_; }

private:
    const UIA11yNode* node() const { return uiA11yNode(viewId_, nodeId_); }
    HRESULT act(uint32_t action, const std::string& value = "") {
        if (!node()) return UIA_E_ELEMENTNOTAVAILABLE;
        uiA11yAction(viewId_, nodeId_, action, value);
        return S_OK;
    }
    HRESULT number(double* out, float UIA11yNode::*field) const {
        if (!out) return E_INVALIDARG;
        const UIA11yNode* n = node();
        if (!n) return UIA_E_ELEMENTNOTAVAILABLE;
        *out = n->*field;
        return S_OK;
    }

    LONG refs_ = 1;
    uint32_t viewId_;
    uint32_t nodeId_;
};

class UIARoot : public IRawElementProviderSimple,
                public IRawElementProviderFragment,
                public IRawElementProviderFragmentRoot {
public:
    UIARoot(uint32_t viewId, HWND hwnd) : viewId_(viewId), hwnd_(hwnd) {}

    IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&refs_); }
    IFACEMETHODIMP_(ULONG) Release() override {
        const LONG n = InterlockedDecrement(&refs_);
        if (!n) delete this;
        return n;
    }
    IFACEMETHODIMP QueryInterface(REFIID riid, void** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IRawElementProviderSimple)) {
            *out = static_cast<IRawElementProviderSimple*>(this);
        } else if (riid == __uuidof(IRawElementProviderFragment)) {
            *out = static_cast<IRawElementProviderFragment*>(this);
        } else if (riid == __uuidof(IRawElementProviderFragmentRoot)) {
            *out = static_cast<IRawElementProviderFragmentRoot*>(this);
        } else {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }

    IFACEMETHODIMP get_ProviderOptions(ProviderOptions* out) override {
        if (!out) return E_INVALIDARG;
        *out = (ProviderOptions)(ProviderOptions_ServerSideProvider | ProviderOptions_UseComThreading);
        return S_OK;
    }
    IFACEMETHODIMP GetPatternProvider(PATTERNID, IUnknown** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP GetPropertyValue(PROPERTYID property, VARIANT* out) override {
        if (!out) return E_INVALIDARG;
        VariantInit(out);
        if (property == UIA_ControlTypePropertyId) {
            out->vt = VT_I4;
            out->lVal = UIA_PaneControlTypeId;
        }
        return S_OK;
    }
    IFACEMETHODIMP get_HostRawElementProvider(IRawElementProviderSimple** out) override {
        if (!out) return E_INVALIDARG;
        return UiaHostProviderFromHwnd(hwnd_, out);
    }

    IFACEMETHODIMP Navigate(NavigateDirection direction, IRawElementProviderFragment** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        UIA11yState* st = uiA11yStateOf(viewId_);
        if (!st || st->roots.empty()) return S_OK;
        if (direction == NavigateDirection_FirstChild) {
            *out = new UIANode(viewId_, st->nodes[st->roots.front()].id);
        } else if (direction == NavigateDirection_LastChild) {
            *out = new UIANode(viewId_, st->nodes[st->roots.back()].id);
        }
        return S_OK;
    }
    IFACEMETHODIMP GetRuntimeId(SAFEARRAY** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP get_BoundingRectangle(UiaRect* out) override {
        if (!out) return E_INVALIDARG;
        *out = {};
        return S_OK;
    }
    IFACEMETHODIMP GetEmbeddedFragmentRoots(SAFEARRAY** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        return S_OK;
    }
    IFACEMETHODIMP SetFocus() override { return S_OK; }
    IFACEMETHODIMP get_FragmentRoot(IRawElementProviderFragmentRoot** out) override {
        if (!out) return E_INVALIDARG;
        *out = this;
        AddRef();
        return S_OK;
    }

    // IRawElementProviderFragmentRoot
    IFACEMETHODIMP ElementProviderFromPoint(double x, double y, IRawElementProviderFragment** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        UIA11yState* st = uiA11yStateOf(viewId_);
        WGPUView* view = uiViewById(viewId_);
        if (st && view && view->hwnd) {
            POINT pt = {(LONG)x, (LONG)y};
            ScreenToClient(view->hwnd, &pt);
            const double s = uiScaleOf(view);
            const float lx = (float)(pt.x / s), ly = (float)(pt.y / s);
            // pre-order: the last node containing the point is the deepest
            for (size_t i = st->nodes.size(); i-- > 0;) {
                const UIA11yNode& n = st->nodes[i];
                if (lx >= n.x && ly >= n.y && lx < n.x + n.w && ly < n.y + n.h) {
                    *out = new UIANode(viewId_, n.id);
                    return S_OK;
                }
            }
        }
        *out = this;
        AddRef();
        return S_OK;
    }
    IFACEMETHODIMP GetFocus(IRawElementProviderFragment** out) override {
        if (!out) return E_INVALIDARG;
        *out = nullptr;
        UIA11yState* st = uiA11yStateOf(viewId_);
        if (!st) return S_OK;
        for (const UIA11yNode& n : st->nodes) {
            if (n.state & kA11yFocused) {
                *out = new UIANode(viewId_, n.id);
                break;
            }
        }
        return S_OK;
    }

private:
    LONG refs_ = 1;
    uint32_t viewId_;
    HWND hwnd_;
};

IFACEMETHODIMP UIANode::Navigate(NavigateDirection direction, IRawElementProviderFragment** out) {
    if (!out) return E_INVALIDARG;
    *out = nullptr;
    UIA11yState* st = uiA11yStateOf(viewId_);
    if (!st) return UIA_E_ELEMENTNOTAVAILABLE;
    auto it = st->index.find(nodeId_);
    if (it == st->index.end()) return UIA_E_ELEMENTNOTAVAILABLE;
    const uint32_t self = it->second;
    const UIA11yNode& n = st->nodes[self];
    const bool hasParent = n.parent < st->nodes.size();
    switch (direction) {
    case NavigateDirection_Parent:
        if (hasParent) {
            *out = new UIANode(viewId_, st->nodes[n.parent].id);
        } else if (st->root) {
            *out = st->root;
            (*out)->AddRef();
        }
        break;
    case NavigateDirection_NextSibling:
    case NavigateDirection_PreviousSibling: {
        const std::vector<uint32_t>& siblings = hasParent ? st->nodes[n.parent].kids : st->roots;
        auto pos = std::find(siblings.begin(), siblings.end(), self);
        if (pos == siblings.end()) break;
        if (direction == NavigateDirection_NextSibling && pos + 1 != siblings.end()) {
            *out = new UIANode(viewId_, st->nodes[*(pos + 1)].id);
        } else if (direction == NavigateDirection_PreviousSibling && pos != siblings.begin()) {
            *out = new UIANode(viewId_, st->nodes[*(pos - 1)].id);
        }
        break;
    }
    case NavigateDirection_FirstChild:
        if (!n.kids.empty()) *out = new UIANode(viewId_, st->nodes[n.kids.front()].id);
        break;
    case NavigateDirection_LastChild:
        if (!n.kids.empty()) *out = new UIANode(viewId_, st->nodes[n.kids.back()].id);
        break;
    }
    return S_OK;
}

IFACEMETHODIMP UIANode::get_FragmentRoot(IRawElementProviderFragmentRoot** out) {
    if (!out) return E_INVALIDARG;
    *out = nullptr;
    UIA11yState* st = uiA11yStateOf(viewId_);
    if (!st || !st->root) return UIA_E_ELEMENTNOTAVAILABLE;
    *out = st->root;
    (*out)->AddRef();
    return S_OK;
}

// The view's UIA root; asks the UI core for its tree the first time.
static UIARoot* uiA11yRootFor(WGPUView* view) {
    UIViewHandlers h = uiHandlersOf(view);
    if (!h.a11yRequest) return nullptr;
    UIA11yState& st = g_uiA11y[view->webviewId];
    if (!st.root) {
        // providers use COM threading: UIA calls them in this (main) STA
        CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        st.root = new UIARoot(view->webviewId, view->hwnd);
        // builds the tree synchronously (wgpuViewSetAccessibilityTree)
        h.a11yRequest(h.a11yCtx);
        if (view->retired) return nullptr;
    }
    return st.root;
}

static void uiA11yDisconnect(uint32_t viewId) {
    // Disconnect can pump messages, including installation of a new root.
    auto retired = g_uiA11y.extract(viewId);
    if (retired.empty()) return;
    if (UIARoot* root = retired.mapped().root) {
        UiaDisconnectProvider(root);
        root->Release();
    }
}

static void uiA11yParseTree(const uint8_t* buf, size_t len, UIA11yState& st) {
    size_t o = 0;
    auto u32 = [&]() -> uint32_t {
        uint32_t v = 0;
        if (o + 4 <= len) memcpy(&v, buf + o, 4);
        o += 4;
        return v;
    };
    auto f32 = [&]() -> float {
        float v = 0;
        if (o + 4 <= len) memcpy(&v, buf + o, 4);
        o += 4;
        return v;
    };
    auto str = [&]() -> std::wstring {
        const uint32_t n = u32();
        if (o + n > len) {
            o = len;
            return L"";
        }
        std::wstring out;
        if (!electrobun::utf8ToWide(std::string_view((const char*)buf + o, n), out)) out.clear();
        o += n;
        return out;
    };
    st.nodes.clear();
    st.roots.clear();
    st.index.clear();
    const uint32_t count = u32();
    for (uint32_t i = 0; i < count && o < len; i++) {
        UIA11yNode n;
        n.id = u32();
        n.parent = u32();
        n.role = o < len ? buf[o] : 0;
        n.level = o + 1 < len ? buf[o + 1] : 0;
        o += 2;
        if (o + 2 <= len) memcpy(&n.state, buf + o, 2);
        o += 2;
        n.x = f32();
        n.y = f32();
        n.w = f32();
        n.h = f32();
        n.min = f32();
        n.max = f32();
        n.now = f32();
        n.name = str();
        n.value = str();
        n.description = str();
        if (n.role == kRoleHeading && n.value.empty()) n.value = n.name;
        // parents precede their children; anything else becomes a root
        if (n.parent >= i) n.parent = UINT32_MAX;
        st.index[n.id] = (uint32_t)st.nodes.size();
        st.nodes.push_back(std::move(n));
        const uint32_t self = (uint32_t)st.nodes.size() - 1;
        if (st.nodes[self].parent != UINT32_MAX) {
            st.nodes[st.nodes[self].parent].kids.push_back(self);
        } else {
            st.roots.push_back(self);
        }
    }
}

ELECTROBUN_EXPORT void wgpuViewSetAccessibilityHandlers(AbstractView* abstractView, void* ctx,
                                                        UIViewA11yRequestCallback request,
                                                        UIViewA11yActionCallback action) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view) return;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        view->ui.handlers.a11yCtx = ctx;
        view->ui.handlers.a11yRequest = request;
        view->ui.handlers.a11yAction = action;
    }
    if (!request) {
        MainThreadDispatcher::dispatch_async([owner]() {
            if (!owner->retired && !uiHandlersOf(owner.get()).a11yRequest)
                uiA11yDisconnect(owner->webviewId);
        });
    }
}

// Replace the accessibility tree (format: ui-core a11y.serialize). Main thread.
ELECTROBUN_EXPORT void wgpuViewSetAccessibilityTree(AbstractView* abstractView, const uint8_t* buf,
                                                    size_t len) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view || !buf || len < 4) return;
    WGPUView::Activity active(view);
    UIA11yState& st = g_uiA11y[view->webviewId];
    // what changed, for UIA events
    std::map<uint32_t, std::pair<uint16_t, std::wstring>> before;
    uint32_t focusedBefore = 0;
    for (const UIA11yNode& n : st.nodes) {
        before[n.id] = {n.state, n.value};
        if (n.state & kA11yFocused) focusedBefore = n.id;
    }
    uiA11yParseTree(buf, len, st);
    if (!st.root || !UiaClientsAreListening()) return;
    UiaRaiseStructureChangedEvent(st.root, StructureChangeType_ChildrenInvalidated, nullptr, 0);
    if (view->retired) return;
    uint32_t focused = 0;
    for (const UIA11yNode& n : st.nodes) {
        if (n.state & kA11yFocused) focused = n.id;
        auto it = before.find(n.id);
        if (it == before.end()) continue;
        if (it->second.second != n.value && uiA11ySupports(n.role, UIA_ValuePatternId, n.state)) {
            UIANode* p = new UIANode(view->webviewId, n.id);
            VARIANT oldV, newV;
            VariantInit(&oldV);
            VariantInit(&newV);
            oldV.vt = newV.vt = VT_BSTR;
            uiBstr(it->second.second, &oldV.bstrVal);
            uiBstr(n.value, &newV.bstrVal);
            UiaRaiseAutomationPropertyChangedEvent(p, UIA_ValueValuePropertyId, oldV, newV);
            VariantClear(&oldV);
            VariantClear(&newV);
            p->Release();
            if (view->retired) return;
        }
        const uint16_t toggleBits = kA11yChecked | kA11yMixed;
        if ((it->second.first & toggleBits) != (n.state & toggleBits) && uiA11ySupports(n.role, UIA_TogglePatternId, n.state)) {
            UIANode* p = new UIANode(view->webviewId, n.id);
            auto toggle = [](uint16_t s) {
                return (long)((s & kA11yMixed) ? ToggleState_Indeterminate
                               : (s & kA11yChecked) ? ToggleState_On : ToggleState_Off);
            };
            VARIANT oldV, newV;
            VariantInit(&oldV);
            VariantInit(&newV);
            oldV.vt = newV.vt = VT_I4;
            oldV.lVal = toggle(it->second.first);
            newV.lVal = toggle(n.state);
            UiaRaiseAutomationPropertyChangedEvent(p, UIA_ToggleToggleStatePropertyId, oldV, newV);
            p->Release();
            if (view->retired) return;
        }
    }
    if (focused && focused != focusedBefore && GetFocus() == view->hwnd) {
        UIANode* p = new UIANode(view->webviewId, focused);
        UiaRaiseAutomationEvent(p, UIA_AutomationFocusChangedEventId);
        p->Release();
    }
}
// ---- window procedure ----

static LRESULT CALLBACK uiViewWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    auto* view = static_cast<WGPUView*>(GetPropW(hwnd, kUIViewProp));
    if (uiHostDebug() && ((msg >= WM_KEYFIRST && msg <= WM_KEYLAST) || (msg >= WM_IME_STARTCOMPOSITION && msg <= WM_IME_KEYLAST) || msg == WM_IME_ENDCOMPOSITION || msg == WM_SETFOCUS || msg == WM_KILLFOCUS)) {
        fprintf(stderr, "[ebui host] msg=0x%04x wp=0x%llx lp=0x%llx\n", msg, (unsigned long long)wParam, (unsigned long long)lParam);
    }
    if (!view) return DefWindowProcW(hwnd, msg, wParam, lParam);
    WGPUView::Activity active(view);
    const WNDPROC original = view->ui.originalProc;
    if (view->retired && msg != WM_DESTROY && msg != WM_NCDESTROY)
        return CallWindowProcW(original, hwnd, msg, wParam, lParam);
    switch (msg) {
    case WM_DROPFILES: {
        HDROP files = reinterpret_cast<HDROP>(wParam);
        POINT pt{};
        const UIViewHandlers h = uiInputHandlersOf(view);
        const double scale = uiScaleOf(view);
        if (!view->dropTarget && h.fileDrop && DragQueryPoint(files, &pt) &&
            h.fileDrop(h.ctx, pt.x / scale, pt.y / scale, nullptr)) {
            UINT count = DragQueryFileW(files, 0xffffffff, nullptr, 0);
            for (UINT i = 0; i < count; ++i) {
                UINT len = DragQueryFileW(files, i, nullptr, 0);
                if (!len || len > 32767) continue;
                std::wstring path(len + 1, L'\0');
                if (DragQueryFileW(files, i, path.data(), len + 1) != len) continue;
                path.resize(len);
                std::string utf8;
                if (electrobun::wideToUtf8(path, utf8))
                    h.fileDrop(h.ctx, pt.x / scale, pt.y / scale, utf8.c_str());
            }
        }
        DragFinish(files);
        return 0;
    }
    case WM_NCHITTEST:
        // STATIC windows are transparent to the mouse
        return view->isMousePassthroughEnabled ? HTTRANSPARENT : HTCLIENT;
    case WM_SETCURSOR:
        if (LOWORD(lParam) == HTCLIENT) {
            SetCursor(g_uiCursorHidden.load() ? nullptr : g_uiCursor.load());
            return TRUE;
        }
        break;
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        // Internal pacing paints have no update region. GDI components only
        // need to replay unchanged pixels on a real exposure.
        if (GetUpdateRect(hwnd, nullptr, FALSE)) view->ui.exposed = true;
        ValidateRect(hwnd, nullptr);
        uiPaintFrame(view);
        return 0;
    }
    case WM_SHOWWINDOW:
        // SW_PARENTCLOSING and SW_PARENTOPENING describe the ancestor.
        if (!lParam && view->ui.delayedFrame.setHidden(hwnd, !wParam) && uiHandlersOf(view).frame)
            uiScheduleFrame(view);
        break;
    case WM_TIMER:
        if (view->ui.delayedFrame.take(hwnd, wParam)) {
            // Handler changes can be published before their event-thread
            // uninstall runs. Never forward this wake to another attachment.
            std::lock_guard<std::mutex> lock(view->ui.mutex);
            const auto& h = view->ui.handlers;
            if (h.frame && h.attachment == view->ui.frameAttachment)
                uiScheduleFrame(view);
            return 0;
        }
        if (wParam != 0 && uiPaintFrame(view, static_cast<uint64_t>(wParam))) return 0;
        break;
    case WM_SIZE:
    case WM_DPICHANGED_AFTERPARENT:
        // draw at the new size now, so live resizes don't show stale frames
        uiRunFrame(view);
        break;
    case WM_MOUSEMOVE:
        if (!view->ui.pointerInside) {
            view->ui.pointerInside = true;
            TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
            TrackMouseEvent(&track);
            uiPointer(view, 4, GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam), 0, 0);
        }
        uiPointer(view, 0, GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam), 0, 0);
        return 0;
    case WM_MOUSELEAVE:
        view->ui.pointerInside = false;
        uiPointer(view, 5, 0, 0, 0, 0);
        return 0;
    case WM_LBUTTONDOWN: case WM_LBUTTONDBLCLK:
    case WM_RBUTTONDOWN: case WM_RBUTTONDBLCLK:
    case WM_MBUTTONDOWN: case WM_MBUTTONDBLCLK: {
        view->ui.wantsFocus = true;
        uiTakeFocus(view);
        uiCompleteComposition(view);
        SetCapture(hwnd);
        // DOM-ish button numbers as on macOS: 0 primary, 1 secondary, 2 other
        const double button = (msg == WM_LBUTTONDOWN || msg == WM_LBUTTONDBLCLK) ? 0
                              : (msg == WM_RBUTTONDOWN || msg == WM_RBUTTONDBLCLK) ? 1 : 2;
        uiPointer(view, 1, GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam), button, 0);
        return 0;
    }
    case WM_LBUTTONUP: case WM_RBUTTONUP: case WM_MBUTTONUP: {
        const double button = msg == WM_LBUTTONUP ? 0 : msg == WM_RBUTTONUP ? 1 : 2;
        if (!(wParam & (MK_LBUTTON | MK_RBUTTON | MK_MBUTTON)) && GetCapture() == hwnd) ReleaseCapture();
        uiPointer(view, 2, GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam), button, 0);
        return 0;
    }
    case WM_MOUSEWHEEL:
    case WM_MOUSEHWHEEL:
        uiWheel(view, wParam, lParam, msg == WM_MOUSEHWHEEL);
        return 0;
    case WM_MOUSEACTIVATE:
        return MA_ACTIVATE;
    case WM_GETOBJECT:
        if ((LONG)lParam == UiaRootObjectId) {
            if (UIARoot* root = uiA11yRootFor(view)) return UiaReturnRawElementProvider(hwnd, wParam, lParam, root);
        }
        break;
    case WM_GETDLGCODE:
        return DLGC_WANTALLKEYS | DLGC_WANTCHARS | DLGC_WANTARROWS | DLGC_WANTTAB;
    case WM_KEYDOWN:
    case WM_KEYUP:
        uiHandleKey(view, msg, wParam, lParam);
        return 0;
    case WM_SYSKEYDOWN:
    case WM_SYSKEYUP:
        uiHandleKey(view, msg, wParam, lParam);
        // keep Alt+F4, Alt+Space and menu access
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    case kUIImeEndResult:
        view->ui.imeEcho.expire(wParam);
        return 0;
    case WM_IME_CHAR:
        if (!uiInputHandlersOf(view).attachment) return 0;
        if (view->ui.imeEcho.consume((wchar_t)wParam)) return 0;
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    case WM_CHAR:
        if (view->ui.imeEcho.consume((wchar_t)wParam)) return 0;
        uiHandleChar(view, (wchar_t)wParam);
        return 0;
    case WM_UNICHAR:
        if (wParam == UNICODE_NOCHAR) return TRUE;
        break;
    case WM_SETFOCUS:
        if (uiHostDebug()) {
            HIMC imc = ImmGetContext(hwnd);
            fprintf(stderr, "[ebui host] focus himc=%p open=%d hkl=%p\n", (void*)imc,
                    imc ? ImmGetOpenStatus(imc) : -1, (void*)GetKeyboardLayout(0));
            if (imc) ImmReleaseContext(hwnd, imc);
        }
        view->ui.highSurrogate = 0;
        uiUpdateImeWindow(view);
        uiScheduleFrame(view);
        return 0;
    case WM_KILLFOCUS: {
        uiReleaseSceneShift(view);
        uiCompleteComposition(view);
        view->ui.imeEcho.reset();
        view->ui.highSurrogate = 0;
        // focus moved to another view of this window: stop reclaiming it
        HWND next = (HWND)wParam;
        if (next && GetAncestor(next, GA_ROOT) == GetAncestor(hwnd, GA_ROOT) &&
            next != GetAncestor(hwnd, GA_ROOT)) {
            view->ui.wantsFocus = false;
        }
        return 0;
    }
    case WM_IME_SETCONTEXT:
        // the UI draws the composition inline
        return DefWindowProcW(hwnd, msg, wParam, lParam & ~ISC_SHOWUICOMPOSITIONWINDOW);
    case WM_IME_STARTCOMPOSITION:
        view->ui.imeEcho.reset();
        view->ui.suppressChar = false;
        view->ui.composing = true;
        uiUpdateImeWindow(view);
        return 0;
    case WM_IME_COMPOSITION:
        uiImeComposition(view, lParam);
        return 0;
    case WM_IME_ENDCOMPOSITION:
        if (view->ui.composing) {
            view->ui.composing = false;
            uiSetMarkedText(view, L"", 0);
        }
        return 0;
    case WM_UNDO:
        uiShortcut(view, "z", 2);
        return TRUE;
    case WM_CUT:
        uiShortcut(view, "x", 2);
        return 0;
    case WM_COPY:
        uiShortcut(view, "c", 2);
        return 0;
    case WM_PASTE:
        uiShortcut(view, "v", 2);
        return 0;
    case EM_SETSEL:
        uiShortcut(view, "a", 2);
        return 0;
    case WM_DESTROY:
        file_drag::detach(hwnd, view->dropTarget);
        break;
    case WM_NCDESTROY: {
        view->ui.delayedFrame.cancel(hwnd);
        uiRetireFrameSchedule(view, hwnd);
        RemovePropW(hwnd, kUIViewProp);
        SetWindowLongPtrW(hwnd, GWLP_WNDPROC, (LONG_PTR)original);
        view->ui.installed = false;
        view->ui.inputAttachment = 0;
        view->ui.originalProc = nullptr;
        return CallWindowProcW(original, hwnd, msg, wParam, lParam);
    }
    default:
        break;
    }
    // A nested parent close can already have delivered WM_NCDESTROY.
    if (!view->ui.installed) return 0;
    return CallWindowProcW(original, hwnd, msg, wParam, lParam);
}

// The subclass can outlive an attachment when a queued detach is superseded.
// Cancel retired input without uninstalling the replacement's frame machinery.
static void uiResetAttachmentInput(WGPUView* view) {
    const HWND hwnd = view->hwnd;
    view->ui.inputAttachment = 0;
    view->ui.sceneShiftDown = false;
    if (hwnd && view->ui.composing) {
        view->ui.composing = false;
        if (HIMC imc = ImmGetContext(hwnd)) {
            ImmNotifyIME(imc, NI_COMPOSITIONSTR, CPS_CANCEL, 0);
            ImmReleaseContext(hwnd, imc);
        }
    }
    // Both IMM and capture changes can dispatch messages synchronously.
    if (view->ui.inputAttachment || !view->ui.installed) return;
    if (hwnd && GetCapture() == hwnd) ReleaseCapture();
    if (view->ui.inputAttachment || !view->ui.installed) return;
    view->ui.pointerInside = false;
    view->ui.suppressChar = false;
    view->ui.highSurrogate = 0;
    view->ui.composing = false;
    view->ui.imeEcho.reset();
}

static void uiInstallInput(WGPUView* view, const electrobun::UIHandlerChange& change) {
    if (!view->hwnd) return;
    if (view->ui.installed) {
        if (view->ui.inputAttachment == change.attachment) return;
        uiResetAttachmentInput(view);
        const auto h = uiHandlersOf(view);
        if (!change.current(h.attachment) || !view->ui.installed || !view->hwnd) return;
        view->ui.inputAttachment = change.attachment;
        DragAcceptFiles(view->hwnd, !view->dropTarget && h.fileDrop != nullptr);
        return;
    }
    SetPropW(view->hwnd, kUIViewProp, view);
    view->ui.originalProc =
        (WNDPROC)SetWindowLongPtrW(view->hwnd, GWLP_WNDPROC, (LONG_PTR)uiViewWndProc);
    view->ui.installed = true;
    view->ui.inputAttachment = change.attachment;
    view->ui.delayedFrame.setHidden(view->hwnd, !(GetWindowLongPtrW(view->hwnd, GWL_STYLE) & WS_VISIBLE));
    view->ui.wantsFocus = true;
    if (!g_uiCursor.load()) g_uiCursor.store(LoadCursor(nullptr, IDC_ARROW));
    // the window may already be active
    HWND root = GetAncestor(view->hwnd, GA_ROOT);
    HWND focus = GetFocus();
    if (root && GetForegroundWindow() == root && (!focus || focus == root || GetParent(focus) == root)) {
        uiTakeFocus(view);
    }
}

static void uiUninstallInput(WGPUView* view, const electrobun::UIHandlerChange* change = nullptr) {
    view->ui.delayedFrame.cancel(view->hwnd);
    if (!view->ui.installed) {
        uiRetireFrameSchedule(view, view->hwnd, change);
        return;
    }
    uiResetAttachmentInput(view);
    if (!view->ui.installed || (change && !change->current(uiHandlersOf(view).attachment))) return;
    if (view->hwnd) {
        DragAcceptFiles(view->hwnd, FALSE);
        SetWindowLongPtrW(view->hwnd, GWLP_WNDPROC, (LONG_PTR)view->ui.originalProc);
        RemovePropW(view->hwnd, kUIViewProp);
    }
    view->ui.installed = false;
    view->ui.originalProc = nullptr;
    view->ui.exposed = false;
    // Retire after composition teardown, whose callbacks can request a frame.
    // The WGPU view may stay alive and accept a fresh UI attachment later.
    view->ui.delayedFrame.cancel(view->hwnd);
    uiRetireFrameSchedule(view, view->hwnd, change);
}

ELECTROBUN_EXPORT void wgpuViewCompositionRelease(AbstractView* abstractView);

static void uiBeginViewRemoval(WGPUView* view) {
    view->ui.delayedFrame.cancel(view->hwnd);
    uiRetireFrameSchedule(view, view->hwnd, nullptr, true);
    uiA11yDisconnect(view->webviewId);
}

static void uiHostViewRemoved(WGPUView* view) {
    file_drag::detach(view->hwnd, view->dropTarget);
    // Retire the UI attachment while its native surface is still valid. Both
    // registration and removal run on the event thread. Clear the hook before
    // invoking it, and hold no mutex: detach reenters the handler setters.
    const auto destroy = view->ui.destroy;
    void* destroyCtx = view->ui.destroyCtx;
    view->ui.destroy = nullptr;
    view->ui.destroyCtx = nullptr;
    if (destroy) destroy(destroyCtx);
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        view->ui.handlers = {};
        view->ui.motion = {};
    }
    wgpuViewCompositionRelease(view);
    uiUninstallInput(view);
}

// Synthetic UI input enters the event thread before taking the UI core lock:
// clipboard and window-drag operations may synchronously call Win32 here.
ELECTROBUN_EXPORT void uiRunOnMainThread(void (*callback)(void*), void* ctx) {
    if (!callback) return;
    MainThreadDispatcher::dispatch_sync([callback, ctx]() { callback(ctx); });
}

// Called on the native event thread by the UI host, outside the UI core lock.
ELECTROBUN_EXPORT void wgpuViewSetUIDestroyHandler(AbstractView* abstractView, void* ctx,
                                                   UIViewDestroyCallback destroy) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view) return;
    view->ui.destroyCtx = ctx;
    view->ui.destroy = destroy;
}

// Route a WGPU view's input and frames to the native UI core. Any thread;
// does not wait for the main thread (the caller holds the UI lock, which
// main-thread callbacks also take).
ELECTROBUN_EXPORT void wgpuViewSetUIHandlers(AbstractView* abstractView, void* ctx,
                                             UIViewPointerCallback pointer, UIViewKeyCallback key,
                                             UIViewTextCallback text, UIViewFrameCallback frame) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view) return;
    const uint32_t id = view->webviewId;
    const electrobun::UIHandlerChange change(pointer || key || text || frame);
    uint64_t retired = 0;
    {
        std::scoped_lock lock(view->ui.mutex, g_uiFrameMutex);
        if (view->retired) return;
        auto it = g_uiFrames.find(id);
        if (it != g_uiFrames.end()) retired = it->second.retire();
        view->ui.motion = {};
        view->ui.handlers.attachment = change.attachment;
        view->ui.handlers.fileDrop = nullptr;
        view->ui.handlers.ctx = ctx;
        view->ui.handlers.pointer = pointer;
        view->ui.handlers.key = key;
        view->ui.handlers.text = text;
        view->ui.handlers.frame = frame;
    }
    MainThreadDispatcher::dispatch_async([owner, change, retired]() {
        auto* view = owner.get();
        if (view->retired) return;
        WGPUView::Activity active(view);
        // A later registration may already own a new flight. Its ticket
        // cannot match this one, so retire only the old watchdog here.
        if (retired && view->hwnd) KillTimer(view->hwnd, static_cast<UINT_PTR>(retired));
        if (!change.current(uiHandlersOf(view).attachment)) return;
        if (change.enable) {
            // A newer frame may already have armed this attachment.
            if (view->ui.frameAttachment != change.attachment)
                view->ui.delayedFrame.cancel(view->hwnd);
            uiInstallInput(view, change);
        } else {
            uiUninstallInput(view, &change);
        }
    });
}

// Called on the UI thread after the main handlers have been published.
// Their asynchronous input installation does not gate the initial sample.
ELECTROBUN_EXPORT void wgpuViewSetUIMotionHandler(AbstractView* abstractView, void* ctx,
                                                   UIMotionSubscription::Callback callback) {
    auto view = liveWGPUView(abstractView);
    if (!view || !view->hwnd || GetWindowThreadProcessId(view->hwnd, nullptr) != GetCurrentThreadId()) return;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        const auto& h = view->ui.handlers;
        if (view->retired || ctx != h.ctx || !(h.pointer || h.key || h.text || h.frame)) return;
        if (view->ui.motion.callback != callback) view->ui.motion = {callback};
    }
    if (callback) uiPublishMotion(view.get(), readReducedMotion());
}

ELECTROBUN_EXPORT void wgpuViewSetUIFileDropHandler(AbstractView* abstractView, void* ctx,
                                                     UIFileDropCallback callback) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view) return;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        if (ctx != view->ui.handlers.ctx || !view->ui.handlers.pointer) return;
        view->ui.handlers.fileDrop = callback;
    }
    MainThreadDispatcher::dispatch_async([owner, ctx]() {
        auto* current = owner.get();
        if (current->retired || !current->hwnd) return;
        const auto h = uiHandlersOf(current);
        if (h.ctx == ctx) DragAcceptFiles(current->hwnd, !current->dropTarget && h.fileDrop != nullptr);
    });
}

// Only retained WGPU surfaces opt into OLE. Never dereference a caller's
// pointer before matching the live registry entry on the event thread.
ELECTROBUN_EXPORT uint32_t electrobunNativeSetFileDrop(
    void* ptr, uint32_t id, uint64_t generation, file_drag::Deliver deliver) {
    const auto owner = liveWGPUView(ptr);
    return dispatchWindowOperation([=]() -> uint32_t {
        auto* view = uiViewById(id);
        if (!view || view != owner.get() || !IsWindow(view->hwnd)) return 6;
        WGPUView::Activity active(view);
        const auto hwnd = view->hwnd;
        const auto result = file_drag::attach(hwnd, view->dropTarget, id, generation, deliver);
        if (uiViewById(id) == view && view->hwnd == hwnd) {
            const auto h = uiHandlersOf(view);
            DragAcceptFiles(hwnd, !view->dropTarget && h.fileDrop != nullptr);
        }
        return result;
    });
}

static uint32_t startViewFileDrag(bool browser,
    void* ptr, uint32_t id, const char* const* files, uint32_t count,
    uint32_t actions, uint64_t token, file_drag::Done done) {
    if (!files || !count || count > file_drag::maxFiles || !done || !actions || (actions & ~3u)) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (!MainThreadDispatcher::message_window()) return 1;
    try {
        std::vector<std::wstring> paths(count);
        size_t total = 0;
        for (uint32_t i = 0; i < count; ++i) {
            if (!files[i]) return 5;
            const size_t len = strnlen(files[i], file_drag::maxPath + 1);
            if (len > file_drag::maxPath || (total += len) > file_drag::maxTotal ||
                !utf8ToWide({files[i], len}, paths[i]) || !std::filesystem::path(paths[i]).is_absolute())
                return 5;
        }
        if (browser) {
            const auto owner = retainedWebviewById(id);
            if (!owner || owner.get() != ptr) return 6;
            return dispatchWindowOperation([&]() -> uint32_t {
                if (retainedWebviewById(id) != owner || owner->isHidden()) return 6;
                HWND child = nullptr;
                if (auto web = std::dynamic_pointer_cast<WebView2View>(owner)) {
                    if (web->isRemoved()) return 6;
                    child = web->getNativeChildWindow();
                } else if (auto cef = std::dynamic_pointer_cast<CEFView>(owner)) {
                    auto instance = cef->getBrowser();
                    if (instance && instance->GetHost()) child = instance->GetHost()->GetWindowHandle();
                }
                if (!child || !IsWindowVisible(child)) return 1;
                const HWND captured = file_drag::browserCapture(child);
                if (!captured) return 2;
                const bool posted = MainThreadDispatcher::dispatch_async([=, paths = std::move(paths)] {
                    uint32_t action = 0, status = 6;
                    if (g_eventLoopStopping.load()) status = 9;
                    else if (retainedWebviewById(id) == owner && !owner->isHidden() && IsWindowVisible(child)) {
                        try { status = file_drag::start(child, paths, actions, action, captured); }
                        catch (...) { status = 4; }
                    }
                    done(token, status, action);
                });
                return posted ? 0 : 4;
            });
        }
        const auto owner = liveWGPUView(ptr);
        // Shell drag runs a nested message loop. Start after the pointer
        // callback has returned and released the UI lock.
        return dispatchWindowOperation([&]() -> uint32_t {
            auto* source = uiViewById(id);
            if (!source || source != owner.get() || !IsWindow(source->hwnd)) return 6;
            if (!file_drag::ownsGesture(source->hwnd)) return 2;
            const bool posted = MainThreadDispatcher::dispatch_async([=, paths = std::move(paths)] {
                uint32_t action = 0, status = 6;
                auto* view = uiViewById(id);
                if (g_eventLoopStopping.load()) status = 9;
                else if (view && view == owner.get() && IsWindow(view->hwnd)) {
                    try { status = file_drag::start(view->hwnd, paths, actions, action); }
                    catch (...) { status = 4; }
                }
                done(token, status, action);
            });
            return posted ? 0 : 4;
        });
    } catch (...) { return 4; }
}

ELECTROBUN_EXPORT uint32_t electrobunNativeDragFiles(
    void* ptr, uint32_t id, const char* const* files, uint32_t count,
    uint32_t actions, uint64_t token, file_drag::Done done) {
    return startViewFileDrag(false, ptr, id, files, count, actions, token, done);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeDragWebviewFiles(
    void* ptr, uint32_t id, const char* const* files, uint32_t count,
    uint32_t actions, uint64_t token, file_drag::Done done) {
    return startViewFileDrag(true, ptr, id, files, count, actions, token, done);
}

// Request one frame callback at the next display refresh (any thread).
ELECTROBUN_EXPORT void wgpuViewRequestFrame(AbstractView* abstractView) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view) return;
    uiScheduleFrame(view);
}

// Event thread, from the current frame handler. A delayed timer requests
// the regular paced frame instead of entering the renderer from WM_TIMER.
ELECTROBUN_EXPORT bool wgpuViewRequestFrameAfter(AbstractView* abstractView, uint32_t delayMs) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view || !view->hwnd || GetWindowThreadProcessId(view->hwnd, nullptr) != GetCurrentThreadId() ||
        !view->ui.installed || !view->ui.inFrame) return false;
    UINT_PTR ticket;
    {
        std::lock_guard<std::mutex> lock(g_uiFrameMutex);
        ticket = uiNextFrameTicket();
    }
    return view->ui.delayedFrame.arm(view->hwnd, ticket, delayMs);
}

// Main-thread only. Kept until the next frame even when a nested paint
// was deferred while the presenter was submitting a frame.
ELECTROBUN_EXPORT bool wgpuViewTakeUIExposure(AbstractView* abstractView) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view || !view->ui.exposed) return false;
    view->ui.exposed = false;
    return true;
}

// View size in logical px and the device scale. Main thread.
ELECTROBUN_EXPORT void wgpuViewGetMetrics(AbstractView* abstractView, double* width, double* height,
                                          double* scale) {
    *width = 0;
    *height = 0;
    *scale = 1;
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view || !view->hwnd) return;
    RECT rc = {};
    GetClientRect(view->hwnd, &rc);
    *scale = uiScaleOf(view);
    *width = (rc.right - rc.left) / *scale;
    *height = (rc.bottom - rc.top) / *scale;
}

// Caret rectangle (view coordinates, logical px) for the IME windows.
ELECTROBUN_EXPORT void wgpuViewSetImeRect(AbstractView* abstractView, double x, double y, double w,
                                          double h) {
    const auto owner = liveWGPUView(abstractView);
    if (!owner) return;
    auto apply = [owner, x, y, w, h]() {
        auto* view = owner.get();
        if (view->retired) return;
        view->ui.imeX = x;
        view->ui.imeY = y;
        view->ui.imeW = w;
        view->ui.imeH = h;
        uiUpdateImeWindow(view);
    };
    if (MainThreadDispatcher::is_main_thread()) {
        apply();
    } else {
        MainThreadDispatcher::dispatch_async(apply);
    }
}

// Begin a window move from the current primary-button press (main thread,
// from the pointer callback). Modal like the macOS version: the system move
// loop runs until the button is released; returns true if the window moved,
// so a press that didn't move it still counts as a click.
ELECTROBUN_EXPORT bool wgpuViewBeginWindowDrag(AbstractView* abstractView) {
    const auto owner = liveWGPUView(abstractView);
    auto* view = owner.get();
    if (!view || !view->hwnd || !(GetKeyState(VK_LBUTTON) & 0x8000)) return false;
    HWND root = GetAncestor(view->hwnd, GA_ROOT);
    if (!root) return false;
    RECT before = {}, after = {};
    GetWindowRect(root, &before);
    POINT pt;
    GetCursorPos(&pt);
    ReleaseCapture();
    SendMessageW(root, WM_NCLBUTTONDOWN, HTCAPTION, MAKELPARAM(pt.x, pt.y));
    GetWindowRect(root, &after);
    return before.left != after.left || before.top != after.top || before.right != after.right ||
           before.bottom != after.bottom;
}

// Set the mouse cursor (CSS cursor name) for UI views. Any thread.
ELECTROBUN_EXPORT void uiSetCursor(const char* name) {
    const std::string css = name && *name ? name : "default";
    LPCTSTR id = IDC_ARROW;
    if (css == "pointer") id = IDC_HAND;
    else if (css == "text" || css == "vertical-text") id = IDC_IBEAM;
    else if (css == "move" || css == "all-scroll" || css == "grabbing") id = IDC_SIZEALL;
    else if (css == "grab") id = IDC_HAND;
    else if (css == "not-allowed" || css == "no-drop") id = IDC_NO;
    else if (css == "wait") id = IDC_WAIT;
    else if (css == "progress") id = IDC_APPSTARTING;
    else if (css == "crosshair" || css == "cell") id = IDC_CROSS;
    else if (css == "help" || css == "context-menu") id = IDC_HELP;
    else if (css == "ew-resize" || css == "col-resize" || css == "e-resize" || css == "w-resize") id = IDC_SIZEWE;
    else if (css == "ns-resize" || css == "row-resize" || css == "n-resize" || css == "s-resize") id = IDC_SIZENS;
    else if (css == "nesw-resize" || css == "ne-resize" || css == "sw-resize") id = IDC_SIZENESW;
    else if (css == "nwse-resize" || css == "nw-resize" || css == "se-resize") id = IDC_SIZENWSE;
    g_uiCursorHidden.store(css == "none");
    g_uiCursor.store(LoadCursor(nullptr, id));
    if (MainThreadDispatcher::is_main_thread()) {
        uiApplyCursor();
    } else {
        MainThreadDispatcher::dispatch_async([]() { uiApplyCursor(); });
    }
}

// Free a string returned by clipboardReadText (the caller's C runtime may
// not be this library's).
ELECTROBUN_EXPORT void clipboardFreeText(const char* text) {
    free((void*)text);
}

// ----------------------- WGPU Main-Thread Shims -----------------------

typedef void* (*PFN_wgpuInstanceCreateSurface)(void* instance, const void* descriptor);
typedef void (*PFN_wgpuSurfaceConfigure)(void* surface, const void* config);
typedef void (*PFN_wgpuSurfaceGetCurrentTexture)(void* surface, void* surfaceTexture);
typedef int32_t (*PFN_wgpuSurfacePresent)(void* surface);
typedef WGPUFuture (*PFN_wgpuQueueOnSubmittedWorkDone)(WGPUQueue queue, WGPUQueueWorkDoneCallbackInfo callbackInfo);
typedef WGPUFuture (*PFN_wgpuBufferMapAsync)(WGPUBuffer buffer, WGPUMapMode mode, size_t offset, size_t size, WGPUBufferMapCallbackInfo callbackInfo);
typedef WGPUWaitStatus (*PFN_wgpuInstanceWaitAny)(WGPUInstance instance, size_t futureCount, WGPUFutureWaitInfo* futures, uint64_t timeoutNS);

static HMODULE wgpuLibHandle = nullptr;
static PFN_wgpuInstanceCreateSurface p_wgpuInstanceCreateSurface = nullptr;
static PFN_wgpuSurfaceConfigure p_wgpuSurfaceConfigure = nullptr;
static PFN_wgpuSurfaceGetCurrentTexture p_wgpuSurfaceGetCurrentTexture = nullptr;
static PFN_wgpuSurfacePresent p_wgpuSurfacePresent = nullptr;
static PFN_wgpuQueueOnSubmittedWorkDone p_wgpuQueueOnSubmittedWorkDone = nullptr;
static PFN_wgpuBufferMapAsync p_wgpuBufferMapAsync = nullptr;
static PFN_wgpuInstanceWaitAny p_wgpuInstanceWaitAny = nullptr;


// ----------------------- WGPU adapter and surface helpers -----------------------

// Helper for formatted WGPU logging
// Uses fprintf(stderr) + fflush for immediate visibility, plus the normal log() for file output
static void wgpu_log(const char* fmt, ...) {
    char buf[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    fprintf(stderr, "[WGPU] %s\n", buf);
    fflush(stderr);
    std::cout << "[WGPU] " << buf << std::endl;
    std::cout.flush();
}

// DComp zero-copy bridge function pointers (SharedTextureMemory API)
static WGPUProcDeviceHasFeature p_wgpuDeviceHasFeature = nullptr;
static WGPUProcDeviceImportSharedFence p_wgpuDeviceImportSharedFence = nullptr;
static WGPUProcDeviceImportSharedTextureMemory p_wgpuDeviceImportSharedTextureMemory = nullptr;
static WGPUProcSharedTextureMemoryGetProperties p_wgpuSharedTextureMemoryGetProperties = nullptr;
static WGPUProcSharedTextureMemoryCreateTexture p_wgpuSharedTextureMemoryCreateTexture = nullptr;
static WGPUProcSharedTextureMemoryBeginAccess p_wgpuSharedTextureMemoryBeginAccess = nullptr;
static WGPUProcSharedTextureMemoryEndAccess p_wgpuSharedTextureMemoryEndAccess = nullptr;
static WGPUProcSharedTextureMemoryEndAccessStateFreeMembers p_wgpuSharedTextureMemoryEndAccessStateFreeMembers = nullptr;
static WGPUProcSharedTextureMemoryRelease p_wgpuSharedTextureMemoryRelease = nullptr;
static WGPUProcSharedFenceExportInfo p_wgpuSharedFenceExportInfo = nullptr;
static WGPUProcSharedFenceRelease p_wgpuSharedFenceRelease = nullptr;
static WGPUProcTextureDestroy p_wgpuTextureDestroy = nullptr;
static WGPUProcTextureGetUsage p_wgpuTextureGetUsage = nullptr;
static WGPUProcTextureAddRef p_wgpuTextureAddRef = nullptr;
static WGPUProcTextureRelease p_wgpuTextureRelease = nullptr;
static HMODULE loadWgpuLibrary();  // forward declaration

static bool ensureDCompSymbols() {
    // Publish the entire table together. Failed loads remain retryable.
    static std::atomic<bool> ready{false};
    if (ready.load(std::memory_order_acquire)) return true;
    static std::mutex initMutex;
    std::lock_guard<std::mutex> lock(initMutex);
    if (ready.load(std::memory_order_relaxed)) return true;
    HMODULE handle = loadWgpuLibrary();
    if (!handle) return false;
#define LOAD_DCOMP_SYM(name) \
    p_##name = (decltype(p_##name))GetProcAddress(handle, #name); \
    if (!p_##name) { printf("[DComp] missing symbol " #name "\n"); return false; }
    LOAD_DCOMP_SYM(wgpuDeviceHasFeature);
    LOAD_DCOMP_SYM(wgpuDeviceImportSharedFence);
    LOAD_DCOMP_SYM(wgpuDeviceImportSharedTextureMemory);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryGetProperties);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryCreateTexture);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryBeginAccess);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryEndAccess);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryEndAccessStateFreeMembers);
    LOAD_DCOMP_SYM(wgpuSharedTextureMemoryRelease);
    LOAD_DCOMP_SYM(wgpuSharedFenceExportInfo);
    LOAD_DCOMP_SYM(wgpuSharedFenceRelease);
    LOAD_DCOMP_SYM(wgpuTextureDestroy);
    LOAD_DCOMP_SYM(wgpuTextureGetUsage);
    LOAD_DCOMP_SYM(wgpuTextureAddRef);
    LOAD_DCOMP_SYM(wgpuTextureRelease);
#undef LOAD_DCOMP_SYM
    ready.store(true, std::memory_order_release);
    return true;
}

// DirectComposition zero-copy bridge state (per-surface)
struct DCompBridgeState {
    DCompCompositor compositor;
    ComPtr<ID3D12Resource> stagingDx12;
    ComPtr<ID3D11Device5> presentDevice;
    ComPtr<ID3D11DeviceContext4> presentContext;
    ComPtr<ID3D11Texture2D> presentStagingTex;
    ComPtr<ID3D11Fence> presentationFence;
    WGPUSharedFence presentationSharedFence = nullptr;
    uint64_t presentationFenceValue = 0;
    bool presentationFencePending = false;
    HANDLE stagingSharedHandle = nullptr;
    WGPUSharedTextureMemory sharedTexMem = nullptr;
    WGPUTexture zeroCopyTexture = nullptr;
    std::mutex frameMutex;
    bool accessActive = false;
    std::atomic<bool> unusable{false};
    WGPUDevice wgpuDevice = nullptr;
    WGPUTextureUsage surfaceUsage = WGPUTextureUsage_None;
    uint32_t width = 0;
    uint32_t height = 0;

    void cleanup() {
        std::lock_guard<std::mutex> lock(frameMutex);
        if (accessActive && sharedTexMem && zeroCopyTexture &&
            p_wgpuSharedTextureMemoryEndAccess &&
            p_wgpuSharedTextureMemoryEndAccessStateFreeMembers) {
            WGPUSharedTextureMemoryEndAccessState endState =
                WGPU_SHARED_TEXTURE_MEMORY_END_ACCESS_STATE_INIT;
            p_wgpuSharedTextureMemoryEndAccess(sharedTexMem, zeroCopyTexture, &endState);
            p_wgpuSharedTextureMemoryEndAccessStateFreeMembers(endState);
            accessActive = false;
        }

        if (zeroCopyTexture) {
            if (p_wgpuTextureDestroy) p_wgpuTextureDestroy(zeroCopyTexture);
            // Release our internal ref (the one from SharedTextureMemoryCreateTexture)
            if (p_wgpuTextureRelease) p_wgpuTextureRelease(zeroCopyTexture);
            zeroCopyTexture = nullptr;
        }
        if (sharedTexMem) {
            if (p_wgpuSharedTextureMemoryRelease) p_wgpuSharedTextureMemoryRelease(sharedTexMem);
            sharedTexMem = nullptr;
        }
        if (presentationSharedFence) {
            if (p_wgpuSharedFenceRelease) p_wgpuSharedFenceRelease(presentationSharedFence);
            presentationSharedFence = nullptr;
        }
        presentationFence.Reset();
        presentationFencePending = false;
        presentStagingTex.Reset();
        stagingDx12.Reset();
        if (stagingSharedHandle) {
            CloseHandle(stagingSharedHandle);
            stagingSharedHandle = nullptr;
        }
        presentContext.Reset();
        presentDevice.Reset();
        compositor.shutdown();
    }

    ~DCompBridgeState() { cleanup(); }
};

extern "C++" {

static std::shared_ptr<DCompBridgeState> makeDCompBridge() {
    return std::shared_ptr<DCompBridgeState>(
        new DCompBridgeState(),
        [](DCompBridgeState* bridge) {
            MainThreadDispatcher::dispatch_sync([bridge]() { delete bridge; });
        });
}

static void destroyDCompBridgeOnMainThread(std::shared_ptr<DCompBridgeState> bridge) {
    bridge.reset();
}

static void retireDCompBridge(
    void* surface,
    const std::shared_ptr<DCompBridgeState>& expectedBridge) {
    std::shared_ptr<DCompBridgeState> retiredBridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(surface);
        if (it != g_dcompBridges.end() && it->second == expectedBridge) {
            retiredBridge = std::move(it->second);
            g_dcompBridges.erase(it);
        }
    }
    destroyDCompBridgeOnMainThread(std::move(retiredBridge));
}

static bool drainD3D11Context(ID3D11Device* device, ID3D11DeviceContext* context) {
    if (!device || !context) return false;

    D3D11_QUERY_DESC queryDesc = {};
    queryDesc.Query = D3D11_QUERY_EVENT;
    ComPtr<ID3D11Query> eventQuery;
    if (FAILED(device->CreateQuery(&queryDesc, &eventQuery))) return false;

    context->End(eventQuery.Get());
    context->Flush();
    const ULONGLONG deadline = GetTickCount64() + 2000;
    for (;;) {
        BOOL complete = FALSE;
        const HRESULT hr = context->GetData(
            eventQuery.Get(), &complete, sizeof(complete), 0);
        if (hr == S_OK) return complete == TRUE;
        if (hr != S_FALSE || GetTickCount64() >= deadline) return false;
        SwitchToThread();
    }
}

} // extern "C++"

static std::wstring getExecutableDirW() {
    wchar_t buffer[MAX_PATH];
    DWORD len = GetModuleFileNameW(nullptr, buffer, MAX_PATH);
    if (len == 0 || len == MAX_PATH) return L".";
    std::wstring path(buffer, len);
    size_t pos = path.find_last_of(L"\\/");
    if (pos == std::wstring::npos) return L".";
    return path.substr(0, pos);
}

static HMODULE loadWgpuLibrary() {
    // A worker requesting a device can race UI initialization.
    static std::mutex loadMutex;
    std::lock_guard<std::mutex> lock(loadMutex);
    if (wgpuLibHandle) return wgpuLibHandle;
    std::wstring execDir = getExecutableDirW();
    std::vector<std::wstring> candidates = {
        execDir + L"\\webgpu_dawn.dll",
        execDir + L"\\libwebgpu_dawn.dll",
        execDir + L"\\..\\Resources\\webgpu_dawn.dll",
        execDir + L"\\..\\Resources\\libwebgpu_dawn.dll",
    };
    for (const auto& path : candidates) {
        wgpuLibHandle = LoadLibraryW(path.c_str());
        if (wgpuLibHandle) break;
    }
    if (!wgpuLibHandle) {
        wgpuLibHandle = LoadLibraryW(L"webgpu_dawn.dll");
        if (!wgpuLibHandle) wgpuLibHandle = LoadLibraryW(L"libwebgpu_dawn.dll");
    }
    if (!wgpuLibHandle) {
        ::log("WGPU: failed to load webgpu_dawn.dll");
    }
    return wgpuLibHandle;
}

static bool ensureWgpuSymbols() {
    // Publish the entire table together. Failed loads remain retryable.
    static std::atomic<bool> ready{false};
    if (ready.load(std::memory_order_acquire)) return true;
    static std::mutex initMutex;
    std::lock_guard<std::mutex> lock(initMutex);
    if (ready.load(std::memory_order_relaxed)) return true;
    HMODULE handle = loadWgpuLibrary();
    if (!handle) return false;
    p_wgpuInstanceCreateSurface = (PFN_wgpuInstanceCreateSurface)GetProcAddress(handle, "wgpuInstanceCreateSurface");
    p_wgpuSurfaceConfigure = (PFN_wgpuSurfaceConfigure)GetProcAddress(handle, "wgpuSurfaceConfigure");
    p_wgpuSurfaceGetCurrentTexture = (PFN_wgpuSurfaceGetCurrentTexture)GetProcAddress(handle, "wgpuSurfaceGetCurrentTexture");
    p_wgpuSurfacePresent = (PFN_wgpuSurfacePresent)GetProcAddress(handle, "wgpuSurfacePresent");
    p_wgpuQueueOnSubmittedWorkDone = (PFN_wgpuQueueOnSubmittedWorkDone)GetProcAddress(handle, "wgpuQueueOnSubmittedWorkDone");
    p_wgpuBufferMapAsync = (PFN_wgpuBufferMapAsync)GetProcAddress(handle, "wgpuBufferMapAsync");
    p_wgpuInstanceWaitAny = (PFN_wgpuInstanceWaitAny)GetProcAddress(handle, "wgpuInstanceWaitAny");
    if (!p_wgpuInstanceCreateSurface || !p_wgpuSurfaceConfigure || !p_wgpuSurfaceGetCurrentTexture || !p_wgpuSurfacePresent
        || !p_wgpuQueueOnSubmittedWorkDone || !p_wgpuBufferMapAsync || !p_wgpuInstanceWaitAny) {
        ::log("WGPU: missing symbols");
        return false;
    }
    ready.store(true, std::memory_order_release);
    return true;
}

static WGPUProc lookupWgpuSymbol(const char* name) {
    HMODULE handle = loadWgpuLibrary();
    if (!handle) return nullptr;
    auto proc = reinterpret_cast<WGPUProc>(GetProcAddress(handle, name));
    if (!proc) wgpu_log("missing symbol: %s", name);
    return proc;
}

ELECTROBUN_EXPORT void wgpuSurfaceCapabilitiesFreeMembersShim(void* capabilitiesPtr) {
    if (!capabilitiesPtr) return;
    auto freeMembers = reinterpret_cast<WGPUProcSurfaceCapabilitiesFreeMembers>(
        lookupWgpuSymbol("wgpuSurfaceCapabilitiesFreeMembers"));
    if (!freeMembers) return;
    auto* capabilities = static_cast<WGPUSurfaceCapabilities*>(capabilitiesPtr);
    freeMembers(*capabilities);
    *capabilities = {};
}

// The demo has a single active surface. Each queued operation pins the actual
// registered view. The native session and its timer only run on the UI thread.
struct WindowsCube {
    std::shared_ptr<AbstractView> owner;
    HWND window = nullptr;
    HWND container = nullptr;
    UINT_PTR ticket = 0;
    electrobun::cube::Session* session = nullptr;
    bool drawing = false;

    ~WindowsCube() {
        if (session) electrobun::cube::stop(session);
    }
};
static std::shared_ptr<WindowsCube> g_cube;

static bool cubeViewCurrent(const std::shared_ptr<AbstractView>& view, HWND window) {
    if (g_eventLoopStopping.load() || !window || view->hwnd != window ||
        uiViewById(view->webviewId) != view.get() ||
        GetWindowThreadProcessId(window, nullptr) != GetCurrentThreadId() ||
        !IsChild(view->parentWindow, window)) return false;
    const auto* parent = appWindowData(view->parentWindow);
    return !parent || !parent->closing;
}

static LRESULT CALLBACK cubeContainerProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam,
                                          UINT_PTR ticket, DWORD_PTR) {
    // Also handle external DestroyWindow on the native child, without
    // interfering with the child WNDPROC installed by the UI input host.
    if (g_cube && g_cube->container == hwnd && g_cube->ticket == ticket &&
        (msg == WM_DESTROY || (msg == WM_PARENTNOTIFY && LOWORD(wParam) == WM_DESTROY &&
                               reinterpret_cast<HWND>(lParam) == g_cube->window))) {
        stopWgpuCube();
    }
    return DefSubclassProc(hwnd, msg, wParam, lParam);
}

static void stopWgpuCube(const AbstractView* view, HWND parent) {
    if (!g_cube || (view && g_cube->owner.get() != view) ||
        (parent && g_cube->owner->parentWindow != parent)) return;
    // Remove the active identity before any driver call can reenter. A tick
    // already inside Dawn pins this session only until it returns.
    WGPUView::Activity active(static_cast<WGPUView*>(g_cube->owner.get()));
    auto retired = std::move(g_cube);
    KillTimer(retired->window, retired->ticket);
    RemoveWindowSubclass(retired->container, cubeContainerProc, retired->ticket);
}

static void CALLBACK cubeTimerProc(HWND hwnd, UINT, UINT_PTR ticket, DWORD) {
    // KillTimer cannot retract an already retrieved WM_TIMER. The child may
    // even have been replaced and its HWND recycled.
    if (!g_cube || !g_cube->session || g_cube->drawing ||
        g_cube->window != hwnd || g_cube->ticket != ticket) return;
    // Destroy the local cube reference before detaching a retired HWND.
    auto* view = static_cast<WGPUView*>(g_cube->owner.get());
    if (view->retired) return;
    WGPUView::Activity activeView(view);
    const auto cube = g_cube;
    RECT bounds{};
    if (g_eventLoopStopping.load() || !GetClientRect(hwnd, &bounds)) {
        stopWgpuCube();
        return;
    }
    const LONG width = bounds.right - bounds.left;
    const LONG height = bounds.bottom - bounds.top;
    // Let pending requests progress even when there is no drawable area.
    electrobun::cube::Frame frame{0, 0, 0.5f, 0.5f, 0.0f};
    if (width > 1 && height > 1) {
        frame.width = static_cast<uint32_t>(width);
        frame.height = static_cast<uint32_t>(height);
        POINT point;
        if (GetCursorPos(&point) && ScreenToClient(hwnd, &point)) {
            frame.mouseX = std::clamp(static_cast<float>(point.x) / width, 0.0f, 1.0f);
            frame.mouseY = std::clamp(static_cast<float>(point.y) / height, 0.0f, 1.0f);
        }
        frame.mouseDown = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) ? 1.0f : 0.0f;
    }
    cube->drawing = true;
    const bool active = electrobun::cube::tick(cube->session, frame);
    cube->drawing = false;
    if (!active && g_cube == cube) stopWgpuCube();
}

static void logWgpuStringView(const char* prefix, WGPUStringView sv) {
    if (!sv.data) {
        wgpu_log("%s (null)", prefix);
        return;
    }
    size_t len = sv.length == WGPU_STRLEN ? strlen(sv.data) : (size_t)sv.length;
    std::string msg(sv.data, sv.data + len);
    wgpu_log("%s %s", prefix, msg.c_str());
}

static void wgpuUncapturedError(WGPUDevice const* device, WGPUErrorType type, WGPUStringView message, void* userdata1, void* userdata2) {
    (void)device;
    (void)userdata1;
    (void)userdata2;
    char buf[128];
    snprintf(buf, sizeof(buf), "WGPU uncaptured error type=%d:", (int)type);
    logWgpuStringView(buf, message);
}

static void* runOnMainThreadSyncPtr(std::function<void*()> fn) {
    return MainThreadDispatcher::dispatch_sync([&]() -> void* { return fn(); });
}

static void runOnMainThreadSyncVoid(std::function<void()> fn) {
    MainThreadDispatcher::dispatch_sync([&]() { fn(); });
}

ELECTROBUN_EXPORT void* wgpuInstanceCreateSurfaceMainThread(void* instance, void* descriptor) {
    if (!ensureWgpuSymbols()) return nullptr;
    return runOnMainThreadSyncPtr([&]() -> void* {
        return p_wgpuInstanceCreateSurface(instance, descriptor);
    });
}

// Surface-to-HWND mapping for DComp bridge initialization
static std::map<void*, HWND> g_surfaceToHwnd;
static std::mutex g_surfaceToHwndMutex;

ELECTROBUN_EXPORT void* wgpuCreateSurfaceForView(void* wgpuInstance, AbstractView* abstractView) {
    const auto owner = liveWGPUView(abstractView);
    if (!wgpuInstance || !owner || !ensureWgpuSymbols()) return nullptr;

    HWND hwnd = nullptr;
    void* result = runOnMainThreadSyncPtr([&]() -> void* {
        if (owner->retired || !IsWindow(owner->hwnd)) return nullptr;
        WGPUView::Activity active(owner.get());
        hwnd = owner->hwnd;
        WGPUSurfaceSourceWindowsHWND hwndSource = {};
        hwndSource.chain.sType = WGPUSType_SurfaceSourceWindowsHWND;
        hwndSource.hinstance = (void*)GetModuleHandle(NULL);
        hwndSource.hwnd = (void*)hwnd;

        WGPUSurfaceDescriptor surfaceDesc = {};
        surfaceDesc.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&hwndSource);
        return p_wgpuInstanceCreateSurface(wgpuInstance, &surfaceDesc);
    });
    printf("[WGPU] createSurfaceForView: surface=%p\n", result);

    // Store surface → HWND mapping for DComp bridge initialization
    if (result) {
        std::lock_guard<std::mutex> lock(g_surfaceToHwndMutex);
        g_surfaceToHwnd[result] = hwnd;
    }

    return result;
}

// Helper: Initialize DComp zero-copy bridge for a surface.
// Returns true on success, false if DComp is unavailable or init fails.
static bool initDCompBridgeForSurface(void* surface, void* devicePtr, uint32_t width, uint32_t height,
                                      bool nativeResize = true,
                                      WGPUTextureUsage surfaceUsage = WGPUTextureUsage_CopyDst | WGPUTextureUsage_RenderAttachment) {
    if (!isDCompAvailable()) return false;
    if (!ensureDCompSymbols()) return false;

    WGPUDevice device = (WGPUDevice)devicePtr;

    // Look up the HWND this surface was created for
    HWND hwnd = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_surfaceToHwndMutex);
        auto it = g_surfaceToHwnd.find(surface);
        if (it != g_surfaceToHwnd.end()) hwnd = it->second;
    }
    if (!hwnd) {
        printf("[DComp] No HWND mapping for surface=%p, skipping DComp bridge\n", surface);
        return false;
    }

    // Use the view's own HWND for the DComp target — not the top-level window.
    // Each WGPU view is a child window positioned within its parent.
    // Targeting the child HWND ensures content renders at (0,0) of the view,
    // which the window manager already positions correctly.
    HWND targetHwnd = hwnd;

    // Require DXGI shared handle feature for cross-device sharing
    bool hasDXGISharedHandle = p_wgpuDeviceHasFeature(device, WGPUFeatureName_SharedTextureMemoryDXGISharedHandle);
    bool hasSharedFence = p_wgpuDeviceHasFeature(device, WGPUFeatureName_SharedFenceDXGISharedHandle);
    // Feature detection done

    if (!hasDXGISharedHandle || !hasSharedFence) {
        printf("[DComp] Zero-copy bridge requires DXGI shared texture and fence support\n");
        return false;
    }

    auto bridge = makeDCompBridge();
    bridge->wgpuDevice = device;
    bridge->surfaceUsage = surfaceUsage;
    bridge->width = width;
    bridge->height = height;

    // Step 1: Init DComp compositor (visual tree) on main thread
    bool compOk = false;
    MainThreadDispatcher::dispatch_sync([&]() {
        compOk = bridge->compositor.initMinimal(targetHwnd, width, height);
    });
    if (!compOk) {
        printf("[DComp] initMinimal failed for HWND=%p\n", targetHwnd);
        return false;
    }

    // Step 2: Get Dawn's DX12 device to find the DXGI adapter
    auto dx12Device = dawn::native::d3d12::GetD3D12Device(device);
    if (!dx12Device) {
        printf("[DComp] GetD3D12Device failed\n");
        return false;
    }

    // Step 3: Create dedicated presentation D3D11 device on Dawn's adapter
    LUID adapterLuid = dx12Device->GetAdapterLuid();
    ComPtr<IDXGIFactory4> dxgiFactory;
    HRESULT hr = CreateDXGIFactory1(IID_PPV_ARGS(&dxgiFactory));
    if (FAILED(hr)) {
        printf("[DComp] CreateDXGIFactory1 failed: 0x%08lx\n", hr);
        return false;
    }
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiFactory->EnumAdapterByLuid(adapterLuid, IID_PPV_ARGS(&adapter));
    if (FAILED(hr)) {
        printf("[DComp] EnumAdapterByLuid failed: 0x%08lx\n", hr);
        return false;
    }

    ComPtr<ID3D11Device> baseDevice;
    D3D_FEATURE_LEVEL featureLevel;
    hr = D3D11CreateDevice(
        adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        nullptr, 0, D3D11_SDK_VERSION,
        &baseDevice, &featureLevel, nullptr);
    if (FAILED(hr)) {
        printf("[DComp] Presentation D3D11CreateDevice failed: 0x%08lx\n", hr);
        return false;
    }

    hr = baseDevice.As(&bridge->presentDevice);
    if (FAILED(hr)) {
        printf("[DComp] Presentation device QI for ID3D11Device5 failed: 0x%08lx\n", hr);
        return false;
    }

    ComPtr<ID3D11DeviceContext> baseCtx;
    bridge->presentDevice->GetImmediateContext(&baseCtx);
    hr = baseCtx.As(&bridge->presentContext);
    if (FAILED(hr)) {
        printf("[DComp] Presentation context QI for ID3D11DeviceContext4 failed: 0x%08lx\n", hr);
        return false;
    }

    // Presentation device ready

    // Step 4: Create swap chain on the presentation device
    bool swapChainOk = false;
    MainThreadDispatcher::dispatch_sync([&]() {
        swapChainOk = bridge->compositor.initSwapChainFromDevice(baseDevice.Get(), width, height);
    });
    if (!swapChainOk) {
        printf("[DComp] initSwapChainFromDevice on presentation device failed\n");
        return false;
    }

    // Step 5: Create DX12 staging texture with shared access
    D3D12_RESOURCE_DESC texDesc = {};
    texDesc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    texDesc.Width = width;
    texDesc.Height = height;
    texDesc.DepthOrArraySize = 1;
    texDesc.MipLevels = 1;
    texDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    texDesc.SampleDesc.Count = 1;
    texDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS | D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    D3D12_HEAP_PROPERTIES heapProps = {};
    heapProps.Type = D3D12_HEAP_TYPE_DEFAULT;

    hr = dx12Device->CreateCommittedResource(
        &heapProps, D3D12_HEAP_FLAG_SHARED,
        &texDesc, D3D12_RESOURCE_STATE_COMMON,
        nullptr, IID_PPV_ARGS(&bridge->stagingDx12));
    if (FAILED(hr)) {
        printf("[DComp] CreateCommittedResource (staging) failed: 0x%08lx\n", hr);
        return false;
    }

    // Step 6: Create DXGI shared handle
    hr = dx12Device->CreateSharedHandle(
        bridge->stagingDx12.Get(), nullptr,
        GENERIC_ALL, nullptr, &bridge->stagingSharedHandle);
    if (FAILED(hr)) {
        printf("[DComp] CreateSharedHandle failed: 0x%08lx\n", hr);
        return false;
    }

    // Step 7: Set up bidirectional cross-device synchronization. EndAccess
    // gives the presentation queue a Dawn fence to wait on. A separate shared
    // D3D11 fence is signaled after CopyResource and passed to the next
    // BeginAccess so Dawn cannot overwrite the texture while it is being read.
    hr = bridge->presentDevice->CreateFence(
        0, D3D11_FENCE_FLAG_SHARED, IID_PPV_ARGS(&bridge->presentationFence));

    HANDLE presentationFenceHandle = nullptr;
    if (SUCCEEDED(hr)) {
        hr = bridge->presentationFence->CreateSharedHandle(
            nullptr, GENERIC_ALL, nullptr, &presentationFenceHandle);
    }

    if (SUCCEEDED(hr) && presentationFenceHandle) {
        WGPUSharedFenceDXGISharedHandleDescriptor dxgiFenceDesc =
            WGPU_SHARED_FENCE_DXGI_SHARED_HANDLE_DESCRIPTOR_INIT;
        dxgiFenceDesc.handle = presentationFenceHandle;

        WGPUSharedFenceDescriptor fenceDesc = WGPU_SHARED_FENCE_DESCRIPTOR_INIT;
        fenceDesc.nextInChain =
            reinterpret_cast<WGPUChainedStruct*>(&dxgiFenceDesc);
        bridge->presentationSharedFence =
            p_wgpuDeviceImportSharedFence(device, &fenceDesc);
    }

    // Dawn duplicates imported DXGI handles, so this process retains no
    // ownership after the import call returns.
    if (presentationFenceHandle) CloseHandle(presentationFenceHandle);

    if (FAILED(hr) || !bridge->presentationSharedFence) {
        printf("[DComp] Shared presentation fence setup failed; using normal HWND surface\n");
        return false;
    }

    // Step 8: Open shared handle on presentation device for CopyResource
    {
        ComPtr<ID3D11Device1> dev1;
        bridge->presentDevice.As(&dev1);
        hr = dev1->OpenSharedResource1(
            bridge->stagingSharedHandle, IID_PPV_ARGS(&bridge->presentStagingTex));
    }
    if (FAILED(hr)) {
        printf("[DComp] OpenSharedResource1 on presentation device failed: 0x%08lx\n", hr);
        return false;
    }
    // Staging texture shared to presentation device

    // Step 9: Import into Dawn via SharedTextureMemory
    WGPUSharedTextureMemoryDXGISharedHandleDescriptor dxgiDesc =
        WGPU_SHARED_TEXTURE_MEMORY_DXGI_SHARED_HANDLE_DESCRIPTOR_INIT;
    dxgiDesc.handle = bridge->stagingSharedHandle;
    dxgiDesc.useKeyedMutex = false;

    WGPUSharedTextureMemoryDescriptor memDesc = WGPU_SHARED_TEXTURE_MEMORY_DESCRIPTOR_INIT;
    memDesc.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&dxgiDesc);
    bridge->sharedTexMem = p_wgpuDeviceImportSharedTextureMemory(device, &memDesc);

    if (!bridge->sharedTexMem) {
        printf("[DComp] wgpuDeviceImportSharedTextureMemory returned null\n");
        return false;
    }

    // Verify properties
    WGPUSharedTextureMemoryProperties props = {};
    WGPUStatus propStatus = p_wgpuSharedTextureMemoryGetProperties(bridge->sharedTexMem, &props);
    if (propStatus != WGPUStatus_Success) {
        printf("[DComp] SharedTextureMemory properties failed (status=%d)\n", propStatus);
        return false;
    }
    // SharedTextureMemory imported successfully

    // Step 10: Preserve the configured surface usage on its replacement
    // texture. Libraries request CopySrc for readback; silently dropping it
    // makes otherwise valid command buffers fail Dawn validation. If this
    // shared allocation cannot support every requested bit, retain the
    // already-configured normal HWND surface instead of a reduced-usage bridge.
    if ((props.usage & surfaceUsage) != surfaceUsage) {
        printf("[DComp] Shared texture cannot support configured surface usage; using normal HWND surface\n");
        return false;
    }

    WGPUTextureDescriptor wgpuTexDesc = {};
    wgpuTexDesc.usage = surfaceUsage;
    wgpuTexDesc.dimension = WGPUTextureDimension_2D;
    wgpuTexDesc.size = { width, height, 1 };
    wgpuTexDesc.format = WGPUTextureFormat_BGRA8Unorm;
    wgpuTexDesc.mipLevelCount = 1;
    wgpuTexDesc.sampleCount = 1;

    bridge->zeroCopyTexture = p_wgpuSharedTextureMemoryCreateTexture(bridge->sharedTexMem, &wgpuTexDesc);
    if (!bridge->zeroCopyTexture) {
        printf("[DComp] wgpuSharedTextureMemoryCreateTexture returned null\n");
        return false;
    }

    // Install the HWND subclass only after every fallible initialization step
    // has succeeded. A partial bridge can then be destroyed without leaving a
    // callback/property that points at freed state.
    if (nativeResize) {
        MainThreadDispatcher::dispatch_sync([&]() {
            bridge->compositor.enableNativeResize();
        });
    }

    // Zero-copy bridge initialized

    // Store the bridge
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        g_dcompBridges[surface] = std::move(bridge);
    }

    return true;
}

ELECTROBUN_EXPORT void wgpuSurfaceConfigureMainThread(void* surface, void* config) {
    if (!ensureWgpuSymbols()) return;
    runOnMainThreadSyncVoid([&]() { p_wgpuSurfaceConfigure(surface, config); });

    // Initialize or resize the DComp replacement for the configured surface.
    const auto* configuration = static_cast<const WGPUSurfaceConfiguration*>(config);
    void* devicePtr = configuration->device;
    uint32_t width = configuration->width;
    uint32_t height = configuration->height;
    WGPUTextureUsage usage = configuration->usage;

    if (!devicePtr || width == 0 || height == 0) return;

    // The bridge owns fixed-size D3D11/D3D12 textures. Reuse it only when
    // dimensions, Dawn device, and requested texture usage are unchanged.
    std::shared_ptr<DCompBridgeState> staleBridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(surface);
        if (it != g_dcompBridges.end()) {
            if (it->second->wgpuDevice == devicePtr &&
                it->second->width == width && it->second->height == height &&
                it->second->surfaceUsage == usage) {
                return;
            }
            staleBridge = std::move(it->second);
            g_dcompBridges.erase(it);
        }
    }

    destroyDCompBridgeOnMainThread(std::move(staleBridge));

    // Try to initialize DComp bridge (graceful fallback on failure)
    initDCompBridgeForSurface(surface, devicePtr, width, height, true, usage);
}

ELECTROBUN_EXPORT void wgpuReleaseSurfaceForView(void* surface) {
    if (!surface) return;

    std::shared_ptr<DCompBridgeState> bridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(surface);
        if (it != g_dcompBridges.end()) {
            bridge = std::move(it->second);
            g_dcompBridges.erase(it);
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_surfaceToHwndMutex);
        g_surfaceToHwnd.erase(surface);
    }

    destroyDCompBridgeOnMainThread(std::move(bridge));
    // Normal HWND surfaces still need release when optional DComp exports
    // are unavailable. Core delegates ownership as soon as it finds this shim.
    auto release = reinterpret_cast<WGPUProcSurfaceRelease>(lookupWgpuSymbol("wgpuSurfaceRelease"));
    if (release) release(static_cast<WGPUSurface>(surface));
}

// The DComp bridge's texture for the next frame, as a WGPUSurfaceTexture.
// False when the surface has no usable bridge (a failing bridge is retired).
static bool dcompBridgeAcquire(void* surface, void* surfaceTexture) {
    // Check for DComp bridge
    std::shared_ptr<DCompBridgeState> bridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(surface);
        if (it != g_dcompBridges.end()) bridge = it->second;
    }

    if (bridge && bridge->zeroCopyTexture && !bridge->unusable.load()) {
        std::unique_lock<std::mutex> lock(bridge->frameMutex);
        auto retireBridge = [&]() {
            bridge->unusable.store(true);
            lock.unlock();
            retireDCompBridge(surface, bridge);
            bridge.reset();
        };

        // If access is still active from a previous frame (e.g. Present wasn't called),
        // end it first to avoid "already used to access" errors.
        if (bridge->accessActive) {
            WGPUSharedTextureMemoryEndAccessState endState =
                WGPU_SHARED_TEXTURE_MEMORY_END_ACCESS_STATE_INIT;
            const WGPUStatus abandonedStatus = p_wgpuSharedTextureMemoryEndAccess(
                bridge->sharedTexMem, bridge->zeroCopyTexture, &endState);
            p_wgpuSharedTextureMemoryEndAccessStateFreeMembers(endState);
            bridge->accessActive = false;
            if (abandonedStatus != WGPUStatus_Success) {
                printf(
                    "[DComp] Failed to abandon previous access (status=%d); retiring bridge\n",
                    abandonedStatus);
                retireBridge();
                return false;
            }
        }

        // Begin access on the shared texture
        WGPUSharedTextureMemoryBeginAccessDescriptor beginDesc = {};
        beginDesc.concurrentRead = false;
        beginDesc.initialized = true;

        // Wait for the previous presentation-device copy before Dawn writes
        // this shared texture again. BeginAccess borrows these local values.
        WGPUSharedFence presentationFence = bridge->presentationSharedFence;
        uint64_t presentationFenceValue = bridge->presentationFenceValue;
        if (bridge->presentationFencePending) {
            beginDesc.fenceCount = 1;
            beginDesc.fences = &presentationFence;
            beginDesc.signaledValues = &presentationFenceValue;
        }

        WGPUStatus status = p_wgpuSharedTextureMemoryBeginAccess(
            bridge->sharedTexMem, bridge->zeroCopyTexture, &beginDesc);

        if (status == WGPUStatus_Success) {
            bridge->presentationFencePending = false;
            bridge->accessActive = true;
            // Add a reference — callers release the texture after each frame
            // (standard WGPU surface pattern), so we need an extra ref to keep it alive.
            p_wgpuTextureAddRef(bridge->zeroCopyTexture);

            // Fill the WGPUSurfaceTexture struct with our shared texture
            // WGPUSurfaceTexture layout: nextInChain(ptr,8) + texture(ptr,8) + status(u32,4)
            *((void**)surfaceTexture) = nullptr;                          // nextInChain = NULL
            *((void**)((uint8_t*)surfaceTexture + 8)) = bridge->zeroCopyTexture;  // texture
            *((uint32_t*)((uint8_t*)surfaceTexture + 16)) = WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal;  // status
            return true;
        }
        printf("[DComp] BeginAccess failed (status=%d); retiring bridge\n", status);
        retireBridge();
    }
    return false;
}

ELECTROBUN_EXPORT void wgpuSurfaceGetCurrentTextureMainThread(void* surface, void* surfaceTexture) {
    if (!ensureWgpuSymbols()) return;
    if (dcompBridgeAcquire(surface, surfaceTexture)) return;

    // Normal HWND path
    runOnMainThreadSyncVoid([&]() { p_wgpuSurfaceGetCurrentTexture(surface, surfaceTexture); });
}

// Present the bridge's frame: 1 presented, 0 failed (the bridge is retired),
// -1 the surface has no active bridge frame.
static int32_t dcompBridgePresent(void* surface) {
    // Check for DComp bridge
    std::shared_ptr<DCompBridgeState> bridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(surface);
        if (it != g_dcompBridges.end()) bridge = it->second;
    }

    if (bridge && bridge->zeroCopyTexture && bridge->accessActive &&
        !bridge->unusable.load()) {
        std::unique_lock<std::mutex> lock(bridge->frameMutex);
        auto retireBridge = [&]() {
            bridge->unusable.store(true);
            lock.unlock();
            retireDCompBridge(surface, bridge);
            bridge.reset();
        };

        auto* swapChain = bridge->compositor.getSwapChain();
        if (!swapChain) {
            retireBridge();
            return 0;
        }

        // End Dawn's access — returns shared fences for cross-device sync
        bridge->accessActive = false;
        WGPUSharedTextureMemoryEndAccessState endState =
            WGPU_SHARED_TEXTURE_MEMORY_END_ACCESS_STATE_INIT;
        WGPUStatus status = p_wgpuSharedTextureMemoryEndAccess(
            bridge->sharedTexMem, bridge->zeroCopyTexture, &endState);
        if (status != WGPUStatus_Success) {
            p_wgpuSharedTextureMemoryEndAccessStateFreeMembers(endState);
            printf("[DComp] EndAccess failed: status=%d; retiring bridge\n", status);
            retireBridge();
            return 0;
        }

        // Cross-device sync: wait for Dawn's GPU work to finish on the presentation device
        bool dawnFenceWaitQueued = endState.fenceCount > 0;
        for (size_t i = 0; i < endState.fenceCount; i++) {
            WGPUSharedFenceDXGISharedHandleExportInfo dxgiExport =
                WGPU_SHARED_FENCE_DXGI_SHARED_HANDLE_EXPORT_INFO_INIT;
            WGPUSharedFenceExportInfo exportInfo = WGPU_SHARED_FENCE_EXPORT_INFO_INIT;
            exportInfo.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&dxgiExport);
            p_wgpuSharedFenceExportInfo(endState.fences[i], &exportInfo);

            if (exportInfo.type != WGPUSharedFenceType_DXGISharedHandle ||
                !dxgiExport.handle) {
                dawnFenceWaitQueued = false;
                break;
            }

            ComPtr<ID3D11Fence> d3d11Fence;
            HRESULT fhr = bridge->presentDevice->OpenSharedFence(
                dxgiExport.handle, IID_PPV_ARGS(&d3d11Fence));
            if (FAILED(fhr) || !d3d11Fence ||
                FAILED(bridge->presentContext->Wait(
                    d3d11Fence.Get(), endState.signaledValues[i]))) {
                dawnFenceWaitQueued = false;
                break;
            }
        }

        if (!dawnFenceWaitQueued) {
            p_wgpuSharedTextureMemoryEndAccessStateFreeMembers(endState);
            printf("[DComp] Failed to queue Dawn fence wait; retiring bridge\n");
            retireBridge();
            return 0;
        }

        p_wgpuSharedTextureMemoryEndAccessStateFreeMembers(endState);

        // Copy staging -> back buffer and present
        ComPtr<ID3D11Texture2D> backBuffer;
        HRESULT hr = swapChain->GetBuffer(0, IID_PPV_ARGS(&backBuffer));
        if (FAILED(hr)) {
            retireBridge();
            return 0;
        }

        bridge->presentContext->CopyResource(backBuffer.Get(), bridge->presentStagingTex.Get());

        const uint64_t nextFenceValue = bridge->presentationFenceValue + 1;
        hr = bridge->presentContext->Signal(
            bridge->presentationFence.Get(), nextFenceValue);
        if (FAILED(hr)) {
            const bool drained = drainD3D11Context(
                bridge->presentDevice.Get(), bridge->presentContext.Get());
            printf(
                "[DComp] Failed to signal presentation fence: 0x%08lx; "
                "retiring bridge (drained=%d)\n",
                hr,
                drained ? 1 : 0);
            retireBridge();
            return 0;
        }
        bridge->presentationFenceValue = nextFenceValue;
        bridge->presentationFencePending = true;
        bridge->presentContext->Flush();

        hr = swapChain->Present(0, 0);
        if (FAILED(hr)) {
            drainD3D11Context(
                bridge->presentDevice.Get(), bridge->presentContext.Get());
            retireBridge();
            return 0;
        }

        auto* dcompDevice = bridge->compositor.getDCompDevice();
        if (!dcompDevice || FAILED(dcompDevice->Commit())) {
            drainD3D11Context(
                bridge->presentDevice.Get(), bridge->presentContext.Get());
            retireBridge();
            return 0;
        }
        return 1;  // success
    }
    return -1;
}

ELECTROBUN_EXPORT int32_t wgpuSurfacePresentMainThread(void* surface) {
    if (!ensureWgpuSymbols()) return 0;
    const int32_t bridged = dcompBridgePresent(surface);
    if (bridged >= 0) return bridged;

    // Normal HWND path
    return (int32_t)(intptr_t)runOnMainThreadSyncPtr([&]() -> void* {
        return (void*)(intptr_t)p_wgpuSurfacePresent(surface);
    });
}

// ---- native UI views: composition without a Dawn surface ----
//
// A UI view in a transparent window (or an overlay view) renders into the DComp
// bridge's shared texture, which the bridge copies into a premultiplied
// composition swapchain on the view's HWND. Dawn's own swapchains ignore
// alpha (DXGI_ALPHA_MODE_IGNORE), so they can't show what is behind the
// window. The bridge is keyed by the view, and no Dawn surface is configured
// on its HWND. Main thread (the UI core's frame callback).

// (Re)create the bridge for this device and size. False if composition is
// unavailable (the caller then falls back to an opaque HWND surface).
ELECTROBUN_EXPORT bool wgpuViewCompositionConfigure(AbstractView* abstractView, void* device,
                                                    uint32_t width, uint32_t height) {
    const auto owner = liveWGPUView(abstractView);
    if (!owner || !owner->hwnd || !device || !width || !height) return false;
    WGPUView::Activity active(owner.get());
    if (!ensureWgpuSymbols() || !ensureDCompSymbols()) return false;
    void* key = abstractView;
    std::shared_ptr<DCompBridgeState> stale;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(key);
        if (it != g_dcompBridges.end()) {
            if (it->second->wgpuDevice == device && it->second->width == width &&
                it->second->height == height && !it->second->unusable.load()) {
                return true;
            }
            stale = std::move(it->second);
            g_dcompBridges.erase(it);
        }
    }
    destroyDCompBridgeOnMainThread(std::move(stale));
    {
        std::lock_guard<std::mutex> lock(g_surfaceToHwndMutex);
        g_surfaceToHwnd[key] = abstractView->hwnd;
    }
    // no resize subclass: the UI view subclasses its HWND itself, and the
    // bridge reconfigures on size changes here
    if (!initDCompBridgeForSurface(key, device, width, height, false)) return false;
    std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
    return g_dcompBridges.count(key) > 0;
}

// The texture to render this frame into (a new reference), or null.
ELECTROBUN_EXPORT void* wgpuViewCompositionAcquire(AbstractView* abstractView) {
    if (!abstractView) return nullptr;
    struct {
        void* next;
        void* texture;
        uint32_t status;
    } surfaceTexture = {};
    if (!dcompBridgeAcquire(abstractView, &surfaceTexture)) return nullptr;
    return surfaceTexture.texture;
}

// Show the acquired frame. False if the bridge failed (it is then retired
// and the next configure recreates it).
ELECTROBUN_EXPORT bool wgpuViewCompositionPresent(AbstractView* abstractView) {
    if (!abstractView) return false;
    return dcompBridgePresent(abstractView) == 1;
}

ELECTROBUN_EXPORT void wgpuViewCompositionRelease(AbstractView* abstractView) {
    if (!abstractView) return;
    std::shared_ptr<DCompBridgeState> bridge;
    {
        std::lock_guard<std::mutex> lock(g_dcompBridgeMapMutex);
        auto it = g_dcompBridges.find(abstractView);
        if (it != g_dcompBridges.end()) {
            bridge = std::move(it->second);
            g_dcompBridges.erase(it);
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_surfaceToHwndMutex);
        g_surfaceToHwnd.erase(abstractView);
    }
    if (!bridge) return;
    // the UI core detaches from its own thread while holding the UI lock that
    // main-thread callbacks take: never wait for the main thread here
    if (MainThreadDispatcher::is_main_thread()) {
        destroyDCompBridgeOnMainThread(std::move(bridge));
    } else {
        MainThreadDispatcher::dispatch_async([bridge]() mutable { bridge.reset(); });
    }
}

ELECTROBUN_EXPORT uint64_t wgpuQueueOnSubmittedWorkDoneShim(void* queue, void* callbackInfo) {
    if (!ensureWgpuSymbols()) return 0;
    if (!callbackInfo) return 0;
    WGPUQueueWorkDoneCallbackInfo info = *(WGPUQueueWorkDoneCallbackInfo*)callbackInfo;
    WGPUFuture future = p_wgpuQueueOnSubmittedWorkDone((WGPUQueue)queue, info);
    return future.id;
}

ELECTROBUN_EXPORT uint64_t wgpuBufferMapAsyncShim(void* buffer, uint64_t mode, uint64_t offset, uint64_t size, void* callbackInfo) {
    if (!ensureWgpuSymbols()) return 0;
    if (!callbackInfo) return 0;
    WGPUBufferMapCallbackInfo info = *(WGPUBufferMapCallbackInfo*)callbackInfo;
    WGPUFuture future = p_wgpuBufferMapAsync((WGPUBuffer)buffer, (WGPUMapMode)mode, (size_t)offset, (size_t)size, info);
    return future.id;
}

ELECTROBUN_EXPORT int32_t wgpuInstanceWaitAnyShim(void* instance, uint64_t futureId, uint64_t timeoutNS) {
    if (!ensureWgpuSymbols()) return 0;
    if (!instance || !futureId) return 0;
    WGPUFutureWaitInfo info;
    info.future.id = futureId;
    info.completed = WGPU_FALSE;
    WGPUWaitStatus status = p_wgpuInstanceWaitAny((WGPUInstance)instance, 1, &info, timeoutNS);
    if (status == WGPUWaitStatus_Success && info.completed) return 1;
    return 0;
}

static const electrobun::wgpu::ReadbackApi& readbackApi() {
    // Retry after a missing library, but resolve a loaded library only once.
    static const electrobun::wgpu::ReadbackApi unavailable{};
    if (!loadWgpuLibrary()) return unavailable;
    static const auto api = electrobun::wgpu::ReadbackApi::resolve(lookupWgpuSymbol);
    return api;
}

ELECTROBUN_EXPORT uint8_t* wgpuBufferReadSyncShim(
    void* instance,
    void* buffer,
    uint64_t offset,
    uint64_t size,
    uint64_t timeoutNS,
    uint64_t* outSize
) {
    return electrobun::wgpu::readSync(readbackApi(), instance, buffer, offset, size, timeoutNS, outSize);
}

ELECTROBUN_EXPORT int32_t wgpuBufferReadSyncIntoShim(
    void* instance,
    void* buffer,
    uint64_t offset,
    uint64_t size,
    uint64_t timeoutNS,
    void* dst
) {
    return electrobun::wgpu::readSyncInto(readbackApi(), instance, buffer, offset, size, timeoutNS, dst);
}

ELECTROBUN_EXPORT void* wgpuBufferReadbackBeginShim(
    void* buffer,
    uint64_t offset,
    uint64_t size,
    void* dst
) {
    return electrobun::wgpu::beginReadback(readbackApi(), buffer, offset, size, dst);
}

ELECTROBUN_EXPORT void* wgpuBufferReadbackBeginCopyShim(void* buffer, uint64_t offset, uint64_t size) {
    return electrobun::wgpu::beginReadbackCopy(readbackApi(), buffer, offset, size);
}

ELECTROBUN_EXPORT int32_t wgpuBufferReadbackCopyShim(void* jobPtr, void* dst, uint64_t capacity) {
    return electrobun::wgpu::copyReadback(jobPtr, dst, capacity);
}

ELECTROBUN_EXPORT int32_t wgpuBufferReadbackStatusShim(void* jobPtr) {
    return electrobun::wgpu::readbackStatus(jobPtr);
}

ELECTROBUN_EXPORT void wgpuBufferReadbackFreeShim(void* jobPtr) {
    electrobun::wgpu::freeReadback(jobPtr);
}

ELECTROBUN_EXPORT void wgpuRunGPUTest(void* abstractView) {
    const auto owner = findRetainedWGPUView(abstractView);
    if (!owner || g_eventLoopStopping.load()) return;
    MainThreadDispatcher::dispatch_async([owner]() {
        const HWND window = owner->hwnd;
        if (!cubeViewCurrent(owner, window) || !loadWgpuLibrary()) return;
        stopWgpuCube();
        if (g_cube || !cubeViewCurrent(owner, window)) return;

        WGPUView::Activity activeView(static_cast<WGPUView*>(owner.get()));
        auto cube = std::make_shared<WindowsCube>();
        cube->owner = owner;
        cube->window = window;
        cube->container = GetParent(window);
        {
            // Share the child HWND's timer namespace with paced and delayed UI frames.
            std::lock_guard<std::mutex> lock(g_uiFrameMutex);
            cube->ticket = uiNextFrameTicket();
        }
        if (!SetWindowSubclass(cube->container, cubeContainerProc, cube->ticket, 0)) return;
        g_cube = cube;
        WGPUSurfaceSourceWindowsHWND source{};
        source.chain.sType = WGPUSType_SurfaceSourceWindowsHWND;
        source.hinstance = GetModuleHandleW(nullptr);
        source.hwnd = window;
        WGPUSurfaceDescriptor surface{};
        surface.nextInChain = &source.chain;
        cube->session = electrobun::cube::start(lookupWgpuSymbol, surface, false);
        if (g_cube != cube) return;
        if (!cube->session || !cubeViewCurrent(owner, window) ||
            !SetTimer(window, cube->ticket, 16, cubeTimerProc)) {
            stopWgpuCube();
        }
    });
}

ELECTROBUN_EXPORT void wgpuToggleGPUTestShader(void* abstractView) {
    const auto owner = findRetainedWGPUView(abstractView);
    if (!owner || g_eventLoopStopping.load()) return;
    MainThreadDispatcher::dispatch_async([owner]() {
        const HWND window = owner->hwnd;
        if (!cubeViewCurrent(owner, window)) return;
        const auto cube = g_cube;
        if (cube && cube->owner == owner && cube->window == window && cube->session)
            electrobun::cube::toggle(cube->session);
    });
}

ELECTROBUN_EXPORT void wgpuCreateAdapterDeviceMainThread(void* instancePtr, void* surfacePtr, void* outAdapterDevice) {
    auto dispatch = [](electrobun::wgpu::Task task, void* context) {
        if (g_eventLoopStopping.load()) return;
        MainThreadDispatcher::dispatch_sync([task, context]() {
            if (!g_eventLoopStopping.load()) task(context);
        });
    };
    electrobun::wgpu::createAdapterDevice(lookupWgpuSymbol, dispatch, instancePtr, surfacePtr,
                                          outAdapterDevice, wgpuUncapturedError,
                                          electrobun::wgpu::AdapterMode::D3D12Interop);
}

ELECTROBUN_EXPORT void loadHTMLInWebView(AbstractView *abstractView, const char *htmlString) {
    if (!abstractView || !htmlString) {
        ::log("ERROR: Invalid parameters passed to loadHTMLInWebView");
        return;
    }

    const std::string html(htmlString);
    dispatchWebviewOperation(abstractView, [html](AbstractView* abstractView) {
        abstractView->loadHTML(html.c_str());
    });
}

ELECTROBUN_EXPORT void webviewFocus(AbstractView* abstractView) {
    if (abstractView) dispatchWebviewOperation(abstractView, [](AbstractView* view) {
        if (!view->isHidden()) view->focus();
    });
}

ELECTROBUN_EXPORT void webviewGoBack(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView or webview in webviewGoBack");
        return;
    }
    
    dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
        abstractView->goBack();
    });
}

ELECTROBUN_EXPORT void webviewGoForward(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView or webview in webviewGoForward");
        return;
    }
    
    dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
        abstractView->goForward();
    });
}

ELECTROBUN_EXPORT void webviewReload(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView or webview in webviewReload");
        return;
    }
    
    dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
        abstractView->reload();
    });
}

ELECTROBUN_EXPORT void webviewRemove(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView in webviewRemove");
        return;
    }

    // CEF browser creation and lifecycle callbacks run on the native UI
    // thread. Serialize removal with OnAfterCreated so a pending async browser
    // cannot attach itself to a view while the runtime is releasing it.
    dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
        g_pendingResizeQueue.remove(abstractView);
        // Retire before calling COM/CEF: close can pump messages reentrantly.
        // The dispatch callback retains ownership through the entire removal.
        releaseRetainedAbstractView(abstractView);
        abstractView->remove();
    });
}

ELECTROBUN_EXPORT BOOL webviewCanGoBack(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView or webview in webviewCanGoBack");
        return FALSE;
    }
    
    return dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) -> BOOL {
        return abstractView->canGoBack() ? TRUE : FALSE;
    }, []() -> BOOL { return FALSE; });
}

ELECTROBUN_EXPORT BOOL webviewCanGoForward(AbstractView *abstractView) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView or webview in webviewCanGoForward");
        return FALSE;
    }
    
    return dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) -> BOOL {
        return abstractView->canGoForward() ? TRUE : FALSE;
    }, []() -> BOOL { return FALSE; });
}

ELECTROBUN_EXPORT void evaluateJavaScriptWithNoCompletion(AbstractView *abstractView, const char *script) {
    if (!abstractView || !script) {
        ::log("ERROR: Invalid parameters passed to evaluateJavaScriptWithNoCompletion");
        return;
    }

    const std::string scriptCopy(script);
    dispatchWebviewOperation(abstractView, [scriptCopy](AbstractView* abstractView) {
        if (abstractView->hasCreationFailed()) {
            ::log("ERROR: Cannot evaluate JavaScript on a webview that failed creation");
            return;
        }
        abstractView->evaluateJavaScriptWithNoCompletion(scriptCopy.c_str());
    });
    
}

ELECTROBUN_EXPORT void testFFI(void *ptr) {
    // Stub implementation
}

ELECTROBUN_EXPORT void callAsyncJavaScript(const char *messageId,
                        AbstractView *abstractView,
                        const char *jsString,
                        uint32_t webviewId,
                        uint32_t hostWebviewId,
                        callAsyncJavascriptCompletionHandler completionHandler) {
    // Stub implementation
    if (completionHandler) {
        completionHandler(messageId, webviewId, hostWebviewId, "\"\"");
    }
}

ELECTROBUN_EXPORT void addPreloadScriptToWebView(AbstractView *abstractView, const char *scriptContent, BOOL forMainFrameOnly) {
    if (abstractView && scriptContent) {
        dispatchWebviewOperation(abstractView, [scriptContent](AbstractView* abstractView) {
            abstractView->addPreloadScriptToWebView(scriptContent);
        });
    }
}

ELECTROBUN_EXPORT void updatePreloadScriptToWebView(AbstractView *abstractView,
                                 const char *scriptIdentifier,
                                 const char *scriptContent,
                                 BOOL forMainFrameOnly) {
    if (abstractView && scriptContent) {
        dispatchWebviewOperation(abstractView, [scriptContent](AbstractView* abstractView) {
            abstractView->updateCustomPreloadScript(scriptContent);
        });
    }
}

ELECTROBUN_EXPORT void invokeDecisionHandler(void (*decisionHandler)(int), int policy) {
    // Stub implementation
    if (decisionHandler) {
        decisionHandler(policy);
    }
}

ELECTROBUN_EXPORT const char* getUrlFromNavigationAction(void *navigationAction) {
    // Stub implementation
    static const char* defaultUrl = "about:blank";
    return defaultUrl;
}

ELECTROBUN_EXPORT const char* getBodyFromScriptMessage(void *message) {
    // Stub implementation
    static const char* emptyString = "";
    return emptyString;
}

// These exports use C++ bool to match the core and SDK FFI declarations.
// Win32 BOOL reads four bytes; a bool caller only guarantees the low byte.
ELECTROBUN_EXPORT void webviewSetTransparent(AbstractView *abstractView, bool transparent) {
    if (abstractView) {
        // UI operations must be performed on the main thread
        dispatchWebviewOperation(abstractView, [transparent](AbstractView* abstractView) {
            abstractView->setTransparent(transparent);
        });
    }
}

ELECTROBUN_EXPORT void webviewSetPassthrough(AbstractView *abstractView, bool enablePassthrough) {
    if (abstractView) {
        // UI operations must be performed on the main thread
        dispatchWebviewOperation(abstractView, [enablePassthrough](AbstractView* abstractView) {
            abstractView->setPassthrough(enablePassthrough);
        });
    }
}

ELECTROBUN_EXPORT void webviewSetHidden(AbstractView *abstractView, bool hidden) {
    if (abstractView) {
        // UI operations must be performed on the main thread
        dispatchWebviewOperation(abstractView, [hidden](AbstractView* abstractView) {
            abstractView->setTransparent(hidden);
        });
    }
}

ELECTROBUN_EXPORT bool webviewSetNativePopupURL(uint32_t id, const char* url) {
    const auto view = std::dynamic_pointer_cast<WebView2View>(retainedWebviewById(id));
    std::wstring destination;
    if (!view || !url || !*url || !electrobun::utf8ToWide(url, destination)) return false;
    return dispatchWindowOperation([=]() -> uint32_t {
        if (view->isRemoved() || view->hasCreationFailed() || !findRetainedAbstractView(view.get())) return 6;
        if (!view->canAcceptNativePopup() ||
            !view->nativePopupURL.empty()) return 2;
        view->nativePopupURL = destination;
        return 0;
    }) == 0;
}

ELECTROBUN_EXPORT bool webview2SetStatusBar(uint32_t id, bool enabled) {
    auto view = std::dynamic_pointer_cast<WebView2View>(retainedWebviewById(id));
    if (!view) return false;
    return dispatchWindowOperation([=]() -> uint32_t {
        if (view->isRemoved() || view->hasCreationFailed() || !findRetainedAbstractView(view.get())) return 6;
        const auto webview = view->getWebView();
        if (!webview) {
            view->pendingStatusBar = enabled;
            return 0;
        }
        ComPtr<ICoreWebView2Settings> settings;
        return SUCCEEDED(webview->get_Settings(&settings)) && settings &&
            SUCCEEDED(settings->put_IsStatusBarEnabled(enabled ? TRUE : FALSE)) ? 0 : 4;
    }) == 0;
}

ELECTROBUN_EXPORT bool webviewSetSpellCheck(AbstractView* abstractView, bool enabled) {
    (void)abstractView;
    (void)enabled;
    // This option intentionally targets macOS WKWebView, not WebView2 or CEF.
    return false;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeInstallWebviewResources(
    uint32_t id, const char* origin, EBResourceOpen open, EBResourceRead read, EBResourceClose close) {
    if (!id || !origin || !open || !read || !close) return 5;
    return dispatchWindowOperation([=]() -> uint32_t {
        auto owner = retainedWebviewById(id);
        if (!owner || owner->hasCreationFailed()) return 6;
        // WebView2 WebResourceRequested has no initiating frame identity.
        auto cef = std::dynamic_pointer_cast<CEFView>(owner);
        if (!cef) return 1;
        auto client = cef->getClient();
        if (!client) return 6;
        auto state = client->resources;
        if (!state || !state->fresh || !protocolAllowed(id, false)) return 2;
        return state->routes.install(id, origin, open, read, close);
    });
}

ELECTROBUN_EXPORT uint32_t installSessionNetwork(const char* partition, const char* proxy,
    const ElectrobunNetworkRule* rules, uint32_t count, uint32_t token, ElectrobunNetworkHit hit) {
    // Older runtimes cannot include worker requests in the interception filter.
    LPWSTR version = nullptr;
    int comparison = 0;
    const bool supported = SUCCEEDED(GetAvailableCoreWebView2BrowserVersionString(nullptr, &version)) &&
        version && SUCCEEDED(CompareBrowserVersions(version, L"130.0.0.0", &comparison)) && comparison >= 0;
    CoTaskMemFree(version);
    if (!supported) return 1;
    try { return networkProfiles.install(partition, proxy, rules, count, token, hit); }
    catch (...) { return 4; }
}

ELECTROBUN_EXPORT uint32_t installWebviewDownloads(uint32_t id, DownloadObserver observer) {
    if (!observer) return 5;
    return dispatchWindowOperation([=]() -> uint32_t {
        auto owner = retainedWebviewById(id);
        if (!owner) return 6;
        auto view = std::dynamic_pointer_cast<WebView2View>(owner);
        if (!view) return 1; // CEF does not use WebView2 deferrals.
        if (view->isRemoved() || view->hasCreationFailed()) return 6;
        if (view->guarded()) return 2;
        if (view->getWebView() && !view->hasDownloadHook) return 1;
        if (view->downloads) return 8;
        try { view->downloads = std::make_shared<WebView2Downloads>(id, observer); }
        catch (...) { return 4; }
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t controlWebviewDownload(
    uint32_t id, uint32_t downloadId, uint32_t action, const char* destination) {
    if (!downloadId || action < 1 || action > 4 || (action == 1) != (destination != nullptr)) return 5;
    // Dispatch is synchronous. The session copies the destination before
    // approving the deferral and does not retain the caller's pointer.
    return dispatchWindowOperation([=]() -> uint32_t {
        auto view = std::dynamic_pointer_cast<WebView2View>(retainedWebviewById(id));
        if (!view || view->isRemoved() || !view->downloads) return 6;
        if (view->guarded()) return 2;
        return view->downloads->control(downloadId, action, destination);
    });
}

ELECTROBUN_EXPORT uint32_t installWebviewNavigationGuard(
    AbstractView* view, const char* rules, DecideNavigationCallback guard) {
    if (!view) return 6;
    if (!guard) return 5;
    return dispatchWebviewOperation(view, [rules, guard](AbstractView* live) -> uint32_t {
        auto* native = dynamic_cast<WebView2View*>(live);
        return native ? native->installGuard(rules, guard) : 1;
    }, []() -> uint32_t { return 6; });
}

ELECTROBUN_EXPORT void setWebviewNavigationRules(AbstractView *abstractView, const char *rulesJson) {
    if (abstractView) {
        // UI operations must be performed on the main thread
        dispatchWebviewOperation(abstractView, [rulesJson](AbstractView* abstractView) {
            abstractView->setNavigationRulesFromJSON(rulesJson);
        });
    }
}

ELECTROBUN_EXPORT void webviewFindInPage(AbstractView *abstractView, const char *searchText, bool forward, bool matchCase) {
    if (abstractView) {
        dispatchWebviewOperation(abstractView, [searchText, forward, matchCase](AbstractView* abstractView) {
            abstractView->findInPage(searchText, forward, matchCase);
        });
    }
}

// Remote DevTools helper functions for CEF on Windows
void openRemoteDevTools(uint32_t webviewId) {
    // TODO: Implement remote debugger approach for Windows CEF
    // This should trigger the remote debugger system when it's ported from macOS
    // For now, this is a placeholder that can be implemented once the 
    // remote debugger approach is fully ported to Windows
}

void closeRemoteDevTools(uint32_t webviewId) {
    // TODO: Close remote debugger window for Windows CEF
}

void toggleRemoteDevTools(uint32_t webviewId) {
    // TODO: Toggle remote debugger window for Windows CEF  
    // For now, just try to open
    openRemoteDevTools(webviewId);
}

ELECTROBUN_EXPORT void webviewStopFind(AbstractView *abstractView) {
    if (abstractView) {
        dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
            abstractView->stopFindInPage();
        });
    }
}

ELECTROBUN_EXPORT void webviewOpenDevTools(AbstractView *abstractView) {
    if (abstractView) {
        dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
            abstractView->openDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewCloseDevTools(AbstractView *abstractView) {
    if (abstractView) {
        dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
            abstractView->closeDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewToggleDevTools(AbstractView *abstractView) {
    if (abstractView) {
        dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) {
            abstractView->toggleDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewSetPageZoom(AbstractView *abstractView, double zoomLevel) {
    if (!abstractView) return;

    dispatchWebviewOperation(abstractView, [zoomLevel](AbstractView* abstractView) {
        if (auto webview2 = dynamic_cast<WebView2View*>(abstractView)) {
            webview2->setPageZoom(zoomLevel);
            return;
        }

        if (auto cefView = dynamic_cast<CEFView*>(abstractView)) {
            cefView->pageZoom->set(zoomLevel, cefView->getBrowser());
        }
    });
}

ELECTROBUN_EXPORT double webviewGetPageZoom(AbstractView *abstractView) {
    if (!abstractView) return 1.0;

    return dispatchWebviewOperation(abstractView, [](AbstractView* abstractView) -> double {
        if (auto webview2 = dynamic_cast<WebView2View*>(abstractView)) {
            return webview2->getPageZoom();
        }

        if (auto cefView = dynamic_cast<CEFView*>(abstractView)) {
            return cefView->pageZoom->get(cefView->getBrowser());
        }

        return 1.0;
    }, []() { return 1.0; });
}

ELECTROBUN_EXPORT NSRect createNSRectWrapper(double x, double y, double width, double height) {
    // Stub implementation
    NSRect rect = {x, y, width, height};
    return rect;
}

ELECTROBUN_EXPORT NSWindow* createNSWindowWithFrameAndStyle(uint32_t windowId,
                                         createNSWindowWithFrameAndStyleParams config,
                                         WindowCloseHandler zigCloseHandler,
                                         WindowMoveHandler zigMoveHandler,
                                         WindowResizeHandler zigResizeHandler,
                                         WindowFocusHandler zigFocusHandler,
                                         WindowBlurHandler zigBlurHandler,
                                         WindowKeyHandler zigKeyHandler,
                                         WindowShouldCloseHandler zigShouldCloseHandler) {
    // Stub implementation
    return new NSWindow();
}

ELECTROBUN_EXPORT void testFFI2(void (*completionHandler)()) {
    // Stub implementation
    if (completionHandler) {
        completionHandler();
    }
}

ELECTROBUN_EXPORT HWND createWindowWithFrameAndStyleFromWorker(
    uint32_t windowId,
    double x, double y,
    double width, double height,
    uint32_t styleMask,
    const char* titleBarStyle,
    bool transparent,
    double trafficLightOffsetX,
    double trafficLightOffsetY,
    WindowCloseHandler zigCloseHandler,
    WindowMoveHandler zigMoveHandler,
    WindowResizeHandler zigResizeHandler,
    WindowFocusHandler zigFocusHandler,
    WindowBlurHandler zigBlurHandler,
    WindowKeyHandler zigKeyHandler,
    WindowShouldCloseHandler zigShouldCloseHandler) {

    (void)trafficLightOffsetX;
    (void)trafficLightOffsetY;

    // Everything GUI-related needs to be dispatched to main thread
    HWND hwnd = MainThreadDispatcher::dispatch_sync([=]() -> HWND {

        // Register window class with our custom procedure
        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSW wc = {0};
            wc.lpfnWndProc = WindowProc;
            wc.hInstance = g_hInstanceDll;
            wc.lpszClassName = L"BasicWindowClass";
            if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
                ::log("ERROR: Failed to register BasicWindowClass");
                return NULL;
            }
            classRegistered = true;
        }

        // Create window data structure to store callbacks
        WindowData* data = (WindowData*)calloc(1, sizeof(WindowData));
        if (!data) return NULL;

        data->windowId = windowId;
        data->closeHandler = zigCloseHandler;
        data->shouldCloseHandler = zigShouldCloseHandler;
        data->moveHandler = zigMoveHandler;
        data->resizeHandler = zigResizeHandler;
        data->focusHandler = zigFocusHandler;
        data->blurHandler = zigBlurHandler;
        data->keyHandler = zigKeyHandler;
        data->bypassShouldClose = false;
        data->pendingHighSurrogate = 0;

        // Map style mask to Windows style
        DWORD windowStyle = WS_OVERLAPPEDWINDOW; // Default
        // Bit 16 is reserved by the Windows SDK adapter for skipTaskbar.
        data->taskbarStyles = WS_EX_APPWINDOW;
        DWORD windowExStyle = (styleMask & (1u << 16)) ? WS_EX_TOOLWINDOW : WS_EX_APPWINDOW;

        // Handle titleBarStyle options
        data->captionOverlay = !transparent && titleBarStyle && strcmp(titleBarStyle, "overlay") == 0;
        data->chromeStyle = ChromeStyle::Default;
        if (titleBarStyle && strcmp(titleBarStyle, "hidden") == 0) {
            // "hidden" = borderless window (no titlebar, no native controls)
            // This is for completely custom chrome
            windowStyle = WS_POPUP;
        } else if (data->captionOverlay || (titleBarStyle && strcmp(titleBarStyle, "hiddenInset") == 0)) {
            // "hiddenInset" = frameless window with resize borders and DWM shadow.
            // We use WS_CAPTION | WS_THICKFRAME so the system treats it as a
            // standard framed window (giving us shadow and border resizing),
            // then remove the caption bar area in WM_NCCALCSIZE.
            windowStyle = WS_CAPTION | WS_THICKFRAME | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX
                | WS_CLIPCHILDREN | WS_CLIPSIBLINGS;
            data->chromeStyle = ChromeStyle::HiddenInset;
        }
        // else: default titleBarStyle = WS_OVERLAPPEDWINDOW (standard window)

        // Handle transparent windows
        if (transparent) {
            // Per-pixel alpha through composition: GPU content (Dawn and UI
            // views via DirectComposition, WebView2, windowed CEF) blends
            // with the desktop, and no opaque GDI redirection surface sits
            // behind it. Only settable at creation. CEF off-screen rendering
            // still draws with UpdateLayeredWindow and makes the window
            // layered when it starts (OSRWindow::UpdateLayeredWindow).
            windowExStyle |= WS_EX_NOREDIRECTIONBITMAP;
        }

        // Electrobun's cross-platform window geometry is expressed in DIPs.
        // PMv2 Win32 APIs consume physical pixels, so select the destination
        // monitor in logical space and scale both rectangle edges once.
        const auto targetMonitor =
            electrobun::windowsMonitorForLogicalPoint(x, y);
        const RECT physicalFrame = electrobun::logicalToPhysicalScreenRect(
            x, y, width, height, targetMonitor);

        // Create the window
        HWND hwnd = CreateWindowExW(
            windowExStyle,
            L"BasicWindowClass",
            L"",
            windowStyle,
            physicalFrame.left, physicalFrame.top,
            physicalFrame.right - physicalFrame.left,
            physicalFrame.bottom - physicalFrame.top,
            NULL, NULL, g_hInstanceDll, NULL
        );

        if (hwnd) {
            // Store our data with the window
            SetWindowLongPtr(hwnd, GWLP_USERDATA, (LONG_PTR)data);
            configureWindowRelaunch(hwnd);
            updateWindowTheme(hwnd);
            setWindowIcons(hwnd, data);

            // Apply transparent window background if requested
            if (transparent) {
                // For transparent windows using OSR, UpdateLayeredWindow will handle
                // the rendering with per-pixel alpha. We don't use SetLayeredWindowAttributes.
                // The OSRWindow will call UpdateLayeredWindow with the CEF-rendered content.
            }

            // Don't apply application menu to transparent or custom chrome windows
            // Only apply to windows with default titleBarStyle
            bool isCustomChrome = transparent ||
                                 (titleBarStyle && strcmp(titleBarStyle, "hidden") == 0) ||
                                 data->chromeStyle == ChromeStyle::HiddenInset;

            data->acceptsMenu = !isCustomChrome;
            if (data->acceptsMenu && !autoHideApplicationMenu && g_applicationMenu) {
                if (SetMenu(hwnd, g_applicationMenu)) {
                    DrawMenuBar(hwnd);
                    // char logMsg[256];
                    // sprintf_s(logMsg, "Applied application menu to new window: HWND=%p", hwnd);
                    // ::log(logMsg);
                } else {
                    ::log("Failed to apply application menu to new window");
                }
            }


            // Force the window frame to recalculate so WM_NCCALCSIZE
            // is sent again with chromeStyle already set.
            if (data->chromeStyle == ChromeStyle::HiddenInset) {
                if (data->captionOverlay) extendCaptionFrame(hwnd);
                SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
                    SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            }

            // The Zig core shows the window after creation unless hidden=true.
            // Creating it visible here makes the hidden option impossible to honor.
            UpdateWindow(hwnd);
        } else {
            // Clean up if window creation failed
            free(data);
        }

        return hwnd;
    });

    return hwnd;
}

static void activateVisibleWindow(HWND hwnd) {
    if (!IsWindowVisible(hwnd)) {
        return;
    }

    // Bring window to foreground - this is more complex on Windows
    // due to foreground window restrictions
    if (SetForegroundWindow(hwnd)) {
    } else {
        DWORD currentThreadId = GetCurrentThreadId();
        DWORD foregroundThreadId = GetWindowThreadProcessId(GetForegroundWindow(), NULL);

        if (currentThreadId != foregroundThreadId) {
            if (AttachThreadInput(currentThreadId, foregroundThreadId, TRUE)) {
                SetForegroundWindow(hwnd);
                SetFocus(hwnd);
                AttachThreadInput(currentThreadId, foregroundThreadId, FALSE);
            } else {
                FLASHWINFO fwi = {0};
                fwi.cbSize = sizeof(FLASHWINFO);
                fwi.hwnd = hwnd;
                fwi.dwFlags = FLASHW_ALL | FLASHW_TIMERNOFG;
                fwi.uCount = 3;
                fwi.dwTimeout = 0;
                FlashWindowEx(&fwi);
            }
        }
    }

    SetActiveWindow(hwnd);
    SetFocus(hwnd);
    SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);

    // Top-level HWND activation alone does not return keyboard focus to an
    // embedded WebView2 controller after an OLE drag/drop deactivates it.
    auto containerIt = g_containerViews.find(hwnd);
    if (containerIt != g_containerViews.end()) {
        containerIt->second->FocusActiveView();
    }
}

ELECTROBUN_EXPORT void showWindow(void *window, bool activate) {
    // On Windows, window ptr is actually HWND
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in showWindow");
        return;
    }
    
    // Dispatch to main thread to ensure thread safety
    MainThreadDispatcher::dispatch_sync([=]() {
        if (!IsWindowVisible(hwnd)) {
            ShowWindow(hwnd, activate ? SW_SHOW : SW_SHOWNOACTIVATE);
        } else if (!activate) {
            ShowWindow(hwnd, SW_SHOWNA);
        }

        if (activate) {
            activateVisibleWindow(hwnd);
        } else {
            SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | SWP_NOACTIVATE);
        }
    });
}

ELECTROBUN_EXPORT void activateWindow(void *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in activateWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        activateVisibleWindow(hwnd);
    });
}

ELECTROBUN_EXPORT void hideWindow(void *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in hideWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        ShowWindow(hwnd, SW_HIDE);
    });
}

ELECTROBUN_EXPORT bool isWindowVisible(void *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in isWindowVisible");
        return false;
    }

    return MainThreadDispatcher::dispatch_sync([=]() -> bool {
        return IsWindowVisible(hwnd) != FALSE;
    });
}

ELECTROBUN_EXPORT void setWindowTitle(NSWindow *window, const char *title) {
    // On Windows, NSWindow* is actually HWND
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in setWindowTitle");
        return;
    }
    
    // Dispatch to main thread to ensure thread safety
    MainThreadDispatcher::dispatch_sync([=]() {
        const std::string_view utf8Title = title ? std::string_view(title) : std::string_view();
        if (!electrobun::setWindowTextUtf8(hwnd, utf8Title)) {
            DWORD error = GetLastError();
            char errorMsg[256];
            sprintf_s(errorMsg, "Failed to set UTF-8 window title, error: %lu", error);
            ::log(errorMsg);
        }
    });
}

ELECTROBUN_EXPORT void closeWindow(NSWindow *window) {
    // On Windows, NSWindow* is actually HWND
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in closeWindow");
        return;
    }

    // Dispatch to main thread to ensure thread safety
    MainThreadDispatcher::dispatch_sync([=]() {

        WindowData* data = (WindowData*)GetWindowLongPtr(hwnd, GWLP_USERDATA);
        if (data) {
            data->bypassShouldClose = true;
        }


        // Send WM_CLOSE message to the window
        // This triggers the core close trampoline, which unregisters child
        // webviews before WM_DESTROY releases the owning ContainerView. Erasing
        // the container here would destroy those views first and leave stale
        // pointers in the core registry during the close callback.
        if (PostMessage(hwnd, WM_CLOSE, 0, 0)) {
        } else {
            DWORD error = GetLastError();
            char errorMsg[256];
            sprintf_s(errorMsg, "Failed to send WM_CLOSE message, error: %lu", error);
            ::log(errorMsg);

            // If PostMessage fails, try DestroyWindow as a fallback
            ::log("Attempting DestroyWindow as fallback");
            if (DestroyWindow(hwnd)) {
            } else {
                DWORD destroyError = GetLastError();
                char destroyErrorMsg[256];
                sprintf_s(destroyErrorMsg, "DestroyWindow also failed, error: %lu", destroyError);
                ::log(destroyErrorMsg);
            }
        }
    });
}

ELECTROBUN_EXPORT void requestWindowClose(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;
    PostMessage(hwnd, WM_CLOSE, 0, 0);
}

ELECTROBUN_EXPORT void minimizeWindow(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in minimizeWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        ShowWindow(hwnd, SW_MINIMIZE);
    });
}

ELECTROBUN_EXPORT void restoreWindow(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in restoreWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        ShowWindow(hwnd, SW_RESTORE);
    });
}

ELECTROBUN_EXPORT bool isWindowMinimized(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        return false;
    }

    return IsIconic(hwnd) != 0;
}

ELECTROBUN_EXPORT void maximizeWindow(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in maximizeWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        ShowWindow(hwnd, SW_MAXIMIZE);
    });
}

ELECTROBUN_EXPORT void unmaximizeWindow(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in unmaximizeWindow");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        ShowWindow(hwnd, SW_RESTORE);
    });
}

ELECTROBUN_EXPORT bool isWindowMaximized(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        return false;
    }

    return IsZoomed(hwnd) != 0;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowContentLimits(
    void* window, uint32_t id, double minWidth, double minHeight, double maxWidth, double maxHeight
) {
    const ContentLimits limits{minWidth, minHeight, maxWidth, maxHeight};
    if (!limits.valid()) return 5;
    auto hwnd = static_cast<HWND>(window);
    return dispatchWindowOperation([=]() -> uint32_t {
        auto* data = checkedWindow(hwnd, id);
        if (!data) return 6;
        if (!limits.active() || IsIconic(hwnd) || IsZoomed(hwnd) || data->controls.fullscreen) {
            data->controls.limits = limits;
            return 0;
        }
        RECT frame{};
        MINMAXINFO bounds{};
        bounds.ptMaxTrackSize = {LONG_MAX, LONG_MAX};
        if (!GetWindowRect(hwnd, &frame) || !limits.applyToWindow(hwnd, bounds)) return 4;
        const LONG w = frame.right - frame.left, h = frame.bottom - frame.top;
        const LONG width = std::clamp(w, bounds.ptMinTrackSize.x, bounds.ptMaxTrackSize.x);
        const LONG height = std::clamp(h, bounds.ptMinTrackSize.y, bounds.ptMaxTrackSize.y);
        const auto old = data->controls.limits;
        data->controls.limits = limits;
        if ((width != w || height != h) && !SetWindowPos(hwnd, nullptr, 0, 0, width, height,
            SWP_NOMOVE | SWP_NOACTIVATE | SWP_NOZORDER)) {
            if (checkedWindow(hwnd, id)) data->controls.limits = old;
            return 4;
        }
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowResizable(void* window, uint32_t id, bool enabled) {
    auto hwnd = static_cast<HWND>(window);
    return dispatchWindowOperation([=]() -> uint32_t {
        auto* data = checkedWindow(hwnd, id);
        if (!data) return 6;
        const bool fullscreen = data->controls.fullscreen;
        const LONG style = fullscreen ? data->controls.restoreStyle : GetWindowLongW(hwnd, GWL_STYLE);
        constexpr LONG mask = WS_THICKFRAME | WS_MAXIMIZEBOX;
        const LONG next = enabled ? style | mask : style & ~mask;
        if (next == style) return 0;
        if (fullscreen) {
            data->controls.restoreStyle = next;
            return 0;
        }
        SetLastError(0);
        if (!SetWindowLongW(hwnd, GWL_STYLE, next) && GetLastError()) return 4;
        if (!SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
            SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE | SWP_NOZORDER | SWP_FRAMECHANGED)) {
            if (checkedWindow(hwnd, id)) SetWindowLongW(hwnd, GWL_STYLE, style);
            return 4;
        }
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeMoveView(bool gpu, uint32_t id, void* raw,
    uint32_t from, void* target, uint32_t to, const void* context, electrobun::CommitViewMove commit) {
    return dispatchWindowOperation([=]() -> uint32_t {
        auto view = gpu ? findRetainedWGPUView(raw) : retainedWebviewById(id);
        if (!view || view.get() != raw || view->webviewId != id || view->creationFailed) return 6;
        HWND oldWindow = view->parentWindow;
        HWND newWindow = static_cast<HWND>(target);
        if (!checkedWindow(oldWindow, from) || !checkedWindow(newWindow, to)) return 6;
        if (oldWindow == newWindow) return commit(context);
        auto* destination = GetOrCreateContainer(newWindow);
        auto source = g_containerViews.find(oldWindow);
        if (!destination || source == g_containerViews.end()) return 6;
        const HWND previous = source->second->GetHwnd();
        const HWND next = destination->GetHwnd();
        auto web = std::dynamic_pointer_cast<WebView2View>(view);
        auto cef = std::dynamic_pointer_cast<CEFView>(view);
        HWND child = view->hwnd;
        if (web) {
            if (!web->isReady()) return 8;
            child = web->getNativeChildWindow();
        } else if (cef) {
            if (cef->isOSRMode()) return 1;
            if (!cef->getBrowser()) return 8;
            child = cef->getBrowser()->GetHost()->GetWindowHandle();
        }
        if (!child || !IsChild(previous, child)) return 6;
        HWND focus = GetFocus();
        bool focused = focus == child || IsChild(child, focus);
        const auto attach = [&](HWND parent) {
            if (web) return web->moveController(parent);
            return SetParent(child, parent) != nullptr;
        };
        // Controller reparenting is fallible and may run nested messages.
        // Revalidate both containers after the move, before publishing it.
        if (!attach(next)) return 4;
        const auto current = [&](HWND window, uint32_t windowId, HWND container) {
            auto it = g_containerViews.find(window);
            return checkedWindow(window, windowId) && it != g_containerViews.end() &&
                   it->second->GetHwnd() == container;
        };
        const auto status = current(oldWindow, from, previous) && current(newWindow, to, next)
            ? commit(context) : 6u;
        if (status) {
            if (IsWindow(previous)) attach(previous);
            return status;
        }
        g_containerViews.at(oldWindow)->RemoveAbstractView(view.get());
        view->parentWindow = newWindow;
        if (!gpu) view->hwnd = newWindow;
        if (web) {
            web->setContainerHwnd(next);
            web->focusContainer = destination;
            web->eventBridgeHandler->currentWindow.store(to);
            std::erase_if(g_webview2Views, [&](const auto& entry) { return entry.second == raw; });
            g_webview2Views[next] = raw;
        } else if (cef) {
            std::erase_if(g_cefViews, [&](const auto& entry) { return entry.second == raw; });
            g_cefViews[next] = raw;
        }
        destination->AddAbstractView(view);
        if (focused) destination->RememberFocusedView(view.get());
        RECT bounds{};
        if (view->fullSize ? GetClientRect(next, &bounds) : view->physicalFrameForDpi(view->parentDpi(), bounds))
            view->resize(bounds, nullptr);
        view->applyVisualMask();
        view->notifyParentWindowPositionChanged();
        if (cef && cef->getClient()) cef->getClient()->MoveWindow(from, to);
        if (!gpu) view->evaluateJavaScriptWithNoCompletion(electrobun::windowAssignment(to).c_str());
        if (focused && GetActiveWindow() == newWindow) {
            if (gpu) SetFocus(child);
            else view->focus();
        }
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowParent(
    void* window, uint32_t id, void* parentWindow, uint32_t parentId, bool modal
) {
    auto hwnd = static_cast<HWND>(window);
    auto parent = static_cast<HWND>(parentWindow);
    if (parent == hwnd || (!parent && (modal || parentId))) return 5;
    return dispatchWindowOperation([=]() -> uint32_t {
        auto* data = checkedWindow(hwnd, id);
        if (!data || (parent && !checkedWindow(parent, parentId))) return 6;
        // GWLP_HWNDPARENT sets owner on a top-level HWND. SetParent would
        // make a child control and change its coordinates and visibility.
        SetLastError(0);
        if (!SetWindowLongPtrW(hwnd, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(parent)) && GetLastError()) return 4;
        auto& controls = data->controls;
        if (controls.owner != parent || controls.modal != modal) {
            auto previous = controls;
            controls.owner = parent;
            controls.ownerId = parentId;
            controls.modal = modal;
            controls.disabledOwner = false;
            updateModalOwner(previous, false);
        }
        if (checkedWindow(hwnd, id)) updateModalOwner(controls, IsWindowVisible(hwnd) != FALSE);
        return 0;
    });
}

ELECTROBUN_EXPORT void setWindowFullScreen(NSWindow *window, bool fullScreen) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in setWindowFullScreen");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        auto* data = appWindowData(hwnd);
        if (!data) return;
        auto& controls = data->controls;
        LONG style = GetWindowLong(hwnd, GWL_STYLE);
        const bool isCurrentlyFullScreen = controls.fullscreen;

        if (fullScreen && !isCurrentlyFullScreen) {
            // Save current state
            WINDOWPLACEMENT wp = { sizeof(WINDOWPLACEMENT) };
            GetWindowPlacement(hwnd, &wp);
            controls.placement = wp;
            controls.restoreStyle = style;
            controls.fullscreen = true;

            // Get the monitor info for the window
            HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            MONITORINFO mi = { sizeof(MONITORINFO) };
            GetMonitorInfo(monitor, &mi);

            // Remove window decorations and set to fullscreen
            SetWindowLong(hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW | WS_POPUP);
            SetWindowPos(hwnd, HWND_TOP,
                mi.rcMonitor.left, mi.rcMonitor.top,
                mi.rcMonitor.right - mi.rcMonitor.left,
                mi.rcMonitor.bottom - mi.rcMonitor.top,
                SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        } else if (!fullScreen && isCurrentlyFullScreen) {
            // Restore saved state
            controls.fullscreen = false;
            const WINDOWPLACEMENT placement = controls.placement;
            SetWindowLong(hwnd, GWL_STYLE, controls.restoreStyle);
            SetWindowPlacement(hwnd, &placement);

            SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        }
    });
}

ELECTROBUN_EXPORT bool isWindowFullScreen(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        return false;
    }

    return MainThreadDispatcher::dispatch_sync([=]() -> bool {
        const auto* data = appWindowData(hwnd);
        return data && data->controls.fullscreen;
    });
}

// Share WS_EX_LAYERED between alpha and passthrough. Never remove a layer
// owned by the renderer or call SetLayeredWindowAttributes on an OSR layer.
static bool setEffectStyles(HWND hwnd, LONG_PTR styles) {
    SetLastError(ERROR_SUCCESS);
    return SetWindowLongPtrW(hwnd, GWL_EXSTYLE, styles) || GetLastError() == ERROR_SUCCESS;
}

ELECTROBUN_EXPORT bool setWindowOpacity(HWND hwnd, uint32_t id, double alpha) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        auto* data = checkedWindow(hwnd, id);
        if (!data) return false;
        const LONG_PTR styles = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        if ((styles & WS_EX_LAYERED) && !data->ownsLayeredStyle) return false;
        if (alpha == 1 && !(styles & WS_EX_TRANSPARENT)) {
            if (data->ownsLayeredStyle && !setEffectStyles(hwnd, styles & ~WS_EX_LAYERED)) return false;
            data->ownsLayeredStyle = data->hasOpacity = false;
            return true;
        }
        if (!setEffectStyles(hwnd, styles | WS_EX_LAYERED)) return false;
        if (!SetLayeredWindowAttributes(hwnd, 0, static_cast<BYTE>(alpha * 255 + 0.5), LWA_ALPHA)) {
            setEffectStyles(hwnd, styles);
            return false;
        }
        data->ownsLayeredStyle = true;
        data->hasOpacity = alpha != 1;
        return true;
    });
}

ELECTROBUN_EXPORT bool setWindowIgnoreMouse(HWND hwnd, uint32_t id, bool ignore, bool, bool osr) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        auto* data = checkedWindow(hwnd, id);
        if (!data) return false;
        const LONG_PTR styles = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        if (!ignore) {
            LONG_PTR next = styles & ~WS_EX_TRANSPARENT;
            if (data->ownsLayeredStyle && !data->hasOpacity) next &= ~WS_EX_LAYERED;
            if (!setEffectStyles(hwnd, next)) return false;
            data->ownsLayeredStyle = data->hasOpacity;
            return true;
        }
        if (!setEffectStyles(hwnd, styles | WS_EX_LAYERED | WS_EX_TRANSPARENT)) return false;
        if (!(styles & WS_EX_LAYERED) && !osr) {
            if (!SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)) {
                setEffectStyles(hwnd, styles);
                return false;
            }
            data->ownsLayeredStyle = true;
        }
        return true;
    });
}

ELECTROBUN_EXPORT bool electrobunPointerLock(HWND hwnd, uint32_t id, uint32_t operation, double* delta) {
    return delta && MainThreadDispatcher::dispatch_sync([=]() {
        if (!checkedWindow(hwnd, id) || (operation == 1 && g_isMovingWindow)) return false;
        return pointerLock.update(hwnd, operation, delta);
    });
}

ELECTROBUN_EXPORT bool sampleWindowMouse(HWND hwnd, uint32_t id, double* out) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        RECT bounds{};
        POINT p{};
        if (!out || !checkedWindow(hwnd, id) || !IsWindowVisible(hwnd) || IsIconic(hwnd) ||
            !GetClientRect(hwnd, &bounds) || !bounds.right || !bounds.bottom ||
            !GetCursorPos(&p) || !ScreenToClient(hwnd, &p)) return false;
        out[0] = double(p.x) / bounds.right;
        out[1] = double(p.y) / bounds.bottom;
        out[2] = ((GetAsyncKeyState(VK_LBUTTON) | GetAsyncKeyState(VK_RBUTTON) |
                   GetAsyncKeyState(VK_MBUTTON)) & 0x8000) != 0;
        return true;
    });
}

ELECTROBUN_EXPORT bool setWindowMaterial(HWND hwnd, uint32_t id, uint32_t material) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        if (!checkedWindow(hwnd, id) || (material != 2 && material != 3)) return false;
        // DWMWA_SYSTEMBACKDROP_TYPE, DWMSBT_MAINWINDOW / DWMSBT_TRANSIENTWINDOW.
        // Older DWM versions reject this attribute.
        return SUCCEEDED(DwmSetWindowAttribute(hwnd, 38, &material, sizeof(material)));
    });
}

ELECTROBUN_EXPORT bool setWindowSkipTaskbar(HWND hwnd, uint32_t id, bool skip) {
    return MainThreadDispatcher::dispatch_sync([=]() {
        auto* data = checkedWindow(hwnd, id);
        if (!data) return false;
        constexpr LONG_PTR mask = WS_EX_APPWINDOW | WS_EX_TOOLWINDOW;
        const LONG_PTR current = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        const LONG_PTR desired = skip ? WS_EX_TOOLWINDOW : data->taskbarStyles;
        if ((current & mask) == desired) return true;
        if (skip) data->taskbarStyles = current & mask;

        // Explorer samples taskbar eligibility on show. Keep unrelated bits
        // (including topmost and transparency) and leave hidden windows hidden.
        const bool visible = IsWindowVisible(hwnd);
        const bool active = GetForegroundWindow() == hwnd;
        if (visible) ShowWindow(hwnd, SW_HIDE);
        if (!checkedWindow(hwnd, id)) return false;
        SetLastError(ERROR_SUCCESS);
        const auto old = SetWindowLongPtrW(hwnd, GWL_EXSTYLE,
            (GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & ~mask) | desired);
        const bool changed = old || GetLastError() == ERROR_SUCCESS;
        if (changed) SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
            SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        if (visible && checkedWindow(hwnd, id)) ShowWindow(hwnd, active ? SW_SHOW : SW_SHOWNA);
        return changed;
    });
}

ELECTROBUN_EXPORT void setWindowAlwaysOnTop(NSWindow *window, bool alwaysOnTop) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in setWindowAlwaysOnTop");
        return;
    }

    MainThreadDispatcher::dispatch_sync([=]() {
        SetWindowPos(hwnd,
            alwaysOnTop ? HWND_TOPMOST : HWND_NOTOPMOST,
            0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE);
    });
}

ELECTROBUN_EXPORT bool isWindowAlwaysOnTop(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);

    if (!IsWindow(hwnd)) {
        return false;
    }

    LONG exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
    return (exStyle & WS_EX_TOPMOST) != 0;
}

ELECTROBUN_EXPORT void setWindowVisibleOnAllWorkspaces(NSWindow *window, bool visible) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in setWindowVisibleOnAllWorkspaces");
        return;
    }

    std::lock_guard<std::mutex> lock(g_visibleOnAllWorkspacesMutex);
    g_visibleOnAllWorkspaces[hwnd] = visible;
}

ELECTROBUN_EXPORT bool isWindowVisibleOnAllWorkspaces(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) {
        return false;
    }

    std::lock_guard<std::mutex> lock(g_visibleOnAllWorkspacesMutex);
    auto it = g_visibleOnAllWorkspaces.find(hwnd);
    return it != g_visibleOnAllWorkspaces.end() && it->second;
}

ELECTROBUN_EXPORT void setWindowPosition(NSWindow *window, double x, double y) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    const auto targetMonitor = electrobun::windowsMonitorForLogicalPoint(
        x,
        y,
        MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
    const POINT physicalOrigin = electrobun::logicalScreenPointToPhysical(
        x, y, targetMonitor);
    SetWindowPos(
        hwnd,
        NULL,
        physicalOrigin.x,
        physicalOrigin.y,
        0,
        0,
        SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

ELECTROBUN_EXPORT void centerWindow(NSWindow *window) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    RECT windowRect{};
    RECT workArea{};
    if (!GetWindowRect(hwnd, &windowRect) ||
        !SystemParametersInfoW(SPI_GETWORKAREA, 0, &workArea, 0)) {
        return;
    }

    const int width = windowRect.right - windowRect.left;
    const int height = windowRect.bottom - windowRect.top;
    const int x = workArea.left + std::max<LONG>(0, ((workArea.right - workArea.left) - width) / 2);
    const int y = workArea.top + std::max<LONG>(0, ((workArea.bottom - workArea.top) - height) / 2);
    SetWindowPos(hwnd, NULL, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

ELECTROBUN_EXPORT void setWindowButtonPosition(NSWindow *window, double x, double y) {
    (void)window;
    (void)x;
    (void)y;
    // Not applicable on Windows - no-op
}

ELECTROBUN_EXPORT void getWindowButtonPosition(NSWindow *window, double* x, double* y) {
    (void)window;
    if (x) *x = 0;
    if (y) *y = 0;
}

ELECTROBUN_EXPORT void setWindowSize(NSWindow *window, double width, double height) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    const UINT dpi = electrobun::windowsDpiForWindow(hwnd);
    const RECT physicalSize = electrobun::logicalToPhysicalRect(
        0, 0, width, height, dpi);
    SetWindowPos(
        hwnd,
        NULL,
        0,
        0,
        physicalSize.right,
        physicalSize.bottom,
        SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
}

ELECTROBUN_EXPORT void setWindowFrame(NSWindow *window, double x, double y, double width, double height) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    const auto targetMonitor = electrobun::windowsMonitorForLogicalPoint(
        x,
        y,
        MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
    const RECT physicalFrame = electrobun::logicalToPhysicalScreenRect(
        x, y, width, height, targetMonitor);
    SetWindowPos(
        hwnd,
        NULL,
        physicalFrame.left,
        physicalFrame.top,
        physicalFrame.right - physicalFrame.left,
        physicalFrame.bottom - physicalFrame.top,
        SWP_NOZORDER | SWP_NOACTIVATE);
}

ELECTROBUN_EXPORT void getWindowFrame(NSWindow *window, double *outX, double *outY, double *outWidth, double *outHeight) {
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) {
        *outX = 0;
        *outY = 0;
        *outWidth = 0;
        *outHeight = 0;
        return;
    }

    RECT rect = {};
    if (!GetWindowRect(hwnd, &rect)) {
        *outX = 0;
        *outY = 0;
        *outWidth = 0;
        *outHeight = 0;
        return;
    }
    const auto monitor = electrobun::windowsMonitorForHandle(
        MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST));
    const POINT logicalOrigin = electrobun::physicalScreenPointToLogical(
        rect.left, rect.top, monitor);
    *outX = logicalOrigin.x;
    *outY = logicalOrigin.y;
    *outWidth = electrobun::physicalToLogicalCoordinate(
        rect.right - rect.left, monitor.dpi);
    *outHeight = electrobun::physicalToLogicalCoordinate(
        rect.bottom - rect.top, monitor.dpi);
}

// Return the drawable client area's screen-space origin. Public window frames
// include the non-client border/title bar, while WGPU views are positioned in
// client coordinates. UI hit testing must therefore translate the cursor from
// this origin rather than GetWindowRect's outer origin.
ELECTROBUN_EXPORT void getWindowContentOrigin(NSWindow *window, double *outX, double *outY) {
    if (!outX || !outY) return;

    *outX = 0;
    *outY = 0;
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    POINT clientOrigin = {0, 0};
    if (!ClientToScreen(hwnd, &clientOrigin)) return;

    const auto monitor = electrobun::windowsMonitorForHandle(
        MonitorFromPoint(clientOrigin, MONITOR_DEFAULTTONEAREST));
    const POINT logicalOrigin = electrobun::physicalScreenPointToLogical(
        clientOrigin.x, clientOrigin.y, monitor);
    *outX = logicalOrigin.x;
    *outY = logicalOrigin.y;
}

ELECTROBUN_EXPORT void getWindowContentSize(NSWindow *window, double *outWidth, double *outHeight) {
    if (!outWidth || !outHeight) return;

    *outWidth = 0;
    *outHeight = 0;
    HWND hwnd = reinterpret_cast<HWND>(window);
    if (!IsWindow(hwnd)) return;

    RECT clientRect = {};
    if (!GetClientRect(hwnd, &clientRect)) return;
    const UINT dpi = electrobun::windowsDpiForWindow(hwnd);
    *outWidth = electrobun::physicalToLogicalCoordinate(
        clientRect.right - clientRect.left, dpi);
    *outHeight = electrobun::physicalToLogicalCoordinate(
        clientRect.bottom - clientRect.top, dpi);
}

ELECTROBUN_EXPORT void resizeWebview(AbstractView *abstractView, double x, double y, double width, double height, const char *masksJson) {
    if (!abstractView) {
        ::log("ERROR: Invalid AbstractView in resizeWebview");
        return;
    }
    queueResize(abstractView, x, y, width, height, masksJson);
}

static void queueResize(AbstractView* handle, double x, double y, double width, double height, const char* masks) {
    const bool first = g_pendingResizeQueue.enqueue(handle, [&](AbstractView* abstractView) {
        if (width == -1 && height == -1 && masks && *masks) {
            abstractView->storePendingMask(masks);
            return;
        }
        abstractView->setLogicalFrame(x, y, width, height);
        const RECT bounds = electrobun::logicalToPhysicalRect(x, y, width, height, abstractView->parentDpi());
        abstractView->storePendingResize(bounds, masks);
    });
    if (first) schedulePendingResizeDrain();
}

// Internal function to stop window movement (without export linkage)



ELECTROBUN_EXPORT void stopWindowMove() {
    if (g_isMovingWindow) {
        // Unregister raw input device
        RAWINPUTDEVICE rid;
        rid.usUsagePage = 0x01;
        rid.usUsage = 0x02;
        rid.dwFlags = RIDEV_REMOVE;
        rid.hwndTarget = NULL;
        
        RegisterRawInputDevices(&rid, 1, sizeof(RAWINPUTDEVICE));
        g_isMovingWindow = FALSE;
        g_targetWindow = NULL;
    }
}

ELECTROBUN_EXPORT void startWindowMove(NSWindow *window) {
    // On Windows, NSWindow* is actually HWND
    HWND hwnd = reinterpret_cast<HWND>(window);
    
    if (!IsWindow(hwnd)) {
        ::log("ERROR: Invalid window handle in startWindowMove");
        return;
    }
    
    // Set up window dragging state
    g_targetWindow = hwnd;
    g_isMovingWindow = TRUE;
    
    // Get initial cursor and window positions
    GetCursorPos(&g_initialCursorPos);
    RECT windowRect;
    GetWindowRect(hwnd, &windowRect);
    g_initialWindowPos.x = windowRect.left;
    g_initialWindowPos.y = windowRect.top;
    
    // Register for raw mouse input to bypass WebView2 event consumption
    RAWINPUTDEVICE rid;
    rid.usUsagePage = 0x01;  // HID_USAGE_PAGE_GENERIC
    rid.usUsage = 0x02;      // HID_USAGE_GENERIC_MOUSE
    rid.dwFlags = RIDEV_INPUTSINK; // Receive input even when not in foreground
    rid.hwndTarget = hwnd;   // Send messages to our window
    
    if (!RegisterRawInputDevices(&rid, 1, sizeof(RAWINPUTDEVICE))) {
        ::log("ERROR: Failed to register raw input device - error: " + std::to_string(GetLastError()));
        g_isMovingWindow = FALSE;
        g_targetWindow = NULL;
    }
}

ELECTROBUN_EXPORT BOOL moveToTrash(char *pathString) {
    if (!pathString) {
        ::log("ERROR: NULL path string passed to moveToTrash");
        return FALSE;
    }
    
    std::wstring widePathValue;
    if (!electrobun::utf8ToWide(pathString, widePathValue)) {
        ::log("ERROR: Failed to convert path to wide string");
        return FALSE;
    }

    std::vector<wchar_t> widePath(
        widePathValue.begin(), widePathValue.end());
    widePath.push_back(L'\0');
    widePath.push_back(L'\0');
    
    // Use SHFileOperation to move to recycle bin
    SHFILEOPSTRUCTW fileOp = {};
    fileOp.hwnd = NULL;
    fileOp.wFunc = FO_DELETE;
    fileOp.pFrom = widePath.data();
    fileOp.pTo = NULL;
    fileOp.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT;
    fileOp.fAnyOperationsAborted = FALSE;
    fileOp.hNameMappings = NULL;
    fileOp.lpszProgressTitle = NULL;
    
    int result = SHFileOperationW(&fileOp);
    
    if (result == 0 && !fileOp.fAnyOperationsAborted) {
        ::log("Successfully moved to trash: " + std::string(pathString));
        return TRUE;
    } else {
        ::log("ERROR: Failed to move to trash: " + std::string(pathString) + " (error code: " + std::to_string(result) + ")");
        return FALSE;
    }
}

ELECTROBUN_EXPORT void showItemInFolder(char *path) {
    if (!path) {
        ::log("ERROR: NULL path passed to showItemInFolder");
        return;
    }
    
    std::string pathString(path);
    if (pathString.empty()) {
        ::log("ERROR: Empty path passed to showItemInFolder");
        return;
    }
    
    std::wstring widePath;
    if (!electrobun::utf8ToWide(pathString, widePath)) {
        ::log("ERROR: Failed to convert path to wide string in showItemInFolder");
        return;
    }

    // Use ShellExecute to open Explorer and select the file
    std::wstring selectParam = L"/select,\"" + widePath + L"\"";
    
    HINSTANCE result = ShellExecuteW(
        NULL,                    // parent window
        L"open",                 // operation
        L"explorer.exe",         // executable
        selectParam.c_str(),     // parameters
        NULL,                    // working directory
        SW_SHOWNORMAL           // show command
    );
    
    // Check if the operation was successful
    if (reinterpret_cast<INT_PTR>(result) <= 32) {
        ::log("ERROR: Failed to show item in folder: " + pathString + " (error code: " + std::to_string(reinterpret_cast<INT_PTR>(result)) + ")");
    } else {
        ::log("Successfully opened folder for: " + pathString);
    }
}

// Open a URL in the default browser or appropriate application
ELECTROBUN_EXPORT BOOL openExternal(const char *urlString) {
    if (!urlString) {
        ::log("ERROR: NULL URL passed to openExternal");
        return FALSE;
    }

    std::string url(urlString);
    if (url.empty()) {
        ::log("ERROR: Empty URL passed to openExternal");
        return FALSE;
    }

    std::wstring wideUrl;
    if (!electrobun::utf8ToWide(url, wideUrl)) {
        ::log("ERROR: Failed to convert URL to wide string");
        return FALSE;
    }

    // Use ShellExecuteW to open the URL
    HINSTANCE result = ShellExecuteW(
        NULL,           // parent window
        L"open",        // operation
        wideUrl.c_str(), // URL to open
        NULL,           // parameters
        NULL,           // working directory
        SW_SHOWNORMAL   // show command
    );

    if (reinterpret_cast<INT_PTR>(result) <= 32) {
        ::log("ERROR: Failed to open external URL: " + url + " (error code: " + std::to_string(reinterpret_cast<INT_PTR>(result)) + ")");
        return FALSE;
    }

    ::log("Successfully opened external URL: " + url);
    return TRUE;
}

// Open a file or folder with the default application
ELECTROBUN_EXPORT BOOL openPath(const char *pathString) {
    if (!pathString) {
        ::log("ERROR: NULL path passed to openPath");
        return FALSE;
    }

    std::string path(pathString);
    if (path.empty()) {
        ::log("ERROR: Empty path passed to openPath");
        return FALSE;
    }

    std::wstring widePath;
    if (!electrobun::utf8ToWide(path, widePath)) {
        ::log("ERROR: Failed to convert path to wide string");
        return FALSE;
    }

    // Use ShellExecuteW to open the file/folder with default application
    HINSTANCE result = ShellExecuteW(
        NULL,            // parent window
        L"open",         // operation
        widePath.c_str(), // file/folder to open
        NULL,            // parameters
        NULL,            // working directory
        SW_SHOWNORMAL    // show command
    );

    if (reinterpret_cast<INT_PTR>(result) <= 32) {
        ::log("ERROR: Failed to open path: " + path + " (error code: " + std::to_string(reinterpret_cast<INT_PTR>(result)) + ")");
        return FALSE;
    }

    ::log("Successfully opened path: " + path);
    return TRUE;
}

static void enqueueNotification(std::string titleCopy, std::string bodyCopy, std::string subtitleCopy,
    bool isSilent, bool showWhenFocused, std::string payload);

ELECTROBUN_EXPORT void showNotification(const char *title, const char *body, const char *subtitle, BOOL silent) {
    if (title) enqueueNotification(title, body ? body : "", subtitle ? subtitle : "", silent != FALSE, true, {});
}

ELECTROBUN_EXPORT void setNotificationHandler(NotificationHandler handler) {
    g_notificationHandler.store(handler);
}

ELECTROBUN_EXPORT bool showNotificationWithOptions(const char* json) {
    if (!json) return false;
    // Bun can call from a worker without a WinRT apartment. Leave an
    // existing STA intact and balance each successful initialization.
    struct Apartment {
        HRESULT result = RoInitialize(RO_INIT_MULTITHREADED);
        ~Apartment() { if (SUCCEEDED(result)) RoUninitialize(); }
    } apartment;
    if (FAILED(apartment.result) && apartment.result != RPC_E_CHANGED_MODE) return false;
    try {
        using winrt::Windows::Data::Json::JsonObject;
        using winrt::Windows::Data::Json::JsonValue;
        const auto options = JsonObject::Parse(winrt::to_hstring(json));
        const auto id = options.GetNamedString(L"id");
        if (id.empty()) return false;
        JsonObject event;
        event.SetNamedValue(L"id", JsonValue::CreateStringValue(id));
        event.SetNamedValue(L"actionIdentifier", JsonValue::CreateStringValue(L"default"));
        if (options.HasKey(L"data")) event.SetNamedValue(L"data", options.GetNamedValue(L"data"));
        enqueueNotification(winrt::to_string(options.GetNamedString(L"title")),
            winrt::to_string(options.GetNamedString(L"body", L"")),
            winrt::to_string(options.GetNamedString(L"subtitle", L"")),
            options.GetNamedBoolean(L"silent", false), options.GetNamedBoolean(L"showWhenFocused", true),
            winrt::to_string(event.Stringify()));
        return true;
    } catch (...) {
        return false;
    }
}

static void enqueueNotification(std::string titleCopy, std::string bodyCopy, std::string subtitleCopy,
    bool isSilent, bool showWhenFocused, std::string payload) {
    MainThreadDispatcher::dispatch_async(
        [titleCopy, bodyCopy, subtitleCopy, isSilent, showWhenFocused, payload]() {
            if (!showWhenFocused) {
                DWORD pid = 0;
                GetWindowThreadProcessId(GetForegroundWindow(), &pid);
                if (pid == GetCurrentProcessId()) return;
            }
            HWND owner = MainThreadDispatcher::message_window();
            if (!owner) {
                ::log("ERROR: Cannot show notification before the Windows event loop starts");
                return;
            }

            std::wstring wideTitle;
            std::wstring wideBody;
            std::wstring wideSubtitle;
            if (!electrobun::utf8ToWide(titleCopy, wideTitle) ||
                !electrobun::utf8ToWide(bodyCopy, wideBody) ||
                !electrobun::utf8ToWide(subtitleCopy, wideSubtitle)) {
                ::log("ERROR: Notification text is not valid UTF-8");
                return;
            }

            if (!wideSubtitle.empty()) {
                wideBody = wideBody.empty()
                    ? wideSubtitle
                    : wideSubtitle + L"\n" + wideBody;
            }
            // An empty szInfo removes a balloon instead of showing one.
            if (wideBody.empty()) {
                wideBody = wideTitle;
            }

            NOTIFYICONDATAW nid = {};
            nid.cbSize = sizeof(nid);
            nid.hWnd = owner;
            nid.uID = g_notifications.add(payload);
            if (!nid.uID) return;
            nid.uCallbackMessage = WM_ELECTROBUN_NOTIFICATION;
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            nid.hIcon = LoadIconW(NULL, MAKEINTRESOURCEW(32512));
            nid.dwInfoFlags = NIIF_INFO | (isSilent ? NIIF_NOSOUND : 0);

            electrobun::copyUtf8ToWideBuffer(titleCopy, nid.szTip);
            electrobun::copyWideToBuffer(wideTitle, nid.szInfoTitle);
            electrobun::copyWideToBuffer(wideBody, nid.szInfo);

            if (!Shell_NotifyIconW(NIM_ADD, &nid)) {
                std::string unused;
                g_notifications.finish(nid.uID, unused);
                ::log("ERROR: Shell_NotifyIconW(NIM_ADD) failed");
                return;
            }

            nid.uVersion = NOTIFYICON_VERSION_4;
            Shell_NotifyIconW(NIM_SETVERSION, &nid);
            nid.uFlags |= NIF_INFO;
            if (!Shell_NotifyIconW(NIM_MODIFY, &nid)) {
                ::log("ERROR: Shell_NotifyIconW(NIM_MODIFY) failed");
                removeTransientNotificationIcon(owner, nid.uID);
                return;
            }

            // The shell normally reports balloon completion through the
            // callback above. This timer prevents a stale tray icon if it does
            // not (for example while Explorer is restarting).
            if (!SetTimer(owner, nid.uID, 30000, transientNotificationTimerProc)) {
                removeTransientNotificationIcon(owner, nid.uID);
            }
            ::log("Notification shown: " + titleCopy);
        });
}

ELECTROBUN_EXPORT const char* openFileDialog(const char *startingFolder,
                          const char *allowedFileTypes,
                          BOOL canChooseFiles,
                          BOOL canChooseDirectories,
                          BOOL allowsMultipleSelection) {
    if (!canChooseFiles && !canChooseDirectories) {
        ::log("ERROR: Both canChooseFiles and canChooseDirectories are false");
        return nullptr;
    }
    
    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    if (FAILED(hr)) {
        ::log("ERROR: Failed to initialize COM");
        return nullptr;
    }
    
    IFileOpenDialog *pFileDialog = nullptr;
    hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_ALL, IID_IFileOpenDialog, (void**)&pFileDialog);
    if (FAILED(hr)) {
        ::log("ERROR: Failed to create file dialog");
        CoUninitialize();
        return nullptr;
    }
    
    // Set dialog options
    DWORD dwFlags = 0;
    pFileDialog->GetOptions(&dwFlags);
    
    if (canChooseDirectories) {
        dwFlags |= FOS_PICKFOLDERS;
    }
    if (allowsMultipleSelection) {
        dwFlags |= FOS_ALLOWMULTISELECT;
    }
    if (!canChooseFiles) {
        dwFlags |= FOS_PICKFOLDERS;
    }
    
    pFileDialog->SetOptions(dwFlags);
    
    // Set starting folder
    if (startingFolder && strlen(startingFolder) > 0) {
        std::wstring wideStartingFolder;
        if (electrobun::utf8ToWide(startingFolder, wideStartingFolder)) {
            IShellItem *pStartingFolder = nullptr;
            hr = SHCreateItemFromParsingName(
                wideStartingFolder.c_str(),
                nullptr,
                IID_IShellItem,
                (void**)&pStartingFolder);
            if (SUCCEEDED(hr)) {
                pFileDialog->SetFolder(pStartingFolder);
                pStartingFolder->Release();
            }
        }
    }
    
    // Set file type filters
    if (allowedFileTypes && strlen(allowedFileTypes) > 0 && strcmp(allowedFileTypes, "*") != 0) {
        std::string typesStr(allowedFileTypes);
        std::vector<std::string> extensions;
        std::stringstream ss(typesStr);
        std::string extension;
        
        while (std::getline(ss, extension, ',')) {
            // Trim whitespace
            extension.erase(0, extension.find_first_not_of(" \t"));
            extension.erase(extension.find_last_not_of(" \t") + 1);
            if (!extension.empty()) {
                extensions.push_back(extension);
            }
        }
        
        if (!extensions.empty()) {
            // Create filter specification
            std::vector<COMDLG_FILTERSPEC> filterSpecs;
            std::vector<std::wstring> filterNames;
            std::vector<std::wstring> filterPatterns;
            filterNames.reserve(extensions.size());
            filterPatterns.reserve(extensions.size());
            
            for (const auto& ext : extensions) {
                std::wstring wExt;
                if (!electrobun::utf8ToWide(ext, wExt)) {
                    ::log("ERROR: File dialog extension is not valid UTF-8");
                    continue;
                }
                if (wExt.find(L".") != 0) {
                    wExt = L"." + wExt;
                }
                std::wstring pattern = L"*" + wExt;
                std::wstring name = wExt.substr(1) + L" files";
                
                filterNames.push_back(name);
                filterPatterns.push_back(pattern);
            }

            filterSpecs.reserve(filterNames.size());
            for (size_t index = 0; index < filterNames.size(); ++index) {
                COMDLG_FILTERSPEC spec;
                spec.pszName = filterNames[index].c_str();
                spec.pszSpec = filterPatterns[index].c_str();
                filterSpecs.push_back(spec);
            }
            
            if (!filterSpecs.empty()) {
                pFileDialog->SetFileTypes(static_cast<UINT>(filterSpecs.size()), filterSpecs.data());
            }
        }
    }
    
    // Show the dialog
    hr = pFileDialog->Show(nullptr);
    std::vector<std::string> paths;
    
    if (SUCCEEDED(hr)) {
        if (allowsMultipleSelection) {
            IShellItemArray *pShellItemArray = nullptr;
            hr = pFileDialog->GetResults(&pShellItemArray);
            if (SUCCEEDED(hr)) {
                DWORD itemCount = 0;
                pShellItemArray->GetCount(&itemCount);
                
                for (DWORD i = 0; i < itemCount; i++) {
                    IShellItem *pShellItem = nullptr;
                    hr = pShellItemArray->GetItemAt(i, &pShellItem);
                    if (SUCCEEDED(hr)) {
                        PWSTR pszPath = nullptr;
                        hr = pShellItem->GetDisplayName(SIGDN_FILESYSPATH, &pszPath);
                        if (SUCCEEDED(hr)) {
                            std::string utf8Path;
                            if (pszPath && electrobun::wideToUtf8(pszPath, utf8Path)) {
                                paths.push_back(std::move(utf8Path));
                            }
                            CoTaskMemFree(pszPath);
                        }
                        pShellItem->Release();
                    }
                }
                pShellItemArray->Release();
            }
        } else {
            IShellItem *pShellItem = nullptr;
            hr = pFileDialog->GetResult(&pShellItem);
            if (SUCCEEDED(hr)) {
                PWSTR pszPath = nullptr;
                hr = pShellItem->GetDisplayName(SIGDN_FILESYSPATH, &pszPath);
                if (SUCCEEDED(hr)) {
                    std::string utf8Path;
                    if (pszPath && electrobun::wideToUtf8(pszPath, utf8Path)) {
                        paths.push_back(std::move(utf8Path));
                    }
                    CoTaskMemFree(pszPath);
                }
                pShellItem->Release();
            }
        }
    }
    
    pFileDialog->Release();
    CoUninitialize();
    
    if (paths.empty()) {
        ::log("File dialog cancelled or no selection made");
    }

    return strdup(serializeDialogPaths(paths).c_str());
}

using TaskDialogIndirectFn = HRESULT (WINAPI*)(
    const TASKDIALOGCONFIG*, int*, int*, BOOL*);

static HRESULT showTaskDialogWithDllActivationContext(
    const TASKDIALOGCONFIG& config,
    int& pressedButton
) {
    ACTCTXW activationConfig = {};
    activationConfig.cbSize = sizeof(activationConfig);
    activationConfig.dwFlags =
        ACTCTX_FLAG_HMODULE_VALID | ACTCTX_FLAG_RESOURCE_NAME_VALID;
    activationConfig.hModule = g_hInstanceDll;
    // DLL manifests use resource ID 2 by convention.
    activationConfig.lpResourceName = MAKEINTRESOURCEW(2);

    HANDLE activationContext = CreateActCtxW(&activationConfig);
    ULONG_PTR activationCookie = 0;
    const bool activated = activationContext != INVALID_HANDLE_VALUE &&
        ActivateActCtx(activationContext, &activationCookie) != FALSE;

    HMODULE commonControls = LoadLibraryW(L"comctl32.dll");
    auto taskDialogIndirect = commonControls
        ? reinterpret_cast<TaskDialogIndirectFn>(
              GetProcAddress(commonControls, "TaskDialogIndirect"))
        : nullptr;
    const HRESULT result = taskDialogIndirect
        ? taskDialogIndirect(&config, &pressedButton, nullptr, nullptr)
        : HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);

    if (commonControls) {
        FreeLibrary(commonControls);
    }
    if (activated) {
        DeactivateActCtx(0, activationCookie);
    }
    if (activationContext != INVALID_HANDLE_VALUE) {
        ReleaseActCtx(activationContext);
    }
    return result;
}

ELECTROBUN_EXPORT int showMessageBox(const char *type,
                                     const char *title,
                                     const char *message,
                                     const char *detail,
                                     const char *buttons,
                                     int defaultId,
                                     int cancelId) {
    return MainThreadDispatcher::dispatch_sync([=]() -> int {
        std::wstring wideTitle;
        std::wstring wideMessage;
        std::wstring wideDetail;
        if (!electrobun::utf8ToWide(title ? title : "", wideTitle) ||
            !electrobun::utf8ToWide(message ? message : "", wideMessage) ||
            !electrobun::utf8ToWide(detail ? detail : "", wideDetail)) {
            ::log("ERROR: Message box text is not valid UTF-8");
            return -1;
        }

        std::vector<std::wstring> buttonLabels;
        if (!electrobun::parseWindowsDialogButtonLabels(
                buttons ? buttons : "", buttonLabels)) {
            ::log("ERROR: Message box button text is not valid UTF-8");
            return -1;
        }
        if (buttonLabels.size() > 4096) {
            ::log("ERROR: Message box has too many buttons");
            return -1;
        }

        std::vector<TASKDIALOG_BUTTON> taskButtons;
        taskButtons.reserve(buttonLabels.size());
        for (size_t index = 0; index < buttonLabels.size(); ++index) {
            taskButtons.push_back({
                electrobun::windowsTaskDialogButtonId(index),
                buttonLabels[index].c_str(),
            });
        }

        PCWSTR icon = TD_INFORMATION_ICON;
        const std::string typeString(type ? type : "info");
        if (typeString == "warning") {
            icon = TD_WARNING_ICON;
        } else if (typeString == "error" || typeString == "critical") {
            icon = TD_ERROR_ICON;
        }

        HWND owner = GetActiveWindow();
        TASKDIALOGCONFIG config = {};
        config.cbSize = sizeof(config);
        config.hwndParent = owner;
        config.hInstance = g_hInstanceDll;
        config.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT;
        if (owner) {
            config.dwFlags |= TDF_POSITION_RELATIVE_TO_WINDOW;
        }
        config.pszWindowTitle = wideTitle.c_str();
        config.pszMainInstruction = wideMessage.empty()
            ? nullptr
            : wideMessage.c_str();
        config.pszContent = wideDetail.empty() ? nullptr : wideDetail.c_str();
        config.pszMainIcon = icon;
        config.cButtons = static_cast<UINT>(taskButtons.size());
        config.pButtons = taskButtons.data();
        config.nDefaultButton = electrobun::windowsTaskDialogButtonId(
            static_cast<size_t>(electrobun::normalizeWindowsDialogDefaultId(
                defaultId, buttonLabels.size())));

        int pressedButton = 0;
        const HRESULT result = showTaskDialogWithDllActivationContext(
            config, pressedButton);
        if (FAILED(result)) {
            ::log(
                "ERROR: TaskDialogIndirect failed with HRESULT " +
                std::to_string(static_cast<long>(result)));
            std::wstring fallbackText = wideMessage;
            if (!wideDetail.empty()) {
                if (!fallbackText.empty()) fallbackText += L"\n\n";
                fallbackText += wideDetail;
            }
            MessageBoxW(
                owner,
                fallbackText.c_str(),
                wideTitle.c_str(),
                MB_OK | MB_ICONERROR);
            return 0;
        }

        return electrobun::windowsTaskDialogButtonIndex(
            pressedButton, buttonLabels.size(), cancelId);
    });
}

// ============================================================================
// Clipboard API
// ============================================================================

ELECTROBUN_EXPORT uint32_t electrobunNativeWriteClipboard(
    const char* text, const char* html, const uint8_t* png, uint32_t pngLength,
    const char* const* files, uint32_t fileCount) {
    return dispatchWindowOperation([=]() -> uint32_t {
        return electrobun::clipboard::write(MainThreadDispatcher::message_window(),
            text, html, png, pngLength, files, fileCount);
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeReadClipboard(
    uint32_t format, void* context, electrobun::clipboard::Emit emit) {
    return dispatchWindowOperation([=]() -> uint32_t {
        return electrobun::clipboard::read(MainThreadDispatcher::message_window(), format, context, emit);
    });
}

static bool openClipboardWithRetry(HWND owner = nullptr) {
    for (int attempt = 0; attempt < 50; attempt++) {
        if (OpenClipboard(owner)) {
            return true;
        }
        Sleep(10);
    }
    return false;
}

// clipboardReadText - Read text from the system clipboard
// Returns: UTF-8 string (caller must free) or NULL if no text available
ELECTROBUN_EXPORT const char* clipboardReadText() {
    return MainThreadDispatcher::dispatch_sync([=]() -> const char* {
        if (!openClipboardWithRetry()) {
            return nullptr;
        }

        const char* result = nullptr;
        HANDLE hData = GetClipboardData(CF_UNICODETEXT);
        if (hData) {
            wchar_t* wText = static_cast<wchar_t*>(GlobalLock(hData));
            if (wText) {
                std::string utf8TextValue;
                if (electrobun::wideToUtf8(wText, utf8TextValue)) {
                    char* utf8Text = static_cast<char*>(
                        malloc(utf8TextValue.size() + 1));
                    if (utf8Text) {
                        memcpy(
                            utf8Text,
                            utf8TextValue.c_str(),
                            utf8TextValue.size() + 1);
                    }
                    result = utf8Text;
                }
                GlobalUnlock(hData);
            }
        }

        CloseClipboard();
        return result;
    });
}

// clipboardWriteText - Write text to the system clipboard
ELECTROBUN_EXPORT void clipboardWriteText(const char* text) {
    if (!text) return;

    MainThreadDispatcher::dispatch_sync([=]() {
        if (!openClipboardWithRetry()) {
            return;
        }

        EmptyClipboard();

        std::wstring wideText;
        if (electrobun::utf8ToWide(text, wideText)) {
            const size_t wideBytes =
                (wideText.size() + 1) * sizeof(wchar_t);
            HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, wideBytes);
            if (hMem) {
                wchar_t* wText = static_cast<wchar_t*>(GlobalLock(hMem));
                if (wText) {
                    memcpy(wText, wideText.c_str(), wideBytes);
                    GlobalUnlock(hMem);
                    if (!SetClipboardData(CF_UNICODETEXT, hMem)) {
                        GlobalFree(hMem);
                    }
                } else {
                    GlobalFree(hMem);
                }
            }
        }

        CloseClipboard();
    });
}

// clipboardReadImage - Read image from clipboard as PNG data
// Returns: PNG data (caller must free) and sets outSize, or NULL if no image
ELECTROBUN_EXPORT const uint8_t* clipboardReadImage(size_t* outSize) {
    return MainThreadDispatcher::dispatch_sync([=]() -> const uint8_t* {
        if (outSize) *outSize = 0;

        if (!openClipboardWithRetry()) {
            return nullptr;
        }

        const uint8_t* result = nullptr;

        // Prefer the registered PNG format written by Electrobun. Keep the
        // legacy DIB path for clients that understand native bitmap data.
        const UINT png = RegisterClipboardFormatW(L"PNG");
        HANDLE encoded = png ? GetClipboardData(png) : nullptr;
        if (encoded) {
            const SIZE_T length = GlobalSize(encoded);
            const void* src = GlobalLock(encoded);
            if (src) {
                auto* bytes = static_cast<uint8_t*>(malloc(length));
                if (bytes) {
                    memcpy(bytes, src, length);
                    if (outSize) *outSize = length;
                }
                GlobalUnlock(encoded);
                CloseClipboard();
                return bytes;
            }
        }

        // Try CF_DIB format (Device Independent Bitmap)
        HANDLE hData = GetClipboardData(CF_DIB);
        if (hData) {
            BITMAPINFO* bmi = static_cast<BITMAPINFO*>(GlobalLock(hData));
            if (bmi) {
                // For now, return raw DIB data - full PNG conversion would require
                // additional libraries like libpng or GDI+
                // TODO: Implement proper PNG conversion using GDI+ or similar
                size_t dataSize = GlobalSize(hData);
                uint8_t* buffer = static_cast<uint8_t*>(malloc(dataSize));
                if (buffer) {
                    memcpy(buffer, bmi, dataSize);
                    if (outSize) *outSize = dataSize;
                }
                result = buffer;
                GlobalUnlock(hData);
            }
        }

        CloseClipboard();
        return result;
    });
}

ELECTROBUN_EXPORT void clipboardFreeImage(const void* data) {
    free(const_cast<void*>(data));
}

// clipboardWriteImage - Write PNG image data to clipboard
ELECTROBUN_EXPORT void clipboardWriteImage(const uint8_t* pngData, size_t size) {
    if (!pngData || size == 0) return;

    MainThreadDispatcher::dispatch_sync([=]() {
        if (!openClipboardWithRetry()) {
            return;
        }

        EmptyClipboard();

        // For now, store as raw data - proper PNG to DIB conversion would require
        // additional libraries
        // TODO: Implement proper PNG to DIB conversion
        HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, size);
        if (hMem) {
            void* data = GlobalLock(hMem);
            if (data) {
                memcpy(data, pngData, size);
                GlobalUnlock(hMem);
                UINT pngFormat = RegisterClipboardFormatA("PNG");
                if (!pngFormat || !SetClipboardData(pngFormat, hMem)) GlobalFree(hMem);
            } else {
                GlobalFree(hMem);
            }
        }

        CloseClipboard();
    });
}

// clipboardClear - Clear the clipboard
ELECTROBUN_EXPORT void clipboardClear() {
    MainThreadDispatcher::dispatch_sync([=]() {
        if (openClipboardWithRetry()) {
            EmptyClipboard();
            CloseClipboard();
        }
    });
}

ELECTROBUN_EXPORT bool electrobunWatchClipboard(uint32_t* snapshot) {
    if (!snapshot) return true;
    const auto sequence = GetClipboardSequenceNumber();
    if (!snapshot[2] && snapshot[0] != sequence) {
        const auto html = RegisterClipboardFormatW(L"HTML Format");
        const auto png = RegisterClipboardFormatW(L"PNG");
        snapshot[1] = (IsClipboardFormatAvailable(CF_UNICODETEXT) ? 1 : 0) |
                      (html && IsClipboardFormatAvailable(html) ? 2 : 0) |
                      (IsClipboardFormatAvailable(CF_BITMAP) || IsClipboardFormatAvailable(CF_DIB) ||
                       IsClipboardFormatAvailable(CF_DIBV5) || (png && IsClipboardFormatAvailable(png)) ? 4 : 0) |
                      (IsClipboardFormatAvailable(CF_HDROP) ? 8 : 0);
    }
    snapshot[0] = sequence;
    return true;
}

// clipboardAvailableFormats - Get available formats in clipboard
// Returns: comma-separated list of formats (caller must free)
ELECTROBUN_EXPORT const char* clipboardAvailableFormats() {
    return MainThreadDispatcher::dispatch_sync([=]() -> const char* {
        if (!openClipboardWithRetry()) {
            return strdup("");
        }

        bool hasText = false;
        const UINT png = RegisterClipboardFormatW(L"PNG");
        bool hasImage = png && IsClipboardFormatAvailable(png);
        bool hasFiles = false;
        bool hasHtml = false;
        UINT htmlFormat = RegisterClipboardFormatA("HTML Format");

        UINT format = 0;
        while ((format = EnumClipboardFormats(format)) != 0) {
            switch (format) {
                case CF_UNICODETEXT:
                case CF_TEXT:
                case CF_OEMTEXT:
                    hasText = true;
                    break;
                case CF_DIB:
                case CF_DIBV5:
                case CF_BITMAP:
                    hasImage = true;
                    break;
                case CF_HDROP:
                    hasFiles = true;
                    break;
                default:
                    if (format == htmlFormat) {
                        hasHtml = true;
                    }
                    break;
            }
        }

        if (!hasText && (GetClipboardData(CF_UNICODETEXT) || GetClipboardData(CF_TEXT))) {
            hasText = true;
        }

        CloseClipboard();

        std::vector<std::string> formats;
        if (hasText) formats.push_back("text");
        if (hasImage) formats.push_back("image");
        if (hasFiles) formats.push_back("files");
        if (hasHtml) formats.push_back("html");

        // Join formats with comma
        std::string result;
        for (size_t i = 0; i < formats.size(); i++) {
            if (i > 0) result += ",";
            result += formats[i];
        }

        return strdup(result.c_str());
    });
}

static void trackTrayMenu(const std::shared_ptr<NSStatusItem>& item, POINT point, UINT alignment) {
    auto& state = item->controls;
    const auto resources = item->menuResources;
    if (state.busy() || !resources || !resources->menu) return;
    state.tracking = true;
    SetForegroundWindow(item->hwnd);
    UINT selected = 0;
    if (g_trayItems.count(item->hwnd)) {
        selected = TrackPopupMenu(resources->menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | alignment,
            point.x, point.y, 0, item->hwnd, nullptr);
    }
    state.tracking = false;
    if (!g_trayItems.count(item->hwnd)) return;
    PostMessageW(item->hwnd, WM_NULL, 0, 0);
    if (selected) handleMenuItemSelection(selected, resources);
}

LRESULT CALLBACK TrayWindowProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (msg == WM_CLOSE || msg == WM_COMMAND) return 0;
    if (msg != g_trayMessageId && msg != trayPopupMessage && msg != trayLegacyClickMessage)
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    const auto it = g_trayItems.find(hwnd);
    if (it == g_trayItems.end()) return 0;
    const auto item = it->second;
    auto& state = item->controls;
    if (msg == trayPopupMessage) {
        if (state.queued) {
            state.queued = false;
            trackTrayMenu(item, state.point, state.alignment);
        }
    } else if (msg == trayLegacyClickMessage) {
        dispatchMenuCallback(item->handler, item->trayId, "");
    } else {
        const auto button = WindowsTray::button(LOWORD(lParam));
        if (!button) return 0;
        state.report(item->trayId, button, GetKeyState);
        // The detailed handler may have synchronously removed its own tray.
        if (!g_trayItems.count(hwnd)) return 0;
        if (!item->menuResources && button != 3 && item->handler) {
            // Keep the legacy empty-action callback asynchronous. Sending to
            // this window also cancels delivery when the tray is destroyed.
            PostMessageW(hwnd, trayLegacyClickMessage, 0, 0);
        } else if (state.automatic(button)) {
            POINT point{};
            if (GetCursorPos(&point)) trackTrayMenu(item, point, TPM_BOTTOMALIGN);
        }
    }
    return 0;
}

ELECTROBUN_EXPORT NSStatusItem* createTray(uint32_t trayId, const char *title, const char *pathToImage, bool isTemplate,
                        uint32_t width, uint32_t height, ZigStatusItemHandler zigTrayItemHandler) {
    
    return MainThreadDispatcher::dispatch_sync([=]() -> NSStatusItem* {
        // ::log("Creating system tray icon");
        
        auto statusItem = std::make_shared<NSStatusItem>();
        statusItem->trayId = trayId;
        statusItem->controls.iconWidth = width;
        statusItem->controls.iconHeight = height;
        statusItem->handler = zigTrayItemHandler;
        
        if (title) {
            statusItem->title = std::string(title);
        }
        if (pathToImage) {
            statusItem->imagePath = std::string(pathToImage);
        }
        
        // Create a hidden window to receive tray messages
        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSW wc = {0};
            wc.lpfnWndProc = TrayWindowProc;
            wc.hInstance = g_hInstanceDll;
            wc.lpszClassName = L"TrayWindowClass";
            wc.hbrBackground = NULL;
            wc.hCursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
            wc.style = 0; // No special styles
            
            if (!RegisterClassW(&wc)) {
                DWORD error = GetLastError();
                if (error != ERROR_CLASS_ALREADY_EXISTS) {
                    char errorMsg[256];
                    sprintf_s(errorMsg, "Failed to register TrayWindowClass: %lu", error);
                    ::log(errorMsg);
                    return nullptr;
                }
            }
            classRegistered = true;
        }
        
        // Create message-only window (safer for tray operations)
        statusItem->hwnd = CreateWindowW(
            L"TrayWindowClass",
            L"TrayWindow",
            0,                    // No visible style
            0, 0, 0, 0,          // Position and size (ignored for message-only)
            HWND_MESSAGE,        // Message-only window
            NULL, 
            g_hInstanceDll,
            NULL
        );
        
        if (!statusItem->hwnd) {
            DWORD error = GetLastError();
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Failed to create tray window: %lu", error);
            ::log(errorMsg);
            return nullptr;
        }
        
        // Store in global map before setting up the tray icon
        g_trayItems[statusItem->hwnd] = statusItem;
        
        // Set up NOTIFYICONDATA
        statusItem->nid.cbSize = sizeof(NOTIFYICONDATAW);
        statusItem->nid.hWnd = statusItem->hwnd;
        statusItem->nid.uID = trayId;
        statusItem->nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
        statusItem->nid.uCallbackMessage = g_trayMessageId;
        
        // Set title/tooltip
        if (!statusItem->title.empty()) {
            if (!electrobun::copyUtf8ToWideBuffer(
                    statusItem->title, statusItem->nid.szTip)) {
                ::log("ERROR: Tray title is not valid UTF-8");
            }
        }
        
        statusItem->nid.hIcon = statusItem->controls.loadIconFile(statusItem->imagePath);

        // Add to system tray
        if (Shell_NotifyIconW(NIM_ADD, &statusItem->nid)) {
            // char successMsg[256];
            // sprintf_s(successMsg, "System tray icon created successfully: ID=%u, HWND=%p", trayId, statusItem->hwnd);
            // ::log(successMsg);
        } else {
            DWORD error = GetLastError();
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Failed to add icon to system tray: %lu", error);
            ::log(errorMsg);
            
            g_trayItems.erase(statusItem->hwnd);
            return nullptr;
        }
        
        return statusItem.get();
    });
}

ELECTROBUN_EXPORT void setTrayTitle(NSStatusItem *statusItem, const char *title) {
    if (!statusItem) return;
    
    MainThreadDispatcher::dispatch_sync([=]() {
        
        if (statusItem->controls.explicitTip) return;
        if (title) {
            statusItem->title = std::string(title);
            if (!electrobun::copyUtf8ToWideBuffer(
                    statusItem->title, statusItem->nid.szTip)) {
                ::log("ERROR: Tray title is not valid UTF-8");
            }
        } else {
            statusItem->title.clear();
            statusItem->nid.szTip[0] = L'\0';
        }
        
        // Update the tray icon
        Shell_NotifyIconW(NIM_MODIFY, &statusItem->nid);
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeImageDecode(
    const uint8_t* encoded, uint32_t length, uint32_t maxEdge, void* context, native_image::Emit emit) {
    return native_image::decode(encoded, length, maxEdge, context, emit);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeImageEncode(
    const uint8_t* rgba, uint32_t width, uint32_t height, uint32_t format, uint32_t quality,
    void* context, native_image::Emit emit) {
    return native_image::encode(rgba, width, height, format, quality, context, emit);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetTrayImage(
    void* tray, const uint8_t* rgba, uint32_t width, uint32_t height,
    uint32_t scale, uint32_t isTemplate) {
    if (!tray || !rgba || !native_image::validSize(width, height) ||
        !scale || scale > 16000 || isTemplate > 1) return 5;
    // The Windows shell uses physical icon dimensions and has no template
    // flag. Preserve the tray's requested size and the original colors.
    UINT cx = 0, cy = 0;
    const auto status = dispatchTray(tray, [&](NSStatusItem& item) -> uint32_t {
        cx = item.controls.targetWidth();
        cy = item.controls.targetHeight();
        return 0;
    });
    if (status) return status;
    native_image::PendingIcon icon{native_image::trayIcon(rgba, width, height, cx, cy)};
    if (!icon.handle) return 4;
    return dispatchTray(tray, [&](NSStatusItem& item) -> uint32_t {
        const auto result = icon.publish(item.nid);
        if (!result) item.imagePath.clear();
        return result;
    });
}

ELECTROBUN_EXPORT void setTrayImage(NSStatusItem *statusItem, const char *image) {
    if (!statusItem) return;
    dispatchTray(statusItem, [=](NSStatusItem& item) -> uint32_t {
        std::string path = image ? image : "";
        const auto result = item.controls.replaceIconFile(item.nid, path);
        if (!result) item.imagePath = std::move(path);
        else ::log("ERROR: Failed to update tray image");
        return result;
    });
}

static uint32_t replaceTrayMenu(NSStatusItem& item, const char* json, bool strict) {
    if (!json) return 5;
    if (strict && item.controls.busy()) return 8;
    try {
        SimpleJsonValue config;
        if (strict) {
            if (!trayParser.parse(json, config)) return 5;
        } else {
            config = parseJson(json);
            if (config.type != SimpleJsonValue::ARRAY) return 5;
        }
        auto resources = std::make_shared<NativeMenuResources>(NativeMenuResources::Dispatch::ReturnCommand);
        resources->handler = item.handler;
        resources->ownerId = item.trayId;
        const auto menu = createMenuFromConfig(config, resources);
        if (!menu || !resources->valid) return 4;
        if (strict && GetMenuItemCount(menu) == 0) resources.reset();
        item.menuResources = std::move(resources);
        return 0;
    } catch (...) { return 4; }
}

ELECTROBUN_EXPORT void setTrayMenuFromJSON(NSStatusItem* item, const char* json) {
    if (!item || !json) return;
    MainThreadDispatcher::dispatch_sync([=]() {
        if (item->handler) replaceTrayMenu(*item, json, false);
    });
}

ELECTROBUN_EXPORT void setTrayMenu(NSStatusItem* item, const char* json) {
    setTrayMenuFromJSON(item, json);
}

ELECTROBUN_EXPORT uint32_t electrobunUpdateTrayMenu(void* tray, const char* json) {
    return dispatchTray(tray, [=](NSStatusItem& item) { return replaceTrayMenu(item, json, true); });
}

ELECTROBUN_EXPORT uint32_t electrobunSetTrayTooltip(void* tray, const char* text) {
    return dispatchTray(tray, [=](NSStatusItem& item) {
        return item.controls.tooltip(item.nid, text, Shell_NotifyIconW);
    });
}

ELECTROBUN_EXPORT uint32_t electrobunSetTrayClickHandler(void* tray, ZigStatusItemHandler handler) {
    return dispatchTray(tray, [=](NSStatusItem& item) -> uint32_t {
        item.controls.click = handler;
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunSetTrayMenuTrigger(void* tray, uint32_t trigger) {
    if (trigger > 4) return 5;
    return dispatchTray(tray, [=](NSStatusItem& item) -> uint32_t {
        item.controls.trigger = trigger;
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunGetTrayBounds(void* tray, double* out) {
    if (!out) return 5;
    return dispatchTray(tray, [=](NSStatusItem& item) -> uint32_t {
        RECT rect{};
        if (!WindowsTray::bounds(item.nid, rect, Shell_NotifyIconGetRect)) return 1;
        const auto monitor = MonitorFromRect(&rect, MONITOR_DEFAULTTONULL);
        if (!monitor) return 1;
        WindowsTray::logicalBounds(rect, windowsMonitorForHandle(monitor), out);
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunPopupTrayMenu(void* tray, uint32_t position, double x, double y) {
    if (position > 2 || (position == 2 && (!std::isfinite(x) || !std::isfinite(y) ||
        std::abs(x) > 10000000 || std::abs(y) > 10000000))) return 5;
    return dispatchTray(tray, [=](NSStatusItem& item) -> uint32_t {
        auto& state = item.controls;
        if (state.busy()) return 8;
        if (!item.menuResources || GetMenuItemCount(item.menuResources->menu) <= 0) return 1;
        RECT rect{};
        if (!WindowsTray::bounds(item.nid, rect, Shell_NotifyIconGetRect)) return 1;
        if (position == 0) {
            state.point = {rect.left + (rect.right - rect.left) / 2, rect.top};
            state.alignment = TPM_BOTTOMALIGN | TPM_CENTERALIGN;
        } else if (position == 1) {
            if (!GetCursorPos(&state.point)) return 1;
            state.alignment = TPM_BOTTOMALIGN;
        } else {
            state.point = logicalScreenPointToPhysical(x, y, windowsMonitorForLogicalPoint(x, y));
            state.alignment = TPM_TOPALIGN;
        }
        // Run the tracking loop after Core returns to its caller.
        state.queued = PostMessageW(item.hwnd, trayPopupMessage, 0, 0) != FALSE;
        return state.queued ? 0 : 4;
    });
}

ELECTROBUN_EXPORT void removeTray(NSStatusItem* item) {
    if (!item) return;
    MainThreadDispatcher::dispatch_sync([=]() {
        for (auto it = g_trayItems.begin(); it != g_trayItems.end(); ++it) {
            if (it->second.get() != item) continue;
            auto retained = it->second;
            g_trayItems.erase(it);
            if (retained->controls.tracking) EndMenu();
            return;
        }
    });
}

ELECTROBUN_EXPORT const char* getTrayBounds(NSStatusItem *statusItem) {
    (void)statusItem;
    return _strdup("{\"x\":0,\"y\":0,\"width\":0,\"height\":0}");
}

ELECTROBUN_EXPORT void setApplicationMenu(const char *jsonString, ZigStatusItemHandler zigTrayItemHandler) {
    if (!jsonString) {
        ::log("ERROR: NULL JSON string passed to setApplicationMenu");
        return;
    }
    
    
    MainThreadDispatcher::dispatch_sync([=]() {
        try {
            // Parse JSON using our simple parser
            SimpleJsonValue menuConfig = parseJson(std::string(jsonString));
            
            if (menuConfig.type != SimpleJsonValue::ARRAY) {
                ::log("ERROR: Application menu JSON configuration is not an array");
                return;
            }
            
            const auto previous = g_applicationMenuResources;
            auto resources = std::make_shared<NativeMenuResources>(NativeMenuResources::Dispatch::NotifyByPosition);
            resources->handler = zigTrayItemHandler;
            clearMenuAccelerators();

            HMENU replacement = createApplicationMenuFromConfig(menuConfig, resources);
            if (!replacement) return;
            g_applicationMenu = replacement;
            g_applicationMenuResources = resources;
            // Hold the previous generation until every eligible window has
            // switched. Hidden bars retain the same accelerator table.
            refreshMenuBars();
            rebuildAcceleratorTable();
        } catch (const std::exception& e) {
            char errorMsg[256];
            sprintf_s(errorMsg, "ERROR: Exception in setApplicationMenu: %s", e.what());
            ::log(errorMsg);
        } catch (...) {
            ::log("ERROR: Unknown exception in setApplicationMenu");
        }
    });
}


ELECTROBUN_EXPORT void showContextMenu(const char *jsonString, ZigStatusItemHandler contextMenuHandler) {
    if (!jsonString) {
        ::log("ERROR: NULL JSON string passed to showContextMenu");
        return;
    }
    
    if (!contextMenuHandler) {
        ::log("ERROR: NULL context menu handler passed to showContextMenu");
        return;
    }
    
    MainThreadDispatcher::dispatch_sync([=]() {
        try {
            SimpleJsonValue menuConfig = parseJson(std::string(jsonString));

            auto resources = std::make_shared<NativeMenuResources>(NativeMenuResources::Dispatch::ReturnCommand);
            resources->handler = contextMenuHandler;

            HMENU menu = createMenuFromConfig(menuConfig, resources);
            if (!menu) {
                ::log("ERROR: Failed to create context menu");
                return;
            }
            
            // Get cursor position for menu display
            POINT pt;
            GetCursorPos(&pt);
            
            // Get the foreground window or use desktop
            HWND hwnd = GetForegroundWindow();
            if (!hwnd) {
                hwnd = GetDesktopWindow();
            }
            
            // Required for proper menu operation
            SetForegroundWindow(hwnd);
                        
            // Show the context menu
            UINT cmd = TrackPopupMenu(
                menu,
                TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                pt.x, pt.y,
                0, hwnd, NULL
            );
            
            // Handle menu selection
            if (cmd != 0) {
                handleMenuItemSelection(cmd, resources);
            }
            
            // Required for proper cleanup
            PostMessage(hwnd, WM_NULL, 0, 0);
            
            // The local resource owner releases the menu and every command.
            
        } catch (const std::exception& e) {
            ::log("ERROR: Exception in showContextMenu: " + std::string(e.what()));
        }
    });
}

ELECTROBUN_EXPORT void getWebviewSnapshot(uint32_t hostId, uint32_t webviewId,
                       WKWebView *webView,
                       zigSnapshotCallback callback) {
    // Stub implementation
    if (callback) {
        static const char* emptyDataUrl = "data:image/png;base64,";
        callback(hostId, webviewId, emptyDataUrl);
    }
}

ELECTROBUN_EXPORT void setJSUtils(GetMimeType getMimeType, GetHTMLForWebviewSync getHTMLForWebviewSync) {
    ::log("setJSUtils called but using map-based approach instead of callbacks");
}

extern "C" ELECTROBUN_EXPORT void setWebviewHTMLContent(uint32_t webviewId, const char* htmlContent) {
    webviewHTML.set(webviewId, htmlContent);
}

extern "C" ELECTROBUN_EXPORT const char* getWebviewHTMLContent(uint32_t webviewId) {
    return webviewHTML.copyForFFI(webviewId);
}

// Adding a few Windows-specific functions for interop if needed
ELECTROBUN_EXPORT uint32_t getWindowStyle(
    bool Borderless,
    bool Titled,
    bool Closable,
    bool Miniaturizable,
    bool Resizable,
    bool UnifiedTitleAndToolbar,
    bool FullScreen,
    bool FullSizeContentView,
    bool UtilityWindow,
    bool DocModalWindow,
    bool NonactivatingPanel,
    bool HUDWindow) {
    // Stub implementation that returns a composite style mask
    uint32_t mask = 0;
    if (Borderless) mask |= 1;
    if (Titled) mask |= 2;
    if (Closable) mask |= 4;
    if (Resizable) mask |= 8;
    return mask;
}

} // extern "C"

// New function for handling views:// scheme requests
void setupViewsSchemeHandler(ICoreWebView2* webview, uint32_t webviewId) {
    
    // Add web resource request filter for views:// scheme
    EventRegistrationToken resourceToken;
    HRESULT hr = webview->add_WebResourceRequested(
        Callback<ICoreWebView2WebResourceRequestedEventHandler>(
            [webviewId](ICoreWebView2* sender, ICoreWebView2WebResourceRequestedEventArgs* args) -> HRESULT {
                ComPtr<ICoreWebView2WebResourceRequest> request;
                args->get_Request(&request);
                
                LPWSTR uri;
                request->get_Uri(&uri);
                
                std::wstring wUri(uri ? uri : L"");
                
                
                
                // Check if this is a views:// URL
                if (wUri.find(L"views://") == 0 && protocolAllowed(webviewId, false)) {
                    handleViewsSchemeRequest(args, wUri, webviewId);
                }
                
                CoTaskMemFree(uri);
                return S_OK;
            }).Get(), 
        &resourceToken);
    
    if (FAILED(hr)) {
        char errorMsg[256];
        sprintf_s(errorMsg, "Failed to add WebResourceRequested handler: 0x%lx", hr);
        ::log(errorMsg);
        return;
    }
    
    // Add filter for views:// scheme
    hr = webview->AddWebResourceRequestedFilter(L"views://*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
    if (FAILED(hr)) {
        char errorMsg[256];
        sprintf_s(errorMsg, "Failed to add resource filter for views://: 0x%lx", hr);
        ::log(errorMsg);
    } else {
    }
}

// Updated function to handle views:// scheme requests
void handleViewsSchemeRequest(ICoreWebView2WebResourceRequestedEventArgs* args, 
                             const std::wstring& uri, 
                             uint32_t webviewId) {
    
    
    std::string uriStr;
    if (!electrobun::wideToUtf8(uri, uriStr)) {
        ::log("ERROR: views:// URI is not valid UTF-16");
        return;
    }

    
    // Extract the path after "views://"
    std::string path;
    if (uriStr.length() > 8) {
        path = normalizeViewsRelativePath(uriStr);
    } else {
        path = "index.html"; // Default
    }
    
    ComPtr<IStream> stream;
    std::string responseData;
    std::string mimeType = "text/html";
    
    if (path == "internal/index.html") {
        // Handle internal HTML content using stored content
        ::log("DEBUG Windows: Handling views://internal/index.html");
        responseData = *inlineHTMLForWebview(webviewId);
        mimeType = "text/html";
    } else {
        // Handle other file requests
        responseData = loadViewsFile(path, stream.GetAddressOf());
        mimeType = electrobun::mimeTypeForPath(path);
        
        if (!stream && responseData.empty()) {
            responseData = "<html><body><h1>404 - Views file not found</h1><p>Path: " + path + "</p></body></html>";
            mimeType = "text/html";
            ::log("Views file not found, returning 404");
        }
    }
    
    // sprintf_s(logMsg, "Response data length: %zu bytes, MIME type: %s", responseData.length(), mimeType.c_str());
    // log(logMsg);
    
    // Create the response using the global environment
    if (!g_environment) {
        ::log("ERROR: No global environment available for creating response");
        return;
    }
    
    try {
        if (!stream) {
            stream.Attach(electrobun::WindowsAssetStream::copy(responseData));
            if (!stream) {
                ::log("ERROR: Failed to create views resource stream");
                return;
            }
        }

        // Create the response
        ComPtr<ICoreWebView2WebResourceResponse> response;
        std::wstring mimeTypeW;
        if (!electrobun::utf8ToWide(mimeType, mimeTypeW)) {
            mimeTypeW = L"application/octet-stream";
        }
        std::wstring headers = L"Content-Type: " + mimeTypeW + L"\r\nAccess-Control-Allow-Origin: *";
        
        HRESULT responseResult = g_environment->CreateWebResourceResponse(
            stream.Get(),               // content stream
            200,                       // status code
            L"OK",                     // reason phrase
            headers.c_str(),           // headers
            &response);
        
        if (FAILED(responseResult) || !response) {
            ::log("ERROR: Failed to create web resource response");
            return;
        }
        
        // Set the response
        HRESULT setResult = args->put_Response(response.Get());
        if (FAILED(setResult)) {
            ::log("ERROR: Failed to set response");
            return;
        }
        
        
    } catch (...) {
        ::log("ERROR: Exception occurred while creating response");
    }
}

// Helper functions
std::string loadViewsFile(const std::string& path, IStream** archiveStream) {
    const std::filesystem::path resourcesDir =
        electrobun::windowsResourcesDirectory();
    if (resourcesDir.empty()) {
        ::log("ERROR loadViewsFile: Failed to resolve Resources directory");
        return "";
    }

    const std::filesystem::path asarPath = resourcesDir / L"app.asar";
    if (electrobun::windowsRegularFileExists(asarPath)) {
        static const auto archive = [&] {
            auto result = electrobun::WindowsAsarArchive::open(electrobun::windowsExtendedLengthPath(asarPath));
            if (!result) ::log("ERROR loadViewsFile: Failed to open ASAR archive at " +
                               electrobun::windowsPathForLog(asarPath));
            return result;
        }();
        if (archive) {
            electrobun::WindowsAssetStream buffer;
            std::string content;
            bool found = false;
            if (archive->readFile("views/" + path, [&](size_t bytes) {
                found = true;
                if (archiveStream) return buffer.allocate(bytes);
                content.resize(bytes);
                return content.data();
            })) {
                if (archiveStream) *archiveStream = buffer.detach();
                return content;
            }
            // Never substitute a loose file for an archive entry on an
            // allocation error or short read.
            if (found) {
                ::log("ERROR loadViewsFile: Failed to read ASAR entry");
                return {};
            }
        }
    }

    // Fallback: Read from flat file system (for non-ASAR builds or missing files)
    std::wstring wideRelativePath;
    if (!electrobun::utf8ToWide(path, wideRelativePath)) {
        ::log("ERROR loadViewsFile: Relative path is not valid UTF-8");
        return "";
    }
    std::error_code ec;
    const std::filesystem::path viewsRoot = std::filesystem::weakly_canonical(
        resourcesDir / L"app" / L"views", ec);
    if (ec) return "";
    const std::filesystem::path fullPath = std::filesystem::weakly_canonical(
        viewsRoot / std::filesystem::path(wideRelativePath), ec);
    if (ec) return "";
    auto rootIt = viewsRoot.begin(), targetIt = fullPath.begin();
    for (; rootIt != viewsRoot.end(); ++rootIt, ++targetIt) {
        if (targetIt == fullPath.end() || _wcsicmp(rootIt->c_str(), targetIt->c_str()) != 0) {
            ::log("ERROR loadViewsFile: Path escapes views root");
            return "";
        }
    }
    const std::string fullPathLog = electrobun::windowsPathForLog(fullPath);

    ::log("DEBUG loadViewsFile: Attempting flat file read: " + fullPathLog);

    std::string content;
    if (!electrobun::readWindowsBinaryFile(fullPath, content)) {
        ::log("ERROR: Could not open views file: " + fullPathLog);
        return "";
    }
    return content;
}

/*
 * =============================================================================
 * GLOBAL KEYBOARD SHORTCUTS
 * =============================================================================
 */

// Helper to parse virtual key code from key string
static UINT getVirtualKeyCode(const std::string& key) {
    std::string lowerKey = key;
    std::transform(lowerKey.begin(), lowerKey.end(), lowerKey.begin(), ::tolower);

    // Letters
    if (lowerKey.length() == 1 && lowerKey[0] >= 'a' && lowerKey[0] <= 'z') {
        return 'A' + (lowerKey[0] - 'a');
    }
    // Numbers
    if (lowerKey.length() == 1 && lowerKey[0] >= '0' && lowerKey[0] <= '9') {
        return '0' + (lowerKey[0] - '0');
    }
    // Function keys
    if (lowerKey.length() >= 2 && lowerKey.length() <= 3 && lowerKey[0] == 'f') {
        int fNum = 0;
        for (size_t i = 1; i < lowerKey.size(); ++i) {
            if (lowerKey[i] < '0' || lowerKey[i] > '9') return 0;
            fNum = fNum * 10 + lowerKey[i] - '0';
        }
        if (fNum >= 1 && fNum <= 24) return VK_F1 + (fNum - 1);
    }
    // Special keys
    if (lowerKey == "space" || lowerKey == " ") return VK_SPACE;
    if (lowerKey == "return" || lowerKey == "enter") return VK_RETURN;
    if (lowerKey == "tab") return VK_TAB;
    if (lowerKey == "escape" || lowerKey == "esc") return VK_ESCAPE;
    if (lowerKey == "backspace") return VK_BACK;
    if (lowerKey == "delete") return VK_DELETE;
    if (lowerKey == "up") return VK_UP;
    if (lowerKey == "down") return VK_DOWN;
    if (lowerKey == "left") return VK_LEFT;
    if (lowerKey == "right") return VK_RIGHT;
    if (lowerKey == "home") return VK_HOME;
    if (lowerKey == "end") return VK_END;
    if (lowerKey == "pageup") return VK_PRIOR;
    if (lowerKey == "pagedown") return VK_NEXT;
    // Symbols
    if (lowerKey == "-") return VK_OEM_MINUS;
    if (lowerKey == "=") return VK_OEM_PLUS;
    if (lowerKey == "[") return VK_OEM_4;
    if (lowerKey == "]") return VK_OEM_6;
    if (lowerKey == "\\") return VK_OEM_5;
    if (lowerKey == ";") return VK_OEM_1;
    if (lowerKey == "'") return VK_OEM_7;
    if (lowerKey == ",") return VK_OEM_COMMA;
    if (lowerKey == ".") return VK_OEM_PERIOD;
    if (lowerKey == "/") return VK_OEM_2;
    if (lowerKey == "`") return VK_OEM_3;

    return 0;
}

// Parse modifiers from accelerator string for global shortcuts using the
// shared cross-platform parser. Returns MOD_CONTROL, MOD_ALT, MOD_SHIFT flags.
static UINT parseModifiers(const std::string& accelerator, std::string& outKey) {
    auto parts = electrobun::parseAccelerator(accelerator);
    outKey = parts.key;

    UINT modifiers = 0;
    if (parts.commandOrControl || parts.command || parts.control) modifiers |= MOD_CONTROL;
    if (parts.alt)                                                modifiers |= MOD_ALT;
    if (parts.shift)                                              modifiers |= MOD_SHIFT;
    if (parts.super)                                              modifiers |= MOD_WIN;
    return modifiers;
}

extern "C" ELECTROBUN_EXPORT void setGlobalShortcutCallback(electrobun::WindowsHotkeys::Callback callback) {
    g_hotkeys.setCallback(callback);
}

extern "C" ELECTROBUN_EXPORT BOOL registerGlobalShortcut(const char* accelerator) {
    if (!accelerator) return FALSE;
    std::string key;
    const UINT modifiers = parseModifiers(accelerator, key);
    const UINT vkCode = getVirtualKeyCode(key);
    return vkCode != 0 && g_hotkeys.add(accelerator, modifiers, vkCode);
}

extern "C" ELECTROBUN_EXPORT BOOL unregisterGlobalShortcut(const char* accelerator) {
    return accelerator && g_hotkeys.remove(accelerator);
}

extern "C" ELECTROBUN_EXPORT void unregisterAllGlobalShortcuts() {
    g_hotkeys.clear();
}

extern "C" ELECTROBUN_EXPORT BOOL isGlobalShortcutRegistered(const char* accelerator) {
    return accelerator && g_hotkeys.contains(accelerator);
}

/*
 * =============================================================================
 * SCREEN API
 * =============================================================================
 */

static std::string serializeWindowsDisplay(
    const electrobun::WindowsLogicalMonitor& monitor
) {
    const double scaleFactor = static_cast<double>(monitor.dpi) /
        electrobun::kWindowsDefaultDpi;
    const RECT& bounds = monitor.logicalBounds;
    const RECT& workArea = monitor.logicalWorkArea;
    std::ostringstream json;
    json << "{";
    json << "\"id\":" << reinterpret_cast<uintptr_t>(monitor.handle) << ",";
    json << "\"bounds\":{";
    json << "\"x\":" << bounds.left << ",";
    json << "\"y\":" << bounds.top << ",";
    json << "\"width\":" << (bounds.right - bounds.left) << ",";
    json << "\"height\":" << (bounds.bottom - bounds.top);
    json << "},";
    json << "\"workArea\":{";
    json << "\"x\":" << workArea.left << ",";
    json << "\"y\":" << workArea.top << ",";
    json << "\"width\":" << (workArea.right - workArea.left) << ",";
    json << "\"height\":" << (workArea.bottom - workArea.top);
    json << "},";
    json << "\"scaleFactor\":" << scaleFactor << ",";
    json << "\"isPrimary\":" << (monitor.primary ? "true" : "false");
    json << "}";
    return json.str();
}

extern "C" ELECTROBUN_EXPORT uint32_t getPowerState(
    uint32_t* available, uint32_t* flags, uint32_t* batteryPercent) {
    if (!available || !flags || !batteryPercent) return 5;
    const auto sample = WindowsPower::read();
    *available = sample.available;
    *flags = sample.flags;
    *batteryPercent = sample.percent;
    return sample.available ? 0 : 1;
}

extern "C" ELECTROBUN_EXPORT uint32_t setPowerEventHandler(PowerObserver::Handler handler) {
    if (!handler && !MainThreadDispatcher::message_window()) return 0;
    return dispatchWindowOperation([=]() -> uint32_t {
        return powerObserver.set(g_hInstanceDll, handler);
    });
}

extern "C" ELECTROBUN_EXPORT uint32_t acquireSleepInhibitor(
    uint32_t kind, const char* reason, uint64_t* outToken) {
    return powerRequests.acquire(kind, reason, outToken);
}

extern "C" ELECTROBUN_EXPORT uint32_t releaseSleepInhibitor(uint64_t token) {
    return powerRequests.release(token);
}

extern "C" ELECTROBUN_EXPORT uint32_t getSystemAppearance(
    uint32_t* available, uint32_t* flags, uint32_t* accentRGBA) {
    if (!available || !flags || !accentRGBA) return 5;
    return dispatchWindowOperation([=]() -> uint32_t {
        const auto sample = WindowsAppearance::read();
        if (!sample.available) return 1;
        *available = sample.available;
        *flags = sample.flags;
        *accentRGBA = sample.rgba;
        return 0;
    });
}

extern "C" ELECTROBUN_EXPORT uint32_t setSystemAppearanceChangeHandler(
    AppearanceObserver::Handler handler) {
    if (!handler && !MainThreadDispatcher::message_window()) return 0;
    return dispatchWindowOperation([=]() -> uint32_t {
        return appearanceObserver.set(g_hInstanceDll, handler);
    });
}

extern "C" ELECTROBUN_EXPORT uint32_t setDisplayChangeHandler(DisplayObserver::Handler handler) {
    if (!handler && !MainThreadDispatcher::message_window()) return 0;
    return dispatchWindowOperation([=]() -> uint32_t {
        return displayObserver.set(g_hInstanceDll, handler) ? 0 : 4;
    });
}

// The legacy display getters use _strdup in this DLL's CRT.
extern "C" ELECTROBUN_EXPORT void freeDisplayJSON(const char* json) {
    free(const_cast<char*>(json));
}

// Get all displays as JSON array
extern "C" ELECTROBUN_EXPORT const char* getAllDisplays() {
    const auto monitors = electrobun::windowsLogicalMonitors();
    std::ostringstream result;
    result << "[";
    for (size_t i = 0; i < monitors.size(); ++i) {
        if (i > 0) result << ",";
        result << serializeWindowsDisplay(monitors[i]);
    }
    result << "]";
    return _strdup(result.str().c_str());
}

// Get primary display as JSON
extern "C" ELECTROBUN_EXPORT const char* getPrimaryDisplay() {
    const auto monitors = electrobun::windowsLogicalMonitors();
    for (const auto& monitor : monitors) {
        if (monitor.primary) {
            return _strdup(serializeWindowsDisplay(monitor).c_str());
        }
    }
    return _strdup("{}");
}

// Get current cursor position as JSON: {"x": 123, "y": 456}
extern "C" ELECTROBUN_EXPORT const char* getCursorScreenPoint() {
    static thread_local std::string resultStorage;

    POINT cursorPos;
    if (GetCursorPos(&cursorPos)) {
        const HMONITOR monitor = MonitorFromPoint(
            cursorPos, MONITOR_DEFAULTTONEAREST);
        const auto logicalMonitor =
            electrobun::windowsMonitorForHandle(monitor);
        const POINT logicalCursor =
            electrobun::physicalScreenPointToLogical(
                cursorPos.x, cursorPos.y, logicalMonitor);
        std::ostringstream json;
        json << "{\"x\":" << logicalCursor.x
             << ",\"y\":" << logicalCursor.y << "}";
        resultStorage = json.str();
    } else {
        resultStorage = "{\"x\":0,\"y\":0}";
    }

    return resultStorage.c_str();
}

extern "C" ELECTROBUN_EXPORT bool captureScreenRegion(
    double x,
    double y,
    uint32_t width,
    uint32_t height,
    uint8_t* out_rgba,
    uint64_t out_len
) {
    if (!out_rgba || width == 0 || height == 0 ||
        !std::isfinite(x) || !std::isfinite(y)) {
        return false;
    }

    const uint64_t pixelCount =
        static_cast<uint64_t>(width) * static_cast<uint64_t>(height);
    if (pixelCount > std::numeric_limits<uint64_t>::max() / 4) {
        return false;
    }
    const uint64_t requiredLength = pixelCount * 4;
    if (out_len != requiredLength) return false;

    const auto monitors = electrobun::windowsLogicalMonitors();
    if (monitors.empty()) return false;

    const auto monitorForLogicalPoint = [&monitors](
        double logicalX,
        double logicalY
    ) -> const electrobun::WindowsLogicalMonitor* {
        if (!std::isfinite(logicalX) || !std::isfinite(logicalY) ||
            logicalX < std::numeric_limits<LONG>::min() ||
            logicalX > std::numeric_limits<LONG>::max() ||
            logicalY < std::numeric_limits<LONG>::min() ||
            logicalY > std::numeric_limits<LONG>::max()) {
            return nullptr;
        }

        const LONG roundedX = static_cast<LONG>(std::lround(logicalX));
        const LONG roundedY = static_cast<LONG>(std::lround(logicalY));
        const electrobun::WindowsLogicalMonitor* firstMatch = nullptr;
        for (const auto& monitor : monitors) {
            if (!electrobun::pointInRectInclusive(
                    monitor.logicalBounds, roundedX, roundedY)) {
                continue;
            }
            if (monitor.primary) return &monitor;
            if (!firstMatch) firstMatch = &monitor;
        }
        return firstMatch;
    };

    HDC screen = GetDC(nullptr);
    if (!screen) return false;

    bool succeeded = true;
    for (uint32_t row = 0; row < height && succeeded; ++row) {
        for (uint32_t column = 0; column < width; ++column) {
            const double logicalX = x + static_cast<double>(column);
            const double logicalY = y + static_cast<double>(row);
            const auto* monitor =
                monitorForLogicalPoint(logicalX, logicalY);
            if (!monitor) {
                succeeded = false;
                break;
            }

            const POINT physical =
                electrobun::logicalScreenPointToPhysical(
                    logicalX, logicalY, *monitor);
            const COLORREF color = GetPixel(screen, physical.x, physical.y);
            if (color == CLR_INVALID) {
                succeeded = false;
                break;
            }

            const uint64_t outputIndex =
                (static_cast<uint64_t>(row) * width + column) * 4;
            out_rgba[outputIndex] = GetRValue(color);
            out_rgba[outputIndex + 1] = GetGValue(color);
            out_rgba[outputIndex + 2] = GetBValue(color);
            out_rgba[outputIndex + 3] = 255;
        }
    }

    ReleaseDC(nullptr, screen);
    return succeeded;
}

extern "C" ELECTROBUN_EXPORT uint64_t getMouseButtons() {
    uint64_t buttons = 0;
    if (GetAsyncKeyState(VK_LBUTTON) & 0x8000) buttons |= 1ull << 0;
    if (GetAsyncKeyState(VK_RBUTTON) & 0x8000) buttons |= 1ull << 1;
    if (GetAsyncKeyState(VK_MBUTTON) & 0x8000) buttons |= 1ull << 2;
    return buttons;
}

/*
 * =============================================================================
 * COOKIE MANAGEMENT API
 * =============================================================================
 */

/*
 * Session operations run on the WebView2 UI thread. A session without a live
 * view uses a temporary, invisible controller on the same persistent profile;
 * it never guesses another partition or deletes locked profile directories.
 */
using WebView2SessionOperation = std::function<void(ICoreWebView2*, const electrobun::WebView2SessionResult&)>;

static void invokeWebView2SessionOperation(ICoreWebView2* view,
    const electrobun::WebView2SessionResult& completion, const WebView2SessionOperation& operation) {
    if (completion->cancelled) { completion->finish(E_ABORT); return; }
    try { operation(view, completion); }
    catch (const winrt::hresult_error& error) { completion->finish(error.code()); }
    catch (...) { completion->finish(E_FAIL); }
}

static void startWebView2SessionOperation(const std::string& partition,
    const electrobun::WebView2SessionResult& completion, const WebView2SessionOperation& operation) {
    if (!MainThreadDispatcher::is_main_thread() || completion->cancelled) {
        completion->finish(E_ABORT);
        return;
    }
    const auto* network = networkProfiles.begin(partition);
    // Session APIs also work before the application's first webview exists.
    static thread_local electrobun::WebView2SessionApartment apartment;
    if (FAILED(apartment.result)) { completion->finish(apartment.result); return; }
    std::shared_ptr<WebView2View> matchingView;
    {
        // g_webview2Views is keyed by the parent container HWND, so sibling
        // views overwrite one another there. Session lookup needs every view.
        std::lock_guard<std::mutex> lock(g_retainedAbstractViewsMutex);
        for (const auto& [id, retained] : g_retainedAbstractViews) {
            (void)id;
            auto view = std::dynamic_pointer_cast<WebView2View>(retained);
            if (view && !view->isRemoved() && view->partitionIdentifier == partition && view->getWebView()) {
                matchingView = std::move(view);
                break;
            }
        }
    }
    if (matchingView) {
        invokeWebView2SessionOperation(matchingView->getWebView().Get(), completion, operation);
        return;
    }
    // Nonpersistent views currently have per-view directories. Without a live
    // matching view there is no persistent session to open.
    if (!partition.empty() && partition.rfind("persist:", 0) != 0) {
        completion->finish(HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
        return;
    }
    std::wstring identifier, channel, widePartition;
    const auto localAppData = electrobun::getEnvironmentVariableWide(L"LOCALAPPDATA");
    if (localAppData.empty() || !electrobun::utf8ToWide(g_electrobunIdentifier, identifier) ||
        !electrobun::utf8ToWide(g_electrobunChannel, channel) ||
        !electrobun::utf8ToWide(partition, widePartition)) {
        completion->finish(E_INVALIDARG);
        return;
    }
    const auto folder = electrobun::buildWebView2UserDataPath(localAppData, identifier, channel, widePartition, 0);
    if (!electrobun::canPersistWebView2UserDataPath(folder)) { completion->finish(E_INVALIDARG); return; }
    completion->offlineDirectory = folder;
    auto cached = electrobun::OfflineWebView2Sessions::current().take(folder);
    if (cached) {
        ComPtr<ICoreWebView2> view;
        if (SUCCEEDED(cached->get_CoreWebView2(&view)) && view) {
            electrobun::traceWebView2Session("reusing offline controller");
            completion->temporaryController = std::move(cached);
            invokeWebView2SessionOperation(view.Get(), completion, operation);
            return;
        }
        cached->Close();
    }
    const int directoryResult = SHCreateDirectoryExW(nullptr, folder.c_str(), nullptr);
    if (directoryResult != ERROR_SUCCESS && directoryResult != ERROR_ALREADY_EXISTS && directoryResult != ERROR_FILE_EXISTS) {
        completion->finish(HRESULT_FROM_WIN32(directoryResult));
        return;
    }
    electrobun::traceWebView2Session("creating offline environment");
    auto options = createWebView2EnvironmentOptions(network, partition);
    if (!options) { completion->finish(E_FAIL); return; }
    const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(bundledWebView2Folder(), folder.c_str(), options.Get(),
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [completion, operation, network](HRESULT result, ICoreWebView2Environment* environment) -> HRESULT {
                electrobun::traceWebView2Session("offline environment created", result);
                if (FAILED(result) || !environment || completion->cancelled) {
                    completion->finish(FAILED(result) ? result : E_ABORT);
                    return S_OK;
                }
                // WebView2 supports HWND_MESSAGE for an always-invisible
                // controller; no application window is needed or activated.
                const HRESULT hr = environment->CreateCoreWebView2Controller(HWND_MESSAGE,
                    Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                        [completion, operation, network, env = ComPtr<ICoreWebView2Environment>(environment)]
                        (HRESULT result, ICoreWebView2Controller* controller) -> HRESULT {
                            electrobun::traceWebView2Session("offline controller created", result);
                            if (FAILED(result) || !controller) {
                                completion->finish(FAILED(result) ? result : E_FAIL);
                                return S_OK;
                            }
                            controller->put_IsVisible(FALSE);
                            ComPtr<ICoreWebView2> view;
                            const HRESULT hr = controller->get_CoreWebView2(&view);
                            if (FAILED(hr) || !view ||
                                (network && !network->attach(view.Get(), env.Get(), completion->offlineDirectory))) {
                                controller->Close();
                                completion->finish(FAILED(hr) ? hr : E_FAIL);
                                return S_OK;
                            }
                            completion->temporaryController = controller;
                            invokeWebView2SessionOperation(view.Get(), completion, operation);
                            return S_OK;
                        }).Get());
                if (FAILED(hr)) completion->finish(hr);
                return S_OK;
            }).Get());
    if (FAILED(hr)) completion->finish(hr);
}

static bool waitForWebView2Session(const electrobun::WebView2SessionResult& completion) {
    constexpr DWORD timeout = 10000;
    if (!MainThreadDispatcher::is_main_thread()) {
        if (WaitForSingleObject(completion->event, timeout) == WAIT_OBJECT_0) return true;
    } else {
        const ULONGLONG deadline = GetTickCount64() + timeout;
        for (;;) {
            const auto now = GetTickCount64();
            if (now >= deadline) break;
            const DWORD result = MsgWaitForMultipleObjects(1, &completion->event, FALSE,
                static_cast<DWORD>(deadline - now), QS_ALLINPUT);
            if (result == WAIT_OBJECT_0) return true;
            if (result != WAIT_OBJECT_0 + 1) break;
            MSG message;
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
                if (message.message == WM_QUIT) { PostQuitMessage(static_cast<int>(message.wParam)); completion->cancelled = true; return false; }
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
    }
    completion->cancelled = true;
    return false;
}

static electrobun::WebView2SessionResult runWebView2SessionOperation(const char* partitionIdentifier,
    WebView2SessionOperation operation) {
    auto completion = std::make_shared<electrobun::WebView2SessionCompletion>();
    if (!completion->event) return nullptr;
    completion->deferCompletion = [](std::function<void()> callback) {
        MainThreadDispatcher::dispatch_async(std::move(callback));
    };
    const std::string partition = partitionIdentifier ? partitionIdentifier : "";
    MainThreadDispatcher::dispatch_sync([partition, operation, completion]() {
        try { startWebView2SessionOperation(partition, completion, operation); }
        catch (const winrt::hresult_error& error) { completion->finish(error.code()); }
        catch (...) { completion->finish(E_FAIL); }
    });
    if (!waitForWebView2Session(completion)) return nullptr;
    return completion;
}

extern "C" ELECTROBUN_EXPORT const char* sessionGetCookies(const char* partitionIdentifier, const char* filterJson) {
    const std::string filterText = filterJson ? filterJson : "{}";
    const auto result = runWebView2SessionOperation(partitionIdentifier,
        [filterText](ICoreWebView2* view, const auto& completion) {
            const auto filter = electrobun::parseSessionObject(filterText);
            const auto url = filter.GetNamedString(L"url", L"");
            const auto manager = electrobun::webView2CookieManager(view);
            if (!manager) { completion->finish(E_NOINTERFACE); return; }
            const HRESULT hr = manager->GetCookies(url.empty() ? nullptr : url.c_str(),
                Callback<ICoreWebView2GetCookiesCompletedHandler>(
                    [completion, filter](HRESULT result, ICoreWebView2CookieList* list) -> HRESULT {
                        try {
                            if (FAILED(result) || !list) { completion->finish(FAILED(result) ? result : E_FAIL); return S_OK; }
                            UINT count = 0;
                            winrt::check_hresult(list->get_Count(&count));
                            electrobun::session_json::JsonArray cookies;
                            for (UINT i = 0; i < count; ++i) {
                                ComPtr<ICoreWebView2Cookie> cookie;
                                winrt::check_hresult(list->GetValueAtIndex(i, &cookie));
                                const auto value = electrobun::webView2CookieJson(cookie.Get());
                                if (electrobun::webView2CookieMatches(value, filter)) cookies.Append(value);
                            }
                            completion->finish(S_OK, winrt::to_string(cookies.Stringify()));
                        } catch (const winrt::hresult_error& error) { completion->finish(error.code()); }
                        catch (...) { completion->finish(E_FAIL); }
                        return S_OK;
                    }).Get());
            if (FAILED(hr)) completion->finish(hr);
        });
    return _strdup(result && SUCCEEDED(result->result) ? result->json.c_str() : "[]");
}

extern "C" ELECTROBUN_EXPORT bool sessionSetCookie(const char* partitionIdentifier, const char* cookieJson) {
    if (!cookieJson) return false;
    const std::string text = cookieJson;
    const auto result = runWebView2SessionOperation(partitionIdentifier,
        [text](ICoreWebView2* view, const auto& completion) {
            const auto data = electrobun::parseSessionObject(text);
            const auto manager = electrobun::webView2CookieManager(view);
            if (!manager) { completion->finish(E_NOINTERFACE); return; }
            const auto name = data.GetNamedString(L"name");
            auto domain = data.GetNamedString(L"domain", L"");
            if (domain.empty()) {
                const auto url = data.GetNamedString(L"url", L"");
                URL_COMPONENTS components = {};
                components.dwStructSize = sizeof(components);
                components.dwHostNameLength = static_cast<DWORD>(-1);
                if (!WinHttpCrackUrl(url.c_str(), static_cast<DWORD>(url.size()), 0, &components)) {
                    completion->finish(E_INVALIDARG); return;
                }
                domain = winrt::hstring(components.lpszHostName, components.dwHostNameLength);
            }
            ComPtr<ICoreWebView2Cookie> cookie;
            const auto value = data.GetNamedString(L"value");
            const auto path = data.GetNamedString(L"path", L"/");
            winrt::check_hresult(manager->CreateCookie(name.c_str(), value.c_str(), domain.c_str(), path.c_str(), &cookie));
            winrt::check_hresult(cookie->put_IsSecure(data.GetNamedBoolean(L"secure", false)));
            winrt::check_hresult(cookie->put_IsHttpOnly(data.GetNamedBoolean(L"httpOnly", false)));
            if (data.HasKey(L"expirationDate")) winrt::check_hresult(cookie->put_Expires(data.GetNamedNumber(L"expirationDate")));
            if (data.HasKey(L"sameSite")) {
                const auto value = data.GetNamedString(L"sameSite");
                if (value != L"strict" && value != L"lax" && value != L"no_restriction") { completion->finish(E_INVALIDARG); return; }
                winrt::check_hresult(cookie->put_SameSite(value == L"strict" ? COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT :
                    value == L"no_restriction" ? COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE : COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX));
            }
            electrobun::finishWebView2CookieMutation(manager.Get(), completion, manager->AddOrUpdateCookie(cookie.Get()));
        });
    return result && SUCCEEDED(result->result);
}

extern "C" ELECTROBUN_EXPORT bool sessionRemoveCookie(const char* partitionIdentifier, const char* urlStr, const char* cookieName) {
    if (!urlStr || !cookieName) return false;
    const std::string url = urlStr, name = cookieName;
    const auto result = runWebView2SessionOperation(partitionIdentifier,
        [url, name](ICoreWebView2* view, const auto& completion) {
            const auto manager = electrobun::webView2CookieManager(view);
            if (!manager) { completion->finish(E_NOINTERFACE); return; }
            const HRESULT hr = manager->DeleteCookies(winrt::to_hstring(name).c_str(), winrt::to_hstring(url).c_str());
            electrobun::finishWebView2CookieMutation(manager.Get(), completion, hr);
        });
    return result && SUCCEEDED(result->result);
}

static void clearWebView2Storage(const char* partitionIdentifier, const std::string& types) {
    runWebView2SessionOperation(partitionIdentifier,
        [types](ICoreWebView2* view, const auto& completion) {
            const auto kinds = electrobun::webView2StorageKinds(types);
            if (kinds == 0) { completion->finish(S_OK); return; }
            ComPtr<ICoreWebView2_13> view13;
            ComPtr<ICoreWebView2Profile> profile;
            ComPtr<ICoreWebView2Profile2> profile2;
            winrt::check_hresult(view->QueryInterface(IID_PPV_ARGS(&view13)));
            winrt::check_hresult(view13->get_Profile(&profile));
            winrt::check_hresult(profile.As(&profile2));
            const HRESULT hr = profile2->ClearBrowsingData(kinds,
                Callback<ICoreWebView2ClearBrowsingDataCompletedHandler>([completion](HRESULT result) -> HRESULT {
                    completion->finish(result);
                    return S_OK;
                }).Get());
            if (FAILED(hr)) completion->finish(hr);
        });
}

extern "C" ELECTROBUN_EXPORT void sessionClearCookies(const char* partitionIdentifier) {
    clearWebView2Storage(partitionIdentifier, "[\"cookies\"]");
}

extern "C" ELECTROBUN_EXPORT void sessionClearStorageData(const char* partitionIdentifier, const char* storageTypesJson) {
    clearWebView2Storage(partitionIdentifier, storageTypesJson ? storageTypesJson : "[\"all\"]");
}


// URL scheme handler - macOS only, stub for Windows
extern "C" ELECTROBUN_EXPORT void setURLOpenHandler(void (*callback)(const char*)) {
    (void)callback;
    // Not supported on Windows - stub to prevent dlopen failure
    // Windows URL protocol handling is done via registry
}

// App reopen handler - macOS only, stub for Windows
extern "C" ELECTROBUN_EXPORT void setAppReopenHandler(void (*callback)()) {
    (void)callback;
    // Not supported on Windows - stub to prevent dlopen failure
}

// Dock icon visibility - macOS only, stubs for Windows
extern "C" ELECTROBUN_EXPORT void setDockIconVisible(bool visible) {
    (void)visible;
    // Not supported on Windows - stub to prevent dlopen failure
}

extern "C" ELECTROBUN_EXPORT bool isDockIconVisible() {
    // Not supported on Windows
    return true;
}

extern "C" ELECTROBUN_EXPORT void setWindowIcon(void* window, const char* iconPath) {
    std::wstring path;
    if (iconPath && !electrobun::utf8ToWide(iconPath, path)) return;
    MainThreadDispatcher::dispatch_sync([=]() {
        const HWND hwnd = static_cast<HWND>(window);
        if (auto* data = appWindowData(hwnd))
            setWindowIcons(hwnd, data, path.empty() ? nullptr : path.c_str());
    });
}

// DComp exported API removed — zero-copy bridge is now an internal
// implementation detail of the WGPU surface lifecycle (see
// wgpuSurfaceConfigureMainThread, wgpuSurfaceGetCurrentTextureMainThread,
// wgpuSurfacePresentMainThread).
