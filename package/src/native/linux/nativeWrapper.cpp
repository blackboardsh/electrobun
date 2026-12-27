#include <gtk/gtk.h>
#include <signal.h>
#include <fcntl.h>
#include <webkit2/webkit2.h>
#include <libsoup/soup.h>
#include <jsc/jsc.h>
#include "notifications.h"
#include "global_shortcuts.h"
#ifndef NO_APPINDICATOR
#include "tray_menu.h"
#endif
#include <gdk/gdkx.h>
#include <X11/Xlib.h>
#include <X11/extensions/shape.h>
#include <X11/Xatom.h>
#include <X11/cursorfont.h>
#include <X11/keysymdef.h>
#include <X11/XF86keysym.h>
#include <X11/XKBlib.h>
#include <X11/Xutil.h>
#include <poll.h>
#include <locale.h>
#include <string>
#include <vector>
#include <memory>
#include <pthread.h>
#include <map>
#include <iostream>
#include <cstring>
#include <dlfcn.h>
#include <algorithm>
#include <limits>
#include <sstream>
#include <thread>
#include <atomic>
#include <chrono>
#include <unistd.h>
#include <functional>
#include <execinfo.h>
#include <cmath>
#include <atomic>
#include "../shared/pending_resize_queue.h"
#include "../shared/deferred_navigation.h"
#include "ui_focus.h"
#include "ui_frame.h"
#include "x11_event_source.h"
#include "bridge_auth.h"
#include "webkit_partition_context.h"
#include "webkit_session_network.h"
#include "webkit_mask.h"
#include "webkit_focus.h"
#include "webkit_lifecycle.h"
#include "webkit_navigation_guard.h"
#include <gio/gio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <mutex>
#include <condition_variable>
#include <fstream>
#include <filesystem>
#include <set>
#include <cstdarg>
#include <sys/socket.h>
#include <netinet/in.h>
#include "dawn/webgpu.h"

// Shared cross-platform utilities
#include "../shared/glob_match.h"
#include "../shared/callbacks.h"
#include "../shared/menu_callbacks.h"
#include "../shared/permissions.h"
#include "../shared/mime_types.h"
#include "../shared/ui_ime.h"
#include "../shared/asar.h"
#include "../shared/config.h"
#include "../shared/preload_script.h"
#include "../shared/webview_html.h"
#include "../shared/navigation_rules.h"
#include "../shared/thread_safe_map.h"
#include "../shared/shutdown_guard.h"
#include "../shared/ffi_helpers.h"
#include "../shared/json_menu_parser.h"
#include "../shared/download_event.h"
#include "../shared/app_paths.h"
#include "../shared/views_url.h"
#include "../shared/accelerator_parser.h"
#include "../shared/chromium_flags.h"
#include "../shared/cache_migration.h"
#include "../shared/console_forwarding.h"
#include "native_file_dialog.h"
#include "save_as.h"
#include "secret_service.h"
#include "native_file_drag.h"
#include "../shared/dialog_paths.h"
#include "../shared/cef_find_session.h"
#include "../shared/linux_dpi.h"
#include "../shared/linux_x11_geometry.h"
#include "wayland_screen_capture.h"
#include "window_resize_handles.h"
#include "window_management.h"
#include "display_observer.h"
#include "system_appearance.h"
#include "power.h"
#include "clipboard_formats.h"
#include "webkit_output.h"
#include "image_codec.h"
#ifndef NO_APPINDICATOR
#include "tray_image.h"
#endif

using namespace electrobun;

static std::string popupEventData(const std::string& url, bool userGesture) {
    std::string escaped;
    for (unsigned char c : url) {
        if (c == '"' || c == '\\') {
            escaped += '\\';
            escaped += c;
        } else if (c < 0x20) {
            char unicode[7];
            snprintf(unicode, sizeof(unicode), "\\u%04x", c);
            escaped += unicode;
        } else {
            escaped += c;
        }
    }
    return "{\"url\":\"" + escaped + "\",\"isCmdClick\":false,\"userGesture\":" +
        (userGesture ? "true" : "false") + "}";
}

// Global ASAR archive handle (lazy-loaded) with thread-safe initialization
// ASAR C FFI declarations are in shared/asar.h
static AsarArchive* g_asarArchive = nullptr;
static std::once_flag g_asarArchiveInitFlag;
static std::mutex g_asarReadMutex; // Mutex to protect ASAR read operations

// Global shutdown flag to prevent race conditions during cleanup
// Note: shared/shutdown_guard.h provides ShutdownManager singleton for new code
// This local atomic is kept for direct access patterns used throughout this file
static std::atomic<bool> g_shuttingDown{false};

// Quit/shutdown coordination
static QuitRequestedHandler g_quitRequestedHandler = nullptr;
static std::atomic<bool> g_shutdownComplete{false};
static std::atomic<bool> g_eventLoopStopping{false};
static electrobun::shortcuts::Controller shortcutController;
static screens::Observer displayObserver;
static appearance::Observer appearanceObserver;
static power::Observer powerObserver;
static screens::Observer::Wake displayWake = nullptr;
static void deliverDisplayChange() {
    if (!g_eventLoopStopping.load() && displayWake) displayWake();
}

// Thread that runs the UI event loop. GLib context ownership alone cannot
// identify it: CefRunMessageLoop runs Chromium tasks (process messages,
// browser callbacks) outside GLib dispatch, where the default context is not
// owned. Re-entrant SDK calls from those callbacks must run inline instead of
// queueing onto the loop they are blocking.
static std::atomic<std::thread::id> g_eventLoopThreadId{std::thread::id()};

static bool isEventLoopThread() {
    return g_main_context_is_owner(g_main_context_default()) ||
           g_eventLoopThreadId.load(std::memory_order_acquire) == std::this_thread::get_id();
}

// Self-pipe for async-signal-safe signal handling.
// Signal handler writes to pipe, GLib IO watch reads and dispatches.
static int g_signal_pipe[2] = {-1, -1};
static int g_sigint_count = 0;

// Additional race condition protection
static std::atomic<int> g_activeOperations{0};
static std::mutex g_cefBrowserMutex;

// Map from CEF browser identifier to electrobun webviewId, used by scheme handlers
static std::map<int, uint32_t> g_browserIdToWebviewId;
static std::mutex g_browserIdToWebviewIdMutex;

// Use OperationGuard from shared/shutdown_guard.h
using electrobun::OperationGuard;

// CEF includes - always include them even if it marginally increases binary size
// we want a few binaries that will work whenever an electrobun developer
// adds CEF into their bundles
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/views/cef_display.h"
#include "include/cef_load_handler.h"
#include "include/cef_task.h"
#include "../shared/webview_resources_cef.h"
#include "include/cef_request_handler.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_display_handler.h"
#include "include/cef_response_filter.h"
#include "include/cef_permission_handler.h"
#include "include/cef_dialog_handler.h"
#include "../shared/permissions_cef.h"
#include "../shared/cef_capture_consent.h"
#include "../shared/partition_context.h"
#include "include/cef_download_handler.h"
#include "include/wrapper/cef_helpers.h"

// CEF dynamic loader for weak linking
#include "cef_loader.h"

// Ensure the exported functions have appropriate visibility
#define ELECTROBUN_EXPORT __attribute__((visibility("default")))

extern "C" ELECTROBUN_EXPORT void setMenuCallbackDispatcher(electrobun::MenuCallbackDispatcher dispatcher) {
    electrobun::configureMenuCallbackDispatcher(dispatcher);
}



static std::once_flag g_xlibThreadsOnce;
static std::atomic<bool> g_xlibThreadsInitialized{false};

static void ensureXlibThreadSupport() {
    std::call_once(g_xlibThreadsOnce, []() {
        g_xlibThreadsInitialized.store(XInitThreads() != 0);
    });
    if (!g_xlibThreadsInitialized.load()) {
        fprintf(stderr, "FATAL: XInitThreads failed before X11 initialization\n");
        abort();
    }
}

// X11 Error Handler (non-fatal errors are common in WebKit/GTK)
static int x11_error_handler(Display* display, XErrorEvent* error) {
    // Only log severe errors, ignore common ones like BadWindow for destroyed widgets
    if (error->error_code != BadWindow && error->error_code != BadDrawable) {
        char error_text[256];
        XGetErrorText(display, error->error_code, error_text, sizeof(error_text));
        fprintf(stderr, "X11 Error: %s (code %d)\n", error_text, error->error_code);
    }
    return 0; // Continue execution
}

// Helper macros
#ifndef MAX
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#endif

// OOPIF positioning - GTK uses separate containers instead of offscreen positioning

// Forward declare callback types
typedef void (*WindowCloseCallback)(uint32_t windowId);
typedef void (*WindowMoveCallback)(uint32_t windowId, double x, double y);
typedef void (*WindowResizeCallback)(uint32_t windowId, double x, double y, double width, double height);
typedef void (*WindowFocusCallback)(uint32_t windowId);
typedef void (*WindowBlurCallback)(uint32_t windowId);

// Forward declaration for WebKit scheme handler
static void handleViewsURIScheme(WebKitURISchemeRequest* request, gpointer user_data);

// Forward declaration for partition context management
static WebKitWebContext* getContextForPartition(const char* partitionIdentifier);
static void releaseContextForPartition(const std::string& partition);


// Webview and tray callback types are defined in shared/callbacks.h
// Platform-specific alias
typedef StatusItemHandler ZigStatusItemHandler;

// Menu item structure
struct MenuItemData {
    uint32_t menuId;
    std::string action;
    std::string type;
    ZigStatusItemHandler clickHandler;
};

// Global menu item counter and storage
static uint32_t g_nextMenuId = 1;
static std::map<uint32_t, std::shared_ptr<MenuItemData>> g_menuItems;
static std::mutex g_menuItemsMutex;

// Global application menu storage
static std::string g_applicationMenuConfig;
static ZigStatusItemHandler g_applicationMenuHandler = nullptr;

static electrobun::WebviewHTML webviewHTML;

// Global variables for CEF cache path isolation
static std::string g_electrobunChannel = "";
static std::string g_electrobunIdentifier = "";
static std::string g_electrobunName = "";
static std::string g_electrobunWindowClass = "Electrobun";

static std::string deriveLinuxWindowClass(
    const std::string& name,
    const std::string& channel) {
    std::string result;
    result.reserve(name.size() + channel.size() + 1);
    for (char character : name) {
        if (character != ' ') {
            result.push_back(character);
        }
    }
    if (result.empty()) {
        result = "Electrobun";
    }
    if (!channel.empty() && channel != "stable") {
        // version.json.name is already the channel-qualified bundle name.
        // Also accept unqualified names from callers supplying AppInfo directly.
        const std::string suffix = "-" + channel;
        if (result.size() < suffix.size() ||
            result.compare(result.size() - suffix.size(), suffix.size(), suffix) != 0) {
            result += suffix;
        }
    }
    return result;
}

// The launcher sets this private marker only for the exact `--automation`
// opt-in. WebKitGTK permits automation on one context per process, so the first
// context used by an Electrobun WebKit view becomes the sole automation context.
static constexpr const char* kWebKitAutomationEnvironment = "ELECTROBUN_WEBKIT_AUTOMATION";
static constexpr const char* kWebKitAutomationInspectorServerEnvironment =
    "ELECTROBUN_WEBKIT_AUTOMATION_INSPECTOR_SERVER";
static WebKitWebContext* g_webKitAutomationContext = nullptr;
static WebKitWebView* g_webKitAutomationTarget = nullptr;
static bool g_webKitAutomationConfigured = false;
static bool g_webKitAutomationInspectorServerRestored = false;

// Forward declarations for HTML content management
extern "C" ELECTROBUN_EXPORT const char* getWebviewHTMLContent(uint32_t webviewId);
extern "C" ELECTROBUN_EXPORT void setWebviewHTMLContent(uint32_t webviewId, const char* htmlContent);

// MIME type detection function is in shared/mime_types.h
// Permission cache types and functions are in shared/permissions.h

// Menu JSON structure is now defined in shared/json_menu_parser.h
// Alias for backward compatibility with existing code
using MenuJsonValue = MenuItemJson;

// Forward declarations
class ContainerView;
class CEFWebViewImpl;
std::string getExecutableDir();
std::string getExecutableBaseName();
GtkWidget* getContainerViewOverlay(GtkWidget* window);
GtkWidget* createMenuFromParsedItems(const std::vector<MenuJsonValue>& items, ZigStatusItemHandler clickHandler, uint32_t trayId);
GtkWidget* createApplicationMenuBar(const std::vector<MenuJsonValue>& items, ZigStatusItemHandler clickHandler);
void applyApplicationMenuToWindow(GtkWidget* window);
void initializeGTK();

struct UIXim {
    Display* display;
    XIM im;
    XIMStyle style;
};

// Each CEF parent opens a private connection. GPU children share its input
// method until the last XIC has been destroyed. A CEF client can outlive
// both during asynchronous browser creation or teardown. Keep only the
// connection alive there, never the input method or source callback.
struct X11Connection {
    std::shared_ptr<Display> display;
    UIXim xim{};

    explicit X11Connection(Display* d) : display(d, XCloseDisplay) {}
    X11Connection(const X11Connection&) = delete;
    X11Connection& operator=(const X11Connection&) = delete;
    ~X11Connection() {
        if (xim.im) XCloseIM(xim.im);
    }
};

// X11 Window structure to replace GTK windows
struct X11Window {
    Display* display;
    Window window;
    uint32_t windowId;
    double x, y, width, height;
    std::string title;
    WindowCloseCallback closeCallback;
    WindowShouldCloseHandler shouldCloseCallback;
    WindowMoveCallback moveCallback;
    WindowResizeCallback resizeCallback;
    WindowFocusCallback focusCallback;
    WindowBlurCallback blurCallback;
    WindowKeyHandler keyCallback;
    std::vector<Window> childWindows;  // For managing webviews
    ContainerView* containerView = nullptr;  // Associated container for webview management
    windows::X11Policy policy;
    bool transparent = false;  // Track if window is transparent

    // The WM applies move/resize requests asynchronously, so an immediate
    // XGetWindowAttributes still reports the old geometry. Report the latest
    // request until a ConfigureNotify confirms it (or a WM adjustment wins).
    struct RequestedGeometry {
        bool hasPosition = false;
        bool hasSize = false;
        double x = 0, y = 0, width = 0, height = 0;
        gint64 requestedAtUs = 0;
    } requestedGeometry;

    void requestPosition(double newX, double newY) {
        requestedGeometry.hasPosition = true;
        requestedGeometry.x = newX;
        requestedGeometry.y = newY;
        requestedGeometry.requestedAtUs = g_get_monotonic_time();
    }

    void requestSize(double newWidth, double newHeight) {
        requestedGeometry.hasSize = true;
        requestedGeometry.width = newWidth;
        requestedGeometry.height = newHeight;
        requestedGeometry.requestedAtUs = g_get_monotonic_time();
    }

    // Called with WM-confirmed geometry from ConfigureNotify.
    void settleRequestedGeometry(double actualX, double actualY, double actualWidth, double actualHeight) {
        auto near = [](double a, double b) { return std::abs(a - b) <= 1.0; };
        const bool expired =
            g_get_monotonic_time() - requestedGeometry.requestedAtUs > 1000000;
        if (requestedGeometry.hasPosition &&
            (expired || (near(actualX, requestedGeometry.x) && near(actualY, requestedGeometry.y)))) {
            requestedGeometry.hasPosition = false;
        }
        if (requestedGeometry.hasSize &&
            (expired || (near(actualWidth, requestedGeometry.width) && near(actualHeight, requestedGeometry.height)))) {
            requestedGeometry.hasSize = false;
        }
    }

    // Destroy the watch before releasing its borrowed Display.
    std::shared_ptr<X11Connection> connection;
    X11EventSource events;

    X11Window() : display(nullptr), window(0), windowId(0), x(0), y(0), width(800), height(600), closeCallback(nullptr), shouldCloseCallback(nullptr), moveCallback(nullptr), resizeCallback(nullptr), focusCallback(nullptr), blurCallback(nullptr), keyCallback(nullptr), transparent(false) {}
};

// Forward declarations for icon management
static void autoSetWindowIcon(void* window);
static void setX11WindowIcon(X11Window* x11win, GdkPixbuf* pixbuf);
extern "C" void stopWgpuTestForWindow(Window window);

// Forward declaration for X11 menu function
void applyApplicationMenuToX11Window(X11Window* x11win);

// Use parseMenuJson from shared/json_menu_parser.h
using electrobun::parseMenuJson;

// Parse maskJSON string into rectangles
std::vector<MaskRect> parseMaskJson(const std::string& jsonStr) {
    std::vector<MaskRect> rects;
    
    
    if (jsonStr.empty()) {
        return rects;
    }
    
    // Handle double-escaped JSON by unescaping quotes
    std::string unescapedJson = jsonStr;
    size_t pos = 0;
    while ((pos = unescapedJson.find("\\\"", pos)) != std::string::npos) {
        unescapedJson.replace(pos, 2, "\"");
        pos += 1;
    }
    
    // Simple JSON parser for rectangle arrays
    // Looking for patterns like [{"x":10,"y":20,"width":100,"height":50}]
    size_t parsePos = 0;
    while (parsePos < unescapedJson.length()) {
        size_t objStart = unescapedJson.find("{", parsePos);
        if (objStart == std::string::npos) break;
        
        size_t objEnd = unescapedJson.find("}", objStart);
        if (objEnd == std::string::npos) break;
        
        std::string obj = unescapedJson.substr(objStart, objEnd - objStart + 1);
        
        MaskRect rect = {};
        
        // Geometry originates in getBoundingClientRect(), so retain fractional
        // DIPs until the final X11 conversion.
        // Parse x
        size_t xPos = obj.find("\"x\":");
        if (xPos != std::string::npos) {
            size_t valueStart = obj.find_first_of("0123456789-.", xPos + 4);
            if (valueStart != std::string::npos) {
                rect.x = strtod(obj.c_str() + valueStart, nullptr);
            }
        }
        
        // Parse y
        size_t yPos = obj.find("\"y\":");
        if (yPos != std::string::npos) {
            size_t valueStart = obj.find_first_of("0123456789-.", yPos + 4);
            if (valueStart != std::string::npos) {
                rect.y = strtod(obj.c_str() + valueStart, nullptr);
            }
        }
        
        // Parse width
        size_t widthPos = obj.find("\"width\":");
        if (widthPos != std::string::npos) {
            size_t valueStart = obj.find_first_of("0123456789-.", widthPos + 8);
            if (valueStart != std::string::npos) {
                rect.width = strtod(obj.c_str() + valueStart, nullptr);
            }
        }
        
        // Parse height
        size_t heightPos = obj.find("\"height\":");
        if (heightPos != std::string::npos) {
            size_t valueStart = obj.find_first_of("0123456789-.", heightPos + 9);
            if (valueStart != std::string::npos) {
                rect.height = strtod(obj.c_str() + valueStart, nullptr);
            }
        }
        
        rects.push_back(rect);
        parsePos = objEnd + 1;
    }
    
    return rects;
}

// Check if a point is within any of the mask rectangles
bool isPointInMask(double x, double y, const std::vector<MaskRect>& masks) {
    for (const auto& mask : masks) {
        if (x >= mask.x && x < mask.x + mask.width &&
            y >= mask.y && y < mask.y + mask.height) {
            return true;
        }
    }
    return false;
}

// Note: X11 window extraction removed - WebKit now uses GTK-native input shape masking

// Forward declarations
class AbstractView;

// Helper function to check navigation rules - defined after AbstractView class
bool checkNavigationRules(std::shared_ptr<AbstractView> view, const std::string& url);

// CEF globals and implementation
static std::atomic<bool> g_cefInitialized{false};
static std::atomic<bool> g_useCEF{false};
static std::atomic<bool> g_checkedForCEF{false};

// Browser views and WGPU views have independent ID allocators. Keep their
// ownership registries separate so equal IDs cannot replace one another.
static std::map<uint32_t, std::shared_ptr<AbstractView>> g_webviewMap;
static std::mutex g_webviewMapMutex;
static std::map<uint32_t, std::shared_ptr<AbstractView>> g_wgpuViewMap;
static std::mutex g_wgpuViewMapMutex;
static std::map<uint32_t, std::string> g_webviewViewsRoot;
static std::mutex g_webviewViewsRootMutex;
static constexpr const char* kWebviewIdDataKey = "electrobun-webview-id";
struct AllowedProtocols { bool views = true; bool appData = false; };
static std::map<uint32_t, AllowedProtocols> g_allowedProtocols;
static std::mutex g_allowedProtocolsMutex;

static bool protocolAllowed(uint32_t webviewId, bool appData) {
    std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
    auto it = g_allowedProtocols.find(webviewId);
    return it != g_allowedProtocols.end() && (appData ? it->second.appData : it->second.views);
}

static std::filesystem::path appDataRoot() {
    const char* xdg = g_getenv("XDG_DATA_HOME");
    std::string base;
    if (xdg && *xdg) base = xdg;
    else if (const char* home = g_get_home_dir()) base = std::string(home) + "/.local/share";
    return buildAppDataPath(base, g_electrobunIdentifier, g_electrobunChannel);
}

static bool readContainedFile(const std::filesystem::path& rootPath,
                              const std::string& relative,
                              std::string& data) {
    if (relative.empty()) return false;
    std::error_code ec;
    const auto root = std::filesystem::weakly_canonical(rootPath, ec);
    if (ec) return false;
    const auto target = std::filesystem::weakly_canonical(root / relative, ec);
    if (ec) return false;
    auto rootIt = root.begin(), targetIt = target.begin();
    for (; rootIt != root.end(); ++rootIt, ++targetIt) {
        if (targetIt == target.end() || *rootIt != *targetIt) return false;
    }
    if (!std::filesystem::is_regular_file(target, ec) || ec) return false;
    std::ifstream stream(target, std::ios::binary);
    if (!stream) return false;
    data.assign(
        std::istreambuf_iterator<char>(stream),
        std::istreambuf_iterator<char>());
    return true;
}

// CefShutdown requires every browser to have completed OnBeforeClose first.
// Track browsers independently of g_webviewMap because a removed view can keep
// closing asynchronously after its owner has been erased from that map.
static std::map<int, CefRefPtr<CefBrowser>> g_liveCefBrowsers;
static std::mutex g_liveCefBrowsersMutex;
static std::atomic<int> g_pendingCefBrowserCreations{0};

// Global map to store preload scripts by browser ID (for multi-process CEF)
static std::map<int, std::string> g_preloadScripts;

CefRefPtr<class ElectrobunApp> g_app;
electrobun::ChromiumFlagConfig g_userChromiumFlags;

static bool IsPortAvailable(int port) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return false;

    int opt = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(static_cast<uint16_t>(port));

    const int result = bind(sock, reinterpret_cast<sockaddr*>(&address), sizeof(address));
    close(sock);
    return result == 0;
}


// Get the directory of the current executable
std::string getExecutableDir() {
    char path[1024];
    ssize_t len = readlink("/proc/self/exe", path, sizeof(path) - 1);
    if (len != -1) {
        path[len] = '\0';
        std::string exePath(path);
        size_t lastSlash = exePath.find_last_of('/');
        if (lastSlash != std::string::npos) {
            return exePath.substr(0, lastSlash);
        }
    }
    return "."; // fallback to current directory
}

std::string getExecutableBaseName() {
    char path[1024];
    ssize_t len = readlink("/proc/self/exe", path, sizeof(path) - 1);
    if (len != -1) {
        path[len] = '\0';
        std::string exePath(path);
        size_t lastSlash = exePath.find_last_of('/');
        std::string fileName = lastSlash != std::string::npos
            ? exePath.substr(lastSlash + 1)
            : exePath;
        if (!fileName.empty()) {
            return fileName;
        }
    }
    return "bun";
}

static bool x11GetWindowAttributesSafe(Display* display, Window window, XWindowAttributes* outAttrs) {
    if (!display || !window || !outAttrs) return false;
    // The process-wide handler installed by initializeGTK ignores BadWindow.
    // Do not swap Xlib's global handler here: another Display may be painting
    // concurrently on CEF's UI thread.
    return XGetWindowAttributes(display, window, outAttrs) != 0;
}

static void x11DestroyWindowSafe(Display* display, Window window) {
    if (!display || !window) return;
    XDestroyWindow(display, window);
    XSync(display, False);
}

// CEF availability check - runtime check for CEF files in app bundle
bool isCEFAvailable() {
    // Return cached result if we've already checked
    if (g_checkedForCEF) {
        return g_useCEF;
    }
    
    // Perform the check once and cache the result
    // Get the directory where the executable is located
    std::string execDir = getExecutableDir();
    
    // Check for CEF shared library in cef subdirectory (where it's bundled)
    std::string cefLibPath = execDir + "/cef/libcef.so";
   
    // Check if the CEF library file exists
    if (access(cefLibPath.c_str(), F_OK) == 0) {
        g_useCEF = true;
    } else {
        // Also check for CEF in main directory (fallback)
        cefLibPath = execDir + "/libcef.so";
        if (access(cefLibPath.c_str(), F_OK) == 0) {
            g_useCEF = true;
        } else {
            g_useCEF = false;
        }
    }
    
    // Mark that we've performed the check
    g_checkedForCEF = true;
    
    return g_useCEF;
}




// CEF Response Filter for preload script injection (Mac-style clean approach)
#include "../shared/cef_response_filter.h"

// CEF views:// scheme handler implementation
class ViewsResourceHandler : public CefResourceHandler {
public:
    explicit ViewsResourceHandler(uint32_t webviewId) : webviewId_(webviewId) {}
    
    bool Open(CefRefPtr<CefRequest> request, bool& handle_request, CefRefPtr<CefCallback> callback) override {
        auto& data = body_.startFile();
        std::string url = request->GetURL();
        const bool appData = url.rfind("appdata://", 0) == 0;
        if (!protocolAllowed(webviewId_, appData)) {
            handle_request = false;
            return false;
        }
        
        // Parse the URI to get everything after views://
        std::string fullPath = normalizeViewsRelativePath(url);
        if (appData) {
            if (!readContainedFile(appDataRoot(), fullPath, data)) {
                handle_request = false;
                return false;
            }
            mimeType_ = mimeTypeForPath(fullPath);
            handle_request = true;
            return true;
        }
        
        // Check if this is the internal HTML request
        if (fullPath == "internal/index.html") {
            body_.startHTML(webviewHTML.snapshot(webviewId_));
            mimeType_ = "text/html";
            handle_request = true;
            return true;
        }
        
        // Check if this webview has a custom viewsRoot
        std::string viewsRootPath;
        {
            std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
            auto it = g_webviewViewsRoot.find(webviewId_);
            if (it != g_webviewViewsRoot.end()) {
                viewsRootPath = it->second;
            }
        }
        
        // If viewsRoot is set, try to read from that directory first
        if (!viewsRootPath.empty() && readContainedFile(viewsRootPath, fullPath, data)) {
            mimeType_ = mimeTypeForPath(fullPath);
            handle_request = true;
            return true;
        }

        // All paths, including the missing-file case, release the GLib strings.
        g_autofree gchar* cwd = g_get_current_dir();
        g_autofree gchar* resourcesDir = g_build_filename(cwd, "..", "Resources", nullptr);
        g_autofree gchar* asarPath = g_build_filename(resourcesDir, "app.asar", nullptr);

        // Check if ASAR archive exists
        if (g_file_test(asarPath, G_FILE_TEST_EXISTS)) {
            // Thread-safe lazy-load ASAR archive on first use
            std::call_once(g_asarArchiveInitFlag, [asarPath]() {
                g_asarArchive = asar_open(asarPath);
                if (!g_asarArchive) {
                    printf("ERROR CEF loadViewsFile: Failed to open ASAR archive at %s\n", asarPath);
                }
            });

            // If ASAR archive is loaded, try to read from it
            if (g_asarArchive) {
                // The ASAR contains the entire app directory, so prepend "views/" to the path
                std::string asarFilePath = "views/" + fullPath;

                size_t fileSize = 0;
                const uint8_t* fileData = nullptr;
                
                // Protect ASAR read operations with mutex
                {
                    std::lock_guard<std::mutex> lock(g_asarReadMutex);
                    fileData = asar_read_file(g_asarArchive, asarFilePath.c_str(), &fileSize);
                    
                    if (fileData && fileSize > 0) {
                        // Create std::string that copies the buffer while holding the lock
                        data = std::string(reinterpret_cast<const char*>(fileData), fileSize);
                        // Free the ASAR buffer before releasing the lock
                        asar_free_buffer(fileData, fileSize);
                    }
                }

                if (!data.empty()) {
                    mimeType_ = mimeTypeForPath(fullPath);
                    handle_request = true;
                    return true;
                }
            }
        }

        // Fallback to flat files for non-ASAR builds or missing entries.
        g_autofree gchar* viewsDir = g_build_filename(resourcesDir, "app", "views", nullptr);
        handle_request = readContainedFile(viewsDir, fullPath, data);
        if (handle_request) mimeType_ = mimeTypeForPath(fullPath);
        return handle_request;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& response_length, CefString& redirectUrl) override {
        response->SetStatus(200);
        response->SetMimeType(mimeType_);
        response->SetStatusText("OK");
        CefResponse::HeaderMap headers;
        headers.emplace("Access-Control-Allow-Origin", "*");
        headers.emplace("X-Content-Type-Options", "nosniff");
        response->SetHeaderMap(headers);
        response_length = body_.size();
    }
    
    bool Read(void* data_out, int bytes_to_read, int& bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        return body_.read(data_out, bytes_to_read, bytes_read);
    }

    void Cancel() override {
        // Nothing to cancel
    }
    
private:
    electrobun::WebviewResponseBody body_;
    std::string mimeType_;
    uint32_t webviewId_;
    
    IMPLEMENT_REFCOUNTING(ViewsResourceHandler);
};

// CEF views:// scheme handler factory
class ViewsSchemeHandlerFactory : public CefSchemeHandlerFactory {
public:
    CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, 
                                       const CefString& scheme_name, CefRefPtr<CefRequest> request) override {
        // Resolve the webviewId for the browser making this request
        uint32_t webviewId = 0;
        if (browser) {
            std::lock_guard<std::mutex> lock(g_browserIdToWebviewIdMutex);
            auto it = g_browserIdToWebviewId.find(browser->GetIdentifier());
            if (it != g_browserIdToWebviewId.end()) {
                webviewId = it->second;
            }
        }
        return new ViewsResourceHandler(webviewId);
    }
    
private:
    IMPLEMENT_REFCOUNTING(ViewsSchemeHandlerFactory);
};

// V8 Handler for postMessage functions
class V8MessageHandler : public CefV8Handler {
public:
    V8MessageHandler(CefRefPtr<CefBrowser> browser, const CefString& messageName)
        : browser_(browser), message_name_(messageName) {}

    virtual bool Execute(const CefString& name,
                       CefRefPtr<CefV8Value> object,
                       const CefV8ValueList& arguments,
                       CefRefPtr<CefV8Value>& retval,
                       CefString& exception) override {
        
        if (arguments.size() > 0 && arguments[0]->IsString()) {
            std::string msgContent = arguments[0]->GetStringValue();
            
            // Create and send process message to the browser process
            CefRefPtr<CefProcessMessage> message = CefProcessMessage::Create(message_name_);
            message->GetArgumentList()->SetString(0, msgContent);
            browser_->GetMainFrame()->SendProcessMessage(PID_BROWSER, message);
            return true;
        }
        return false;
    }

private:
    CefRefPtr<CefBrowser> browser_;
    CefString message_name_;
    IMPLEMENT_REFCOUNTING(V8MessageHandler);
};

// ElectrobunApp implementation for Linux
class ElectrobunApp : public CefApp,
                     public CefBrowserProcessHandler,
                     public CefRenderProcessHandler {
public:
    ElectrobunApp() {}
    
    void OnBeforeCommandLineProcessing(const CefString& process_type, CefRefPtr<CefCommandLine> command_line) override {
        command_line->AppendSwitchWithValue("custom-scheme", "views,appdata");

        // Linux default flags — can be overridden via chromiumFlags in config
        // GPU acceleration disabled by default for VM compatibility;
        // skip with e.g. chromiumFlags: { "disable-gpu": false }
        static const std::vector<electrobun::DefaultFlag> defaults = {
            {"use-mock-keychain", ""},
            {"disable-gpu", ""},
            {"disable-gpu-compositing", ""},
            {"disable-gpu-sandbox", ""},
            {"disable-accelerated-video-decode", ""},
            {"disable-accelerated-video-encode", ""},
            {"disable-dev-shm-usage", ""},
            {"disable-extensions", ""},
            {"disable-plugins", ""},
            {"disable-web-security", ""},
            {"no-sandbox", ""},
            {"ozone-platform", "x11"},
            {"use-x11", ""},
        };
        electrobun::applyDefaultFlags(defaults, g_userChromiumFlags.skip, command_line);

        // Apply user-defined chromium flags from build.json
        electrobun::applyChromiumFlags(g_userChromiumFlags, command_line);
    }
    
    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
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
    
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }
    
    CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
        // In multi-process mode, return nullptr so render process uses the helper
        return nullptr;
    }
    
    
    void OnContextInitialized() override {
        CefRegisterSchemeHandlerFactory("views", "", new ViewsSchemeHandlerFactory());
        CefRegisterSchemeHandlerFactory("appdata", "", new ViewsSchemeHandlerFactory());
    }
    
    // Render process handler methods
    void OnContextCreated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         CefRefPtr<CefV8Context> context) override {
        
        // Enter the context
        context->Enter();
        
        // Get the global object
        CefRefPtr<CefV8Value> global = context->GetGlobal();
        
        // Create hostBridge/bunBridge object with postMessage method
        CefRefPtr<CefV8Value> bunBridge = CefV8Value::CreateObject(nullptr, nullptr);
        CefRefPtr<CefV8Handler> bunHandler = new V8MessageHandler(browser, "BunBridgeMessage");
        CefRefPtr<CefV8Value> bunPostMessage = CefV8Value::CreateFunction("postMessage", bunHandler);
        bunBridge->SetValue("postMessage", bunPostMessage, V8_PROPERTY_ATTRIBUTE_NONE);
        global->SetValue("hostBridge", bunBridge, V8_PROPERTY_ATTRIBUTE_NONE);
        global->SetValue("bunBridge", bunBridge, V8_PROPERTY_ATTRIBUTE_NONE);
        
        // Create internalBridge object with postMessage method
        CefRefPtr<CefV8Value> internalBridge = CefV8Value::CreateObject(nullptr, nullptr);
        CefRefPtr<CefV8Handler> internalHandler = new V8MessageHandler(browser, "internalMessage");
        CefRefPtr<CefV8Value> internalPostMessage = CefV8Value::CreateFunction("postMessage", internalHandler);
        internalBridge->SetValue("postMessage", internalPostMessage, V8_PROPERTY_ATTRIBUTE_NONE);
        global->SetValue("internalBridge", internalBridge, V8_PROPERTY_ATTRIBUTE_NONE);
        
        
        // Exit the context
        context->Exit();
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunApp);
    DISALLOW_COPY_AND_ASSIGN(ElectrobunApp);
};


// Opt-in lifecycle evidence for constructor-adjacent navigation failures. Keep
// data URLs bounded and on one line; normal application runs remain silent.
static void traceCEFNavigation(uint32_t webviewId, const char* event,
                               const std::string& detail, int code = 0) {
    static const bool enabled = [] {
        const char* value = getenv("ELECTROBUN_TRACE_CEF_NAVIGATION");
        return value && strcmp(value, "1") == 0;
    }();
    if (!enabled) return;
    std::string summary = detail.substr(0, 240);
    for (char& character : summary) {
        if (character == '\n' || character == '\r' || character == '\t') character = ' ';
    }
    fprintf(stderr, "[CEF navigation] time=%lldms view=%u event=%s code=%d detail=%s\n",
            static_cast<long long>(g_get_monotonic_time() / 1000), webviewId,
            event, code, summary.c_str());
}

// ElectrobunClient implementation for Linux
class ElectrobunClient : public CefClient,
                        public CefLoadHandler,
                        public CefRequestHandler,
                        public CefContextMenuHandler,
                        public CefKeyboardHandler,
                        public CefDisplayHandler,
                        public CefResourceRequestHandler,
                        public CefLifeSpanHandler,
                        public CefPermissionHandler,
                        public CefDialogHandler,
                        public CefDownloadHandler,
                        public CefRenderHandler {
private:
    uint32_t webview_id_;
    HandlePostMessage event_bridge_handler_;
    HandlePostMessage bun_bridge_handler_;
    HandlePostMessage webview_tag_handler_;
    WebviewEventHandler webview_event_handler_;
    DecideNavigationCallback navigation_callback_;
    bool is_sandboxed_;

    std::string electrobun_script_;
    std::string custom_script_;
    CefRefPtr<CefBrowser> browser_;
    
    GtkWidget* gtk_widget_;
    std::function<void()> positioning_callback_;
    std::function<void(CefRefPtr<CefBrowser>)> browser_created_callback_;
    std::function<void()> browser_close_callback_;  // Callback to clear parent webview browser
    std::function<void()> load_end_callback_;  // Callback for page load completion
    std::function<void()> load_commit_callback_;  // Callback after a main-frame commit
    std::atomic<bool> owner_detached_{false};
    std::atomic<bool> initial_browser_creation_pending_{false};
    electrobun::DeferredNavigation navigation_;
    lifecycle::CefNavigation lifecycle_;
    guint layout_interval_source_id_ = 0;
    
    // OSR (Off-Screen Rendering) members for transparency
    Window x11_window_;
    Display* display_;
    bool osr_enabled_;
    int osr_width_, osr_height_;
    Cursor osr_cursor_;
    std::mutex osr_state_mutex_;
    
    // Parent window handle for proper CEF window parenting
    Window parent_window_handle_;
    std::shared_ptr<Display> parent_display_;

public:
    CefWebviewResources resources;

    ElectrobunClient(uint32_t webviewId,
                     HandlePostMessage eventBridgeHandler,
                     HandlePostMessage bunBridgeHandler,
                     HandlePostMessage internalBridgeHandler,
                     WebviewEventHandler webviewEventHandler,
                     DecideNavigationCallback navigationCallback,
                     GtkWidget* gtkWidget,
                     bool sandbox)
        : webview_id_(webviewId)
        , event_bridge_handler_(eventBridgeHandler)
        , bun_bridge_handler_(bunBridgeHandler)
        , webview_tag_handler_(internalBridgeHandler)
        , webview_event_handler_(webviewEventHandler)
        , navigation_callback_(navigationCallback)
        , is_sandboxed_(sandbox)
        , gtk_widget_(gtkWidget)
        , x11_window_(0)
        , display_(nullptr)
        , osr_enabled_(false)
        , osr_width_(0)
        , osr_height_(0)
        , osr_cursor_(0)
        , parent_window_handle_(0)
        , parent_display_(nullptr) {}

    void AddPreloadScript(const std::string& script, bool mainFrameOnly = false) {
        electrobun_script_ = script;
    }

    void UpdateCustomPreloadScript(const std::string& script) {
        custom_script_ = script;
    }
    
    std::string GetCombinedScript() {
        std::string combined_script = electrobun_script_;
        if (!custom_script_.empty()) {
            combined_script += "\n" + custom_script_;
        }
        return combined_script;
    }
    
    void SetBrowser(CefRefPtr<CefBrowser> browser) {
        browser_ = browser;
    }
    
    void SetParentWindowHandle(Window parent_window, const std::shared_ptr<Display>& parent_display) {
        parent_window_handle_ = parent_window;
        parent_display_ = parent_display;
    }
    
    CefRefPtr<CefBrowser> GetBrowser() {
        return browser_;
    }

    void QueueNavigation(const std::string& url) {
        CEF_REQUIRE_UI_THREAD();
        if (owner_detached_.load() || g_shuttingDown.load()) return;

        class NavigationTask : public CefTask {
        public:
            explicit NavigationTask(electrobun::DeferredNavigation::Action action)
                : action_(std::move(action)) {}
            void Execute() override { action_(); }
        private:
            electrobun::DeferredNavigation::Action action_;
            IMPLEMENT_REFCOUNTING(NavigationTask);
        };

        // CEF locks navigation during OnAfterCreated and posts a LoadURL made
        // there for later. An inline LoadURL from our GLib source can overtake
        // that task, letting the stale constructor URL overwrite the new one.
        // Put both initial and subsequent requests on CEF's task queue, and
        // discard a queued request when a newer one supersedes it.
        CefRefPtr<ElectrobunClient> self(this);
        navigation_.request(url, [](electrobun::DeferredNavigation::Action action) {
            return CefPostTask(TID_UI, new NavigationTask(std::move(action)));
        }, [self](const std::string& nextUrl) {
            if (self->owner_detached_.load() || g_shuttingDown.load() || !self->browser_) return;
            auto frame = self->browser_->GetMainFrame();
            if (!frame) return;
            traceCEFNavigation(self->webview_id_, "execute-url", nextUrl);
            frame->LoadURL(nextUrl);
        });
    }

    void MarkInitialBrowserCreationPending() {
        bool expected = false;
        if (initial_browser_creation_pending_.compare_exchange_strong(expected, true)) {
            g_pendingCefBrowserCreations.fetch_add(1);
        }
    }

    void ResolveInitialBrowserCreationPending() {
        if (initial_browser_creation_pending_.exchange(false)) {
            g_pendingCefBrowserCreations.fetch_sub(1);
        }
    }
    
    void SetBrowserCreatedCallback(std::function<void(CefRefPtr<CefBrowser>)> callback) {
        if (owner_detached_.load()) return;
        browser_created_callback_ = callback;
    }
    
    void SetBrowserCloseCallback(std::function<void()> callback) {
        if (owner_detached_.load()) return;
        browser_close_callback_ = callback;
    }
    
    void SetLoadEndCallback(std::function<void()> callback) {
        if (owner_detached_.load()) return;
        load_end_callback_ = callback;
    }

    void SetLoadCommitCallback(std::function<void()> callback) {
        if (owner_detached_.load()) return;
        load_commit_callback_ = callback;
    }

    void CancelLayoutInterval() {
        const guint sourceId = layout_interval_source_id_;
        layout_interval_source_id_ = 0;
        if (sourceId) {
            g_source_remove(sourceId);
        }
    }

    void DetachOwnerCallbacks() {
        owner_detached_.store(true);
        resources.revoke();
        navigation_.cancel();
        CancelLayoutInterval();
        DisableOSR();
        browser_created_callback_ = nullptr;
        browser_close_callback_ = nullptr;
        load_end_callback_ = nullptr;
        load_commit_callback_ = nullptr;
        positioning_callback_ = nullptr;
    }
    
    void SetBrowserPreloadScript(int browserId, const std::string& script) {
        g_preloadScripts[browserId] = script;
    }
    
    void SetPositioningCallback(std::function<void()> callback) {
        positioning_callback_ = callback;
    }
    
    void EnableOSR(Window x11_window, Display* display, int width, int height) {
        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        x11_window_ = x11_window;
        display_ = display;
        osr_enabled_ = true;
        osr_width_ = std::max(1, width);
        osr_height_ = std::max(1, height);
        printf("CEF: OSR enabled for window %lu, size %dx%d\n", x11_window, width, height);
    }

    void DisableOSR() {
        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        osr_enabled_ = false;
        if (display_ && osr_cursor_) {
            XFreeCursor(display_, osr_cursor_);
        }
        osr_cursor_ = 0;
        x11_window_ = 0;
        display_ = nullptr;
    }

    void UpdateOSRSize(int width, int height) {
        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        if (!osr_enabled_) return;
        osr_width_ = std::max(1, width);
        osr_height_ = std::max(1, height);
    }
    
    void SendMouseEvent(const CefMouseEvent& event, bool mouse_down, int click_count) {
        CefRefPtr<CefBrowser> browser;
        {
            std::lock_guard<std::mutex> lock(osr_state_mutex_);
            if (!browser_ || !osr_enabled_) return;
            browser = browser_;
        }
        browser->GetHost()->SendMouseMoveEvent(event, false);
        if (mouse_down) {
            browser->GetHost()->SendMouseClickEvent(
                event, MBT_LEFT, false, click_count);
        }
    }
    
    void SendKeyEvent(const CefKeyEvent& event) {
        CefRefPtr<CefBrowser> browser;
        {
            std::lock_guard<std::mutex> lock(osr_state_mutex_);
            if (!browser_ || !osr_enabled_) return;
            browser = browser_;
        }
        browser->GetHost()->SendKeyEvent(event);
    }

    virtual CefRefPtr<CefLoadHandler> GetLoadHandler() override {
        return this;
    }

    virtual CefRefPtr<CefRequestHandler> GetRequestHandler() override {
        return this;
    }

    virtual CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
        return this;
    }

    virtual CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override {
        return this;
    }

    virtual CefRefPtr<CefDisplayHandler> GetDisplayHandler() override {
        return this;
    }

    virtual CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override {
        return this;
    }
    
    virtual CefRefPtr<CefPermissionHandler> GetPermissionHandler() override {
        return this;
    }
    
    virtual CefRefPtr<CefDialogHandler> GetDialogHandler() override {
        return this;
    }

    virtual CefRefPtr<CefDownloadHandler> GetDownloadHandler() override {
        return this;
    }

    virtual CefRefPtr<CefRenderHandler> GetRenderHandler() override {
        return this;
    }

    bool OnCursorChange(CefRefPtr<CefBrowser> browser,
                        CefCursorHandle cursor,
                        cef_cursor_type_t type,
                        const CefCursorInfo& custom_cursor_info) override {
        (void)browser;
        (void)cursor;
        (void)custom_cursor_info;

        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        if (!osr_enabled_) {
            return false;
        }

        Display* display = display_ ? display_ : parent_display_.get();
        Window window = x11_window_ ? x11_window_ : parent_window_handle_;
        if (!display || !window) {
            return false;
        }

        unsigned int cursorShape = XC_left_ptr;
        switch (type) {
            case CT_IBEAM:
            case CT_VERTICALTEXT:
                cursorShape = XC_xterm;
                break;
            case CT_HAND:
                cursorShape = XC_hand2;
                break;
            case CT_CROSS:
                cursorShape = XC_crosshair;
                break;
            case CT_WAIT:
            case CT_PROGRESS:
                cursorShape = XC_watch;
                break;
            case CT_HELP:
                cursorShape = XC_question_arrow;
                break;
            case CT_MOVE:
            case CT_GRAB:
            case CT_GRABBING:
                cursorShape = XC_fleur;
                break;
            case CT_EASTRESIZE:
            case CT_WESTRESIZE:
            case CT_EASTWESTRESIZE:
            case CT_COLUMNRESIZE:
                cursorShape = XC_sb_h_double_arrow;
                break;
            case CT_NORTHRESIZE:
            case CT_SOUTHRESIZE:
            case CT_NORTHSOUTHRESIZE:
            case CT_ROWRESIZE:
                cursorShape = XC_sb_v_double_arrow;
                break;
            case CT_NORTHEASTRESIZE:
            case CT_SOUTHWESTRESIZE:
            case CT_NORTHEASTSOUTHWESTRESIZE:
                cursorShape = XC_top_right_corner;
                break;
            case CT_NORTHWESTRESIZE:
            case CT_SOUTHEASTRESIZE:
            case CT_NORTHWESTSOUTHEASTRESIZE:
                cursorShape = XC_top_left_corner;
                break;
            case CT_NOTALLOWED:
            case CT_NODROP:
            case CT_DND_NONE:
                cursorShape = XC_X_cursor;
                break;
            default:
                cursorShape = XC_left_ptr;
                break;
        }

        WakeBufferedX11Input wake{display};
        Cursor nextCursor = XCreateFontCursor(display, cursorShape);
        if (!nextCursor) {
            return false;
        }

        XDefineCursor(display, window, nextCursor);
        XFlush(display);

        if (osr_cursor_) {
            XFreeCursor(display, osr_cursor_);
        }
        osr_cursor_ = nextCursor;
        return true;
    }

    // Static debounce timestamp for ctrl+click handling
    static double lastCtrlClickTime;

    bool observesBrowser(CefRefPtr<CefBrowser> browser) const {
        // DevTools can share this CefClient with the application browser.
        return !owner_detached_.load() && !g_shuttingDown.load() && !browser->IsPopup();
    }

    // Handle navigation requests
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       CefRefPtr<CefRequest> request,
                       bool user_gesture,
                       bool is_redirect) override {
        std::string url = request->GetURL().ToString();

        if (frame->IsMain()) resources.begin(browser, url);

        // Check for Ctrl key using GDK (must use pointer device, not keyboard, for gdk_device_get_state)
        GdkDisplay* display = gdk_display_get_default();
        GdkSeat* seat = display ? gdk_display_get_default_seat(display) : nullptr;
        GdkDevice* pointer = seat ? gdk_seat_get_pointer(seat) : nullptr;
        GdkModifierType modifiers = (GdkModifierType)0;
        bool isCtrlHeld = false;

        if (pointer) {
            gdk_device_get_state(pointer, gdk_get_default_root_window(), NULL, &modifiers);
            isCtrlHeld = (modifiers & GDK_CONTROL_MASK) != 0;
        }

        if (isCtrlHeld && !is_redirect && webview_event_handler_) {
            // Debounce: ignore ctrl+click navigations within 500ms
            double now = g_get_monotonic_time() / 1000000.0;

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
                // Use strdup to create persistent copies for the FFI callback
                if (frame->IsMain() && observesBrowser(browser))
                    lifecycle_.before(webview_id_, url, false, false);
                webview_event_handler_(webview_id_, strdup("new-window-open"), strdup(eventData.c_str()));
                traceCEFNavigation(webview_id_, "cancel-modifier-navigation", url);
                return true;  // Cancel navigation
            }
        }

        // Check navigation rules synchronously from native-stored rules  
        // Note: This mirrors the same logic in WebKit policy handler
        bool shouldAllow = true;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            auto it = g_webviewMap.find(webview_id_);
            if (it != g_webviewMap.end() && it->second != nullptr) {
                // Forward to the navigation rules check method (defined later in this file)
                shouldAllow = checkNavigationRules(it->second, url);
            }
        }

        if (frame->IsMain() && observesBrowser(browser))
            lifecycle_.before(webview_id_, url, shouldAllow, is_redirect);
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
            webview_event_handler_(webview_id_, strdup("will-navigate"), strdup(eventData.c_str()));
        }

        traceCEFNavigation(webview_id_, shouldAllow ? "allow-navigation" : "deny-navigation", url);
        return !shouldAllow;  // Return true to cancel navigation
    }

    virtual CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        bool is_navigation,
        bool is_download,
        const CefString& request_initiator,
        bool& disable_default_handling) override {
        if (auto handler = resources.intercept(browser, frame, request, is_navigation,
                                                is_download, request_initiator, disable_default_handling))
            return handler;
        return this;
    }
    
    // Response filter for preload script injection (Mac-style clean approach)
    virtual CefRefPtr<CefResponseFilter> GetResourceResponseFilter(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        CefRefPtr<CefResponse> response) override {
        
        // Only inject scripts into HTML responses in main frame
        if (frame->IsMain() && 
            response->GetMimeType().ToString().find("html") != std::string::npos) {
            
            std::string combined_script = GetCombinedScript();
            if (!combined_script.empty()) {
                return new ElectrobunResponseFilter(electrobun_script_, custom_script_);
            }
        }
        return nullptr;
    }


    void OnLoadStart(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     TransitionType transition_type) override {
        if (frame->IsMain()) resources.commit(browser, frame);
        if (frame->IsMain() && (webview_event_handler_ || lifecycle::hasHandler())) {
            std::string url = frame->GetURL().ToString();
            traceCEFNavigation(webview_id_, "load-start", url);
            if (observesBrowser(browser) && !resources.ignoreBootstrap(url))
                lifecycle_.commit(webview_id_, url);
            if (webview_event_handler_)
                webview_event_handler_(webview_id_, strdup("did-commit-navigation"), strdup(url.c_str()));
        }
        if (frame->IsMain() && !owner_detached_.load() && load_commit_callback_) {
            load_commit_callback_();
        }
    }

    void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                  CefRefPtr<CefFrame> frame,
                  int httpStatusCode) override {
        if (frame->IsMain() && (webview_event_handler_ || lifecycle::hasHandler())) {
            std::string url = frame->GetURL().ToString();
            traceCEFNavigation(webview_id_, "load-end", url, httpStatusCode);
            if (observesBrowser(browser)) lifecycle_.finish(webview_id_, url, httpStatusCode);
            if (webview_event_handler_)
                webview_event_handler_(webview_id_, strdup("did-navigate"), strdup(url.c_str()));
        }
        
        // Call load end callback for deferred operations (like transparency)
        if (frame->IsMain() && !owner_detached_.load() && load_end_callback_) {
            load_end_callback_();
        }
        
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode, const CefString& errorText,
                     const CefString& failedUrl) override {
        if (frame->IsMain()) {
            const auto url = failedUrl.ToString();
            if (observesBrowser(browser)) resources.revoke();
            if (observesBrowser(browser))
                lifecycle_.fail(webview_id_, url, static_cast<int>(errorCode), errorCode == ERR_ABORTED);
            traceCEFNavigation(webview_id_, "load-error",
                               url + " " + errorText.ToString(),
                               static_cast<int>(errorCode));
        }
    }

    void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                   TerminationStatus status, int errorCode,
                                   const CefString& errorString) override {
        if (observesBrowser(browser)) {
            resources.revoke();
            const char* reason = status == TS_PROCESS_OOM ? "memory-limit" :
                status == TS_PROCESS_WAS_KILLED ? "killed" :
                status == TS_PROCESS_CRASHED ? "crashed" : "terminated";
            lifecycle_.rendererGone(webview_id_, errorCode ? errorCode : static_cast<int>(status), reason);
        }
        traceCEFNavigation(webview_id_, "renderer-terminated",
                           "status=" + std::to_string(static_cast<int>(status)) +
                           " " + errorString.ToString(), errorCode);
    }

    // Context menu handler with DevTools option
    void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            CefRefPtr<CefMenuModel> model) override {
        printf("CEF: Creating context menu with DevTools options\n");
        
        // Don't clear the default menu - let CEF show its default items
        // model->Clear();
        
        // Add DevTools option to existing menu
        if (model->GetCount() > 0) {
            model->AddSeparator();
        }
        model->AddItem(26501, "Inspect Element");
        model->AddItem(26502, "Open DevTools");
        
        printf("CEF: Context menu now has %zu items\n", model->GetCount());
    }
    
    // Handle context menu display
    bool RunContextMenu(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       CefRefPtr<CefContextMenuParams> params,
                       CefRefPtr<CefMenuModel> model,
                       CefRefPtr<CefRunContextMenuCallback> callback) override {
        printf("CEF: RunContextMenu called - using CEF's default implementation\n");
        
        // Return false to let CEF handle the context menu with its native implementation
        // CEF will create its own X11 window for the menu that works properly
        return false;
    }
    
    // Handle context menu commands
    bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                             CefRefPtr<CefFrame> frame,
                             CefRefPtr<CefContextMenuParams> params,
                             int command_id,
                             EventFlags event_flags) override {
        printf("CEF: Context menu command selected: %d\n", command_id);
        
        switch (command_id) {
            case 26501: // Inspect Element
            case 26502: // Open DevTools
                printf("CEF: Opening DevTools...\n");
                {
                    CefWindowInfo devToolsInfo;
                    devToolsInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
                    browser->GetHost()->ShowDevTools(devToolsInfo, this, CefBrowserSettings(), CefPoint());
                }
                return true;
                
            case 26503: // Reload
                printf("CEF: Reloading page...\n");
                browser->Reload();
                return true;
                
            case 26504: // View Source
                printf("CEF: Viewing source...\n");
                frame->ViewSource();
                return true;
                
            default:
                return false;
        }
    }
    
    // Handle keyboard shortcuts (F12 for DevTools)
    bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser,
                       const CefKeyEvent& event,
                       CefEventHandle os_event,
                       bool* is_keyboard_shortcut) override {
        if (event.type == KEYEVENT_KEYDOWN && event.windows_key_code == 123) { // F12 key
            printf("CEF: F12 pressed - opening DevTools\n");
            {
                CefWindowInfo devToolsInfo;
                devToolsInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
                browser->GetHost()->ShowDevTools(devToolsInfo, this, CefBrowserSettings(), CefPoint());
            }
            return true; // Consume the event
        }
        return false;
    }

    // CefLifeSpanHandler methods
    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      int popup_id,
                      const CefString& target_url,
                      const CefString& target_frame_name,
                      CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                      bool user_gesture,
                      const CefPopupFeatures& popupFeatures,
                      CefWindowInfo& windowInfo,
                      CefRefPtr<CefClient>& client,
                      CefBrowserSettings& settings,
                      CefRefPtr<CefDictionaryValue>& extra_info,
                      bool* no_javascript_access) override {
        if (webview_event_handler_) {
            const auto data = popupEventData(target_url.ToString(), user_gesture);
            webview_event_handler_(webview_id_, strdup("new-window-open"), strdup(data.c_str()));
        }
        // Report the request without allowing unmanaged top-level windows.
        return true;  // Return true to cancel the popup
    }
    
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        traceCEFNavigation(webview_id_, "browser-created", "");
        
        // Set the browser reference
        resources.attach(browser);
        SetBrowser(browser);
        ResolveInitialBrowserCreationPending();

        // Keep a strong reference until OnBeforeClose. A view may already have
        // been removed from g_webviewMap while its close is still in flight.
        {
            std::lock_guard<std::mutex> lock(g_liveCefBrowsersMutex);
            g_liveCefBrowsers[browser->GetIdentifier()] = browser;
        }
        
        // Register browser ID → webviewId so scheme handlers can look up content
        {
            std::lock_guard<std::mutex> lock(g_browserIdToWebviewIdMutex);
            g_browserIdToWebviewId[browser->GetIdentifier()] = webview_id_;
        }
        
        // A view can be removed before asynchronous browser creation finishes.
        // In that case the client owns the only safe reference and must close
        // the new browser instead of leaving it orphaned.
        if (g_shuttingDown.load() || owner_detached_.load()) {
            browser->GetHost()->CloseBrowser(g_shuttingDown.load());
            return;
        }

        // Schedule rapid interval to trigger OOPIF positioning
        // Runs every 5ms for up to 1 second to ensure OOPIFs are positioned correctly
        struct LayoutIntervalData {
            CefRefPtr<ElectrobunClient> owner;
            CefRefPtr<CefBrowser> browser;
            Display* display;
            gint64 start_time;
        };

        CancelLayoutInterval();
        auto* interval_data = new LayoutIntervalData{
            this,
            browser,
            parent_display_.get(),
            g_get_monotonic_time(), // microseconds since arbitrary point
        };

        layout_interval_source_id_ = g_timeout_add_full(
            G_PRIORITY_DEFAULT,
            5,
            [](gpointer data) -> gboolean {
            auto* lid = static_cast<LayoutIntervalData*>(data);

            const auto finish = [lid]() {
                if (lid->owner) {
                    lid->owner->layout_interval_source_id_ = 0;
                }
                return G_SOURCE_REMOVE;
            };

            // Check if 1 second has elapsed
            gint64 elapsed = g_get_monotonic_time() - lid->start_time;
            if (elapsed > 1000000) { // 1 second in microseconds
                return finish();
            }

            if (g_shuttingDown.load() || !lid->owner ||
                lid->owner->owner_detached_.load()) {
                return finish();
            }

            if (lid->browser) {
                CefWindowHandle cefWindow = lid->browser->GetHost()->GetWindowHandle();
                
                if (cefWindow && cefWindow != 0x1) {
                    
                    
                    // Get window dimensions for mouse event coordinates
                    Display* display = lid->display;
                    XWindowAttributes attrs;
                    if (display && XGetWindowAttributes(display, (Window)cefWindow, &attrs) != 0) {
                        // Send mouse move event to trigger layout recalculation
                        CefMouseEvent moveEvent;
                        moveEvent.x = attrs.width / 2;
                        moveEvent.y = attrs.height / 2;
                        lid->browser->GetHost()->SendMouseMoveEvent(moveEvent, false);
                        
                        // Send minimal scroll event
                        CefMouseEvent scrollEvent;
                        scrollEvent.x = attrs.width / 2;
                        scrollEvent.y = attrs.height / 2;
                        lid->browser->GetHost()->SendMouseWheelEvent(scrollEvent, 0, 1);
                        lid->browser->GetHost()->SendMouseWheelEvent(scrollEvent, 0, -1);
                    }
                    
                }
            }

            return G_SOURCE_CONTINUE; // Continue interval
        }, interval_data, [](gpointer data) {
            delete static_cast<LayoutIntervalData*>(data);
        });
        
        // The CEF browser window is now fully created
        CefWindowHandle cefWindow = browser->GetHost()->GetWindowHandle();
        
        // printf("CEF: [BROWSER_CREATED] Browser created, window handle: 0x%lx\n", (unsigned long)cefWindow);
        
        // Validate the CEF window handle and ensure proper parenting
        if (cefWindow) {
            Display* display = parent_display_.get();
            if (!display) {
                fprintf(stderr, "CEF: parent X11 Display is unavailable\n");
            } else {
            
            // Try to get window attributes to validate the handle
            XWindowAttributes attrs;
            int result = XGetWindowAttributes(display, (Window)cefWindow, &attrs);
            
            // Ensure the CEF window is properly parented to the main window
            if (parent_window_handle_) {
                if (cefWindow != 0x1 && result != 0) {
                    XReparentWindow(display, cefWindow, parent_window_handle_, 0, 0);
                    XMapRaised(display, cefWindow);
                    XFlush(display);
                } else {
                    // printf("CEF: [BROWSER_CREATED] Skipping reparenting due to invalid window handle\n");
                }
            } else {
                printf("CEF: [BROWSER_CREATED] No parent window handle set\n");
            }
                
                // Get window geometry to verify positioning
                XWindowAttributes parent_attrs, cef_attrs;
                if (XGetWindowAttributes(display, parent_window_handle_, &parent_attrs) &&
                    XGetWindowAttributes(display, cefWindow, &cef_attrs)) {
                    
                }
                            
            XWindowAttributes tree_attrs;
            if (XGetWindowAttributes(display, cefWindow, &tree_attrs) == 0) {
                Window root, parent;
                Window* children;
                unsigned int nchildren;
                
                // Get the root window
                Window rootWindow = DefaultRootWindow(display);
                if (XQueryTree(display, rootWindow, &root, &parent, &children, &nchildren) != 0) {
                    for (unsigned int i = 0; i < nchildren; i++) {
                        XWindowAttributes childAttrs;
                        if (XGetWindowAttributes(display, children[i], &childAttrs) != 0) {
                            // printf("CEF: Valid window found: 0x%lx (decimal: %lu)\n", 
                            //        (unsigned long)children[i], (unsigned long)children[i]);
                        }
                    }
                    XFree(children);
                }
            } else {
                       
                // Try positioning callback if window is ready
                if (!owner_detached_.load() && positioning_callback_) {
                    positioning_callback_();
                }
            }
            }
        }

        // Reparenting above resets child coordinates to 0,0. Notify the owning
        // view only after that step so its final WM/DPI-aware bounds win.
        if (!owner_detached_.load() && browser_created_callback_) {
            browser_created_callback_(browser);
        }
    }

    // Critical: Handle browser cleanup to prevent use-after-free
    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        if (observesBrowser(browser)) resources.revoke();
        traceCEFNavigation(webview_id_, "browser-close", "");
        navigation_.cancel();
        printf("CEF: OnBeforeClose called for browser %d\n", browser->GetIdentifier());
        CancelLayoutInterval();

        // This is the shutdown barrier: only after this erase may the main
        // loop observe that every CEF browser has finished closing.
        {
            std::lock_guard<std::mutex> lock(g_liveCefBrowsersMutex);
            g_liveCefBrowsers.erase(browser->GetIdentifier());
        }
        
        // Remove browser ID → webviewId mapping
        {
            std::lock_guard<std::mutex> lock(g_browserIdToWebviewIdMutex);
            g_browserIdToWebviewId.erase(browser->GetIdentifier());
        }
        
        // Clear browser reference to prevent use-after-free
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        
        if (browser_ && browser_->IsSame(browser)) {
            browser_ = nullptr;
            
            // Notify parent webview to clear its browser reference too
            if (!owner_detached_.load() && browser_close_callback_) {
                browser_close_callback_();
            }
        }
    }

    // Try using OnLoadingStateChange to detect when CEF is fully ready
    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
        if (owner_detached_.load()) return;
        if (!isLoading) {
            // Notify browser of resize when loading completes to ensure OOPIFs are positioned
            browser->GetHost()->WasResized();
            
            // Check if CEF window handle is valid now
            CefWindowHandle cefWindow = browser->GetHost()->GetWindowHandle();
            
            if (cefWindow) {
   
                
                Display* display = parent_display_.get();
                if (!display || owner_detached_.load()) return;
                XWindowAttributes attrs = {};
                int result = XGetWindowAttributes(display, cefWindow, &attrs);
                
                if (result == 0) {
                    printf("CEF: [LOADING_STATE] ERROR - Cannot get window attributes\n");
                } else {
                    
                    // Check window class hint
                    XClassHint class_hint;
                    if (XGetClassHint(display, cefWindow, &class_hint) != 0) {
                       
                        // Analyze toolkit based on class names
                        // if (class_hint.res_class) {
                        //     if (strstr(class_hint.res_class, "Gtk") || strstr(class_hint.res_class, "gtk")) {
                        //         // printf("CEF: TOOLKIT DETECTED: GTK (based on class name)\n");
                        //     } else if (strstr(class_hint.res_class, "Qt") || strstr(class_hint.res_class, "qt")) {
                        //         // printf("CEF: TOOLKIT DETECTED: Qt (based on class name)\n");
                        //     } else {
                        //         // printf("CEF: TOOLKIT: Likely native X11 (class: %s)\n", class_hint.res_class);
                        //     }
                        // }
                        
                        if (class_hint.res_class) XFree(class_hint.res_class);
                        if (class_hint.res_name) XFree(class_hint.res_name);
                    }
                    
                    // Check window manager name
                    char *wm_name = nullptr;
                    if (XFetchName(display, cefWindow, &wm_name) && wm_name) {
                        XFree(wm_name);
                    }
                    
                    // Check parent window
                    Window root, parent;
                    Window* children;
                    unsigned int nchildren;
                    if (XQueryTree(display, cefWindow, &root, &parent, &children, &nchildren) != 0) {
                        if (children) XFree(children);
                    }
                    
                    // Check window type
                    Atom actual_type;
                    int actual_format;
                    unsigned long nitems, bytes_after;
                    unsigned char* prop_data = nullptr;
                    Atom window_type_atom = XInternAtom(display, "_NET_WM_WINDOW_TYPE", False);
                    Atom atom_type = XInternAtom(display, "ATOM", False);
                    if (XGetWindowProperty(display, cefWindow, window_type_atom, 0, 1, False,
                                         atom_type, &actual_type, &actual_format, &nitems,
                                         &bytes_after, &prop_data) == Success && prop_data) {
                        Atom window_type = *(Atom*)prop_data;
                        char* type_name = XGetAtomName(display, window_type);
                        if (type_name) XFree(type_name);
                        XFree(prop_data);
                    }
                    // Additional toolkit detection via window properties
                    
                    // Check for GTK-specific properties
                    Atom gtk_atom = XInternAtom(display, "_GTK_THEME_VARIANT", True);
                    if (gtk_atom != None) {
                        unsigned char* gtk_data = nullptr;
                        if (XGetWindowProperty(display, cefWindow, gtk_atom, 0, 1, False,
                                             AnyPropertyType, &actual_type, &actual_format, &nitems,
                                             &bytes_after, &gtk_data) == Success && gtk_data) {
                            XFree(gtk_data);
                        }
                    }
                    
                    // Check for Qt-specific properties  
                    Atom qt_atom = XInternAtom(display, "_QT_SELECTION", True);
                    if (qt_atom != None) {
                        unsigned char* qt_data = nullptr;
                        if (XGetWindowProperty(display, cefWindow, qt_atom, 0, 1, False,
                                             AnyPropertyType, &actual_type, &actual_format, &nitems,
                                             &bytes_after, &qt_data) == Success && qt_data) {
                            XFree(qt_data);
                        }
                    }
                    
                    // if (attrs.all_event_masks & 0x400000) {
                    //     // printf("CEF: Event mask suggests modern toolkit (GTK3+ or Qt5+)\n");
                    // }
                }
            }
        }
    }

    // Handle process messages from render process
    virtual bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                        CefRefPtr<CefFrame> frame,
                                        CefProcessId source_process,
                                        CefRefPtr<CefProcessMessage> message) override {
        std::string messageName = message->GetName().ToString();
        std::string messageContent = message->GetArgumentList()->GetString(0).ToString();
        
        
        bool result = false;

        // eventBridge - event-only bridge (always process for all webviews, including sandboxed)
        if (messageName == "EventBridgeMessage") {
            event_bridge_handler_(webview_id_, messageContent.c_str());
            result = true;
        }
        // bunBridge and internalBridge - RPC bridges (only for non-sandboxed webviews)
        else if (!is_sandboxed_) {
            if (messageName == "BunBridgeMessage") {
                // printf("CEF: Forwarding BunBridgeMessage to handler\n");
                bun_bridge_handler_(webview_id_, messageContent.c_str());
                result = true;
            } else if (messageName == "internalMessage") {
                // printf("CEF: Forwarding internalMessage to handler\n");
                webview_tag_handler_(webview_id_, messageContent.c_str());
                result = true;
            }
        }
        
        return result;
    }
    
    // Permission Handler methods for CEF
    bool denyBootstrapPermission(CefRefPtr<CefBrowser> browser) const {
        if (owner_detached_.load() || g_shuttingDown.load()) return true;
        if (!is_sandboxed_) return false;
        auto main = browser ? browser->GetMainFrame() : nullptr;
        return !main || isBootstrapDocument(main->GetURL().ToString().c_str());
    }

    virtual bool OnRequestMediaAccessPermission(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString& requesting_origin,
        uint32_t requested_permissions,
        CefRefPtr<CefMediaAccessCallback> callback) override {
        if (electrobun::rejectNonDeviceMedia(requested_permissions, callback)) return true;
        if (denyBootstrapPermission(browser)) {
            callback->Cancel();
            return true;
        }
        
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
        
        // Create camera/microphone permission dialog
        std::string message = "This page wants to access your camera and/or microphone.\n\nDo you want to allow this?";
        std::string title = "Camera & Microphone Access";
        
        // Create permission dialog with custom buttons
        GtkWidget* dialog = gtk_dialog_new_with_buttons(
            title.c_str(),
            nullptr,
            GTK_DIALOG_MODAL,
            "Allow", GTK_RESPONSE_YES,
            "Block", GTK_RESPONSE_NO,
            nullptr
        );
        
        // Add message label
        GtkWidget* content_area = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
        GtkWidget* label = gtk_label_new(message.c_str());
        gtk_label_set_line_wrap(GTK_LABEL(label), TRUE);
        gtk_widget_set_margin_top(label, 10);
        gtk_widget_set_margin_bottom(label, 10);
        gtk_widget_set_margin_start(label, 10);
        gtk_widget_set_margin_end(label, 10);
        gtk_container_add(GTK_CONTAINER(content_area), label);
        gtk_widget_show_all(dialog);
        
        gtk_window_set_position(GTK_WINDOW(dialog), GTK_WIN_POS_CENTER);
        
        // Show dialog and get response
        gint response = gtk_dialog_run(GTK_DIALOG(dialog));
        gtk_widget_destroy(dialog);
        
        // Handle response and cache the decision
        if (response == GTK_RESPONSE_YES) {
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
    
    virtual bool OnShowPermissionPrompt(
        CefRefPtr<CefBrowser> browser,
        uint64_t prompt_id,
        const CefString& requesting_origin,
        uint32_t requested_permissions,
        CefRefPtr<CefPermissionPromptCallback> callback) override {
        if (electrobun::rejectCapturedSurfaceControl(requested_permissions, callback)) return true;
        if (denyBootstrapPermission(browser)) {
            callback->Continue(CEF_PERMISSION_RESULT_DENY);
            return true;
        }
        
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
        
        // Create permission dialog with custom buttons
        GtkWidget* dialog = gtk_dialog_new_with_buttons(
            title.c_str(),
            nullptr,
            GTK_DIALOG_MODAL,
            "Allow", GTK_RESPONSE_YES,
            "Block", GTK_RESPONSE_NO,
            nullptr
        );
        
        // Add message label
        GtkWidget* content_area = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
        GtkWidget* label = gtk_label_new(message.c_str());
        gtk_label_set_line_wrap(GTK_LABEL(label), TRUE);
        gtk_widget_set_margin_top(label, 10);
        gtk_widget_set_margin_bottom(label, 10);
        gtk_widget_set_margin_start(label, 10);
        gtk_widget_set_margin_end(label, 10);
        gtk_container_add(GTK_CONTAINER(content_area), label);
        gtk_widget_show_all(dialog);
        
        gtk_window_set_position(GTK_WINDOW(dialog), GTK_WIN_POS_CENTER);
        
        // Show dialog and get response
        gint response = gtk_dialog_run(GTK_DIALOG(dialog));
        gtk_widget_destroy(dialog);
        
        // Handle response and cache the decision
        if (response == GTK_RESPONSE_YES) {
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
    
    virtual void OnDismissPermissionPrompt(
        CefRefPtr<CefBrowser> browser,
        uint64_t prompt_id,
        cef_permission_request_result_t result) override {
        
        printf("CEF: Permission prompt dismissed with result %d\n", result);
        // Optional: Handle prompt dismissal if needed
    }
    
    // CefDialogHandler methods
    virtual bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                            FileDialogMode mode,
                            const CefString& title,
                            const CefString& default_file_path,
                            const std::vector<CefString>& accept_filters,
                            const std::vector<CefString>& accept_extensions,
                            const std::vector<CefString>& accept_descriptions,
                            CefRefPtr<CefFileDialogCallback> callback) override {
        
        printf("CEF Linux: File dialog requested - mode: %d\n", static_cast<int>(mode));
        
        // Run the file dialog using the desktop-native GTK portal integration.
        GtkFileChooserAction action = GTK_FILE_CHOOSER_ACTION_OPEN;
        const char* buttonText = "_Open";
        
        // Configure dialog based on mode
        switch (mode) {
            case FILE_DIALOG_OPEN:
                action = GTK_FILE_CHOOSER_ACTION_OPEN;
                buttonText = "_Open";
                break;
            case FILE_DIALOG_OPEN_MULTIPLE:
                action = GTK_FILE_CHOOSER_ACTION_OPEN;
                buttonText = "_Open";
                break;
            case FILE_DIALOG_OPEN_FOLDER:
                action = GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER;
                buttonText = "_Select";
                break;
            case FILE_DIALOG_SAVE:
                action = GTK_FILE_CHOOSER_ACTION_SAVE;
                buttonText = "_Save";
                break;
        }
        
        const std::string dialogTitle = title.empty() ? "Select File" : title.ToString();
        LinuxNativeFileDialog dialog(dialogTitle.c_str(), nullptr, action, buttonText);
        if (!dialog.valid()) {
            callback->Continue(std::vector<CefString>{});
            return true;
        }
        
        // Set multiple selection for OPEN_MULTIPLE mode
        if (mode == FILE_DIALOG_OPEN_MULTIPLE) {
            dialog.setSelectMultiple(true);
        }
        
        // Set default file path if provided
        if (!default_file_path.empty()) {
            std::string path = default_file_path.ToString();
            if (mode == FILE_DIALOG_SAVE) {
                // For save dialogs, set the filename
                dialog.setCurrentName(path.c_str());
            } else {
                // For open dialogs, set the folder
                dialog.setCurrentFolder(path.c_str());
            }
        }
        
        // Set file filters
        if (!accept_filters.empty()) {
            for (const auto& filter : accept_filters) {
                std::string filterStr = filter.ToString();
                
                GtkFileFilter* gtkFilter = gtk_file_filter_new();
                gtk_file_filter_set_name(gtkFilter, filterStr.c_str());
                
                // Handle common patterns
                if (filterStr == "*.*" || filterStr == "*") {
                    gtk_file_filter_add_pattern(gtkFilter, "*");
                } else if (filterStr.find("*.") == 0) {
                    gtk_file_filter_add_pattern(gtkFilter, filterStr.c_str());
                } else {
                    // Assume it's a file extension
                    std::string pattern = "*." + filterStr;
                    gtk_file_filter_add_pattern(gtkFilter, pattern.c_str());
                }
                
                dialog.addFilter(gtkFilter);
            }
            
            // Always add an "All files" filter
            GtkFileFilter* allFilter = gtk_file_filter_new();
            gtk_file_filter_set_name(allFilter, "All files");
            gtk_file_filter_add_pattern(allFilter, "*");
            dialog.addFilter(allFilter);
        }
        
        // Show the dialog
        gint response = dialog.run();
        
        std::vector<CefString> file_paths;
        if (response == GTK_RESPONSE_ACCEPT) {
            for (const auto& path : dialog.selectedPaths()) {
                file_paths.emplace_back(path);
            }
        }
        
        // Call the callback with results
        callback->Continue(file_paths);
        
        printf("CEF Linux: File dialog completed with %zu files selected\n", file_paths.size());
        return true; // We handled the dialog
    }

    // CefDownloadHandler methods
    bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefDownloadItem> download_item,
                          const CefString& suggested_name,
                          CefRefPtr<CefBeforeDownloadCallback> callback) override {
        printf("CEF Linux: OnBeforeDownload for %s\n", suggested_name.ToString().c_str());

        // Get the Downloads folder using GLib
        const gchar* downloadsDir = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
        if (!downloadsDir) {
            // Fallback to home directory + Downloads
            const gchar* homeDir = g_get_home_dir();
            if (homeDir) {
                gchar* fallbackDir = g_build_filename(homeDir, "Downloads", nullptr);
                downloadsDir = fallbackDir;
            }
        }

        if (downloadsDir) {
            std::string suggestedStr = suggested_name.ToString();
            gchar* destinationPath = g_build_filename(downloadsDir, suggestedStr.c_str(), nullptr);

            // Handle duplicate filenames
            gchar* basePath = g_strdup(destinationPath);
            gchar* extension = nullptr;
            gchar* dot = g_strrstr(basePath, ".");
            if (dot && dot != basePath) {
                // Check if dot is in filename (not in path)
                gchar* lastSlash = g_strrstr(basePath, "/");
                if (!lastSlash || dot > lastSlash) {
                    extension = g_strdup(dot);
                    *dot = '\0';
                }
            }

            int counter = 1;
            while (g_file_test(destinationPath, G_FILE_TEST_EXISTS)) {
                g_free(destinationPath);
                if (extension) {
                    destinationPath = g_strdup_printf("%s (%d)%s", basePath, counter, extension);
                } else {
                    destinationPath = g_strdup_printf("%s (%d)", basePath, counter);
                }
                counter++;
            }

            printf("CEF Linux: Downloading to %s\n", destinationPath);

            // Continue the download to the specified path without showing a dialog
            callback->Continue(destinationPath, false);

            g_free(basePath);
            g_free(extension);
            g_free(destinationPath);
        } else {
            printf("CEF Linux ERROR: Could not determine Downloads directory, using default behavior\n");
            callback->Continue("", false);
        }

        return true;  // We handled it
    }

    void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefDownloadItem> download_item,
                           CefRefPtr<CefDownloadItemCallback> callback) override {
        if (download_item->IsComplete()) {
            printf("CEF Linux: Download complete - %s\n", download_item->GetFullPath().ToString().c_str());
        } else if (download_item->IsCanceled()) {
            printf("CEF Linux: Download canceled\n");
        } else if (download_item->IsInProgress()) {
            int percent = download_item->GetPercentComplete();
            if (percent >= 0 && percent % 25 == 0) {  // Log at 0%, 25%, 50%, 75%, 100%
                printf("CEF Linux: Download progress %d%%\n", percent);
            }
        }
    }

    // CefRenderHandler methods for OSR (Off-Screen Rendering)
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        if (osr_enabled_) {
            rect.Set(0, 0, osr_width_, osr_height_);
            // printf("CEF OSR GetViewRect: returning %dx%d\n", osr_width_, osr_height_);
        } else {
            rect.Set(0, 0, 800, 600); // Default fallback
            // printf("CEF OSR GetViewRect: fallback 800x600\n");
        }
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override {
        std::lock_guard<std::mutex> lock(osr_state_mutex_);
        if (!osr_enabled_ || !display_ || !x11_window_ || type != PET_VIEW) {
            printf("CEF OSR OnPaint: skipping (enabled=%d, display=%p, window=%lu, type=%d)\n", 
                   osr_enabled_, display_, x11_window_, type);
            return;
        }
        

        // Convert BGRA to ARGB format for X11
        const uint32_t* src = static_cast<const uint32_t*>(buffer);
        std::vector<uint32_t> converted_buffer(width * height);
        
        for (int i = 0; i < width * height; i++) {
            uint32_t bgra = src[i];
            uint32_t b = (bgra >> 0) & 0xFF;
            uint32_t g = (bgra >> 8) & 0xFF;
            uint32_t r = (bgra >> 16) & 0xFF;
            uint32_t a = (bgra >> 24) & 0xFF;
            
            // Convert BGRA to ARGB
            converted_buffer[i] = (a << 24) | (r << 16) | (g << 8) | b;
        }
        
        WakeBufferedX11Input wake{display_};
        // Get window attributes to ensure we have the right visual
        XWindowAttributes win_attrs = {};
        if (!XGetWindowAttributes(display_, x11_window_, &win_attrs)) {
            return;
        }
        
        // Create XImage with the window's visual for proper transparency support
        XImage* image = XCreateImage(display_,
                                   win_attrs.visual,
                                   win_attrs.depth, // Use window's depth
                                   ZPixmap,
                                   0,
                                   reinterpret_cast<char*>(converted_buffer.data()),
                                   width,
                                   height,
                                   32, // bitmap_pad
                                   width * 4); // bytes_per_line
        
        if (image) {
            // Create a GC compatible with the window's visual
            GC gc = XCreateGC(display_, x11_window_, 0, nullptr);
            
            // Draw the image to the window
            XPutImage(display_, x11_window_, gc,
                     image, 0, 0, 0, 0, width, height);
            
            XFlush(display_);
            XFreeGC(display_, gc);
            
            // Clean up (don't free the data since it's from converted_buffer)
            image->data = nullptr;
            XDestroyImage(image);
            
            
        }
        
       
    }

private:
    IMPLEMENT_REFCOUNTING(ElectrobunClient);
    DISALLOW_COPY_AND_ASSIGN(ElectrobunClient);
};

// Initialize static debounce timestamp for ctrl+click handling
double ElectrobunClient::lastCtrlClickTime = 0;

static std::mutex g_osrClientsMutex;
static std::map<uint32_t, CefRefPtr<ElectrobunClient>> g_osrClientsByWindowId;

static void registerOSRClientForWindow(uint32_t windowId, CefRefPtr<ElectrobunClient> client) {
    if (!windowId) return;
    std::lock_guard<std::mutex> lock(g_osrClientsMutex);
    if (client) {
        g_osrClientsByWindowId[windowId] = client;
    } else {
        g_osrClientsByWindowId.erase(windowId);
    }
}

static CefRefPtr<ElectrobunClient> getOSRClientForWindow(uint32_t windowId) {
    std::lock_guard<std::mutex> lock(g_osrClientsMutex);
    auto it = g_osrClientsByWindowId.find(windowId);
    return it != g_osrClientsByWindowId.end() ? it->second : nullptr;
}

static int cefEventModifiersFromXState(unsigned int state) {
    int modifiers = EVENTFLAG_NONE;
    if (state & ShiftMask) modifiers |= EVENTFLAG_SHIFT_DOWN;
    if (state & ControlMask) modifiers |= EVENTFLAG_CONTROL_DOWN;
    if (state & Mod1Mask) modifiers |= EVENTFLAG_ALT_DOWN;
    if (state & Button1Mask) modifiers |= EVENTFLAG_LEFT_MOUSE_BUTTON;
    if (state & Button2Mask) modifiers |= EVENTFLAG_MIDDLE_MOUSE_BUTTON;
    if (state & Button3Mask) modifiers |= EVENTFLAG_RIGHT_MOUSE_BUTTON;
    return modifiers;
}

static int cefButtonModifier(unsigned int button) {
    if (button == Button1) return EVENTFLAG_LEFT_MOUSE_BUTTON;
    if (button == Button2) return EVENTFLAG_MIDDLE_MOUSE_BUTTON;
    if (button == Button3) return EVENTFLAG_RIGHT_MOUSE_BUTTON;
    return EVENTFLAG_NONE;
}

struct OSRClickState {
    Window window = 0;
    unsigned int button = 0;
    Time time = 0;
    int x = 0;
    int y = 0;
    int clickCount = 0;
};

static std::map<Window, OSRClickState> g_osrClickStates;

static int osrClickCountForEvent(Window window, const XButtonEvent& buttonEvent, bool pressed) {
    auto& state = g_osrClickStates[window];
    if (!pressed) {
        return std::max(1, state.clickCount);
    }

    const Time doubleClickMs = 500;
    bool sameButton = state.window == window && state.button == buttonEvent.button;
    bool closeInTime = state.time != 0 && buttonEvent.time >= state.time && (buttonEvent.time - state.time) <= doubleClickMs;
    bool closeInSpace = std::abs(buttonEvent.x - state.x) <= 4 && std::abs(buttonEvent.y - state.y) <= 4;

    int clickCount = (sameButton && closeInTime && closeInSpace) ? std::min(state.clickCount + 1, 3) : 1;
    state.window = window;
    state.button = buttonEvent.button;
    state.time = buttonEvent.time;
    state.x = buttonEvent.x;
    state.y = buttonEvent.y;
    state.clickCount = clickCount;
    return clickCount;
}

static void forwardX11EventToOSRClient(const XEvent& event, Display* display, Window window, CefRefPtr<ElectrobunClient> client) {
    if (!client) return;

    CefRefPtr<CefBrowser> browser;
    {
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        browser = client->GetBrowser();
    }
    if (!browser) return;

    auto host = browser->GetHost();

    switch (event.type) {
        case ButtonPress:
        case ButtonRelease: {
            CefMouseEvent mouse_event;
            mouse_event.x = event.xbutton.x;
            mouse_event.y = event.xbutton.y;
            mouse_event.modifiers = cefEventModifiersFromXState(event.xbutton.state);

            if (event.xbutton.button == Button4 || event.xbutton.button == Button5) {
                if (event.type == ButtonPress) {
                    int deltaY = event.xbutton.button == Button4 ? 120 : -120;
                    host->SendMouseWheelEvent(mouse_event, 0, deltaY);
                }
                break;
            }

            cef_mouse_button_type_t button_type = MBT_LEFT;
            if (event.xbutton.button == Button3) button_type = MBT_RIGHT;
            else if (event.xbutton.button == Button2) button_type = MBT_MIDDLE;

            bool mouseUp = event.type == ButtonRelease;
            if (!mouseUp) {
                mouse_event.modifiers |= cefButtonModifier(event.xbutton.button);
            }
            int clickCount = osrClickCountForEvent(window, event.xbutton, !mouseUp);
            host->SendMouseClickEvent(mouse_event, button_type, mouseUp, clickCount);
            break;
        }
        case MotionNotify: {
            CefMouseEvent mouse_event;
            mouse_event.x = event.xmotion.x;
            mouse_event.y = event.xmotion.y;
            mouse_event.modifiers = cefEventModifiersFromXState(event.xmotion.state);
            host->SendMouseMoveEvent(mouse_event, false);
            break;
        }
        case FocusIn:
        case FocusOut:
            host->SetFocus(event.type == FocusIn);
            break;
        case EnterNotify:
            host->SetFocus(true);
            if (display && window) {
                XSetInputFocus(display, window, RevertToParent, CurrentTime);
            }
            break;
        case Expose:
            host->Invalidate(PET_VIEW);
            break;
    }
}

// Initialize CEF for Linux
bool initializeCEF() {
    if (g_cefInitialized) return true;
    
    if (!isCEFAvailable()) {
        printf("CEF not available in app bundle\n");
        return false;
    }
    
    // CRITICAL: Call gtk_disable_setlocale before any CEF operations
    // CEF internally calls GTK initialization, so we must do this first
    gtk_disable_setlocale();
    
    // Get command line arguments
    int argc = 0;
    char** argv = nullptr;
    
    // Read /proc/self/cmdline for arguments
    FILE* cmdline = fopen("/proc/self/cmdline", "r");
    if (cmdline) {
        fseek(cmdline, 0, SEEK_END);
        long size = ftell(cmdline);
        fseek(cmdline, 0, SEEK_SET);
        
        char* buffer = (char*)malloc(size + 1);
        fread(buffer, 1, size, cmdline);
        buffer[size] = '\0';
        fclose(cmdline);
        
        // Count arguments
        for (long i = 0; i < size; i++) {
            if (buffer[i] == '\0') argc++;
        }
        
        argv = (char**)malloc(sizeof(char*) * argc);
        int argIndex = 0;
        char* start = buffer;
        
        for (long i = 0; i <= size; i++) {
            if (buffer[i] == '\0') {
                argv[argIndex++] = strdup(start);
                start = buffer + i + 1;
            }
        }
        free(buffer);
    }
    
    CefMainArgs main_args(argc, argv);
    g_app = new ElectrobunApp();

    // Read user-defined chromium flags from build.json
    std::string buildJsonPath = getExecutableDir() + "/../Resources/build.json";
    std::string buildJsonContent = electrobun::readFileToString(buildJsonPath);
    if (!buildJsonContent.empty()) {
        g_userChromiumFlags = electrobun::parseChromiumFlags(buildJsonContent);
    }

    CefSettings settings;
    settings.no_sandbox = true;
    settings.windowless_rendering_enabled = true;  // Required for OSR/transparent windows
    settings.log_severity = LOGSEVERITY_ERROR;  // Change to WARNING to see more CEF logs

    const auto remoteDebugging = electrobun::resolveRemoteDebugging(
        buildJsonContent,
        g_userChromiumFlags,
        getenv(electrobun::kRemoteDebuggingPortEnvironment));
    const int selectedPort = electrobun::selectRemoteDebuggingPort(
        remoteDebugging,
        IsPortAvailable);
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
    
    // Use centralized GTK initialization to ensure proper setlocale handling
    initializeGTK();
    
    // Set the resource directory to where CEF files are located
    std::string execDir = getExecutableDir();
    // Resources are in the same directory as the executable for Linux
    CefString(&settings.resources_dir_path) = execDir;
    CefString(&settings.locales_dir_path) = execDir + "/locales";
    
    // Match the helper name to the actual host executable (Cottontail or native main).
    CefString(&settings.browser_subprocess_path) =
        execDir + "/" + getExecutableBaseName() + " Helper";
    
    // Set cache path with identifier/channel structure (consistent with CLI and updater)
    // Use ~/.cache/identifier/channel/CEF
    char* home = getenv("HOME");
    if (home) {
        std::string basePath = std::string(home) + "/.cache";
        std::string cachePath = buildAppDataPath(basePath, g_electrobunIdentifier, g_electrobunChannel, "CEF");
        std::cout << "[CEF] Using path: " << cachePath << std::endl;

        // One-shot wipe if Electrobun's cache format version has been bumped
        // since the user's last launch. See cache_migration.h.
        electrobun::migrateCacheFolderIfNeeded(cachePath);

        CefString(&settings.root_cache_path) = cachePath;
    }
    
    // Set language
    CefString(&settings.accept_language_list) = "en-US,en";
    
    bool result = CefInitialize(main_args, settings, g_app.get(), nullptr);

    // Cleanup
    if (argv) {
        for (int i = 0; i < argc; i++) {
            free(argv[i]);
        }
        free(argv);
    }
    
    if (!result) {
        printf("CEF: [INIT] ERROR - CefInitialize failed\n");
        return false;
    } 
    
    g_cefInitialized = true;
    // printf("CEF initialized successfully\n");
    return true;
}

CefRefPtr<CefClient> create_default_handler() {
  class SimpleClient : public CefClient, public CefLifeSpanHandler {
  public:
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    void OnAfterCreated(CefRefPtr<CefBrowser>) override {}
    IMPLEMENT_REFCOUNTING(SimpleClient);
  };
  return new SimpleClient();
}


// AbstractView base class declaration
class AbstractView {
public:
    uint32_t webviewId;
    GtkWidget* widget = nullptr;
    bool isMousePassthroughEnabled = false;
    bool mirrorModeEnabled = false;
    bool fullSize = false;
    bool pendingStartTransparent = false;
    bool pendingStartPassthrough = false;
    bool isReceivingInput = true;
    bool isRemoved = false;  // Flag to prevent operations on removed webviews
    std::string maskJSON;
    GdkRectangle visualBounds = {};
    bool creationFailed = false;

    // Pending resize state (cross-thread)
    std::mutex pendingResizeMutex;
    std::atomic<uint64_t> pendingResizeGeneration{0};
    uint64_t appliedResizeGeneration = 0;
    bool hasPendingResize = false;
    LogicalRect pendingResizeFrame = {};
    std::string pendingResizeMasks;

    // Navigation rules for URL filtering
    std::vector<std::string> navigationRules;
    
    // Root directory for views:// protocol resolution
    std::string viewsRoot;

    AbstractView(uint32_t webviewId) : webviewId(webviewId) {}
    virtual ~AbstractView() {}

    void setNavigationRulesFromJSON(const char* rulesJson) {
        electrobun::setSerializedNavigationRules(navigationRules, rulesJson);
    }

    bool shouldAllowNavigationToURL(const std::string& url) {
        return electrobun::checkNavigationRulesForUrl(navigationRules, url);
    }
    
    // Pure virtual methods that must be implemented by derived classes
    virtual void loadURL(const char* urlString) = 0;
    virtual void loadHTML(const char* htmlString) = 0;
    virtual void focusPage() {}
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
    virtual void resize(const GdkRectangle& frame, const char* masksJson) = 0;
    virtual void resizeLogical(const LogicalRect& frame, const char* masksJson) {
        const GdkRectangle integerFrame = {
            static_cast<int>(frame.x),
            static_cast<int>(frame.y),
            static_cast<int>(frame.width),
            static_cast<int>(frame.height),
        };
        resize(integerFrame, masksJson);
    }
    virtual void applyVisualMask() = 0;
    virtual void removeMasks() = 0;
    virtual void toggleMirrorMode(bool enable) = 0;
    
    // Common methods with default implementation
    virtual void setTransparent(bool transparent) {}
    virtual void setPassthrough(bool enable) { isMousePassthroughEnabled = enable; }
    virtual void setHidden(bool hidden) {}

    // Find in page methods
    virtual void findInPage(const char* searchText, bool forward, bool matchCase) = 0;
    virtual void stopFindInPage() = 0;

    // Developer tools methods
    virtual void openDevTools() = 0;
    virtual void closeDevTools() = 0;
    virtual void toggleDevTools() = 0;

    void storePendingResize(const LogicalRect& frame, const char* masksJson) {
        std::lock_guard<std::mutex> lock(pendingResizeMutex);
        // A mask-only update must not overwrite a queued frame change.
        if (!hasPendingResize || frame.width != -1 || frame.height != -1)
            pendingResizeFrame = frame;
        pendingResizeMasks = masksJson ? masksJson : "";
        hasPendingResize = true;
        pendingResizeGeneration++;
    }

    bool consumePendingResize(LogicalRect& outFrame, std::string& outMasks) {
        std::lock_guard<std::mutex> lock(pendingResizeMutex);
        if (!hasPendingResize) return false;
        uint64_t gen = pendingResizeGeneration.load();
        if (gen == appliedResizeGeneration) return false;
        outFrame = pendingResizeFrame;
        outMasks = pendingResizeMasks;
        appliedResizeGeneration = gen;
        hasPendingResize = false;
        return true;
    }
};

// Pending resize queue (cross-thread)
static PendingResizeQueue g_pendingResizeQueue;
static std::atomic<bool> g_pendingResizeScheduled{false};

static void drainPendingResizes() {
    g_pendingResizeScheduled.store(false);
    auto items = g_pendingResizeQueue.drain();
    for (void* item : items) {
        AbstractView* view = static_cast<AbstractView*>(item);
        if (!view) continue;
        LogicalRect frame = {};
        std::string masks;
        if (view->consumePendingResize(frame, masks)) {
            if (frame.width == -1 && frame.height == -1) {
                view->maskJSON = masks;
                if (masks.empty() || masks == "[]") view->removeMasks();
                else view->applyVisualMask();
            } else {
                view->resizeLogical(frame, masks.c_str());
            }
        }
    }
}

static void schedulePendingResizeDrain() {
    if (g_pendingResizeScheduled.exchange(true)) return;
    g_idle_add([](gpointer) -> gboolean {
        drainPendingResizes();
        return G_SOURCE_REMOVE;
    }, nullptr);
}

// Helper function implementation - calls AbstractView's navigation rules method
bool checkNavigationRules(std::shared_ptr<AbstractView> view, const std::string& url) {
    return view->shouldAllowNavigationToURL(url);
}

static bool isWebKitAutomationRequested() {
    const char* value = getenv(kWebKitAutomationEnvironment);
    return value && strcmp(value, "1") == 0;
}

static void restoreWebKitAutomationInspectorServer() {
    if (!isWebKitAutomationRequested()) {
        return;
    }

    const char* server = getenv(kWebKitAutomationInspectorServerEnvironment);
    if (!server || server[0] == '\0') {
        return;
    }

    setenv("WEBKIT_INSPECTOR_SERVER", server, 1);
    unsetenv(kWebKitAutomationInspectorServerEnvironment);
    g_webKitAutomationInspectorServerRestored = true;
}

static void onWebKitAutomationContextDestroyed(gpointer, GObject*) {
    g_webKitAutomationContext = nullptr;
    g_webKitAutomationConfigured = false;
}

static bool selectWebKitAutomationContext(WebKitWebContext* context) {
    if (!context || !isWebKitAutomationRequested()) {
        return false;
    }

    if (!g_webKitAutomationContext) {
        g_webKitAutomationContext = context;
        g_object_weak_ref(
            G_OBJECT(context),
            onWebKitAutomationContextDestroyed,
            nullptr);
    }

    return context == g_webKitAutomationContext;
}

static WebKitWebView* onWebKitAutomationCreateWebView(
    WebKitAutomationSession*,
    gpointer) {
    if (!g_webKitAutomationTarget ||
        !webkit_web_view_is_controlled_by_automation(g_webKitAutomationTarget)) {
        fprintf(stderr, "ERROR: WebKitGTK automation has no controlled app view\n");
        return nullptr;
    }

    printf("[WebKit] W3C automation attached to the primary app view\n");
    fflush(stdout);
    return g_webKitAutomationTarget;
}

static void onWebKitAutomationStarted(
    WebKitWebContext*,
    WebKitAutomationSession* session,
    gpointer) {
    printf("[WebKit] W3C automation session requested\n");
    fflush(stdout);

    WebKitApplicationInfo* info = webkit_application_info_new();
    webkit_application_info_set_name(
        info,
        g_electrobunIdentifier.empty()
            ? "Electrobun"
            : g_electrobunIdentifier.c_str());
    webkit_automation_session_set_application_info(session, info);
    webkit_application_info_unref(info);

    g_signal_connect(
        session,
        "create-web-view",
        G_CALLBACK(onWebKitAutomationCreateWebView),
        nullptr);
}

static void configureWebKitAutomation(
    WebKitWebContext* context,
    WebKitWebView* target,
    bool isControlledByAutomation) {
    if (!isControlledByAutomation || context != g_webKitAutomationContext) {
        return;
    }

    if (!g_webKitAutomationTarget) {
        g_webKitAutomationTarget = target;
        g_object_add_weak_pointer(
            G_OBJECT(target),
            reinterpret_cast<gpointer*>(&g_webKitAutomationTarget));
    }

    if (g_webKitAutomationConfigured) {
        return;
    }

    g_signal_connect(
        context,
        "automation-started",
        G_CALLBACK(onWebKitAutomationStarted),
        nullptr);
    webkit_web_context_set_automation_allowed(context, TRUE);
    g_webKitAutomationConfigured =
        webkit_web_context_is_automation_allowed(context) == TRUE;

    // Give WebKitGTK's remote-inspector server one main-loop turn to consume
    // the endpoint, then hide it from JavaScriptCore VMs created later.
    if (g_webKitAutomationInspectorServerRestored) {
        g_webKitAutomationInspectorServerRestored = false;
        g_timeout_add(1000, [](gpointer) -> gboolean {
            unsetenv("WEBKIT_INSPECTOR_SERVER");
            return G_SOURCE_REMOVE;
        }, nullptr);
    }

    if (g_webKitAutomationConfigured) {
        printf("[WebKit] W3C automation enabled for the primary app view\n");
        fflush(stdout);
    } else {
        fprintf(stderr, "ERROR: WebKitGTK automation could not be enabled\n");
    }
}

// WebKitGTK implementation
static bool uiWebKitKeyboard(GtkWidget* page, bool request);

class WebKitWebViewImpl : public AbstractView {
public:
    GtkWidget* webview;
    WebKitUserContentManager* manager;
    DecideNavigationCallback navigationCallback;
    WebviewEventHandler eventHandler;
    HandlePostMessage eventBridgeHandler;
    HandlePostMessage bunBridgeHandler;
    HandlePostMessage internalBridgeHandler;
    bool isSandboxed;
    const std::string bridgeToken = createWebKitBridgeToken();
    std::string electrobunPreloadScript;
    std::string customPreloadScript;
    std::string partition;
    bool partitionContextReleased = false;
    std::atomic<bool> focusRetired{false};
    bool isTransparent = false;
    bool isHidden = false;
    
    // Navigation state tracking
    WebKitLifecycle lifecycle{webviewId};
    WebKitOutput output;
    WebKitNavigationGuard navigationGuard;
    bool lastNavigationWasBlocked = false;
    
    WebKitWebViewImpl(uint32_t webviewId,
                      GtkWidget* window,
                      const char* url,
                      double x, double y,
                      double width, double height,
                      bool autoResize,
                      const char* partitionIdentifier,
                      DecideNavigationCallback navigationCallback,
                      WebviewEventHandler webviewEventHandler,
                      HandlePostMessage eventBridgeHandler,
                      HandlePostMessage bunBridgeHandler,
                      HandlePostMessage internalBridgeHandler,
                      const char* electrobunPreloadScript,
                      const char* customPreloadScript,
                      bool sandbox,
                      bool startTransparent,
                      bool startPassthrough)
        : AbstractView(webviewId), navigationCallback(navigationCallback),
          eventHandler(webviewEventHandler), eventBridgeHandler(eventBridgeHandler),
          bunBridgeHandler(bunBridgeHandler),
          internalBridgeHandler(internalBridgeHandler), isSandboxed(sandbox),
          electrobunPreloadScript(electrobunPreloadScript ? electrobunPreloadScript : ""),
          customPreloadScript(customPreloadScript ? customPreloadScript : ""),
          partition(partitionIdentifier ? partitionIdentifier : "")
    {
        // Set initial state flags
        this->pendingStartTransparent = startTransparent;
        this->pendingStartPassthrough = startPassthrough;

        // This is the first WebKitGTK API path used during app webview
        // construction. Restore WebKitWebDriver's endpoint here: the main JSC
        // runtime is already initialized, while WebKit has not initialized yet.
        restoreWebKitAutomationInspectorServer();
        
        // Create the user content controller and manager
        manager = webkit_user_content_manager_new();
        if (!manager) {
            fprintf(stderr, "ERROR: Failed to create WebKit user content manager\n");
            throw std::runtime_error("Failed to create WebKit user content manager");
        }
        
        // Create WebKit settings
        WebKitSettings* settings = webkit_settings_new();
        if (!settings) {
            fprintf(stderr, "ERROR: Failed to create WebKit settings\n");
            throw std::runtime_error("Failed to create WebKit settings");
        }
        webkit_settings_set_enable_developer_extras(settings, TRUE);
        webkit_settings_set_enable_javascript(settings, TRUE);
        webkit_settings_set_javascript_can_access_clipboard(settings, FALSE);
        webkit_settings_set_javascript_can_open_windows_automatically(settings, TRUE);
        webkit_settings_set_enable_back_forward_navigation_gestures(settings, TRUE);
        webkit_settings_set_enable_smooth_scrolling(settings, TRUE);

        // WebKitGTK's accelerated backing store disappears when a positioned
        // view is partially outside its toplevel. Software compositing keeps
        // the full view allocation while its GTK ancestors clip it correctly.
        if (!autoResize) {
            webkit_settings_set_hardware_acceleration_policy(
                settings,
                WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER);
        }
        
        // Enable media stream and WebRTC for camera/microphone access
        webkit_settings_set_enable_media_stream(settings, TRUE);
        webkit_settings_set_enable_webrtc(settings, TRUE);
        webkit_settings_set_enable_media(settings, TRUE);
        
        // Try to improve offscreen rendering without breaking stability
        // webkit_settings_set_enable_accelerated_2d_canvas is deprecated - removed

        // Get or create shared context for this partition
        WebKitWebContext* context = getContextForPartition(partition.empty() ? nullptr : partition.c_str());
        const bool isControlledByAutomation = selectWebKitAutomationContext(context);

        // Create webview with context and user content manager
        webview = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW,
            "web-context", context,
            "user-content-manager", manager,
            "settings", settings,
            "is-controlled-by-automation", isControlledByAutomation ? TRUE : FALSE,
            NULL));
        if (!webview) {
            fprintf(stderr, "ERROR: Failed to create WebKit webview\n");
            throw std::runtime_error("Failed to create WebKit webview");
        }
        // Destroying the parent window destroys and finalizes this widget
        // without going through remove(). The weak pointer clears `webview`
        // when that happens so no later call touches a freed widget.
        g_object_add_weak_pointer(G_OBJECT(webview), reinterpret_cast<gpointer*>(&webview));
        g_object_set_data(
            G_OBJECT(webview),
            kWebviewIdDataKey,
            GUINT_TO_POINTER(webviewId));

        // Connect the session only after the controlled target exists. This
        // prevents WebKitWebDriver from requesting a browsing context during
        // the small gap between enabling the context and constructing the view.
        configureWebKitAutomation(
            context,
            WEBKIT_WEB_VIEW(webview),
            isControlledByAutomation);

        // A GTK size request is a minimum, not a one-time allocation. Full-size
        // host views fill their container through expand/fill, while positioned
        // child views still need their explicit initial allocation.
        gtk_widget_set_size_request(
            webview,
            autoResize ? -1 : (int)width,
            autoResize ? -1 : (int)height
        );
        
        // Check if parent window is transparent and apply transparency to webview
        GtkWidget* toplevel = gtk_widget_get_toplevel(window);
        if (GTK_IS_WINDOW(toplevel)) {
            // Check if window has RGBA visual (transparent)
            GdkScreen* screen = gtk_window_get_screen(GTK_WINDOW(toplevel));
            GdkVisual* visual = gtk_widget_get_visual(toplevel);
            if (visual && gdk_screen_get_rgba_visual(screen) == visual) {
                // Window is transparent, make webview transparent too
                GdkRGBA transparent_color = {0.0, 0.0, 0.0, 0.0};
                webkit_web_view_set_background_color(WEBKIT_WEB_VIEW(webview), &transparent_color);
                printf("GTK WebKit: Applied transparent background to webview\n");
            }
        }
        
        // Console forwarding intentionally includes child frames and does not
        // grant access to host RPC or application events.
        if (shouldForwardWebviewConsole(g_electrobunChannel)) {
            g_signal_connect(manager, "script-message-received::electrobunConsole",
                           G_CALLBACK(onConsoleMessage), this);
            webkit_user_content_manager_register_script_message_handler(manager, "electrobunConsole");
        }
        
        // Set up message handlers

        // eventBridge - event-only bridge (always set up for all webviews, including sandboxed)
        if (eventBridgeHandler) {
            g_signal_connect(manager, "script-message-received::eventBridge",
                           G_CALLBACK(onEventBridgeMessage), this);
            webkit_user_content_manager_register_script_message_handler(manager, "eventBridge");
        }

        // hostBridge/bunBridge aliases and internalBridge - RPC bridges (only for non-sandboxed webviews)
        if (!isSandboxed) {
            if (bunBridgeHandler) {
                g_signal_connect(manager, "script-message-received::hostBridge",
                               G_CALLBACK(onBunBridgeMessage), this);
                webkit_user_content_manager_register_script_message_handler(manager, "hostBridge");
                g_signal_connect(manager, "script-message-received::bunBridge",
                               G_CALLBACK(onBunBridgeMessage), this);
                webkit_user_content_manager_register_script_message_handler(manager, "bunBridge");
            }

            if (internalBridgeHandler) {
                g_signal_connect(manager, "script-message-received::internalBridge",
                               G_CALLBACK(onInternalBridgeMessage), this);
                webkit_user_content_manager_register_script_message_handler(manager, "internalBridge");
            }
        }

        installPreloadScripts();
        
        // Connect navigation decision handler for both navigation callbacks AND navigation rules
        g_signal_connect(webview, "decide-policy", G_CALLBACK(onDecidePolicy), this);
        output.watch(WEBKIT_WEB_VIEW(webview));
        lifecycle.watch(WEBKIT_WEB_VIEW(webview));
        
        // Page focus is native GTK state, independent of the page's JS bridges.
        electrobun::WebKitFocus::watch(webview, webviewId,
            eventHandler ? onKeyboardFocus : nullptr, uiWebKitKeyboard);
        // Set up event handlers
        if (eventHandler) {
            g_signal_connect(webview, "load-changed", G_CALLBACK(onLoadChanged), this);
            g_signal_connect(webview, "load-failed", G_CALLBACK(onLoadFailed), this);
        }
        
        // Enable context menu (right-click menu)
        g_signal_connect(webview, "context-menu", G_CALLBACK(onContextMenu), this);
        
        // Debug scroll events
        g_signal_connect(webview, "scroll-event", G_CALLBACK(onScrollEvent), this);
        
        // Handle permission requests for getUserMedia
        g_signal_connect(webview, "permission-request", G_CALLBACK(onPermissionRequest), this);
        
        // Handle file chooser requests for <input type="file">
        g_signal_connect(webview, "run-file-chooser", G_CALLBACK(onRunFileChooser), this);

        WebKitDownloads::watch(WEBKIT_WEB_VIEW(webview), webviewId, onDownloadStarted);

        // Note: Removed visibility override for stability
        
        this->widget = webview;
        
        // Ensure webview is visible for rendering
        gtk_widget_set_visible(webview, TRUE);
        
        // Widget will be realized after it's added to a container in addWebview()
        
        // Apply initial transparency if requested
        if (this->pendingStartTransparent) {
            this->setTransparent(true);
            this->pendingStartTransparent = false;
        }
        
        // Apply initial passthrough if requested
        if (this->pendingStartPassthrough) {
            this->setPassthrough(true);
            this->pendingStartPassthrough = false;
        }
        
        // Load URL if provided
        if (url && strlen(url) > 0) {
            loadURL(url);
        }
    }
    
    ~WebKitWebViewImpl() {
        releasePartitionContextIfNeeded();
        if (webview) {
            output.detach(WEBKIT_WEB_VIEW(webview));
            WebKitDownloads::block(WEBKIT_WEB_VIEW(webview));
            lifecycle.retire(WEBKIT_WEB_VIEW(webview));
            g_signal_handlers_disconnect_by_data(webview, this);
            g_object_remove_weak_pointer(G_OBJECT(webview), reinterpret_cast<gpointer*>(&webview));
            webview = nullptr;
        }

        // Don't destroy widgets here - they should be destroyed in remove()
        // Just clean up the manager
        if (manager) {
            g_object_unref(manager);
        }
    }

    void releasePartitionContextIfNeeded() {
        if (partitionContextReleased) {
            return;
        }

        partitionContextReleased = true;
        releaseContextForPartition(partition);
    }

    void applyVisibilityState() {
        if (!webview) {
            return;
        }

        GtkWidget* wrapper = (GtkWidget*)g_object_get_data(G_OBJECT(webview), "wrapper");
        bool shouldShow = !isTransparent && !isHidden;

        if (shouldShow) {
            if (wrapper) {
                gtk_widget_show(wrapper);
            }
            gtk_widget_show(webview);
        } else {
            gtk_widget_hide(webview);
            if (wrapper) {
                gtk_widget_hide(wrapper);
            }
        }
    }
    
    void loadURL(const char* urlString) override {
        if (webview && urlString) {
            if (!navigationGuard.allows(webviewId, urlString, navigationRules)) {
                lifecycle::emit(webviewId, lifecycle::blocked, urlString, 0, "policy");
                return;
            }
            navigationGuard.noteLoad(urlString);
            webkit_web_view_load_uri(WEBKIT_WEB_VIEW(webview), urlString);
        } else {
            fprintf(stderr, "ERROR: Cannot load URL - webview=%p, urlString=%s\n", webview, urlString ? urlString : "NULL");
        }
    }
    
    void loadHTML(const char* htmlString) override {
        if (webview && htmlString) {
            // load_html may bypass navigation policy callbacks altogether.
            if (navigationGuard.installed()) {
                lifecycle::emit(webviewId, lifecycle::blocked, nullptr, 0, "policy");
                return;
            }
            navigationGuard.noteHtmlLoad();
            webkit_web_view_load_html(WEBKIT_WEB_VIEW(webview), htmlString, nullptr);
        } else {
            fprintf(stderr, "ERROR: Cannot load HTML - webview=%p, htmlString=%s\n", webview, htmlString ? htmlString : "NULL");
        }
    }
    
    void focusPage() override {
        if (webview && !focusRetired.load()) electrobun::WebKitFocus::focusPage(webview);
    }

    void goBack() override {
        if (webview) {
            webkit_web_view_go_back(WEBKIT_WEB_VIEW(webview));
        }
    }
    
    void goForward() override {
        if (webview) {
            webkit_web_view_go_forward(WEBKIT_WEB_VIEW(webview));
        }
    }
    
    void reload() override {
        if (webview) {
            webkit_web_view_reload(WEBKIT_WEB_VIEW(webview));
        }
    }
    
    void remove() override {
        // Remove from global webview map first
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            const auto it = g_webviewMap.find(webviewId);
            if (it != g_webviewMap.end() && it->second.get() == this) {
                webviewHTML.retire(webviewId, this);
                g_webviewMap.erase(it);
            }
        }
        
        // Mark as removed to prevent further operations
        isRemoved = true;
        
        if (webview) {
            // Non-null means still alive (weak pointer). Stop tracking it and
            // hold a reference until the deferred destroy below.
            // Remove the entire positioned layer. Leaving the GtkFixed alive
            // also leaves its native shape intercepting input above siblings.
            auto* wrapper = static_cast<GtkWidget*>(g_object_get_data(G_OBJECT(webview), "wrapper"));
            GtkWidget* widget_to_destroy = wrapper && wrapper == gtk_widget_get_parent(webview)
                ? wrapper : webview;
            output.detach(WEBKIT_WEB_VIEW(webview));
            WebKitDownloads::block(WEBKIT_WEB_VIEW(webview));
            lifecycle.retire(WEBKIT_WEB_VIEW(webview));
            g_signal_handlers_disconnect_by_data(webview, this);
            g_object_remove_weak_pointer(G_OBJECT(webview), reinterpret_cast<gpointer*>(&webview));
            webview = nullptr;  // Clear our reference immediately
            
            // The parent window may still destroy this widget before the idle
            // callback runs; the reference keeps its memory valid until then.
            g_object_ref(widget_to_destroy);
            g_idle_add([](gpointer data) -> gboolean {
                GtkWidget* widget = static_cast<GtkWidget*>(data);

                // Only try to unparent if the widget still has a live parent.
                GtkWidget* parent = gtk_widget_get_parent(widget);
                if (parent && GTK_IS_CONTAINER(parent)) {
                    gtk_container_remove(GTK_CONTAINER(parent), widget);
                }

                // Idempotent if the parent's teardown already destroyed it.
                gtk_widget_destroy(widget);
                g_object_unref(widget);

                return G_SOURCE_REMOVE;
            }, widget_to_destroy);
        }

        releasePartitionContextIfNeeded();
        
    }
    
    bool canGoBack() override {
        if (webview) {
            return webkit_web_view_can_go_back(WEBKIT_WEB_VIEW(webview));
        }
        return false;
    }
    
    bool canGoForward() override {
        if (webview) {
            return webkit_web_view_can_go_forward(WEBKIT_WEB_VIEW(webview));
        }
        return false;
    }
    
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {
        if (webview && jsString) {
            webkit_web_view_evaluate_javascript(WEBKIT_WEB_VIEW(webview), jsString, -1, nullptr, nullptr, nullptr, nullptr, nullptr);
        }
    }
    
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {
        // TODO: Implement async JavaScript with completion handler
        evaluateJavaScriptWithNoCompletion(jsString);
    }
    
    void addPreloadScriptToWebView(const char* jsString) override {
        if (manager && jsString) {
            WebKitUserScript* script = webkit_user_script_new(jsString, 
                                                            WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                            WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                                                            nullptr, nullptr);
            webkit_user_content_manager_add_script(manager, script);
            webkit_user_script_unref(script);
        }
    }
    
    void installPreloadScripts() {
        if (shouldForwardWebviewConsole(g_electrobunChannel)) {
            WebKitUserScript* script = webkit_user_script_new(
                webviewConsoleForwardingScript(),
                WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
                WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                nullptr, nullptr);
            webkit_user_content_manager_add_script(manager, script);
            webkit_user_script_unref(script);
        }
        // Install before both preloads so the core's bridge aliases resolve to
        // authenticated wrappers. Keep the token in their closure, not a global.
        addPreloadScriptToWebView(webKitBridgeBootstrap(bridgeToken).c_str());
        if (!electrobunPreloadScript.empty()) {
            addPreloadScriptToWebView(electrobunPreloadScript.c_str());
        }
        if (!customPreloadScript.empty()) {
            addPreloadScriptToWebView(customPreloadScript.c_str());
        }
    }

    void updateCustomPreloadScript(const char* jsString) override {
        customPreloadScript = jsString ? jsString : "";
        if (manager) {
            webkit_user_content_manager_remove_all_scripts(manager);
            installPreloadScripts();
        }
    }
    
    void resize(const GdkRectangle& frame, const char* masksJson) override {
        if (webview) {
            // Check if this webview has a wrapper (OOPIF case)
            GtkWidget* wrapper = (GtkWidget*)g_object_get_data(G_OBJECT(webview), "wrapper");

            if (fullSize) {
                // Full-size views receive their allocation from GTK. Keeping
                // the request unset avoids turning every grow into a new
                // minimum window size.
                gtk_widget_set_size_request(webview, -1, -1);
            } else {
                // Positioned child views need an explicit widget allocation.
                gtk_widget_set_size_request(webview, frame.width, frame.height);
            }

            if (wrapper) {
                // For negative positions (scrolled out of view), we need to use
                // gtk_widget_set_margin_* with clamped values and offset the webview inside
                int clampedX = MAX(0, frame.x);
                int clampedY = MAX(0, frame.y);
                int offsetX = frame.x - clampedX;  // Will be negative if frame.x < 0
                int offsetY = frame.y - clampedY;  // Will be negative if frame.y < 0
                
                gtk_widget_set_size_request(wrapper, frame.width, frame.height);
                gtk_widget_set_margin_start(wrapper, clampedX);
                gtk_widget_set_margin_top(wrapper, clampedY);

                // Position the webview by the full clipped distance. GtkFixed
                // coordinates are already in logical pixels, just like the DOM
                // bounds used to construct frame.
                gtk_fixed_move(GTK_FIXED(wrapper), webview, offsetX, offsetY);

                // OOPIF positioned with coordinate adjustment
            } else if (!fullSize) {
                // For host webview, position directly with margins (can't be negative)
                gtk_widget_set_margin_start(webview, MAX(0, frame.x));
                gtk_widget_set_margin_top(webview, MAX(0, frame.y));
            }
            
            visualBounds = frame;
        }
        maskJSON = masksJson ? masksJson : "";
        applyVisualMask();
    }

    void applyVisualMask() override {
        if (webview) WebKitMask::update(webview, parseMaskJson(maskJSON), isMousePassthroughEnabled);
    }

    void removeMasks() override {
        maskJSON.clear();
        applyVisualMask();
    }

    void toggleMirrorMode(bool enable) override {
        if (mirrorModeEnabled == enable) {
            return;
        }
        
        mirrorModeEnabled = enable;
        
        // With separate containers, mirror mode only affects input handling
        // No need to move webviews offscreen since OOPIFs are in non-sizing container
        if (webview) {
            if (enable) {
                // Disable input events for this webview
                gtk_widget_set_sensitive(webview, FALSE);
            } else {
                // Re-enable input events
                gtk_widget_set_sensitive(webview, TRUE);
            }
        }
    }
    
    void setHidden(bool hidden) override {
        isHidden = hidden;
        applyVisibilityState();
    }
    
    void setTransparent(bool transparent) override {
        isTransparent = transparent;
        applyVisibilityState();
    }
    
    void setPassthrough(bool enable) override {
        AbstractView::setPassthrough(enable);
        applyVisualMask();
    }

    // Static callback functions

    static void onConsoleMessage(WebKitUserContentManager* manager, WebKitJavascriptResult* js_result, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (!impl || !js_result) return;
        JSCValue* value = webkit_javascript_result_get_js_value(js_result);
        if (!value || !JSC_IS_VALUE(value) || !jsc_value_is_string(value)) return;
        gchar* message = jsc_value_to_string(value);
        if (!message) return;
        printWebviewConsoleMessage(impl->webviewId, message);
        g_free(message);
    }

    void dispatchBridgeMessage(WebKitJavascriptResult* js_result, HandlePostMessage handler) {
        if (!handler || !js_result) return;
        JSCValue* value = webkit_javascript_result_get_js_value(js_result);
        if (!value || !JSC_IS_VALUE(value) || !jsc_value_is_string(value)) return;
        gchar* message = jsc_value_to_string(value);
        if (const char* payload = authenticatedWebKitBridgePayload(message, bridgeToken)) {
            handler(webviewId, payload);
        }
        g_free(message);
    }

    // All application bridges use the same authentication, including sandboxed
    // views' event-only bridge and both aliases of the host RPC bridge.
    static void onEventBridgeMessage(WebKitUserContentManager* manager, WebKitJavascriptResult* js_result, gpointer user_data) {
        auto* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (impl) impl->dispatchBridgeMessage(js_result, impl->eventBridgeHandler);
    }

    static void onBunBridgeMessage(WebKitUserContentManager* manager, WebKitJavascriptResult* js_result, gpointer user_data) {
        auto* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (impl) impl->dispatchBridgeMessage(js_result, impl->bunBridgeHandler);
    }
    
    static void onInternalBridgeMessage(WebKitUserContentManager* manager, WebKitJavascriptResult* js_result, gpointer user_data) {
        auto* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (impl) impl->dispatchBridgeMessage(js_result, impl->internalBridgeHandler);
    }
    
    // Static debounce timestamp for ctrl+click handling
    static double lastCtrlClickTime;

    static gboolean onDecidePolicy(WebKitWebView* webview, WebKitPolicyDecision* decision, WebKitPolicyDecisionType type, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);

        if (impl->focusRetired.load()) {
            webkit_policy_decision_ignore(decision);
            return TRUE;
        }
        if (impl->navigationGuard.reject(impl->webviewId, decision, type, impl->navigationRules)) {
            if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
                auto* action = webkit_navigation_policy_decision_get_navigation_action(
                    WEBKIT_NAVIGATION_POLICY_DECISION(decision));
                impl->lifecycle.policy(webview,
                    webkit_uri_request_get_uri(webkit_navigation_action_get_request(action)), false);
            }
            webkit_policy_decision_ignore(decision);
            return TRUE;
        }

        if (type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
            auto* action = webkit_navigation_policy_decision_get_navigation_action(
                WEBKIT_NAVIGATION_POLICY_DECISION(decision));
            const char* uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
            if (impl->eventHandler) {
                const auto data = popupEventData(uri ? uri : "", webkit_navigation_action_is_user_gesture(action));
                impl->eventHandler(impl->webviewId, strdup("new-window-open"), strdup(data.c_str()));
            }
            webkit_policy_decision_ignore(decision);
            return TRUE;
        }

        if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
            WebKitNavigationPolicyDecision* nav_decision = WEBKIT_NAVIGATION_POLICY_DECISION(decision);
            WebKitNavigationAction* action = webkit_navigation_policy_decision_get_navigation_action(nav_decision);
            WebKitURIRequest* request = webkit_navigation_action_get_request(action);
            const char* uri = webkit_uri_request_get_uri(request);
            impl->navigationGuard.noteLoad(uri);

            if (WebKitNavigationGuard::controlClick(action) && impl->eventHandler) {
                // Debounce: ignore ctrl+click navigations within 500ms
                double now = g_get_monotonic_time() / 1000000.0;

                if (now - lastCtrlClickTime >= 0.5) {
                    lastCtrlClickTime = now;

                    // Escape URL for JSON
                    std::string url = uri ? uri : "";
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
                    // Use strdup to create persistent copies for the FFI callback
                    impl->lifecycle.policy(webview, uri, false);
                    impl->eventHandler(impl->webviewId, strdup("new-window-open"), strdup(eventData.c_str()));

                    webkit_policy_decision_ignore(decision);
                    return TRUE;
                }
            }

            // Check navigation rules synchronously from native-stored rules
            std::string url = uri ? uri : "";
            bool shouldAllow = true;
            {
                std::lock_guard<std::mutex> lock(g_webviewMapMutex);
                auto it = g_webviewMap.find(impl->webviewId);
                if (it != g_webviewMap.end() && it->second != nullptr) {
                    shouldAllow = it->second->shouldAllowNavigationToURL(url);
                }
            }

            impl->lifecycle.policy(webview, uri, shouldAllow);
            // Fire will-navigate event with allowed status
            if (impl->eventHandler) {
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
                impl->eventHandler(impl->webviewId, strdup("will-navigate"), strdup(eventData.c_str()));
            }

            // Block navigation if not allowed
            if (!shouldAllow) {
                impl->lastNavigationWasBlocked = true;
                webkit_policy_decision_ignore(decision);
                return TRUE;
            }
            
            // Navigation is allowed, reset the flag
            impl->lastNavigationWasBlocked = false;
        }
        return FALSE;
    }
    
    static void onKeyboardFocus(uint32_t id, GtkWidget* page, const char* event) {
        if (g_shuttingDown.load() || g_eventLoopStopping.load()) return;
        std::shared_ptr<WebKitWebViewImpl> view;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            auto it = g_webviewMap.find(id);
            if (it != g_webviewMap.end()) view = std::dynamic_pointer_cast<WebKitWebViewImpl>(it->second);
        }
        // IDs can be reused while a previous GTK widget awaits idle destruction.
        if (!view || view->webview != page || view->focusRetired.load() || !view->eventHandler) return;
        view->eventHandler(id, event, "");
    }

    static void onLoadChanged(WebKitWebView* webview, WebKitLoadEvent event, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (impl->eventHandler) {
            const char* uri = webkit_web_view_get_uri(webview);
            switch (event) {
                case WEBKIT_LOAD_STARTED:
                    impl->eventHandler(impl->webviewId, "load-started", uri);
                    break;
                case WEBKIT_LOAD_REDIRECTED:
                    impl->eventHandler(impl->webviewId, "load-redirected", uri);
                    break;
                case WEBKIT_LOAD_COMMITTED:
                    impl->eventHandler(impl->webviewId, "load-committed", uri);
                    impl->eventHandler(impl->webviewId, "did-commit-navigation", uri);
                    break;
                case WEBKIT_LOAD_FINISHED:
                    impl->eventHandler(impl->webviewId, "load-finished", uri);
                    // Only fire did-navigate event if navigation wasn't blocked
                    if (!impl->lastNavigationWasBlocked) {
                        impl->eventHandler(impl->webviewId, "did-navigate", uri);
                    }
                    break;
            }
        }
    }
    
    static gboolean onLoadFailed(WebKitWebView* webview, WebKitLoadEvent event, gchar* uri, GError* error, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (impl->eventHandler) {
            impl->eventHandler(impl->webviewId, "load-failed", uri);
        }
        return FALSE;
    }
    
    static gboolean onContextMenu(WebKitWebView* webview, WebKitContextMenu* context_menu, GdkEvent* event, WebKitHitTestResult* hit_test_result, gpointer user_data) {
        // Allow the default context menu to be shown
        return FALSE;
    }
    
    static gboolean onScrollEvent(GtkWidget* widget, GdkEventScroll* event, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);
        fflush(stdout);
        return FALSE; // Allow scroll to continue
    }
    
    static gboolean onPermissionRequest(WebKitWebView* webview, WebKitPermissionRequest* request, gpointer user_data) {
        auto* impl = static_cast<WebKitWebViewImpl*>(user_data);
        if (!impl->focusRetired.load() && !g_shuttingDown.load() &&
            impl->navigationGuard.askPermission(webview, impl->isSandboxed,
                WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request),
                WEBKIT_IS_GEOLOCATION_PERMISSION_REQUEST(request))) {
            webkit_permission_request_allow(request);
        } else {
            webkit_permission_request_deny(request);
        }
        return TRUE;
    }

    static gboolean onRunFileChooser(WebKitWebView* webview, WebKitFileChooserRequest* request, gpointer user_data) {
        WebKitWebViewImpl* impl = static_cast<WebKitWebViewImpl*>(user_data);
        
        // Get file chooser details
        gboolean allowsMultipleSelection = webkit_file_chooser_request_get_select_multiple(request);
        const gchar* const* acceptedMimeTypes = webkit_file_chooser_request_get_mime_types(request);
        
        LinuxNativeFileDialog dialog(
            "Select File(s)",
            nullptr, // No parent window for now
            GTK_FILE_CHOOSER_ACTION_OPEN,
            "_Open"
        );
        if (!dialog.valid()) {
            webkit_file_chooser_request_cancel(request);
            return TRUE;
        }
        
        // Set multiple selection
        dialog.setSelectMultiple(allowsMultipleSelection);
        
        // Set up MIME type filters if provided
        if (acceptedMimeTypes && acceptedMimeTypes[0] != nullptr) {
            GtkFileFilter* filter = gtk_file_filter_new();
            gtk_file_filter_set_name(filter, "Allowed file types");
            
            for (int i = 0; acceptedMimeTypes[i] != nullptr; i++) {
                const char* mimeType = acceptedMimeTypes[i];
                
                // Add MIME type to filter
                if (strlen(mimeType) > 0) {
                    gtk_file_filter_add_mime_type(filter, mimeType);
                    
                    // Also add common patterns for known MIME types
                    if (strcmp(mimeType, "image/*") == 0) {
                        gtk_file_filter_add_pattern(filter, "*.jpg");
                        gtk_file_filter_add_pattern(filter, "*.jpeg");
                        gtk_file_filter_add_pattern(filter, "*.png");
                        gtk_file_filter_add_pattern(filter, "*.gif");
                        gtk_file_filter_add_pattern(filter, "*.bmp");
                        gtk_file_filter_add_pattern(filter, "*.webp");
                    } else if (strcmp(mimeType, "text/*") == 0) {
                        gtk_file_filter_add_pattern(filter, "*.txt");
                        gtk_file_filter_add_pattern(filter, "*.html");
                        gtk_file_filter_add_pattern(filter, "*.css");
                        gtk_file_filter_add_pattern(filter, "*.js");
                        gtk_file_filter_add_pattern(filter, "*.json");
                    }
                }
            }
            
            dialog.addFilter(filter);
        }
        
        // Always add "All files" filter as fallback
        GtkFileFilter* allFilter = gtk_file_filter_new();
        gtk_file_filter_set_name(allFilter, "All files");
        gtk_file_filter_add_pattern(allFilter, "*");
        dialog.addFilter(allFilter);
        
        // Run the dialog and handle the response
        gint response = dialog.run();
        
        if (response == GTK_RESPONSE_ACCEPT) {
            const auto filenames = dialog.selectedPaths();
            std::vector<const gchar*> files;
            files.reserve(filenames.size() + 1);
            for (const auto& filename : filenames) {
                files.push_back(filename.c_str());
            }
            files.push_back(nullptr);
            webkit_file_chooser_request_select_files(request, files.data());
        } else {
            webkit_file_chooser_request_cancel(request);
        }
        return TRUE; // We handled the request
    }

    // Download handling callbacks
    static gboolean onDecideDestination(WebKitDownload* download, gchar* suggested_filename, gpointer) {
        fprintf(stderr, "WebKit2GTK: Deciding destination for download: %s\n", suggested_filename);

        // Get the Downloads directory
        const gchar* downloadsDir = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
        g_autofree gchar* fallbackDir = nullptr;
        if (!downloadsDir) {
            // Fallback to home directory + Downloads
            downloadsDir = g_get_home_dir();
            if (downloadsDir) {
                fallbackDir = g_build_filename(downloadsDir, "Downloads", nullptr);
                downloadsDir = fallbackDir;
            }
        }

        if (downloadsDir) {
            gchar* destinationPath = g_build_filename(downloadsDir, suggested_filename, nullptr);

            // Handle duplicate filenames
            gchar* basePath = g_strdup(destinationPath);
            gchar* extension = nullptr;
            gchar* dot = g_strrstr(basePath, ".");
            if (dot && dot != basePath) {
                // Check if dot is in filename (not in path)
                gchar* lastSlash = g_strrstr(basePath, "/");
                if (!lastSlash || dot > lastSlash) {
                    extension = g_strdup(dot);
                    *dot = '\0';
                }
            }

            int counter = 1;
            while (g_file_test(destinationPath, G_FILE_TEST_EXISTS)) {
                g_free(destinationPath);
                if (extension) {
                    destinationPath = g_strdup_printf("%s (%d)%s", basePath, counter, extension);
                } else {
                    destinationPath = g_strdup_printf("%s (%d)", basePath, counter);
                }
                counter++;
            }

            g_free(basePath);
            g_free(extension);

            // Convert path to URI
            gchar* destinationUri = g_filename_to_uri(destinationPath, nullptr, nullptr);
            if (destinationUri) {
                fprintf(stderr, "WebKit2GTK: Downloading to %s\n", destinationPath);
                webkit_download_set_destination(download, destinationUri);
                g_free(destinationUri);
            } else {
                fprintf(stderr, "WebKit2GTK ERROR: Could not convert path to URI: %s\n", destinationPath);
            }

            g_free(destinationPath);
        } else {
            fprintf(stderr, "WebKit2GTK ERROR: Could not determine Downloads directory\n");
        }

        return TRUE; // We handled the signal
    }

    static void onDownloadFinished(WebKitDownload* download, gpointer) {
        const gchar* destination = webkit_download_get_destination(download);
        fprintf(stderr, "WebKit2GTK: Download finished - %s\n", destination ? destination : "unknown");
    }

    static void onDownloadFailed(WebKitDownload* download, GError* error, gpointer) {
        fprintf(stderr, "WebKit2GTK ERROR: Download failed - %s\n", error ? error->message : "unknown error");
    }

    static void onDownloadStarted(WebKitDownload* download, uint32_t /* webviewId */) {
        WebKitURIRequest* request = webkit_download_get_request(download);
        const gchar* uri = webkit_uri_request_get_uri(request);
        fprintf(stderr, "WebKit2GTK: Download started for %s\n", uri);

        // Connect to decide-destination signal
        g_signal_connect(download, "decide-destination", G_CALLBACK(onDecideDestination), nullptr);

        // Connect to finished/failed signals for logging
        g_signal_connect(download, "finished", G_CALLBACK(onDownloadFinished), nullptr);
        g_signal_connect(download, "failed", G_CALLBACK(onDownloadFailed), nullptr);
    }

    void findInPage(const char* searchText, bool forward, bool matchCase) override {
        if (!WEBKIT_IS_WEB_VIEW(webview)) return;

        WebKitFindController* findController = webkit_web_view_get_find_controller(WEBKIT_WEB_VIEW(webview));
        if (!findController) return;

        if (!searchText || strlen(searchText) == 0) {
            webkit_find_controller_search_finish(findController);
            return;
        }

        guint32 findOptions = WEBKIT_FIND_OPTIONS_WRAP_AROUND;
        if (!matchCase) {
            findOptions |= WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE;
        }
        if (!forward) {
            findOptions |= WEBKIT_FIND_OPTIONS_BACKWARDS;
        }

        webkit_find_controller_search(findController, searchText, findOptions, G_MAXUINT);
    }

    void stopFindInPage() override {
        if (!WEBKIT_IS_WEB_VIEW(webview)) return;

        WebKitFindController* findController = webkit_web_view_get_find_controller(WEBKIT_WEB_VIEW(webview));
        if (findController) {
            webkit_find_controller_search_finish(findController);
        }
    }

    void openDevTools() override {
        if (!WEBKIT_IS_WEB_VIEW(webview)) return;
        
        WebKitWebInspector* inspector = webkit_web_view_get_inspector(WEBKIT_WEB_VIEW(webview));
        if (inspector) {
            webkit_web_inspector_show(inspector);
        }
    }

    void closeDevTools() override {
        if (!WEBKIT_IS_WEB_VIEW(webview)) return;
        
        WebKitWebInspector* inspector = webkit_web_view_get_inspector(WEBKIT_WEB_VIEW(webview));
        if (inspector) {
            webkit_web_inspector_close(inspector);
        }
    }

    void toggleDevTools() override {
        if (!WEBKIT_IS_WEB_VIEW(webview)) return;
        
        WebKitWebInspector* inspector = webkit_web_view_get_inspector(WEBKIT_WEB_VIEW(webview));
        if (inspector) {
            if (webkit_web_inspector_is_attached(inspector)) {
                webkit_web_inspector_close(inspector);
            } else {
                webkit_web_inspector_show(inspector);
            }
        }
    }

};

// Per-view hooks used by the native UI core (libElectrobunUI ebui_*). The
// callback types and their semantics mirror the macOS wrapper; see "Per-view
// hooks used by the native UI core" in nativeWrapper.mm and
// src/ui-core/src/host/electrobun.zig.
typedef void (*UIViewPointerCallback)(void* ctx, uint32_t eventType, double x,
                                      double y, double buttonOrDx, double dy,
                                      uint32_t modifiers);
// Key contract (Linux/Windows): keyCode is 0 and charactersIgnoringModifiers
// is the DOM `key` value ("Enter", "ArrowLeft", "a", "A"). Returns 1 when the
// key was handled; printable keys return 0 and their text then arrives
// through the text callback.
typedef uint32_t (*UIViewKeyCallback)(void* ctx, uint32_t keyCode,
                                      uint32_t modifiers, uint32_t isDown,
                                      uint32_t isRepeat, const char* characters,
                                      const char* charactersIgnoringModifiers);
// kind: 0 insert (committed text), 1 set marked text (selection = selLoc,
// UTF-8 bytes), 2 unmark
typedef void (*UIViewTextCallback)(void* ctx, uint32_t kind, const char* text,
                                   uint32_t selLoc);
typedef void (*UIViewFrameCallback)(void* ctx, double timestamp);
typedef void (*UIViewDestroyCallback)(void* ctx);
typedef void (*UIViewA11yRequestCallback)(void* ctx);
typedef void (*UIViewA11yActionCallback)(void* ctx, uint32_t nodeId,
                                         uint32_t action, const char* value);

using UIFileDropCallback = bool (*)(void*, double, double, const char*);
struct UIViewHandlers {
    void* ctx = nullptr;
    UIViewPointerCallback pointer = nullptr;
    UIViewKeyCallback key = nullptr;
    UIViewTextCallback text = nullptr;
    UIViewFrameCallback frame = nullptr;
    UIFileDropCallback fileDrop = nullptr;
};

// Handlers and the frame timer are protected by mutex. The event thread
// invokes callbacks without the mutex; everything else is event-thread only.
struct UIViewHost {
    std::mutex mutex;
    UIViewHandlers handlers;
    void* destroyCtx = nullptr;
    UIViewDestroyCallback destroy = nullptr;
    bool installed = false;      // input mask/XIC set up on the X window
    electrobun::UIFrameTimer frames;
    double lastFrameStart = 0;
    XIC xic = nullptr;
    std::u32string preedit;
    std::set<unsigned int> keysDown;
    // the UI view takes keyboard focus whenever its toplevel is focused (it
    // is the window's first responder, as on macOS) until the user clicks
    // into another view of the window
    bool wantsFocus = true;
    double imeX = 0, imeY = 0, imeW = 0, imeH = 0;
    Time pressTime = 0;
    int pressRootX = 0, pressRootY = 0;
    bool pressValid = false;
};

class WGPUViewImpl;
// defined with the exports, inside their extern "C" block
extern "C" {
static bool uiScheduleFrame(WGPUViewImpl* view, uint32_t delayMs = 0, guint64 queuedFor = 0);
static void uiHostViewRemoved(WGPUViewImpl* view);
static bool uiHostIsInputWindow(Window window);
static bool uiHostHandleXEvent(XEvent* event);
static gboolean uiOnToplevelFocusIn(GtkWidget* widget, GdkEvent* event, gpointer data);
}

// WGPUView implementation (non-webview rendering surface)
class WGPUViewImpl : public AbstractView {
public:
    GtkWidget* viewWidget = nullptr;
    std::shared_ptr<X11Connection> connection; // empty for GDK-owned displays
    Display* xDisplay = nullptr;
    Window parentXWindow = 0;
    Window xWindow = 0;
    Window inputXWindow = 0;
    Cursor inputCursor = 0;
    // physical X pixels per logical px for this X-child view: the GDK window
    // scale in GTK windows (frames arrive in GTK logical px), 1 in CEF X11
    // windows (already physical)
    int xScale = 1;
    UIViewHost ui;
    file_drag::Registration fileDrop; // event thread only

    WGPUViewImpl(uint32_t webviewId)
        : AbstractView(webviewId) {}

    bool createX11Child(Display* display, Window parentWindow, double x, double y, double width, double height, const char* context) {
        if (!display || !parentWindow) {
            fprintf(stderr, "ERROR: Failed to create X11-backed WGPUView (%s): invalid parent\n", context);
            return false;
        }

        int screen = DefaultScreen(display);
        Visual* visual = DefaultVisual(display, screen);
        int depth = DefaultDepth(display, screen);

        XSetWindowAttributes attrs = {};
        attrs.border_pixel = 0;
        attrs.background_pixel = 0;
        attrs.colormap = DefaultColormap(display, screen);
        attrs.event_mask = StructureNotifyMask | ExposureMask | ButtonPressMask | FocusChangeMask;

        xDisplay = display;
        parentXWindow = parentWindow;
        xWindow = XCreateWindow(
            display,
            parentWindow,
            (int)x,
            (int)y,
            std::max(1, (int)width),
            std::max(1, (int)height),
            0,
            depth,
            InputOutput,
            visual,
            CWBorderPixel | CWBackPixel | CWColormap | CWEventMask,
            &attrs
        );

        if (!xWindow) {
            fprintf(stderr, "ERROR: XCreateWindow failed for WGPUView (%s)\n", context);
            xDisplay = nullptr;
            parentXWindow = 0;
            return false;
        }

        return true;
    }

    bool createX11InputChild(Display* display, Window parentWindow, double x, double y, double width, double height, const char* context) {
        if (!display || !parentWindow) {
            fprintf(stderr, "ERROR: Failed to create X11 input layer for WGPUView (%s): invalid parent\n", context);
            return false;
        }

        XSetWindowAttributes attrs = {};
        attrs.event_mask = ButtonPressMask | ButtonReleaseMask | PointerMotionMask |
                           EnterWindowMask | LeaveWindowMask | FocusChangeMask |
                           StructureNotifyMask;

        unsigned long attrMask = CWEventMask;
        inputCursor = XCreateFontCursor(display, XC_left_ptr);
        if (inputCursor) {
            attrs.cursor = inputCursor;
            attrMask |= CWCursor;
        }

        inputXWindow = XCreateWindow(
            display,
            parentWindow,
            (int)x,
            (int)y,
            std::max(1, (int)width),
            std::max(1, (int)height),
            0,
            0,
            InputOnly,
            (Visual*)CopyFromParent,
            attrMask,
            &attrs
        );

        if (!inputXWindow) {
            fprintf(stderr, "ERROR: XCreateWindow failed for WGPUView input layer (%s)\n", context);
            if (inputCursor) {
                XFreeCursor(display, inputCursor);
                inputCursor = 0;
            }
            return false;
        }

        return true;
    }

    bool resolveX11DrawingSurface(Display*& display, Window& window) {
        display = nullptr;
        window = 0;

        if (xDisplay && xWindow) {
            display = xDisplay;
            window = xWindow;
            return true;
        }

        if (viewWidget) {
            GdkWindow* gdkWindow = gtk_widget_get_window(viewWidget);
            if (gdkWindow) {
                display = gdk_x11_display_get_xdisplay(gdk_window_get_display(gdkWindow));
                window = GDK_WINDOW_XID(gdkWindow);
                return display && window;
            }
        }

        return false;
    }

    void setInputShape(Display* display, Window window, const std::vector<MaskRect>& masks) {
        if (!display || !window) {
            return;
        }

        if (isMousePassthroughEnabled) {
            XRectangle emptyRect = {0, 0, 0, 0};
            XShapeCombineRectangles(display, window, ShapeInput, 0, 0, &emptyRect, 1, ShapeSet, YXBanded);
            return;
        }

        const LinuxXRectangleFields baseFields =
            linuxPhysicalRectToXRectangleFields({
                0,
                0,
                std::max(1, visualBounds.width),
                std::max(1, visualBounds.height),
            });
        XRectangle baseRect = {
            baseFields.x,
            baseFields.y,
            baseFields.width,
            baseFields.height,
        };
        XShapeCombineRectangles(display, window, ShapeInput, 0, 0, &baseRect, 1, ShapeSet, YXBanded);

        for (const auto& mask : masks) {
            const LinuxXRectangleFields fields =
                linuxPhysicalRectToXRectangleFields(
                    logicalToLinuxPhysicalRect(
                        mask.x, mask.y, mask.width, mask.height, xScale));
            if (fields.width == 0 || fields.height == 0) continue;
            XRectangle rect = {
                fields.x,
                fields.y,
                fields.width,
                fields.height,
            };
            XShapeCombineRectangles(display, window, ShapeInput, 0, 0, &rect, 1, ShapeSubtract, YXBanded);
        }
    }

    void clearInputShape(Display* display, Window window) {
        if (!display || !window) {
            return;
        }

        XRectangle emptyRect = {0, 0, 0, 0};
        XShapeCombineRectangles(display, window, ShapeInput, 0, 0, &emptyRect, 1, ShapeSet, YXBanded);
    }

    void applyCurrentInputShape() {
        Display* display = nullptr;
        Window drawingWindow = 0;
        if (!resolveX11DrawingSurface(display, drawingWindow)) {
            return;
        }

        if (inputXWindow) {
            clearInputShape(display, drawingWindow);
            XRaiseWindow(display, inputXWindow);
        }

        std::vector<MaskRect> masks;
        if (!maskJSON.empty() && maskJSON != "[]") {
            masks = parseMaskJson(maskJSON);
        }

        setInputShape(display, inputXWindow ? inputXWindow : drawingWindow, masks);
        XFlush(display);
    }

    void loadURL(const char* urlString) override {}
    void loadHTML(const char* htmlString) override {}
    void goBack() override {}
    void goForward() override {}
    void reload() override {}
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {}
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {}
    void addPreloadScriptToWebView(const char* jsString) override {}
    void updateCustomPreloadScript(const char* jsString) override {}

    void resize(const GdkRectangle& logicalFrame, const char* masksJson) override {
        // X-child views take physical pixels; the GtkDrawingArea fallback logical
        const GdkRectangle frame = xDisplay && xWindow
            ? GdkRectangle{logicalFrame.x * xScale, logicalFrame.y * xScale,
                           logicalFrame.width * xScale, logicalFrame.height * xScale}
            : logicalFrame;
        if (xDisplay && xWindow) {
            XMoveResizeWindow(
                xDisplay,
                xWindow,
                frame.x,
                frame.y,
                std::max(1, frame.width),
                std::max(1, frame.height)
            );
            if (inputXWindow) {
                XMoveResizeWindow(
                    xDisplay,
                    inputXWindow,
                    frame.x,
                    frame.y,
                    std::max(1, frame.width),
                    std::max(1, frame.height)
                );
                XRaiseWindow(xDisplay, inputXWindow);
            } else {
                XRaiseWindow(xDisplay, xWindow);
            }
            XFlush(xDisplay);
            visualBounds = frame;
            if (ui.installed) uiScheduleFrame(this);
        } else if (viewWidget) {
            if (fullSize) {
                gtk_widget_set_size_request(viewWidget, -1, -1);
            } else {
                gtk_widget_set_size_request(viewWidget, frame.width, frame.height);
            }

            GtkWidget* wrapper = (GtkWidget*)g_object_get_data(G_OBJECT(viewWidget), "wrapper");
            if (wrapper) {
                int clampedX = MAX(0, frame.x);
                int clampedY = MAX(0, frame.y);
                int offsetX = frame.x - clampedX;
                int offsetY = frame.y - clampedY;

                gtk_widget_set_size_request(wrapper, frame.width, frame.height);
                gtk_widget_set_margin_start(wrapper, clampedX);
                gtk_widget_set_margin_top(wrapper, clampedY);
                gtk_fixed_move(GTK_FIXED(wrapper), viewWidget, offsetX / 2, offsetY / 2);
            } else {
                gtk_widget_set_margin_start(viewWidget, MAX(0, frame.x));
                gtk_widget_set_margin_top(viewWidget, MAX(0, frame.y));
            }

            visualBounds = frame;
        }
        maskJSON = masksJson ? masksJson : "";

        if (masksJson && strlen(masksJson) > 0 && strcmp(masksJson, "[]") != 0) {
            applyVisualMask();
        } else {
            removeMasks();
        }
    }

    void applyVisualMask() override {
        if (maskJSON.empty()) {
            return;
        }

        Display* display = nullptr;
        Window window = 0;
        if (!resolveX11DrawingSurface(display, window)) {
            return;
        }

        std::vector<MaskRect> masks = parseMaskJson(maskJSON);
        if (masks.empty()) {
            applyCurrentInputShape();
            return;
        }

        const LinuxXRectangleFields baseFields =
            linuxPhysicalRectToXRectangleFields({
                0,
                0,
                std::max(1, visualBounds.width),
                std::max(1, visualBounds.height),
            });
        XRectangle baseRect = {
            baseFields.x,
            baseFields.y,
            baseFields.width,
            baseFields.height,
        };
        XShapeCombineRectangles(display, window, ShapeBounding, 0, 0, &baseRect, 1, ShapeSet, YXBanded);

        for (const auto& mask : masks) {
            const LinuxXRectangleFields fields =
                linuxPhysicalRectToXRectangleFields(
                    logicalToLinuxPhysicalRect(
                        mask.x, mask.y, mask.width, mask.height, xScale));
            if (fields.width == 0 || fields.height == 0) continue;
            XRectangle rect = {
                fields.x,
                fields.y,
                fields.width,
                fields.height,
            };
            XShapeCombineRectangles(display, window, ShapeBounding, 0, 0, &rect, 1, ShapeSubtract, YXBanded);
        }
        applyCurrentInputShape();
        XFlush(display);
    }

    void removeMasks() override {
        Display* display = nullptr;
        Window window = 0;
        if (!resolveX11DrawingSurface(display, window)) {
            return;
        }

        XShapeCombineMask(display, window, ShapeBounding, 0, 0, None, ShapeSet);
        maskJSON.clear();
        applyCurrentInputShape();
        XFlush(display);
    }

    void toggleMirrorMode(bool enable) override {
        if (mirrorModeEnabled == enable) return;
        mirrorModeEnabled = enable;
        if (xDisplay && xWindow) {
            setPassthrough(enable);
        } else if (viewWidget) {
            gtk_widget_set_sensitive(viewWidget, enable ? FALSE : TRUE);
        }
    }

    void setHidden(bool hidden) override {
        {
            std::lock_guard<std::mutex> lock(ui.mutex);
            ui.frames.setHidden(hidden);
        }
        if (xDisplay && xWindow) {
            if (hidden) {
                if (inputXWindow) {
                    XUnmapWindow(xDisplay, inputXWindow);
                }
                XUnmapWindow(xDisplay, xWindow);
            } else {
                XMapRaised(xDisplay, xWindow);
                if (inputXWindow) {
                    XMapRaised(xDisplay, inputXWindow);
                }
            }
            XFlush(xDisplay);
        } else if (viewWidget) {
            hidden ? gtk_widget_hide(viewWidget) : gtk_widget_show(viewWidget);
        }
        // Resume even if input installation is still queued. The current
        // handler, not the X11 input mask, determines frame readiness.
        if (!hidden) uiScheduleFrame(this);
    }

    void setTransparent(bool transparent) override {
        if (xDisplay && xWindow) {
            (void)transparent;
        } else if (viewWidget) {
            gtk_widget_set_opacity(viewWidget, transparent ? 0.0 : 1.0);
        }
    }

    void setPassthrough(bool enable) override {
        AbstractView::setPassthrough(enable);
        if (xDisplay && xWindow) {
            applyCurrentInputShape();
        } else if (viewWidget) {
            gtk_widget_set_sensitive(viewWidget, enable ? FALSE : TRUE);
        }
    }

    void findInPage(const char* searchText, bool forward, bool matchCase) override {}
    void stopFindInPage() override {}
    void openDevTools() override {}
    void closeDevTools() override {}
    void toggleDevTools() override {}

    void remove() override {
        uiHostViewRemoved(this);
        if (xDisplay && xWindow) {
            stopWgpuTestForWindow(xWindow);
            if (inputXWindow) {
                x11DestroyWindowSafe(xDisplay, inputXWindow);
                inputXWindow = 0;
            }
            x11DestroyWindowSafe(xDisplay, xWindow);
            if (inputCursor) {
                XFreeCursor(xDisplay, inputCursor);
                inputCursor = 0;
            }
            xWindow = 0;
            xDisplay = nullptr;
            parentXWindow = 0;
            widget = nullptr;
        } else if (viewWidget) {
            GtkWidget* wrapper = (GtkWidget*)g_object_get_data(G_OBJECT(viewWidget), "wrapper");
            if (wrapper) {
                gtk_widget_destroy(wrapper);
            } else {
                gtk_widget_destroy(viewWidget);
            }
            viewWidget = nullptr;
            widget = nullptr;
        }
        isRemoved = true;
    }

    bool canGoBack() override { return false; }
    bool canGoForward() override { return false; }
};

// WebKit gets focus explicitly through webviewFocus or a real GTK press.
// Automatic focus during window creation must not displace a GPU input child.
static bool uiWebKitKeyboard(GtkWidget* page, bool request) {
    auto* top = gtk_widget_get_toplevel(page);
    if (!GTK_IS_WINDOW(top)) return false;
    auto* window = gtk_widget_get_window(top);
    if (!window || !GDK_IS_X11_DISPLAY(gtk_widget_get_display(top))) return true;
    auto* display = gdk_x11_display_get_xdisplay(gdk_window_get_display(window));
    Window parent = GDK_WINDOW_XID(window);
    std::vector<std::shared_ptr<WGPUViewImpl>> inputs;
    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (const auto& [id, entry] : g_wgpuViewMap) {
            auto view = std::dynamic_pointer_cast<WGPUViewImpl>(entry);
            if (!view || !view->ui.installed || !view->ui.wantsFocus || view->isRemoved ||
                view->xDisplay != display || view->parentXWindow != parent) continue;
            if (!request) return false;
            inputs.push_back(std::move(view));
        }
    }
    // XGetInputFocus is a server round trip. Never hold the registry lock here.
    for (const auto& view : inputs) {
        const Window input = view->inputXWindow ? view->inputXWindow : view->xWindow;
        electrobun::WebKitFocus::yieldInput(display, parent, input, view->ui.wantsFocus);
    }
    return true;
}

// Initialize static debounce timestamp for ctrl+click handling
double WebKitWebViewImpl::lastCtrlClickTime = 0;

// Create a CefRequestContext for partition isolation (CEF)
// Platform implementation for partition_context.h — builds the on-disk
// cache_path for a persistent partition under $HOME/.cache, creating any
// missing parent directories.
namespace electrobun {
std::string buildAndEnsurePartitionCachePath(const std::string& partitionName) {
    char* home = getenv("HOME");
    std::string basePath = home ? std::string(home) + "/.cache" : "/tmp";
    std::string cachePath = buildCEFPartitionPath(
        basePath, g_electrobunIdentifier, g_electrobunChannel, "CEF", partitionName);
    g_mkdir_with_parents(cachePath.c_str(), 0755);
    return cachePath;
}
} // namespace electrobun

CefRefPtr<CefRequestContext> CreateRequestContextForPartition(const char* partitionIdentifier,
                                                               uint32_t webviewId) {
    static CefRefPtr<ViewsSchemeHandlerFactory> schemeFactory = new ViewsSchemeHandlerFactory();
    return electrobun::getOrCreateRequestContextForPartition(
        partitionIdentifier, webviewId, schemeFactory);
}

// CEF WebView implementation
class CEFWebViewImpl : public AbstractView {
public:
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<ElectrobunClient> client;
    CefFindSession findSession;
    DecideNavigationCallback navigationCallback;
    WebviewEventHandler eventHandler;
    HandlePostMessage eventBridgeHandler;
    HandlePostMessage bunBridgeHandler;
    HandlePostMessage internalBridgeHandler;
    bool isSandboxed;
    std::string electrobunPreloadScript;
    std::string customPreloadScript;
    std::string partition;
    
    // Public/browser-tag geometry remains in logical pixels until the X11
    // boundary. Full-size views are the explicit exception: ConfigureNotify
    // already reports physical pixels.
    LogicalRect logicalBounds = {};
    LogicalRect pendingFrame = {};
    bool hasPendingFrame = false;

    // Page zoom factor last requested through the API; 0 = none. Chromium
    // zoom is per-host and resets when a navigation commits, while the public
    // API (and WebKitGTK) is per-view, so it is re-applied after each commit.
    double requestedPageZoom = 0;

    void applyRequestedPageZoom() {
        if (browser && requestedPageZoom > 0) {
            // Chromium zoom levels are logarithmic: factor = 1.2^level.
            browser->GetHost()->SetZoomLevel(std::log(requestedPageZoom) / std::log(1.2));
        }
    }
    
    // For popup reparenting approach
    unsigned long parentXWindow = 0;
    Display* parentXDisplay = nullptr;
    CefRect targetBounds;
    double lastAppliedScaleFactor = 1.0;
    
    // For deferred browser creation
    GtkWidget* gtkWindow = nullptr;
    std::string deferredUrl;
    bool resourceBootstrap = true;
    double deferredX = 0, deferredY = 0, deferredWidth = 0, deferredHeight = 0;
    
    // Track if parent window is transparent
    bool parentTransparent = false;
    
    // Transparent OSR input is forwarded by the shared X11 event source.
    uint32_t osr_window_id_ = 0;
    
    CEFWebViewImpl(uint32_t webviewId,
                   GtkWidget* window,
                   const char* url,
                   double x, double y,
                   double width, double height,
                   bool autoResize,
                   const char* partitionIdentifier,
                   DecideNavigationCallback navigationCallback,
                   WebviewEventHandler webviewEventHandler,
                   HandlePostMessage eventBridgeHandler,
                   HandlePostMessage bunBridgeHandler,
                   HandlePostMessage internalBridgeHandler,
                   const char* electrobunPreloadScript,
                   const char* customPreloadScript,
                   bool sandbox,
                   bool startTransparent,
                   bool startPassthrough)
        : AbstractView(webviewId), navigationCallback(navigationCallback),
          eventHandler(webviewEventHandler), eventBridgeHandler(eventBridgeHandler),
          bunBridgeHandler(bunBridgeHandler),
          internalBridgeHandler(internalBridgeHandler), isSandboxed(sandbox),
          electrobunPreloadScript(electrobunPreloadScript ? electrobunPreloadScript : ""),
          customPreloadScript(customPreloadScript ? customPreloadScript : ""),
          partition(partitionIdentifier ? partitionIdentifier : "")
    {
        // This must be known before SetAsChild computes its initial bounds.
        this->fullSize = autoResize;

        // Set initial state flags
        this->pendingStartTransparent = startTransparent;
        this->pendingStartPassthrough = startPassthrough;
        
        // Initialize CEF if not already done
        if (!g_cefInitialized && !initializeCEF()) {
            creationFailed = true;
            return;
        }
        
        createCEFBrowser(window, url, x, y, width, height);
        
        // Browser creation happens immediately in createCEFBrowser
    }
    
    ~CEFWebViewImpl() {
        // Native window teardown can release the last shared_ptr without going
        // through remove(). Detach every callback that captures this before the
        // owner storage becomes invalid.
        if (client) {
            client->DetachOwnerCallbacks();
        }
        if (!isRemoved && browser) {
            browser->GetHost()->CloseBrowser(false);
            browser = nullptr;
        }

        if (osr_window_id_) {
            registerOSRClientForWindow(osr_window_id_, nullptr);
            osr_window_id_ = 0;
        }
    }

    bool queryParentPhysicalBounds(LogicalRect& bounds) const {
        if (!parentXDisplay || !parentXWindow) return false;
        XWindowAttributes attributes = {};
        if (!XGetWindowAttributes(parentXDisplay, parentXWindow, &attributes)) {
            return false;
        }
        bounds = {
            0.0,
            0.0,
            static_cast<double>(attributes.width),
            static_cast<double>(attributes.height),
        };
        return true;
    }

    double parentDeviceScaleFactor() const {
        if (!parentXDisplay || !parentXWindow) return 1.0;

        XWindowAttributes attributes = {};
        int rootX = 0;
        int rootY = 0;
        Window child = 0;
        CefRefPtr<CefDisplay> display;
        if (XGetWindowAttributes(parentXDisplay, parentXWindow, &attributes) &&
            XTranslateCoordinates(
                parentXDisplay,
                parentXWindow,
                DefaultRootWindow(parentXDisplay),
                0,
                0,
                &rootX,
                &rootY,
                &child)) {
            // CEF display bounds are DIPs by default; `true` declares these
            // root coordinates as physical pixels, including negative origins.
            const CefRect physicalParentBounds(
                rootX, rootY, attributes.width, attributes.height);
            display = CefDisplay::GetDisplayMatchingBounds(
                physicalParentBounds, true);
        }
        if (!display) display = CefDisplay::GetPrimaryDisplay();
        return normalizeLinuxScaleFactor(
            display ? display->GetDeviceScaleFactor() : 1.0);
    }

    double x11BoundsScaleFactor() const {
        return fullSize ? 1.0 : parentDeviceScaleFactor();
    }

    LogicalRect clippedLogicalBounds(const LogicalRect& bounds) const {
        if (fullSize) {
            return {
                bounds.x,
                bounds.y,
                std::max(0.0, bounds.width),
                std::max(0.0, bounds.height),
            };
        }
        return clipLinuxLogicalRectToOrigin(bounds);
    }

    LinuxPhysicalRect toX11BoundsRect(const LogicalRect& bounds) const {
        return logicalToLinuxPhysicalRect(
            clippedLogicalBounds(bounds), x11BoundsScaleFactor());
    }

    void rememberLogicalBounds(const LogicalRect& bounds) {
        logicalBounds = bounds;
        const LogicalRect clipped = clippedLogicalBounds(bounds);
        visualBounds = {
            static_cast<int>(clipped.x),
            static_cast<int>(clipped.y),
            static_cast<int>(clipped.width),
            static_cast<int>(clipped.height),
        };
    }
    
    void createCEFBrowser(GtkWidget* window, const char* url, double x, double y, double width, double height) {
        // NO GTK widget needed - CEF will be a direct child of the X11 window
        this->widget = nullptr;
        
        // window parameter is actually X11Window* cast as GtkWidget*
        X11Window* x11win = reinterpret_cast<X11Window*>(window);
        if (!x11win || !x11win->window) {
            printf("CEF: ERROR - X11 window is null or invalid\n");
            creationFailed = true;
            return;
        }
        
        // Store the parent X11 window handle for later window association
        this->parentXWindow = x11win->window;
        this->parentXDisplay = x11win->display;

        LogicalRect initialBounds = {x, y, width, height};
        if (fullSize) {
            // A WM may have replaced the requested startup size before CEF's
            // asynchronous child creation reaches this point.
            queryParentPhysicalBounds(initialBounds);
        }
        rememberLogicalBounds(initialBounds);
        
        // Store the parameters
        this->deferredUrl = url && url[0] ? url : (isSandboxed ? "about:blank" : "https://www.wikipedia.org");
        resourceBootstrap = deferredUrl == "about:blank";
        this->deferredX = initialBounds.x;
        this->deferredY = initialBounds.y;
        this->deferredWidth = initialBounds.width;
        this->deferredHeight = initialBounds.height;
        
        // Create CEF browser immediately as child of X11 window
        CefWindowInfo window_info;
        // Alloy style, matching Windows and macOS. Chrome style hosts an
        // external-parent child browser through CEF's Views
        // ChildWindowDelegate, which on Linux keeps a dangling platform
        // delegate after the browser closes (it is only cleared on Windows) and
        // crashes in OnWindowBoundsChanged when the child window then receives
        // a geometry update. DevTools windows keep Chrome style.
        window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        
        const LinuxPhysicalRect physicalBounds = toX11BoundsRect(initialBounds);
        CefRect cef_rect(
            physicalBounds.x,
            physicalBounds.y,
            std::max(1, physicalBounds.width),
            std::max(1, physicalBounds.height));
        
        // Use SetAsChild with the X11 window
        window_info.SetAsChild(x11win->window, cef_rect);
        
        // Ensure X11 is synced before creating browser
        Display* display = parentXDisplay;
        if (display) {
            XSync(display, False);
        }

        // For transparent windows, use windowless/OSR mode like macOS and Windows
        if (x11win->transparent) {
            // Use windowless (off-screen) rendering for transparency
            window_info.SetAsWindowless(x11win->window);
            // printf("CEF: Using windowless (OSR) mode for transparency\n");
        }
        
        
        CefBrowserSettings browser_settings;
        
        // Check if the parent window is transparent
        if (parentXWindow && x11win->transparent) {
            // For OSR transparent windows, use fully transparent background
            browser_settings.background_color = CefColorSetARGB(0, 0, 0, 0); // Fully transparent
            this->parentTransparent = true;
            // printf("CEF: Using transparent background for OSR mode\n");
        }
        
        // Create client
        client = new ElectrobunClient(
            webviewId,
            eventBridgeHandler,
            bunBridgeHandler,
            internalBridgeHandler,
            eventHandler,
            navigationCallback,
            nullptr,  // No GTK window needed
            isSandboxed
        );
        
        // Set parent window handle for proper CEF window parenting
        client->SetParentWindowHandle(x11win->window, x11win->connection->display);
        
        // Enable OSR for transparent windows
        if (x11win->transparent) {
            client->EnableOSR(
                x11win->window,
                x11win->display,
                std::max(1, physicalBounds.width),
                std::max(1, physicalBounds.height));
        }
        
        // Set up browser creation callback to notify CEFWebViewImpl when browser is ready
        client->SetBrowserCreatedCallback([this, windowId = x11win->windowId](CefRefPtr<CefBrowser> browser) {
            this->findSession.reset();
            this->browser = browser;
            
            CefWindowHandle handle = browser->GetHost()->GetWindowHandle();
            
            // Re-read full-size bounds after WM placement. Nested views retain
            // their latest fractional public frame. This callback runs after
            // OnAfterCreated's reparent step, so the final position is not reset.
            LogicalRect finalBounds = logicalBounds;
            if (fullSize) {
                queryParentPhysicalBounds(finalBounds);
            } else if (hasPendingFrame) {
                finalBounds = pendingFrame;
            }
            hasPendingFrame = false;
            resizeLogical(finalBounds, maskJSON.c_str());

            this->applyRequestedPageZoom();
            
            // Apply deferred initial transparent/passthrough state now that browser is ready
            // Don't apply transparency immediately - wait for page load to complete
            // (CEF navigation events will re-map the window, undoing our transparency)
            if (this->pendingStartPassthrough) {
                this->setPassthrough(true);
                this->pendingStartPassthrough = false;
                
                // Double-check that passthrough was applied
                CefWindowHandle handle = browser->GetHost()->GetWindowHandle();
                if (!handle) {
                    this->pendingStartPassthrough = true; // Keep pending
                }
            }
            
            // For transparent OSR windows, setup event handling
            if (this->parentTransparent) {
                this->osr_window_id_ = windowId;
                registerOSRClientForWindow(windowId, this->client);
                printf("CEF: Transparent window input handling enabled for window %u\n", windowId);
            }

            // Creation is asynchronous: loadURL/loadHTML may have replaced the
            // initial URL before this callback. Start only the latest request.
            traceCEFNavigation(webviewId, "apply-pending-url", this->deferredUrl);
            client->QueueNavigation(this->deferredUrl);
            this->deferredUrl.clear();
        });
        
        // Set up browser close callback to clear browser reference
        client->SetBrowserCloseCallback([this]() {
            // Don't acquire the mutex here - OnBeforeClose already has it
            this->findSession.reset();
            this->browser = nullptr;
            printf("CEF: Browser reference cleared in CEFWebViewImpl\n");
        });
        
        // Set up load end callback for deferred transparency and passthrough application
        client->SetLoadCommitCallback([this]() {
            this->applyRequestedPageZoom();
        });

        client->SetLoadEndCallback([this]() {
            this->applyRequestedPageZoom();
            if (this->pendingStartTransparent) {
                this->setTransparent(true);
                this->pendingStartTransparent = false;
            }
            if (this->pendingStartPassthrough) {
                this->setPassthrough(true);
                this->pendingStartPassthrough = false;
            }
            
            // Also re-apply passthrough if it was already set (in case it got reset)
            if (this->isMousePassthroughEnabled && !this->pendingStartPassthrough) {
                this->setPassthrough(true);
            }
        });
        
        // Add preload scripts to the client
        if (!electrobunPreloadScript.empty()) {
            client->AddPreloadScript(electrobunPreloadScript);
        }
        if (!customPreloadScript.empty()) {
            client->UpdateCustomPreloadScript(customPreloadScript);
        }
        
        // Create the browser with partition-specific request context
        CefRefPtr<CefRequestContext> requestContext = CreateRequestContextForPartition(partition.c_str(), webviewId);
        if (!requestContext) {
            printf("CEF: ERROR - CreateRequestContextForPartition returned null\n");
            creationFailed = true;
            return;
        }

        // Pass sandbox flag to renderer process via extra_info
        CefRefPtr<CefDictionaryValue> extra_info = CefDictionaryValue::Create();
        extra_info->SetBool("sandbox", isSandboxed);

        client->MarkInitialBrowserCreationPending();
        // Navigate in the creation callback so an initial URL scheduled by CEF
        // cannot overwrite a loadURL request made while creation was pending.
        bool create_result = CefBrowserHost::CreateBrowser(window_info, client, "", browser_settings, extra_info, requestContext);
        
        if (!create_result) {
            client->ResolveInitialBrowserCreationPending();
            printf("CEF: CreateBrowser returned false\n");
            creationFailed = true;
        } else {
            // Add this webview to the X11 window's child list.
            // The actual handle is available asynchronously in OnAfterCreated.
            x11win->childWindows.push_back(0);
        }
    }
    
    // Removed createCEFBrowserInX11Window and createCEFBrowserDeferred - functionality moved to createCEFBrowser
    
    void syncCEFPositionWithFrame(const LogicalRect& frame) {
        CefRefPtr<CefBrowser> browserRef;
        {
            std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
            browserRef = browser;
        }
        if (!browserRef || !parentXDisplay) return;

        CefRefPtr<CefBrowserHost> host = browserRef->GetHost();
        if (!host) return;
        const CefWindowHandle cefWindow = host->GetWindowHandle();
        if (!cefWindow) return;

        XWindowAttributes current = {};
        if (!XGetWindowAttributes(
                parentXDisplay, static_cast<Window>(cefWindow), &current)) {
            // Asynchronous creation may not have installed the child XID yet;
            // pendingFrame is retried after OnAfterCreated/reparenting.
            return;
        }

        const LinuxPhysicalRect physicalBounds = toX11BoundsRect(frame);
        const int physicalWidth = std::max(1, physicalBounds.width);
        const int physicalHeight = std::max(1, physicalBounds.height);
        const bool moved =
            current.x != physicalBounds.x || current.y != physicalBounds.y;
        const bool resized =
            current.width != physicalWidth || current.height != physicalHeight;

        if (moved || resized) {
            XMoveResizeWindow(
                parentXDisplay,
                static_cast<Window>(cefWindow),
                physicalBounds.x,
                physicalBounds.y,
                physicalWidth,
                physicalHeight);
            if (resized) {
                // CEF may observe the child from a separate X connection.
                // Complete the server-side resize before notifying its host.
                XSync(parentXDisplay, False);
            } else {
                XFlush(parentXDisplay);
            }
        }

        lastAppliedScaleFactor = x11BoundsScaleFactor();
        if (resized) {
            // Notify only after X11 has accepted the new physical size. Pure
            // moves must not trigger a layout/repaint storm.
            host->WasResized();
        }
    }
    
    // Event handling will be implemented separately after global declarations
    
    void syncCEFPositionWithWidget() {
        if (!browser || !widget) {
            printf("CEF: Cannot sync - browser=%p, widget=%p\n", browser.get(), widget);
            return;
        }
        
        // Get the GTK widget's position relative to the parent window
        GtkWidget* parentWidget = gtk_widget_get_parent(widget);
        if (!parentWidget) {
            printf("CEF: Cannot sync - no parent widget\n");
            return;
        }
        
        // Get widget size first
        GtkAllocation allocation;
        gtk_widget_get_allocation(widget, &allocation);
        
        // Try to get absolute position on screen
        gint absX, absY;
        gdk_window_get_origin(gtk_widget_get_window(gtk_widget_get_toplevel(widget)), &absX, &absY);
        
        // Use the allocation position directly
        int finalX = allocation.x;
        int finalY = allocation.y;
        int finalWidth = MAX(allocation.width, 1);
        int finalHeight = MAX(allocation.height, 1);
        
        // Move the CEF browser window to match the widget position
        CefWindowHandle cefWindow = browser->GetHost()->GetWindowHandle();
        
        if (cefWindow && parentXDisplay) {
            Display* display = parentXDisplay;
            
            // Validate CEF window handle before using it
            XWindowAttributes attrs;
            int result = XGetWindowAttributes(display, cefWindow, &attrs);
            
            if (result == 0) {
                // Skip positioning for now - this is likely during initial creation
                return;
            }
            
            XMoveResizeWindow(display, cefWindow, finalX, finalY, finalWidth, finalHeight);
            XFlush(display);
            

        } else {
            printf("CEF: [SYNC_WIDGET] No CEF window handle available\n");
        }
    }
    
    void retryPositioning() {
        if (browser && widget) {
            // Try to sync position with the current widget allocation
            GtkAllocation allocation;
            gtk_widget_get_allocation(widget, &allocation);
            
            LogicalRect frame = {
                static_cast<double>(allocation.x),
                static_cast<double>(allocation.y),
                static_cast<double>(allocation.width),
                static_cast<double>(allocation.height),
            };
            
            syncCEFPositionWithFrame(frame);
        }
    }
    
    void loadURL(const char* urlString) override {
        OperationGuard guard;
        if (!guard.isValid() || !urlString) return;
        if (*urlString && std::strcmp(urlString, "about:blank")) resourceBootstrap = false;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        if (browser) {
            traceCEFNavigation(webviewId, "request-url", urlString);
            client->QueueNavigation(urlString);
        } else {
            traceCEFNavigation(webviewId, "queue-url", urlString);
            deferredUrl = urlString;
        }
    }
    
    void loadHTML(const char* htmlString) override {
        if (!htmlString) return;
        // Use the same pending-navigation path as loadURL during creation.
        std::string dataUri = "data:text/html;charset=utf-8,";
        dataUri += htmlString;
        loadURL(dataUri.c_str());
    }
    
    void goBack() override {
        OperationGuard guard;
        if (!guard.isValid()) return;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        if (browser) {
            browser->GoBack();
        }
    }
    
    void goForward() override {
        OperationGuard guard;
        if (!guard.isValid()) return;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        if (browser) {
            browser->GoForward();
        }
    }
    
    void reload() override {
        OperationGuard guard;
        if (!guard.isValid()) return;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        if (browser) {
            browser->Reload();
        }
    }
    
    void removeInternal(bool parentIsBeingDestroyed) {
        if (isRemoved) return;
        // Teardown must remain valid after stopEventLoop sets g_shuttingDown;
        // OperationGuard intentionally rejects new work in that state, but a
        // parent XID may not be destroyed until paint/input callbacks detach.
        isRemoved = true;

        // Remove from global webview map first
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            const auto it = g_webviewMap.find(webviewId);
            if (it != g_webviewMap.end() && it->second.get() == this) {
                webviewHTML.retire(webviewId, this);
                g_webviewMap.erase(it);
            }
        }

        CefRefPtr<CefBrowser> browser_to_close;
        GtkWidget* widget_to_destroy = nullptr;
        
        {
            std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
            
            browser_to_close = browser;
            widget_to_destroy = widget;
            
            // Clear our references immediately
            browser = nullptr;
            widget = nullptr;
        }

        // The client may outlive this view while asynchronous creation, load, or
        // close callbacks are still pending. It also closes a browser that is
        // created after this view has already been removed.
        if (client) {
            client->DetachOwnerCallbacks();
        }

        // Parent destruction and global shutdown cannot leave a close request
        // queued behind the XDestroyWindow that invalidates the child XID.
        if (browser_to_close) {
            if (parentIsBeingDestroyed || g_shuttingDown.load()) {
                browser_to_close->GetHost()->CloseBrowser(true);
            } else {
                g_idle_add([](gpointer data) -> gboolean {
                    auto* browser_ref =
                        static_cast<CefRefPtr<CefBrowser>*>(data);
                    if (*browser_ref) {
                        (*browser_ref)->GetHost()->CloseBrowser(false);
                    }
                    delete browser_ref;
                    return G_SOURCE_REMOVE;
                }, new CefRefPtr<CefBrowser>(browser_to_close));
            }
        }
        
        // Destroy widget asynchronously. The parent window may destroy this
        // widget via gtk_widget_destroy cascade first; the reference keeps its
        // memory valid until this callback runs (destroy is then idempotent).
        if (widget_to_destroy) {
            g_object_ref(widget_to_destroy);
            g_idle_add([](gpointer data) -> gboolean {
                GtkWidget* widget = static_cast<GtkWidget*>(data);
                gtk_widget_hide(widget);
                gtk_widget_destroy(widget);
                g_object_unref(widget);
                return G_SOURCE_REMOVE;
            }, widget_to_destroy);
        }
    }

    void removeForParentDestruction() {
        removeInternal(true);
    }

    void remove() override {
        removeInternal(false);
    }
    
    bool canGoBack() override {
        OperationGuard guard;
        if (!guard.isValid()) return false;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        return browser ? browser->CanGoBack() : false;
    }
    
    bool canGoForward() override {
        OperationGuard guard;
        if (!guard.isValid()) return false;
        
        std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
        return browser ? browser->CanGoForward() : false;
    }
    
    void evaluateJavaScriptWithNoCompletion(const char* jsString) override {
        OperationGuard guard;
        if (!guard.isValid() || !jsString || strlen(jsString) == 0) {
            if (jsString && strlen(jsString) == 0) {
                printf("CEF: evaluateJavaScriptWithNoCompletion called with empty jsString\n");
            }
            return;
        }
        
        // Get browser reference without holding lock for JS execution
        CefRefPtr<CefBrowser> browserRef;
        {
            std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
            browserRef = browser;
        }
        
        if (!browserRef) {
            return;
        }
        
        CefRefPtr<CefFrame> frame = browserRef->GetMainFrame();
        if (!frame) {
            printf("CEF: evaluateJavaScriptWithNoCompletion - GetMainFrame returned NULL\n");
            return;
        }
        
        frame->ExecuteJavaScript(CefString(jsString), CefString(""), 0);
    }
    
    void callAsyncJavascript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) override {
        // TODO: Implement async javascript execution with completion handler
        evaluateJavaScriptWithNoCompletion(jsString);
    }
    
    void addPreloadScriptToWebView(const char* jsString) override {
        electrobunPreloadScript = jsString ? jsString : "";
        if (client) {
            if (!electrobunPreloadScript.empty()) client->resources.revoke();
            client->AddPreloadScript(electrobunPreloadScript);
        }
    }
    
    void updateCustomPreloadScript(const char* jsString) override {
        customPreloadScript = jsString ? jsString : "";
        if (client) {
            if (!customPreloadScript.empty()) client->resources.revoke();
            client->UpdateCustomPreloadScript(customPreloadScript);
        }
    }
    
    void resize(const GdkRectangle& frame, const char* masksJson) override {
        resizeLogical(
            {
                static_cast<double>(frame.x),
                static_cast<double>(frame.y),
                static_cast<double>(frame.width),
                static_cast<double>(frame.height),
            },
            masksJson);
    }

    void resizeLogical(const LogicalRect& frame, const char* masksJson) override {
        OperationGuard guard;
        if (!guard.isValid()) return;

        // Internal relayouts may pass maskJSON.c_str(); copy before assigning
        // the destination string so that aliased storage cannot be invalidated.
        const std::string nextMasks = masksJson ? masksJson : "";
        rememberLogicalBounds(frame);
        maskJSON = nextMasks;

        CefRefPtr<CefBrowser> browserRef;
        {
            std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
            browserRef = browser;
        }
        if (!browserRef) {
            pendingFrame = frame;
            hasPendingFrame = true;
            return;
        }

        if (parentTransparent && client) {
            const LinuxPhysicalRect physicalBounds = toX11BoundsRect(frame);
            client->UpdateOSRSize(
                std::max(1, physicalBounds.width),
                std::max(1, physicalBounds.height));
            lastAppliedScaleFactor = x11BoundsScaleFactor();
            browserRef->GetHost()->WasResized();
            browserRef->GetHost()->Invalidate(PET_VIEW);
        } else {
            syncCEFPositionWithFrame(frame);
        }

        // Apply visual mask if maskJSON is provided
        // Check if masksJson is nullptr, empty, or just "[]" (empty array)
        if (!maskJSON.empty() && maskJSON != "[]") {
            applyVisualMask();
        } else {
            // If no masks, remove any existing masks
            removeMasks();
        }
    }

    void handleParentGeometryChanged(
        bool moved,
        bool resized,
        int width,
        int height
    ) {
        CefRefPtr<CefBrowser> browserRef;
        {
            std::lock_guard<std::mutex> lock(g_cefBrowserMutex);
            browserRef = browser;
        }
        if (!browserRef) return;

        CefRefPtr<CefBrowserHost> host = browserRef->GetHost();
        if (!host) return;

        if (moved || resized) {
            // Update CEF's display/DPR model before any scale-driven resize.
            host->NotifyScreenInfoChanged();
            host->NotifyMoveOrResizeStarted();
        }

        if (fullSize && resized) {
            LogicalRect actualBounds = {
                0.0, 0.0, static_cast<double>(width), static_cast<double>(height)};
            queryParentPhysicalBounds(actualBounds);
            resizeLogical(actualBounds, maskJSON.c_str());
        } else if (!fullSize) {
            const double nextScaleFactor = parentDeviceScaleFactor();
            const bool scaleChanged =
                std::abs(nextScaleFactor - lastAppliedScaleFactor) > 0.0001;
            if (scaleChanged) {
                resizeLogical(logicalBounds, maskJSON.c_str());
            }
        }

    }
    
    void applyVisualMask() override {
        
        if (!browser || maskJSON.empty()) {
            return;
        }
        
        // Parse mask rectangles from JSON
        std::vector<MaskRect> masks = parseMaskJson(maskJSON);
        if (masks.empty()) {
            return;
        }
        
        // Get the CEF browser's X11 window
        CefWindowHandle window = browser->GetHost()->GetWindowHandle();
        if (!window) {
            return;
        }
        
        Display* display = parentXDisplay;
        if (!display) return;

        const LogicalRect clippedBounds = clippedLogicalBounds(logicalBounds);
        const double scaleFactor = x11BoundsScaleFactor();
        
        // Convert local mask edges against the original view origin, then
        // express them relative to the clipped child origin. This keeps holes
        // aligned at fractional scale and while a child is scrolled offscreen.
        std::vector<XRectangle> xrects;
        for (const auto& mask : masks) {
            const LinuxPhysicalRect physicalMask =
                logicalSubrectToLinuxPhysicalRect(
                    clippedBounds.x,
                    clippedBounds.y,
                    logicalBounds.x + mask.x - clippedBounds.x,
                    logicalBounds.y + mask.y - clippedBounds.y,
                    mask.width,
                    mask.height,
                    scaleFactor);
            const LinuxXRectangleFields fields =
                linuxPhysicalRectToXRectangleFields(physicalMask);
            if (fields.width == 0 || fields.height == 0) continue;
            XRectangle rect = {fields.x, fields.y, fields.width, fields.height};
            xrects.push_back(rect);
        }
        
        // Apply the shape mask to the X11 window. Rebuild the base even when
        // every parsed hole clips to zero so an older shape cannot linger.
        {
            // First, create the base shape (full window rectangle)
            LinuxPhysicalRect physicalBase = toX11BoundsRect(logicalBounds);
            physicalBase.x = 0;
            physicalBase.y = 0;
            const LinuxXRectangleFields baseFields =
                linuxPhysicalRectToXRectangleFields(physicalBase);
            XRectangle baseRect = {
                baseFields.x,
                baseFields.y,
                baseFields.width,
                baseFields.height};
            
            // Set the base shape to the full window
            XShapeCombineRectangles(display, window, ShapeBounding, 0, 0,
                                   &baseRect, 1, ShapeSet, YXBanded);
            if (!isMousePassthroughEnabled) {
                XShapeCombineRectangles(display, window, ShapeInput, 0, 0,
                                       &baseRect, 1, ShapeSet, YXBanded);
            }
            
            // Subtract each mask rectangle individually
            for (size_t i = 0; i < xrects.size(); i++) {
                XShapeCombineRectangles(display, window, ShapeBounding, 0, 0,
                                       &xrects[i], 1, ShapeSubtract, YXBanded);
                if (!isMousePassthroughEnabled) {
                    XShapeCombineRectangles(display, window, ShapeInput, 0, 0,
                                           &xrects[i], 1, ShapeSubtract, YXBanded);
                }
            }
            
            XFlush(display);
        }
    }
    
    void removeMasks() override {
        if (!browser) {
            return;
        }
        
        // Get the CEF browser's X11 window
        CefWindowHandle window = browser->GetHost()->GetWindowHandle();
        if (!window) {
            return;
        }
        
        Display* display = parentXDisplay;
        if (!display) return;
        
        // Reset the window shape to be fully opaque/visible
        // This removes any existing shape mask
        XShapeCombineMask(display, window, ShapeBounding, 0, 0, None, ShapeSet);
        if (!isMousePassthroughEnabled) {
            XShapeCombineMask(display, window, ShapeInput, 0, 0, None, ShapeSet);
        }
        XFlush(display);
        
        // Clear the mask JSON
        maskJSON.clear();
    }
    
    void toggleMirrorMode(bool enable) override {
        mirrorModeEnabled = enable;
        // TODO: Implement mirror mode for CEF
    }
    
    void setHidden(bool hidden) override {
        if (browser) {
            // Use X11 APIs to show/hide the CEF window
            CefWindowHandle window = browser->GetHost()->GetWindowHandle();
            if (window && parentXDisplay) {
                Display* display = parentXDisplay;
                if (hidden) {
                    XUnmapWindow(display, window);
                } else {
                    XMapWindow(display, window);
                }
                XFlush(display);
            }
        }
    }
    
    void setTransparent(bool transparent) override {
        // Use the same approach as setHidden: XUnmapWindow/XMapWindow
        if (browser) {
            CefWindowHandle window = browser->GetHost()->GetWindowHandle();
            if (window && parentXDisplay) {
                Display* display = parentXDisplay;
                if (transparent) {
                    XUnmapWindow(display, window);
                } else {
                    XMapWindow(display, window);
                    
                    // When making visible again, sync position to ensure it's in the right place
                    // This is needed because unmapped windows don't receive position updates
                    if (logicalBounds.width && logicalBounds.height) {
                        syncCEFPositionWithFrame(logicalBounds);
                    }
                }
                XFlush(display);
            }
        }
    }
    
    void setPassthrough(bool enable) override {
        AbstractView::setPassthrough(enable); // Set the flag

        if (browser) {
            // Use X11 input shape extension for mouse passthrough
            CefWindowHandle window = browser->GetHost()->GetWindowHandle();
            if (window && parentXDisplay) {
                Display* display = parentXDisplay;
                if (enable) {
                    // Make window invisible to mouse events
                    XRectangle rect = {0, 0, 0, 0}; // Empty rectangle
                    XShapeCombineRectangles(display, window, ShapeInput, 0, 0,
                                           &rect, 1, ShapeSet, YXBanded);
                } else {
                    if (!maskJSON.empty() && maskJSON != "[]") {
                        applyVisualMask();
                    } else {
                        XShapeCombineMask(
                            display, window, ShapeInput, 0, 0, None, ShapeSet);
                    }
                }
                XFlush(display);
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
        if (!browser) return;

        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (host) {
            CefWindowInfo devToolsInfo;
            devToolsInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
            host->ShowDevTools(devToolsInfo, nullptr, CefBrowserSettings(), CefPoint());
        }
    }

    void closeDevTools() override {
        if (!browser) return;

        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (host) {
            host->CloseDevTools();
        }
    }

    void toggleDevTools() override {
        if (!browser) return;

        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (host) {
            if (host->HasDevTools()) {
                host->CloseDevTools();
            } else {
                CefWindowInfo devToolsInfo;
                devToolsInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
                host->ShowDevTools(devToolsInfo, nullptr, CefBrowserSettings(), CefPoint());
            }
        }
    }
};

static void removeCEFViewsForParentWindow(Window parent_window) {
    std::vector<std::shared_ptr<CEFWebViewImpl>> views_to_remove;
    {
        std::lock_guard<std::mutex> lock(g_webviewMapMutex);
        for (const auto& [id, view] : g_webviewMap) {
            (void)id;
            auto cef_view = std::dynamic_pointer_cast<CEFWebViewImpl>(view);
            if (cef_view && cef_view->parentXWindow == parent_window && !cef_view->isRemoved) {
                views_to_remove.push_back(std::move(cef_view));
            }
        }
    }

    // Teardown erases g_webviewMap; never invoke it while holding the map lock.
    // The parent-specific path is unconditional during global shutdown.
    for (const auto& view : views_to_remove) {
        view->removeForParentDestruction();
    }
}

// Container for managing multiple webviews
class ContainerView {
public:
    GtkWidget* window;
    GtkWidget* overlay;
    std::vector<std::shared_ptr<AbstractView>> abstractViews;
    AbstractView* activeWebView = nullptr;
    uint32_t windowId;
    WindowCloseCallback closeCallback;
    WindowShouldCloseHandler shouldCloseCallback;
    WindowMoveCallback moveCallback;
    WindowResizeCallback resizeCallback;
    WindowFocusCallback focusCallback;
    WindowBlurCallback blurCallback;
    WindowKeyHandler keyCallback;
  
    ContainerView(GtkWidget* window) : window(window), windowId(0), closeCallback(nullptr), shouldCloseCallback(nullptr), moveCallback(nullptr), resizeCallback(nullptr), focusCallback(nullptr), blurCallback(nullptr), keyCallback(nullptr) {


        // Create an overlay container as the main container
        overlay = gtk_overlay_new();
        gtk_widget_set_hexpand(overlay, TRUE);
        gtk_widget_set_vexpand(overlay, TRUE);
        gtk_container_add(GTK_CONTAINER(window), overlay);
        
        gtk_widget_show(overlay);
    }
    
    ContainerView(GtkWidget* window, uint32_t windowId, WindowCloseCallback closeCallback, WindowShouldCloseHandler shouldCloseCallback, WindowMoveCallback moveCallback, WindowResizeCallback resizeCallback, WindowFocusCallback focusCallback, WindowBlurCallback blurCallback, WindowKeyHandler keyCallback)
        : window(window), windowId(windowId), closeCallback(closeCallback), shouldCloseCallback(shouldCloseCallback), moveCallback(moveCallback), resizeCallback(resizeCallback), focusCallback(focusCallback), blurCallback(blurCallback), keyCallback(keyCallback) {
        // Create an overlay container as the main container
        overlay = gtk_overlay_new();
        gtk_widget_set_hexpand(overlay, TRUE);
        gtk_widget_set_vexpand(overlay, TRUE);
        gtk_container_add(GTK_CONTAINER(window), overlay);
        
        gtk_widget_show(overlay);
    }
    
    
    void addWebview(std::shared_ptr<AbstractView> view, double x = 0, double y = 0) {
        abstractViews.insert(abstractViews.begin(), view);
        if (view->widget) {
            // Prevent webview from affecting window size
            g_object_set(view->widget,
                        "expand", FALSE,
                        "hexpand", FALSE,
                        "vexpand", FALSE,
                        NULL);
            
            // Add webview to overlay container
            if (abstractViews.size() == 1) {
                // First webview becomes the base layer (determines overlay size)
                g_object_set(view->widget,
                            "expand", TRUE,
                            "hexpand", TRUE,
                            "vexpand", TRUE,
                            NULL);

                gtk_container_add(GTK_CONTAINER(overlay), view->widget);
                
                // Now that widget is anchored, realize it for rendering
                gtk_widget_realize(view->widget);
                
                // Apply pending transparency/passthrough flags now that widget is realized
                if (view->pendingStartTransparent) {
                    view->setTransparent(true);
                    view->pendingStartTransparent = false;
                }
                if (view->pendingStartPassthrough) {
                    view->setPassthrough(true);
                    view->pendingStartPassthrough = false;
                }
            } else if (view->fullSize) {
                // Full-size subsequent webview: add directly as overlay (same as first webview)
                // Set it to expand and fill the overlay
                g_object_set(view->widget,
                            "expand", TRUE,
                            "hexpand", TRUE,
                            "vexpand", TRUE,
                            NULL);

                gtk_overlay_add_overlay(GTK_OVERLAY(overlay), view->widget);

                // Now that widget is anchored, realize it for rendering
                gtk_widget_realize(view->widget);

                // Apply pending transparency/passthrough flags now that widget is realized
                if (view->pendingStartTransparent) {
                    view->setTransparent(true);
                    view->pendingStartTransparent = false;
                }
                if (view->pendingStartPassthrough) {
                    view->setPassthrough(true);
                    view->pendingStartPassthrough = false;
                }
            } else {
                // For OOPIFs, wrap in a fixed container to enforce size constraints
                GtkWidget* wrapper = gtk_fixed_new();
                gtk_widget_set_size_request(wrapper, 1, 1); // Don't affect overlay size
                gtk_widget_set_halign(wrapper, GTK_ALIGN_START);
                gtk_widget_set_valign(wrapper, GTK_ALIGN_START);

                // Make wrapper receive no events (pass through to widgets below)
                gtk_widget_set_events(wrapper, 0);
                gtk_widget_set_can_focus(wrapper, FALSE);

                // Add webview to wrapper at 0,0
                gtk_fixed_put(GTK_FIXED(wrapper), view->widget, 0, 0);
                g_object_set_data(G_OBJECT(view->widget), "wrapper", wrapper);

                // Add wrapper as overlay layer
                gtk_overlay_add_overlay(GTK_OVERLAY(overlay), wrapper);

                // The wrapper is exactly the positioned webview's allocation.
                // It must remain an input target; the WGPU layer's XShape hole
                // handles pass-through outside this rectangle.
                gtk_overlay_set_overlay_pass_through(GTK_OVERLAY(overlay), wrapper, FALSE);

                // Position wrapper using margins (will be updated in resize)
                gtk_widget_set_margin_start(wrapper, (int)x);
                gtk_widget_set_margin_top(wrapper, (int)y);

                gtk_widget_show(wrapper);

                // Realize only after the wrapper is attached to the toplevel.
                // Realizing while the GtkFixed is still unanchored is rejected
                // by GTK and can leave positioned WebKit views without a surface.
                gtk_widget_realize(view->widget);

                // Apply pending transparency/passthrough flags now that widget is realized
                if (view->pendingStartTransparent) {
                    view->setTransparent(true);
                    view->pendingStartTransparent = false;
                }
                if (view->pendingStartPassthrough) {
                    view->setPassthrough(true);
                    view->pendingStartPassthrough = false;
                }
            }
            
            if (auto* webKitView = dynamic_cast<WebKitWebViewImpl*>(view.get())) {
                webKitView->applyVisibilityState();
            } else {
                gtk_widget_show(view->widget);
            }
        }
    }
    
    void removeView(uint32_t webviewId) {
        auto it = std::find_if(abstractViews.begin(), abstractViews.end(),
            [webviewId](const std::shared_ptr<AbstractView>& view) {
                return view->webviewId == webviewId;
            });
        
        if (it != abstractViews.end()) {
            if ((*it)->widget) {
                gtk_widget_destroy((*it)->widget);
            }
            abstractViews.erase(it);
        }
    }
    
    void resizeAutoSizingViews(int width, int height) {
        // Skip if no webviews have been added yet (timing issue during window creation)
        if (abstractViews.empty()) {
            return;
        }
        
        GdkRectangle frame = { 0, 0, width, height };
        
        for (auto& view : abstractViews) {
            // Skip removed webviews
            if (view->isRemoved) {
                continue;
            }
            
            if (view->fullSize) {
                // GTK emits configure-event for window moves as well as resizes.
                // A pure move must not reconfigure a full-size WGPU child: doing
                // so with an empty mask removes native-layer holes even though
                // their view-local geometry has not changed.
                const GdkRectangle currentBounds = view->visualBounds;
                if (currentBounds.x == 0 &&
                    currentBounds.y == 0 &&
                    currentBounds.width == width &&
                    currentBounds.height == height) {
                    continue;
                }

                // Auto-resize webviews should fill the entire window
                // Preserve any native-layer masks while the SDK computes and
                // applies updated anchor geometry for the new client size.
                const std::string masks = view->maskJSON;
                view->resize(frame, masks.c_str());
            }
            // OOPIFs (fullSize=false) keep their positioning and don't auto-resize
            // The JavaScript ResizeObserver will handle repositioning them
        }
    }
};

// Window configure callback for move and resize events
static gboolean onWindowConfigure(GtkWidget* widget, GdkEventConfigure* event, gpointer user_data) {
    ContainerView* container = static_cast<ContainerView*>(user_data);
    if (container) {
        // Handle resize events
        container->resizeAutoSizingViews(event->width, event->height);
        
        // Handle move events - call the move callback with position
        if (container->moveCallback) {
            container->moveCallback(container->windowId, event->x, event->y);
        }
        
        // Handle resize events - call the resize callback with position and size
        if (container->resizeCallback) {
            container->resizeCallback(container->windowId, event->x, event->y, event->width, event->height);
        }
    }
    return FALSE; // Let other handlers process this event too
}

// Mouse move callback for debugging
static gboolean onMouseMove(GtkWidget* widget, GdkEventMotion* event, gpointer user_data) {

    return FALSE; // Let other handlers process this event too
}

// Window delete event callback - handles X button clicks
static gboolean onWindowDeleteEvent(GtkWidget* widget, GdkEvent* event, gpointer user_data) {
    ContainerView* container = static_cast<ContainerView*>(user_data);
    if (container) {
        if (container->shouldCloseCallback) {
            container->shouldCloseCallback(container->windowId);
            return TRUE;
        }
        windows::closing(GTK_WINDOW(widget));
        if (container->closeCallback) {
            container->closeCallback(container->windowId);
        }
    }
    
    // Hide the window immediately to give user feedback
    gtk_widget_hide(widget);
    
    // Schedule the window destruction on the next iteration of the main loop
    // This allows the callback to complete before destroying the window
    g_idle_add_full(G_PRIORITY_HIGH, [](gpointer data) -> gboolean {
        GtkWidget* window = GTK_WIDGET(data);
        gtk_widget_destroy(window);
        return G_SOURCE_REMOVE;
    }, widget, nullptr);
    
    // Return TRUE to prevent the default handler from running
    // We're handling the destruction ourselves
    return TRUE;
}

// Tray implementation using AppIndicator
#ifndef NO_APPINDICATOR
class TrayItem {
public:
    uint32_t trayId;
    AppIndicator* indicator;
    GtkWidget* menu;
    ZigStatusItemHandler clickHandler;
    std::string title;
    std::string imagePath;
    images::TrayImage nativeImage;
    
    TrayItem(uint32_t id, const char* title, const char* pathToImage, bool isTemplate, ZigStatusItemHandler handler) 
        : trayId(id), indicator(nullptr), menu(nullptr), clickHandler(handler),
          title(title ? title : ""), imagePath(pathToImage ? pathToImage : "") {
        
        // Hide/show recreates the native tray while the previous indicator
        // may still be registered on D-Bus, so the ID must be unique per
        // instance, not per tray: AppIndicator derives its object path from it.
        static std::atomic<uint64_t> nextIndicatorInstance{0};
        std::string indicatorId = "electrobun-tray-" + std::to_string(id) + "-" +
            std::to_string(nextIndicatorInstance.fetch_add(1));
        
        // Create app indicator
        indicator = app_indicator_new(indicatorId.c_str(), 
                                    !imagePath.empty() ? imagePath.c_str() : "application-default-icon",
                                    APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
        
        if (indicator) {
            app_indicator_set_status(indicator, APP_INDICATOR_STATUS_ACTIVE);
            
            if (!this->title.empty()) {
                app_indicator_set_title(indicator, title);
            }
            
            // Create default menu (required for AppIndicator)
            createDefaultMenu();
        }
    }
    
    ~TrayItem() {
        if (indicator) {
            app_indicator_set_status(indicator, APP_INDICATOR_STATUS_PASSIVE);
        }
        // The indicator may own the menu's last reference, so destroy the menu
        // before releasing the indicator.
        if (menu) {
            gtk_widget_destroy(menu);
        }
        if (indicator) {
            g_object_unref(indicator);
        }
    }
    
    void setTitle(const char* newTitle) {
        title = newTitle ? newTitle : "";
        if (indicator) {
            app_indicator_set_title(indicator, title.c_str());
        }
    }
    
    void setImage(const char* newImage) {
        imagePath = newImage ? newImage : "";
        if (indicator && !imagePath.empty()) {
            app_indicator_set_icon_full(indicator, imagePath.c_str(), "Electrobun Tray Icon");
            nativeImage.clear();
        }
    }
    
    void setMenu(const char* jsonString) {
        if (menu) {
            gtk_widget_destroy(menu);
            menu = nullptr;
        }
        
        if (!jsonString || strlen(jsonString) == 0) {
            createDefaultMenu();
            return;
        }
        
        // Parse JSON menu configuration using our simple parser
        try {
            std::vector<MenuJsonValue> menuItems = parseMenuJson(std::string(jsonString));
            menu = createMenuFromParsedItems(menuItems, this->clickHandler, trayId);
            
            if (menu) {
                gtk_widget_show_all(menu);
                if (indicator) {
                    app_indicator_set_menu(indicator, GTK_MENU(menu));
                }
            }
        } catch (const std::exception& e) {
            // Fallback to default menu
            createDefaultMenu();
        }
    }
    
private:
    void createDefaultMenu() {
        menu = gtk_menu_new();
        
        GtkWidget* defaultItem = gtk_menu_item_new_with_label("Electrobun App");
        gtk_widget_set_sensitive(defaultItem, FALSE);
        gtk_menu_shell_append(GTK_MENU_SHELL(menu), defaultItem);
        
        gtk_widget_show_all(menu);
        
        if (indicator) {
            app_indicator_set_menu(indicator, GTK_MENU(menu));
        }
    }
    
    static void onMenuItemClick(GtkMenuItem* menuItem, gpointer userData) {
        TrayItem* tray = static_cast<TrayItem*>(userData);
        if (tray->clickHandler) {
            dispatchMenuCallback(tray->clickHandler, tray->trayId, "menu-click");
        }
    }
    
    static void onQuitClick(GtkMenuItem* menuItem, gpointer userData) {
        TrayItem* tray = static_cast<TrayItem*>(userData);
        if (tray->clickHandler) {
            dispatchMenuCallback(tray->clickHandler, tray->trayId, "quit");
        }
    }
};
#endif // NO_APPINDICATOR

// Global state
static std::map<uint32_t, std::shared_ptr<ContainerView>> g_containers;
static std::mutex g_containersMutex;
#ifndef NO_APPINDICATOR
static std::map<uint32_t, std::shared_ptr<TrayItem>> g_trays;
static std::mutex g_traysMutex;
#endif
static bool g_gtkInitialized = false;
static std::mutex g_gtkInitMutex;
static std::condition_variable g_gtkInitCondition;

// Window dragging state
static GtkWidget* g_draggedWindow = nullptr;
static gint g_dragStartX = 0;
static gint g_dragStartY = 0;
static guint g_motionHandlerId = 0;
static guint g_buttonReleaseHandlerId = 0;

// X11 window management
static std::map<uint32_t, std::shared_ptr<X11Window>> g_x11_windows;
static std::map<Window, uint32_t> g_x11_window_to_id;
static std::map<Window, uint32_t> g_x11_child_window_to_parent_id;
static std::mutex g_x11WindowsMutex;

static void removeWGPUViewsForParentWindow(Window parent_window) {
    std::vector<std::shared_ptr<WGPUViewImpl>> views_to_remove;
    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (auto it = g_wgpuViewMap.begin(); it != g_wgpuViewMap.end();) {
            auto wgpu_view = std::dynamic_pointer_cast<WGPUViewImpl>(it->second);
            if (wgpu_view && wgpu_view->parentXWindow == parent_window &&
                !wgpu_view->isRemoved) {
                views_to_remove.push_back(wgpu_view);
                it = g_wgpuViewMap.erase(it);
            } else {
                ++it;
            }
        }
    }

    // The resize queue and X11 child routing table both store non-owning view
    // state, so detach them before releasing the registry's shared_ptr.
    for (const auto& view : views_to_remove) {
        g_pendingResizeQueue.remove(view.get());

        if (view->xWindow) {
            std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
            g_x11_child_window_to_parent_id.erase(view->xWindow);
            if (view->inputXWindow) {
                g_x11_child_window_to_parent_id.erase(view->inputXWindow);
            }
        }

        view->remove();
    }
}

static uint32_t modifiersFromX11State(unsigned int state) {
    uint32_t modifiers = 0;
    if (state & ShiftMask) modifiers |= 1u << 0;
    if (state & ControlMask) modifiers |= 1u << 1;
    if (state & Mod1Mask) modifiers |= 1u << 2;
    if (state & Mod4Mask) modifiers |= 1u << 3;
    return modifiers;
}

static uint64_t mouseButtonsFromGdkModifiers(GdkModifierType modifiers) {
    uint64_t buttons = 0;
    if (modifiers & GDK_BUTTON1_MASK) buttons |= 1ull << 0;
    if (modifiers & GDK_BUTTON3_MASK) buttons |= 1ull << 1;
    if (modifiers & GDK_BUTTON2_MASK) buttons |= 1ull << 2;
    return buttons;
}

static void focusX11Window(Display* display, Window window) {
    if (!display || !window) return;
    XRaiseWindow(display, window);
    XSetInputFocus(display, window, RevertToParent, CurrentTime);
    XFlush(display);
}

// Helper function to get ContainerView overlay for a window
GtkWidget* getContainerViewOverlay(GtkWidget* window) {
    std::lock_guard<std::mutex> lock(g_containersMutex);
    for (auto& [id, container] : g_containers) {
        if (container->window == window) {
            return container->overlay;
        }
    }
    return nullptr;
}

static std::shared_ptr<ContainerView> getContainerViewForWindow(GtkWidget* window) {
    std::lock_guard<std::mutex> lock(g_containersMutex);
    for (auto& [id, container] : g_containers) {
        if (container->window == window) {
            return container;
        }
    }
    return nullptr;
}

// GTK_IS_WIDGET dereferences a GTypeInstance. Opaque SDK handles can
// instead point to a plain X11Window. Compare pointer identities first:
// createGTKWindow is also callable directly in CEF-enabled processes.
static bool usesGtkWindow(void* raw) {
    // Only inspect the opposite registry, normally empty.
    if (isCEFAvailable()) {
        std::lock_guard<std::mutex> lock(g_containersMutex);
        for (const auto& entry : g_containers) {
            if (entry.second && entry.second->window == raw) return true;
        }
        return false;
    }
    // GTK teardown may have unregistered the container already. Keep that
    // path working without ever asking GTK to inspect a live X11 parent.
    std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
    for (const auto& entry : g_x11_windows) {
        if (entry.second.get() == raw) return false;
    }
    return true;
}

// Menu item click callback
static void onMenuItemActivate(GtkMenuItem* menuItem, gpointer userData) {
    MenuItemData* itemData = static_cast<MenuItemData*>(userData);
    
    if (itemData && itemData->clickHandler) {
        try {
            dispatchMenuCallback(itemData->clickHandler, itemData->menuId, itemData->action.c_str());
        } catch (...) {
            // Handle exception silently
        }
    }
}

// Create GTK menu from parsed menu items
GtkWidget* createMenuFromParsedItems(const std::vector<MenuJsonValue>& items, ZigStatusItemHandler clickHandler, uint32_t trayId) {
    GtkWidget* menu = gtk_menu_new();
    
    for (const auto& item : items) {
        if (item.type == "divider" || item.type == "separator") {
            // Create separator
            GtkWidget* separator = gtk_separator_menu_item_new();
            gtk_menu_shell_append(GTK_MENU_SHELL(menu), separator);
        } else {
            // Skip hidden items entirely
            if (item.hidden) {
                continue;
            }
            
            // Create normal menu item
            std::string displayLabel = !item.label.empty() ? item.label : 
                                     (!item.role.empty() ? item.role : "Menu Item");
            
            GtkWidget* menuItem;
            if (item.checked) {
                menuItem = gtk_check_menu_item_new_with_label(displayLabel.c_str());
                gtk_check_menu_item_set_active(GTK_CHECK_MENU_ITEM(menuItem), TRUE);
            } else {
                menuItem = gtk_menu_item_new_with_label(displayLabel.c_str());
            }
            
            gtk_widget_set_sensitive(menuItem, item.enabled);
            
            // Create menu item data for callback
            // Popup menus are transient. Scope callback data to each signal
            // connection so dismissing a popup also releases all of its actions.
            auto* itemData = new MenuItemData{
                trayId, item.action.empty() ? item.role : item.action, item.type, clickHandler
            };
            g_signal_connect_data(menuItem, "activate", G_CALLBACK(onMenuItemActivate), itemData,
                [](gpointer data, GClosure*) { delete static_cast<MenuItemData*>(data); },
                GConnectFlags(0));

            // Handle submenu
            if (!item.submenu.empty()) {
                GtkWidget* submenu = createMenuFromParsedItems(item.submenu, clickHandler, trayId);
                if (submenu) {
                    gtk_menu_item_set_submenu(GTK_MENU_ITEM(menuItem), submenu);
                }
            }
            
            gtk_menu_shell_append(GTK_MENU_SHELL(menu), menuItem);
        }
    }
    
    return menu;
}

// Create GTK menu bar for application menus (File, Edit, etc.)
GtkWidget* createApplicationMenuBar(const std::vector<MenuJsonValue>& items, ZigStatusItemHandler clickHandler) {
    GtkWidget* menuBar = gtk_menu_bar_new();
    
    for (const auto& item : items) {
        if (item.type == "divider" || item.type == "separator") {
            // Skip separators at the top level of menu bar (they don't make sense there)
            continue;
        } else {
            // Skip hidden items entirely
            if (item.hidden) {
                continue;
            }
            
            // Create top-level menu item (like "File", "Edit", etc.)
            std::string displayLabel = !item.label.empty() ? item.label : 
                                     (!item.role.empty() ? item.role : "Menu");
            
            GtkWidget* menuItem = gtk_menu_item_new_with_label(displayLabel.c_str());
            
            // Set enabled/disabled state
            gtk_widget_set_sensitive(menuItem, item.enabled);
            
            // If this item has a submenu, create it
            if (!item.submenu.empty()) {
                GtkWidget* submenu = createMenuFromParsedItems(item.submenu, clickHandler, 0);
                gtk_menu_item_set_submenu(GTK_MENU_ITEM(menuItem), submenu);
            } else if (!item.action.empty()) {
                // If no submenu but has an action, create a menu item data and connect signal
                auto itemData = std::make_shared<MenuItemData>();
                itemData->menuId = g_nextMenuId++;
                itemData->action = item.action;
                itemData->type = item.type;
                itemData->clickHandler = clickHandler;
                
                g_menuItems[itemData->menuId] = itemData;
                
                g_signal_connect(menuItem, "activate", G_CALLBACK(onMenuItemActivate), itemData.get());
            }
            
            gtk_menu_shell_append(GTK_MENU_SHELL(menuBar), menuItem);
        }
    }
    
    gtk_widget_show_all(menuBar);
    return menuBar;
}

// Apply the stored application menu to a specific window
// NOTE: Application menus are not supported on Linux due to platform differences.
// On Linux, application menus overlay over content rather than shifting content down
// like on Windows/macOS, which interferes with OOPIF positioning and masking.
// Developers should implement menu UI directly in their HTML instead.
void applyApplicationMenuToWindow(GtkWidget* window) {
    printf("Application menus are not supported on Linux. Implement menu UI in your webview HTML instead.\n");
    fflush(stdout);
}

// Apply the stored application menu to a specific X11 window
// NOTE: Application menus are not supported on Linux due to platform differences.
// X11 application menus would require complex webview positioning adjustments
// that could interfere with OOPIF layering and maskJSON cutout mechanisms.
// Developers should implement menu UI directly in their HTML instead.
void applyApplicationMenuToX11Window(X11Window* x11win) {
    printf("Application menus are not supported on Linux. Implement menu UI in your webview HTML instead.\n");
    fflush(stdout);
}

static uint32_t webviewIdForSchemeRequest(WebKitURISchemeRequest* request) {
    WebKitWebView* requestingWebView = webkit_uri_scheme_request_get_web_view(request);
    if (!requestingWebView) return 0;
    const uint32_t storedWebviewId = GPOINTER_TO_UINT(
        g_object_get_data(G_OBJECT(requestingWebView), kWebviewIdDataKey));
    if (storedWebviewId != 0) return storedWebviewId;
    std::lock_guard<std::mutex> lock(g_webviewMapMutex);
    for (auto& [id, view] : g_webviewMap) {
        auto* wkImpl = dynamic_cast<WebKitWebViewImpl*>(view.get());
        if (wkImpl && wkImpl->webview == GTK_WIDGET(requestingWebView)) return id;
    }
    return 0;
}

static void finishSchemeResponse(WebKitURISchemeRequest* request,
                                 gchar* contents,
                                 gsize size,
                                 const char* mimeType) {
    GInputStream* stream = g_memory_input_stream_new_from_data(contents, size, g_free);
#if WEBKIT_CHECK_VERSION(2, 36, 0)
    WebKitURISchemeResponse* response = webkit_uri_scheme_response_new(stream, size);
    webkit_uri_scheme_response_set_content_type(response, mimeType);
    SoupMessageHeaders* headers = soup_message_headers_new(SOUP_MESSAGE_HEADERS_RESPONSE);
    soup_message_headers_append(headers, "Access-Control-Allow-Origin", "*");
    soup_message_headers_append(headers, "X-Content-Type-Options", "nosniff");
    webkit_uri_scheme_response_set_http_headers(response, headers);
    webkit_uri_scheme_request_finish_with_response(request, response);
    g_object_unref(response);
#else
    webkit_uri_scheme_request_finish(request, stream, size, mimeType);
#endif
    g_object_unref(stream);
}

static void handleAppDataURIScheme(WebKitURISchemeRequest* request, gpointer user_data) {
    const uint32_t webviewId = webviewIdForSchemeRequest(request);
    if (!protocolAllowed(webviewId, true)) {
        GError* error = g_error_new(G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED, "appdata:// is not enabled");
        webkit_uri_scheme_request_finish_error(request, error);
        g_error_free(error);
        return;
    }
    const char* uri = webkit_uri_scheme_request_get_uri(request);
    const std::string relative = normalizeViewsRelativePath(uri ? uri : "");
    std::string data;
    if (!readContainedFile(appDataRoot(), relative, data)) {
        GError* error = g_error_new(G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "File not found");
        webkit_uri_scheme_request_finish_error(request, error);
        g_error_free(error);
        return;
    }
    gchar* contents = static_cast<gchar*>(g_memdup2(data.data(), data.size()));
    finishSchemeResponse(request, contents, data.size(), mimeTypeForPath(relative));
}

// views:// URI scheme handler callback
static void handleViewsURIScheme(WebKitURISchemeRequest* request, gpointer user_data) {
    const uint32_t requestingWebviewId = webviewIdForSchemeRequest(request);
    if (!protocolAllowed(requestingWebviewId, false)) {
        GError* error = g_error_new(G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED, "views:// is not enabled");
        webkit_uri_scheme_request_finish_error(request, error);
        g_error_free(error);
        return;
    }
    const char* uri = webkit_uri_scheme_request_get_uri(request);
    
    // Parse the full URI to get everything after views://
    // For views://webviewtag/index.html, we want "webviewtag/index.html"
    std::string fullPathString = normalizeViewsRelativePath(uri ? std::string(uri) : std::string());
    const char* fullPath = fullPathString.c_str();
    
    // Check if this is the internal HTML request
    if (strcmp(fullPath, "internal/index.html") == 0) {
        fflush(stdout);
        
        // Resolve the webviewId by matching the requesting WebKitWebView to g_webviewMap
        uint32_t webviewId = 0;
        WebKitWebView* requestingWebView = webkit_uri_scheme_request_get_web_view(request);
        if (requestingWebView) {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            for (auto& [id, view] : g_webviewMap) {
                auto* wkImpl = dynamic_cast<WebKitWebViewImpl*>(view.get());
                if (wkImpl && wkImpl->webview == GTK_WIDGET(requestingWebView)) {
                    webviewId = id;
                    break;
                }
            }
        }
        
        const auto html = webviewHTML.snapshot(webviewId);
        const char* bytes = html ? html->c_str() : "<html><body>No content set</body></html>";
        const gsize length = html ? html->size() : strlen(bytes);
        GInputStream* stream = g_memory_input_stream_new_from_data(g_strdup(bytes), length, g_free);
        webkit_uri_scheme_request_finish(request, stream, length, "text/html");
        g_object_unref(stream);
        return;
    }
    
    // Check if this webview has a custom viewsRoot
    std::string viewsRootPath;
    {
        // First get the webviewId for the requesting WebKitWebView
        uint32_t webviewId = 0;
        WebKitWebView* requestingWebView = webkit_uri_scheme_request_get_web_view(request);
        if (requestingWebView) {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            for (auto& [id, view] : g_webviewMap) {
                auto* wkImpl = dynamic_cast<WebKitWebViewImpl*>(view.get());
                if (wkImpl && wkImpl->webview == GTK_WIDGET(requestingWebView)) {
                    webviewId = id;
                    break;
                }
            }
        }
        
        // Now check if this webview has a custom viewsRoot
        if (webviewId > 0) {
            std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
            auto it = g_webviewViewsRoot.find(webviewId);
            if (it != g_webviewViewsRoot.end()) {
                viewsRootPath = it->second;
            }
        }
    }
    
    gchar* fileContents = nullptr;
    gsize fileSize = 0;
    bool foundFile = false;
    
    // If viewsRoot is set, try to read from that directory first
    if (!viewsRootPath.empty()) {
        std::string contents;
        if (readContainedFile(viewsRootPath, fullPath, contents)) {
            fileContents = static_cast<gchar*>(g_memdup2(contents.data(), contents.size()));
            fileSize = contents.size();
            foundFile = true;
        }
    }
    
    // Build paths relative to current directory (bin)
    char* cwd = g_get_current_dir();
    gchar* resourcesDir = g_build_filename(cwd, "..", "Resources", nullptr);
    gchar* asarPath = g_build_filename(resourcesDir, "app.asar", nullptr);

    // Check if ASAR archive exists (only if file not found in viewsRoot)
    if (!foundFile && g_file_test(asarPath, G_FILE_TEST_EXISTS)) {
        // Thread-safe lazy-load ASAR archive on first use
        std::call_once(g_asarArchiveInitFlag, [asarPath]() {
            g_asarArchive = asar_open(asarPath);
            if (g_asarArchive) {
                fflush(stdout);
            } else {
                printf("ERROR WebKit loadViewsFile: Failed to open ASAR archive at %s\n", asarPath);
                fflush(stdout);
            }
        });

        // If ASAR archive is loaded, try to read from it
        if (g_asarArchive) {
            // The ASAR contains the entire app directory, so prepend "views/" to the path
            std::string asarFilePath = "views/" + std::string(fullPath);

            size_t asarFileSize = 0;
            const uint8_t* fileData = nullptr;
            
            // Protect ASAR read operations with mutex
            {
                std::lock_guard<std::mutex> lock(g_asarReadMutex);
                fileData = asar_read_file(g_asarArchive, asarFilePath.c_str(), &asarFileSize);
                
                if (fileData && asarFileSize > 0) {
                    fflush(stdout);
                    // Copy the data (glib will free it)
                    fileContents = (gchar*)g_memdup2(fileData, asarFileSize);
                    fileSize = asarFileSize;
                    foundFile = true;
                    // Free the ASAR buffer before releasing the lock
                    asar_free_buffer(fileData, asarFileSize);
                }
            }
            
            if (!foundFile) {
                fflush(stdout);
                // Fall through to flat file reading
            }
        }
    }

    // Fallback: Read from flat file system (for non-ASAR builds or missing files)
    if (!foundFile) {
        gchar* viewsDir = g_build_filename(resourcesDir, "app", "views", nullptr);
        std::string contents;
        if (readContainedFile(viewsDir, fullPath, contents)) {
            fileContents = static_cast<gchar*>(g_memdup2(contents.data(), contents.size()));
            fileSize = contents.size();
            foundFile = true;
        }
        g_free(viewsDir);
    }

    // Send response if file was found
    if (foundFile && fileContents) {
        // Determine MIME type using shared function
        const char* mimeType = mimeTypeForPath(fullPathString);

        GInputStream* stream = g_memory_input_stream_new_from_data(
            fileContents,
            fileSize,
            g_free);
        webkit_uri_scheme_request_finish(request, stream, fileSize, mimeType);
        g_object_unref(stream);
    } else {
        // Return 404 error
        GError* responseError = g_error_new(G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "File not found: %s", fullPath);
        webkit_uri_scheme_request_finish_error(request, responseError);
        g_error_free(responseError);
    }

    // Cleanup
    g_free(cwd);
    g_free(resourcesDir);
    g_free(asarPath);
}

void initializeGTK() {
    {
        std::unique_lock<std::mutex> lock(g_gtkInitMutex);
        if (!g_gtkInitialized) {
            // Shared Display contract: XInitThreads must precede gtk_init/CEF
            // and every XOpenDisplay. Each X11Window owns its Display, ordinary
            // event/mutation work runs on the GLib main context, and OSR paint
            // and cursor callbacks are the deliberate cross-thread users. Xlib
            // serializes individual calls; Electrobun map locks only protect
            // C++ lifetimes and are never held across Xlib/CEF/application
            // callbacks. OSR's state mutex closes the parent/paint race.
            ensureXlibThreadSupport();

            // Force X11 backend on Wayland systems
            setenv("GDK_BACKEND", "x11", 1);
            
            // Disable setlocale before gtk_init to prevent CEF conflicts
            gtk_disable_setlocale();
            gtk_init(nullptr, nullptr);
            
            // Install X11 error handler for debugging
            XSetErrorHandler(x11_error_handler);
            
            g_gtkInitialized = true;
            
        }
    }
    // Notify all waiting threads that GTK is initialized
    g_gtkInitCondition.notify_all();
}

// Helper function to wait for GTK initialization
void waitForGTKInit() {
    std::unique_lock<std::mutex> lock(g_gtkInitMutex);
    g_gtkInitCondition.wait(lock, []{ return g_gtkInitialized; });
}

// Helper function to dispatch to main thread synchronously
template<typename Func>
auto dispatch_sync_main(Func&& func) -> decltype(func()) {
    using ReturnType = decltype(func());
    
    // If already on main thread, just execute
    if (isEventLoopThread()) {
        return func();
    }
    
    // Structure to hold the function and result
    struct DispatchData {
        Func func;
        ReturnType result;
        GMutex mutex;
        GCond cond;
        bool completed;
        std::exception_ptr exception;
        
        DispatchData(Func&& f) : func(std::forward<Func>(f)), completed(false) {
            g_mutex_init(&mutex);
            g_cond_init(&cond);
        }
        
        ~DispatchData() {
            g_mutex_clear(&mutex);
            g_cond_clear(&cond);
        }
    };
    
    auto data = std::make_unique<DispatchData>(std::forward<Func>(func));
    
    // Lambda to run on main thread
    auto callback = [](gpointer user_data) -> gboolean {
        auto* dispatch_data = static_cast<DispatchData*>(user_data);
        
        try {
            dispatch_data->result = dispatch_data->func();
        } catch (...) {
            dispatch_data->exception = std::current_exception();
        }
        
        g_mutex_lock(&dispatch_data->mutex);
        dispatch_data->completed = true;
        g_cond_signal(&dispatch_data->cond);
        g_mutex_unlock(&dispatch_data->mutex);
        
        return G_SOURCE_REMOVE;
    };
    
    // Schedule on main thread
    g_idle_add(callback, data.get());
    
    // Wait for completion
    g_mutex_lock(&data->mutex);
    while (!data->completed) {
        g_cond_wait(&data->cond, &data->mutex);
    }
    g_mutex_unlock(&data->mutex);
    
    // Rethrow any exception that occurred
    if (data->exception) {
        std::rethrow_exception(data->exception);
    }
    
    return data->result;
}

// Helper for void functions
template<typename Func>
typename std::enable_if<std::is_void<decltype(std::declval<Func>()())>::value>::type
dispatch_sync_main_void(Func&& func) {
    if (isEventLoopThread()) {
        func();
        return;
    }
    
    struct DispatchData {
        Func func;
        GMutex mutex;
        GCond cond;
        bool completed;
        std::exception_ptr exception;
        
        DispatchData(Func&& f) : func(std::forward<Func>(f)), completed(false) {
            g_mutex_init(&mutex);
            g_cond_init(&cond);
        }
        
        ~DispatchData() {
            g_mutex_clear(&mutex);
            g_cond_clear(&cond);
        }
    };
    
    auto data = std::make_unique<DispatchData>(std::forward<Func>(func));
    
    auto callback = [](gpointer user_data) -> gboolean {
        auto* dispatch_data = static_cast<DispatchData*>(user_data);
        
        try {
            dispatch_data->func();
        } catch (...) {
            dispatch_data->exception = std::current_exception();
        }
        
        g_mutex_lock(&dispatch_data->mutex);
        dispatch_data->completed = true;
        g_cond_signal(&dispatch_data->cond);
        g_mutex_unlock(&dispatch_data->mutex);
        
        return G_SOURCE_REMOVE;
    };
    
    g_idle_add(callback, data.get());
    
    g_mutex_lock(&data->mutex);
    while (!data->completed) {
        g_cond_wait(&data->cond, &data->mutex);
    }
    g_mutex_unlock(&data->mutex);
    
    if (data->exception) {
        std::rethrow_exception(data->exception);
    }
}

template<typename Func>
void dispatch_async_main_void(Func&& func) {
    if (isEventLoopThread()) {
        func();
        return;
    }

    using FuncType = typename std::decay<Func>::type;
    struct DispatchData {
        FuncType func;
        explicit DispatchData(Func&& f) : func(std::forward<Func>(f)) {}
    };

    auto data = new DispatchData(std::forward<Func>(func));
    g_idle_add([](gpointer user_data) -> gboolean {
        std::unique_ptr<DispatchData> dispatch_data(static_cast<DispatchData*>(user_data));
        dispatch_data->func();
        return G_SOURCE_REMOVE;
    }, data);
}

// Store for partition-specific contexts (for session storage synchronization)
static WebKitSessionNetwork sessionNetwork;
static std::map<std::string, WebKitWebContext*> g_partitionContexts;
// Non-persistent WebKit partitions should share while live, then reset after the last webview closes.
static std::map<std::string, size_t> g_ephemeralPartitionContextRefCounts;

static bool isPersistentWebKitPartition(const std::string& partition) {
    return partition.compare(0, 8, "persist:") == 0;
}

// Helper function to automatically set window icon from standard location
static void autoSetWindowIcon(void* window) {
    if (!window) return;
    
    // Standard icon location: Resources/appIcon.png
    const char* iconPath = "Resources/appIcon.png";
    
    // Check if icon exists
    struct stat buffer;
    if (stat(iconPath, &buffer) != 0) {
        // Icon doesn't exist, nothing to do
        return;
    }
    
    GError* error = nullptr;
    GdkPixbuf* pixbuf = gdk_pixbuf_new_from_file(iconPath, &error);
    
    if (pixbuf) {
        if (usesGtkWindow(window)) {
            gtk_window_set_icon(GTK_WINDOW(window), pixbuf);
        } else {
            // For X11/CEF windows
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                setX11WindowIcon(x11win, pixbuf);
            }
        }
        g_object_unref(pixbuf);
    } else {
        if (error) {
            g_error_free(error);
        }
    }
}

// Helper function to set X11 window icon from GdkPixbuf
static void setX11WindowIcon(X11Window* x11win, GdkPixbuf* pixbuf) {
    if (!x11win || !x11win->display || !x11win->window || !pixbuf) return;
    
    // Get pixel data
    int width = gdk_pixbuf_get_width(pixbuf);
    int height = gdk_pixbuf_get_height(pixbuf);
    int channels = gdk_pixbuf_get_n_channels(pixbuf);
    guchar* pixels = gdk_pixbuf_get_pixels(pixbuf);
    int rowstride = gdk_pixbuf_get_rowstride(pixbuf);
    
    // Convert to ARGB format for X11
    std::vector<unsigned long> icon_data;
    icon_data.push_back(width);
    icon_data.push_back(height);
    
    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            guchar* pixel = pixels + y * rowstride + x * channels;
            unsigned long argb = 0;
            
            if (channels == 4) {
                // RGBA
                argb = ((unsigned long)pixel[3] << 24) | // A
                       ((unsigned long)pixel[0] << 16) | // R
                       ((unsigned long)pixel[1] << 8)  | // G
                       ((unsigned long)pixel[2]);        // B
            } else if (channels == 3) {
                // RGB (no alpha)
                argb = (0xFFUL << 24) |                  // A (opaque)
                       ((unsigned long)pixel[0] << 16) | // R
                       ((unsigned long)pixel[1] << 8)  | // G
                       ((unsigned long)pixel[2]);        // B
            }
            
            icon_data.push_back(argb);
        }
    }
    
    // Set _NET_WM_ICON property
    Atom net_wm_icon = XInternAtom(x11win->display, "_NET_WM_ICON", False);
    XChangeProperty(x11win->display, x11win->window, net_wm_icon,
                  XA_CARDINAL, 32, PropModeReplace,
                  (unsigned char*)icon_data.data(), icon_data.size());
    
    XFlush(x11win->display);
}

// Get or create a WebKit context for a partition
static WebKitWebContext* getContextForPartition(const char* partitionIdentifier) {
    std::string partition = partitionIdentifier ? partitionIdentifier : "";
    bool isEphemeralPartition = !partition.empty() && !isPersistentWebKitPartition(partition);

    auto it = g_partitionContexts.find(partition);
    if (it != g_partitionContexts.end()) {
        if (isEphemeralPartition) {
            g_ephemeralPartitionContextRefCounts[partition]++;
        }
        return it->second;
    }

    WebKitWebContext* context = nullptr;

    if (partition.empty()) {
        // Default: use default context
        context = webkit_web_context_get_default();
    } else {
        if (isPersistentWebKitPartition(partition)) {
            std::string partitionName = partition.substr(8);

            // Build paths with identifier/channel structure (consistent with CLI and updater)
            char* home = getenv("HOME");
            std::string homeStr = home ? std::string(home) : "/tmp";
            std::string dataPath = buildPartitionPath(homeStr + "/.local/share", g_electrobunIdentifier, g_electrobunChannel, "WebKit", partitionName);
            std::string cachePath = buildPartitionPath(homeStr + "/.cache", g_electrobunIdentifier, g_electrobunChannel, "WebKit", partitionName);

            g_mkdir_with_parents(dataPath.c_str(), 0755);
            g_mkdir_with_parents(cachePath.c_str(), 0755);

            WebKitWebsiteDataManager* dataManager = webkit_website_data_manager_new(
                "base-data-directory", dataPath.c_str(),
                "base-cache-directory", cachePath.c_str(),
                NULL
            );

            // Enable persistent cookie storage (SQLite-backed)
            WebKitCookieManager* cookieManager = webkit_website_data_manager_get_cookie_manager(dataManager);
            if (cookieManager) {
                std::string cookiePath = dataPath + "/cookies.sqlite";
                webkit_cookie_manager_set_persistent_storage(
                    cookieManager,
                    cookiePath.c_str(),
                    WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE
                );
            }

            sessionNetwork.use(partition, dataManager);
            context = createPartitionWebKitContext(dataManager);
            g_object_unref(dataManager);
        } else {
            WebKitWebsiteDataManager* dataManager = webkit_website_data_manager_new_ephemeral();
            sessionNetwork.use(partition, dataManager);
            context = createPartitionWebKitContext(dataManager);
            g_object_unref(dataManager);
        }

        g_partitionContexts[partition] = context;
        if (isEphemeralPartition) {
            g_ephemeralPartitionContextRefCounts[partition] = 1;
        }
    }

    // Mark each context after registration so the default context and custom
    // partition contexts both receive the handler exactly once.
    static const char* viewsSchemeRegisteredKey =
        "electrobun-views-scheme-registered";
    if (!g_object_get_data(G_OBJECT(context), viewsSchemeRegisteredKey)) {
        WebKitSecurityManager* securityManager =
            webkit_web_context_get_security_manager(context);
        webkit_security_manager_register_uri_scheme_as_secure(securityManager, "views");
        webkit_security_manager_register_uri_scheme_as_cors_enabled(securityManager, "views");
        webkit_security_manager_register_uri_scheme_as_secure(securityManager, "appdata");
        webkit_security_manager_register_uri_scheme_as_cors_enabled(securityManager, "appdata");
        webkit_web_context_register_uri_scheme(
            context,
            "views",
            handleViewsURIScheme,
            nullptr,
            nullptr);
        webkit_web_context_register_uri_scheme(
            context,
            "appdata",
            handleAppDataURIScheme,
            nullptr,
            nullptr);
        g_object_set_data(
            G_OBJECT(context),
            viewsSchemeRegisteredKey,
            GINT_TO_POINTER(1));
    }

    return context;
}

static void releaseContextForPartition(const std::string& partition) {
    if (partition.empty() || isPersistentWebKitPartition(partition)) {
        return;
    }

    auto refIt = g_ephemeralPartitionContextRefCounts.find(partition);
    if (refIt == g_ephemeralPartitionContextRefCounts.end()) {
        return;
    }

    if (refIt->second > 1) {
        refIt->second--;
        return;
    }

    g_ephemeralPartitionContextRefCounts.erase(refIt);

    auto contextIt = g_partitionContexts.find(partition);
    if (contextIt != g_partitionContexts.end()) {
        WebKitWebContext* context = contextIt->second;
        g_partitionContexts.erase(contextIt);
        if (context) {
            g_object_unref(context);
        }
    }
}

// Lookup on the UI thread: SDK pointers may have gone stale while dispatching.
// Never ask GTK to inspect a raw X11Window or hold a registry lock across GTK.
struct ManagedLinuxWindow {
    GtkWindow* gtk = nullptr;
    std::shared_ptr<X11Window> x11;

    static ManagedLinuxWindow lookup(void* raw, uint32_t id) {
        if (!raw || !id) return {};
        {
            std::lock_guard<std::mutex> lock(g_containersMutex);
            auto it = g_containers.find(id);
            if (it != g_containers.end() && it->second && it->second->window == raw)
                return {static_cast<GtkWindow*>(raw), nullptr};
        }
        std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
        auto it = g_x11_windows.find(id);
        if (it != g_x11_windows.end() && it->second.get() == raw && it->second->window)
            return {nullptr, it->second};
        return {};
    }
};

static void closingX11Window(X11Window& closing) {
    // X11 transient hints do not own the parent. Explicitly clear them before
    // destroying its XID, which the server can eventually reuse.
    std::vector<std::shared_ptr<X11Window>> children;
    {
        std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
        for (auto& entry : g_x11_windows) {
            if (entry.second && entry.second->policy.parent == closing.window)
                children.push_back(entry.second);
        }
    }
    for (const auto& child : children)
        child->policy.setParent(child->display, child->window, None, false);

    const Window parent = closing.policy.parent;
    if (!parent) return;
    auto* display = closing.display;
    Window focus = None;
    int revert = 0;
    XGetInputFocus(display, &focus, &revert);
    // CEF and GPU views can hold focus on an embedded child XID.
    while (focus != None && focus != PointerRoot && focus != closing.window) {
        Window root, ancestor, *childrenList = nullptr;
        unsigned count;
        if (!XQueryTree(display, focus, &root, &ancestor, &childrenList, &count)) return;
        if (childrenList) XFree(childrenList);
        focus = ancestor;
    }
    if (focus != closing.window) return;
    XWindowAttributes attrs{};
    if (XGetWindowAttributes(display, parent, &attrs) && attrs.map_state == IsViewable)
        focusX11Window(display, parent);
}

extern "C" {

// Constructor to run when library is loaded
__attribute__((constructor))
void on_library_load() {
    // Library constructors run before callers can initialize GTK/CEF or open a
    // Display, satisfying Xlib's ordering requirement for thread support.
    ensureXlibThreadSupport();
}

static bool cefBrowsersFinishedClosing() {
    if (g_pendingCefBrowserCreations.load() != 0) {
        return false;
    }

    std::lock_guard<std::mutex> lock(g_liveCefBrowsersMutex);
    return g_liveCefBrowsers.empty();
}

static gboolean drainCEFForShutdown(gpointer) {
    // OnBeforeClose removes the browser from g_liveCefBrowsers. Pending
    // CreateBrowser calls are also part of the barrier because OnAfterCreated
    // must get a chance to immediately close them during shutdown.
    if (!cefBrowsersFinishedClosing()) {
        return G_SOURCE_CONTINUE;
    }

    printf("[stopEventLoop] All CEF browsers closed\n");
    CefQuitMessageLoop();
    return G_SOURCE_REMOVE;
}

static void beginCEFShutdownOnMainThread() {
    std::vector<CefRefPtr<CefBrowser>> browsers;
    {
        std::lock_guard<std::mutex> lock(g_liveCefBrowsersMutex);
        browsers.reserve(g_liveCefBrowsers.size());
        for (const auto& [browser_id, browser] : g_liveCefBrowsers) {
            (void)browser_id;
            if (browser) {
                browsers.push_back(browser);
            }
        }
    }

    // Force-close is appropriate for application shutdown: a beforeunload
    // handler must not leave the native event-loop thread stuck indefinitely.
    // Never hold the registry mutex while invoking CEF callbacks.
    for (const auto& browser : browsers) {
        browser->GetHost()->CloseBrowser(true);
    }

    // CefRunMessageLoop owns the GLib context. Quit only after every successful
    // CreateBrowser request has resolved and every live browser has reached
    // OnBeforeClose.
    g_timeout_add(10, drainCEFForShutdown, nullptr);
}

// Auto-resize webviews in a specific window
void resizeAutoSizingWebviewsInWindow(uint32_t windowId, int width, int height) {
    OperationGuard guard;
    if (!guard.isValid()) return;

    // Find the X11 window handle for this window ID
    Window x11WindowHandle;
    {
        std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
        auto windowIt = g_x11_windows.find(windowId);
        if (windowIt == g_x11_windows.end()) {
            return;
        }
        x11WindowHandle = windowIt->second->window;
    }
    
    // Find all auto-sized WGPU views that belong to this window.
    std::vector<std::shared_ptr<AbstractView>> fullSizeWebviews;
    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (auto& [webviewId, webview] : g_wgpuViewMap) {
            (void)webviewId;
            if (webview) {
                WGPUViewImpl* wgpuView = dynamic_cast<WGPUViewImpl*>(webview.get());
                // CEF has a separate geometry hook because pure parent moves
                // may change monitor scale without changing parent size.
                if (wgpuView && wgpuView->parentXWindow == x11WindowHandle &&
                    webview->fullSize) {
                    fullSizeWebviews.push_back(webview);
                }
            }
        }
    }
    
    // Process fullSize webviews - resize them to fill the window
    for (const auto& webview : fullSizeWebviews) {
        if (webview && webview->fullSize) {
            // Check if the webview is already the right size to avoid infinite resize loops
            GdkRectangle currentBounds = webview->visualBounds;
            if (currentBounds.width == width && currentBounds.height == height) {
                continue;
            }
            
            // For auto-resize, typically want to fill the entire window starting from (0,0)
            GdkRectangle frame = { 0, 0, width, height };
            const std::string masks = webview->maskJSON;
            webview->resize(frame, masks.c_str());
        }
    }
}

void syncCEFViewsForParentGeometry(
    Window parentWindow,
    bool moved,
    bool resized,
    int width,
    int height
) {
    std::vector<std::shared_ptr<CEFWebViewImpl>> cefViews;
    {
        std::lock_guard<std::mutex> lock(g_webviewMapMutex);
        for (const auto& [webviewId, webview] : g_webviewMap) {
            (void)webviewId;
            auto cefView = std::dynamic_pointer_cast<CEFWebViewImpl>(webview);
            if (cefView && cefView->parentXWindow == parentWindow &&
                !cefView->isRemoved) {
                cefViews.push_back(std::move(cefView));
            }
        }
    }

    // Never call CEF/Xlib while holding the webview registry mutex.
    for (const auto& cefView : cefViews) {
        cefView->handleParentGeometryChanged(moved, resized, width, height);
    }
}

// Run only on the UI thread. Stop watches even when a quiet display
// would never dispatch again. The Display is still borrowed by CEF and WGPU.
static void stopX11EventSources() {
    std::vector<std::shared_ptr<X11Window>> windows;
    {
        std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
        for (const auto& entry : g_x11_windows) windows.push_back(entry.second);
    }
    for (const auto& window : windows) window->events.stop();
}

gboolean process_x11_events(gpointer data) {
    OperationGuard guard;
    if (!guard.isValid() || g_shuttingDown.load()) return G_SOURCE_REMOVE;

    // Keep the window alive through reentrant callbacks without creating a
    // cycle between the registry, source and callback.
    auto x11win = static_cast<std::weak_ptr<X11Window>*>(data)->lock();
    if (!x11win || !x11win->events.current()) return G_SOURCE_REMOVE;
    const uint32_t windowId = x11win->windowId;
    std::vector<uint32_t> windows_to_close;
    {
        LinuxX11GeometryReducer geometryReducer({
            x11win->x,
            x11win->y,
            x11win->width,
            x11win->height,
        });
        
        XEvent event;
        while (x11win->events.next(event)) {
            if (g_shuttingDown.load()) return G_SOURCE_REMOVE;

            // Input-method protocol traffic (XIM). Key events are filtered
            // by their consumer (uiHostHandleXEvent), as GDK does.
            if (event.type != KeyPress && event.type != KeyRelease &&
                XFilterEvent(&event, None)) {
                continue;
            }

            std::shared_ptr<X11Window> childParentWindow;
            {
                std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                auto childIt = g_x11_child_window_to_parent_id.find(event.xany.window);
                if (childIt != g_x11_child_window_to_parent_id.end()) {
                    auto parentIt = g_x11_windows.find(childIt->second);
                    if (parentIt != g_x11_windows.end() && parentIt->second == x11win) {
                        childParentWindow = parentIt->second;
                    }
                }
            }

            if (childParentWindow) {
                // A native-UI view keeps X keyboard focus on its own input
                // window, so only activate (raise) the parent for it.
                const bool uiInput = uiHostIsInputWindow(event.xany.window);
                if (event.type == ButtonPress || event.type == FocusIn) {
                    if (uiInput) {
                        XRaiseWindow(childParentWindow->display, childParentWindow->window);
                    } else {
                        focusX11Window(childParentWindow->display, childParentWindow->window);
                    }
                    if (childParentWindow->focusCallback) {
                        childParentWindow->focusCallback(childParentWindow->windowId);
                    }
                }
                if (uiInput && x11win->events.current()) {
                    uiHostHandleXEvent(&event);
                }
                continue;
            }
            
            // Validate window still exists in maps
            bool window_valid = false;
            {
                std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                auto it = g_x11_window_to_id.find(event.xany.window);
                if (it != g_x11_window_to_id.end() && it->second == windowId) {
                    auto winIt = g_x11_windows.find(windowId);
                    window_valid = (winIt != g_x11_windows.end() && winIt->second.get() == x11win.get());
                }
            }
            
            if (!window_valid) continue;
            
            // CRITICAL FIX: Only process events from actual main windows, not CEF child windows
            // CEF child windows should NEVER be in g_x11_window_to_id, but if they are, ignore them
            if (event.xany.window != x11win->window) {
                continue;
            }

            if (x11win->transparent) {
                CefRefPtr<ElectrobunClient> osrClient = getOSRClientForWindow(windowId);
                if (osrClient) {
                    forwardX11EventToOSRClient(event, x11win->display, x11win->window, osrClient);
                }
            }
            
            switch (event.type) {
                case ClientMessage:
                    if (event.xclient.data.l[0] == (long)XInternAtom(x11win->display, "WM_DELETE_WINDOW", False)) {
                        if (x11win->shouldCloseCallback) {
                            x11win->shouldCloseCallback(x11win->windowId);
                        } else {
                            if (x11win->closeCallback) {
                                x11win->closeCallback(x11win->windowId);
                            }

                            // Mark for safe cleanup after event processing
                            windows_to_close.push_back(windowId);
                        }
                    }
                    break;
                    
                case ConfigureNotify:
                    // Keep only the WM's latest parent geometry in this drain.
                    // Child ConfigureNotify events were filtered above.
                    geometryReducer.observe(
                        event.xconfigure.x,
                        event.xconfigure.y,
                        event.xconfigure.width,
                        event.xconfigure.height);
                    break;
                    
                case Expose:
                    // Handle expose events if needed
                    break;

                case FocusIn:
                    // Window received focus
                    uiHostHandleXEvent(&event);
                    if (x11win->focusCallback) {
                        x11win->focusCallback(x11win->windowId);
                    }
                    break;

                case FocusOut:
                    // Window received focus
                    if (x11win->blurCallback) {
                        x11win->blurCallback(x11win->windowId);
                   }
                   break;
                case KeyPress:
                case KeyRelease:
                    if (x11win->keyCallback) {
                        x11win->keyCallback(
                            x11win->windowId,
                            static_cast<uint32_t>(event.xkey.keycode),
                            modifiersFromX11State(event.xkey.state),
                            event.type == KeyPress ? 1u : 0u,
                            0u
                        );
                    }
                    break;
            }
        }

        const auto windowIsStillRegistered = [&]() {
            std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
            auto current = g_x11_windows.find(windowId);
            return current != g_x11_windows.end() &&
                current->second.get() == x11win.get();
        };

        const bool closeQueued =
            std::find(windows_to_close.begin(), windows_to_close.end(), windowId) !=
            windows_to_close.end();
        const LinuxX11GeometryChange geometryChange = geometryReducer.result();
        if (geometryChange.hasConfigure && !closeQueued &&
            windowIsStillRegistered()) {
            const bool moved = geometryChange.moved;
            const bool resized = geometryChange.resized;

            x11win->x = geometryChange.geometry.x;
            x11win->y = geometryChange.geometry.y;
            x11win->width = geometryChange.geometry.width;
            x11win->height = geometryChange.geometry.height;
            x11win->settleRequestedGeometry(
                x11win->x, x11win->y, x11win->width, x11win->height);

            if (moved && x11win->moveCallback) {
                x11win->moveCallback(
                    x11win->windowId, x11win->x, x11win->y);
            }
            if (!windowIsStillRegistered()) return G_SOURCE_REMOVE;
            if (resized && x11win->resizeCallback) {
                x11win->resizeCallback(
                    x11win->windowId,
                    x11win->x,
                    x11win->y,
                    x11win->width,
                    x11win->height);
            }
            if (!windowIsStillRegistered()) return G_SOURCE_REMOVE;

            if (moved || resized) {
                // This is intentionally separate from public resize delivery:
                // a same-size monitor move can still change CEF's DPR.
                syncCEFViewsForParentGeometry(
                    x11win->window,
                    moved,
                    resized,
                    static_cast<int>(x11win->width),
                    static_cast<int>(x11win->height));
            }
            if (resized) {
                resizeAutoSizingWebviewsInWindow(
                    x11win->windowId,
                    static_cast<int>(x11win->width),
                    static_cast<int>(x11win->height));
            }
        }
    }
    
    // Safely clean up windows that requested closure
    for (uint32_t windowId : windows_to_close) {
        std::shared_ptr<X11Window> closingWindow;
        {
            std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
            auto winIt = g_x11_windows.find(windowId);
            if (winIt != g_x11_windows.end() && winIt->second == x11win) {
                closingWindow = winIt->second;
                if (closingWindow) {
                    for (auto childIt = g_x11_child_window_to_parent_id.begin();
                         childIt != g_x11_child_window_to_parent_id.end();) {
                        if (childIt->second == windowId) {
                            childIt = g_x11_child_window_to_parent_id.erase(childIt);
                        } else {
                            ++childIt;
                        }
                    }
                    g_x11_window_to_id.erase(closingWindow->window);
                }
                g_x11_windows.erase(winIt);
            }
        }

        if (closingWindow && closingWindow->display && closingWindow->window) {
            closingWindow->events.stop();
            closingX11Window(*closingWindow);
            // Disable/detach paint callbacks before invalidating their XID.
            // This function takes registry locks internally, so it must remain
            // outside g_x11WindowsMutex.
            removeCEFViewsForParentWindow(closingWindow->window);
            removeWGPUViewsForParentWindow(closingWindow->window);
            XDestroyWindow(closingWindow->display, closingWindow->window);
            XFlush(closingWindow->display);
        }
    }
    
    return G_SOURCE_CONTINUE;
}

void runCEFEventLoop() {
    // initializeCEF initializes GTK on this thread after disabling locale, and
    // Xlib thread support was already installed by the library constructor.
    ensureXlibThreadSupport();
    printf("=== ELECTROBUN NATIVE WRAPPER VERSION 1.0.2 === CEF EVENT LOOP STARTED ===\n");
    fflush(stdout);

    // Chromium's Linux message pump installs a GLib source that only blocks
    // correctly while CefRunMessageLoop owns it. Driving that source from
    // gtk_main plus a fixed CefDoMessageLoopWork timer leaves it perpetually
    // ready and spins an idle CPU core.
    if (!initializeCEF()) {
        fprintf(stderr, "CEF: initialization failed; running GTK loop for clean shutdown\n");
        initializeGTK();
        gtk_main();
        g_shutdownComplete.store(true);
        return;
    }
    
    CefRunMessageLoop();
    stopX11EventSources();
    
    // Cleanup CEF on shutdown

    if (g_cefInitialized.exchange(false)) {
        CefShutdown();
    }
    g_shutdownComplete.store(true);
}

void runGTKEventLoop() {
    // Initialize GTK on the main thread (this MUST be done here)
    initializeGTK();
    printf("=== ELECTROBUN NATIVE WRAPPER VERSION 1.0.2 === GTK EVENT LOOP STARTED ===\n");

    // Note: GDK_BACKEND=x11 forced for Wayland compatibility

    gtk_main();
    g_shutdownComplete.store(true);
}

void runEventLoop() {    
    g_eventLoopThreadId.store(std::this_thread::get_id(), std::memory_order_release);
    if (isCEFAvailable()) {      
        runCEFEventLoop();
    } else {  
        runGTKEventLoop();
    }
}


// Forward declarations
void showWindow(void* window, bool activate);

void* createX11Window(uint32_t windowId, double x, double y, double width, double height, const char* title,
                   WindowCloseCallback closeCallback, WindowMoveCallback moveCallback, WindowResizeCallback resizeCallback, WindowFocusCallback focusCallback, WindowBlurCallback blurCallback, WindowKeyHandler keyCallback, WindowShouldCloseHandler shouldCloseCallback,
                   const char* titleBarStyle = nullptr, bool transparent = false) {
    
    void* result = dispatch_sync_main([&]() -> void* {
        
            // CEF mode - create pure X11 window
            
            // Create X11 window
            ensureXlibThreadSupport();
            Display* display = XOpenDisplay(nullptr);
            if (!display) {
                printf("ERROR: Failed to open X11 display\n");
                return nullptr;
            }
            auto connection = std::make_shared<X11Connection>(display);
            
            int screen = DefaultScreen(display);
            Window root = RootWindow(display, screen);
            
            // Create window attributes
            XSetWindowAttributes attrs;
            attrs.event_mask = ExposureMask | KeyPressMask | KeyReleaseMask | 
                              ButtonPressMask | ButtonReleaseMask | PointerMotionMask |
                              FocusChangeMask | StructureNotifyMask | SubstructureNotifyMask |
                              EnterWindowMask | LeaveWindowMask;
            
            unsigned long attr_mask = CWEventMask;
            Visual* visual = DefaultVisual(display, screen);
            int depth = DefaultDepth(display, screen);
            
            // For transparent windows, use ARGB visual for true transparency
            if (transparent) {
                // Find ARGB visual for transparency  
                XVisualInfo vinfo;
                if (XMatchVisualInfo(display, screen, 32, TrueColor, &vinfo)) {
                    visual = vinfo.visual;
                    depth = vinfo.depth;
                    attrs.colormap = XCreateColormap(display, root, visual, AllocNone);
                    attr_mask |= CWColormap;
                    // Use transparent background pixel
                    attrs.background_pixel = 0x00000000;  // Fully transparent
                    attr_mask |= CWBackPixel;
                    attrs.border_pixel = 0;
                    attr_mask |= CWBorderPixel;
                    printf("X11: Created transparent window with 32-bit ARGB visual\n");
                } else {
                    printf("WARNING: 32-bit visual not available, using dark background fallback\n");
                    attrs.background_pixel = 0x101010;  // Very dark gray fallback
                    attrs.border_pixel = 0;
                    attrs.colormap = DefaultColormap(display, screen);
                    attr_mask |= CWBackPixel | CWBorderPixel | CWColormap;
                }
            } else {
                attrs.background_pixel = WhitePixel(display, screen);
                attrs.border_pixel = BlackPixel(display, screen);
                attrs.colormap = DefaultColormap(display, screen);
                attr_mask |= CWBackPixel | CWBorderPixel | CWColormap;
            }
            
            // Create the main window
            Window x11_window = XCreateWindow(
                display, root,
                (int)x, (int)y, (int)width, (int)height, 0,
                depth, InputOutput,
                visual,
                attr_mask,
                &attrs
            );
            
            // Window created successfully
            
            // Note: For Linux, transparent windows are handled as borderless windows
            
            if (!x11_window) {
                printf("ERROR: Failed to create X11 window\n");
                return nullptr;
            }
            
            // Set window title
            XStoreName(display, x11_window, title);
            
            // Set WM_CLASS for proper taskbar icon matching
            XClassHint class_hint;
            class_hint.res_name = const_cast<char*>(g_electrobunWindowClass.c_str());
            class_hint.res_class = const_cast<char*>(g_electrobunWindowClass.c_str());
            XSetClassHint(display, x11_window, &class_hint);
            
            // Set window protocols for close button
            Atom wmDelete = XInternAtom(display, "WM_DELETE_WINDOW", False);
            XSetWMProtocols(display, x11_window, &wmDelete, 1);
            
            // Select input events for interaction
            long event_mask = ExposureMask | KeyPressMask | KeyReleaseMask | 
                             ButtonPressMask | ButtonReleaseMask | PointerMotionMask |
                             FocusChangeMask | EnterWindowMask | LeaveWindowMask |
                             StructureNotifyMask;
            XSelectInput(display, x11_window, event_mask);
            
            // Handle window decorations based on titleBarStyle
            if (titleBarStyle && strcmp(titleBarStyle, "hidden") == 0) {
                // Remove window decorations for borderless windows
                Atom wmHints = XInternAtom(display, "_MOTIF_WM_HINTS", False);
                struct {
                    unsigned long flags;
                    unsigned long functions;
                    unsigned long decorations;
                    long inputMode;
                    unsigned long status;
                } hints = { 2, 0, 0, 0, 0 };  // MWM_HINTS_DECORATIONS = 2, no decorations
                
                XChangeProperty(display, x11_window, wmHints, wmHints, 32,
                               PropModeReplace, (unsigned char*)&hints, 5);
            }
            
            // Set window type for better compositor handling
            if (transparent || (titleBarStyle && strcmp(titleBarStyle, "hidden") == 0)) {
                Atom wmWindowType = XInternAtom(display, "_NET_WM_WINDOW_TYPE", False);
                Atom wmWindowTypeNormal = XInternAtom(display, "_NET_WM_WINDOW_TYPE_NORMAL", False);
                XChangeProperty(display, x11_window, wmWindowType, XA_ATOM, 32,
                               PropModeReplace, (unsigned char*)&wmWindowTypeNormal, 1);
            }
            
            // Set size and position hints to ensure window manager honors our positioning
            XSizeHints* sizeHints = XAllocSizeHints();
            if (sizeHints) {
                sizeHints->flags = PPosition | PSize;
                sizeHints->x = (int)x;
                sizeHints->y = (int)y;
                sizeHints->width = (int)width;
                sizeHints->height = (int)height;
                XSetWMNormalHints(display, x11_window, sizeHints);
                XFree(sizeHints);
            }
            
            // Create X11Window structure
            auto x11win = std::make_shared<X11Window>();
            x11win->connection = std::move(connection);
            x11win->display = display;
            x11win->window = x11_window;
            x11win->windowId = windowId;
            x11win->x = x;
            x11win->y = y;
            x11win->width = width;
            x11win->height = height;
            x11win->title = title;
            x11win->closeCallback = closeCallback;
            x11win->shouldCloseCallback = shouldCloseCallback;
            x11win->moveCallback = moveCallback;
            x11win->resizeCallback = resizeCallback;
            x11win->focusCallback = focusCallback;
            x11win->blurCallback = blurCallback;
            x11win->keyCallback = keyCallback;
            x11win->transparent = transparent;

            // Store in global maps
            {
                std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                g_x11_windows[windowId] = x11win;
                g_x11_window_to_id[x11_window] = windowId;
            }
            
            // Never register a GDK-owned display here. All CEF parent and
            // child XIDs on this connection share the same event consumer.
            x11win->events.attach(display, process_x11_events,
                new std::weak_ptr<X11Window>(x11win),
                [](gpointer data) { delete static_cast<std::weak_ptr<X11Window>*>(data); });
            
            // Apply application menu if one has been set
            applyApplicationMenuToX11Window(x11win.get());
            
            return (void*)x11win.get();
        
    });
    
    
    
    return result;
}

ELECTROBUN_EXPORT void* createGTKWindow(uint32_t windowId, double x, double y, double width, double height, const char* title,
                   WindowCloseCallback closeCallback, WindowMoveCallback moveCallback, WindowResizeCallback resizeCallback, WindowFocusCallback focusCallback, WindowBlurCallback blurCallback, WindowKeyHandler keyCallback, WindowShouldCloseHandler shouldCloseCallback,
                   const char* titleBarStyle = nullptr, bool transparent = false) {
    
   
    
    void* result = dispatch_sync_main([&]() -> void* {
      
  
        
        
        GtkWidget* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
       
        gtk_window_set_title(GTK_WINDOW(window), title);
        
        // Match the channel-specific StartupWMClass emitted by Hutch.
        gtk_window_set_wmclass(
            GTK_WINDOW(window),
            g_electrobunWindowClass.c_str(),
            g_electrobunWindowClass.c_str());
        
        gtk_window_set_default_size(GTK_WINDOW(window), (int)width, (int)height);
       
        if (x >= 0 && y >= 0) {
            gtk_window_move(GTK_WINDOW(window), (int)x, (int)y);
        }
        
        // Handle titleBarStyle for custom titlebars
        if (titleBarStyle && (strcmp(titleBarStyle, "hidden") == 0 ||
                             strcmp(titleBarStyle, "hiddenInset") == 0)) {
            // Both custom-titlebar styles need client resize handles when
            // server decorations are disabled. In particular, existing apps
            // using hidden must not need a style change to become resizable.
            gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
            attachGtkWindowResizeHandles(window);
        }
        
        // Handle transparency
        if (transparent) {
            // Enable RGBA visual for transparency
            GdkScreen* screen = gtk_window_get_screen(GTK_WINDOW(window));
            GdkVisual* visual = gdk_screen_get_rgba_visual(screen);
            
            if (visual && gdk_screen_is_composited(screen)) {
                gtk_widget_set_visual(window, visual);
                gtk_widget_set_app_paintable(window, TRUE);
                
                // Connect to draw signal to paint transparent background
                g_signal_connect(window, "draw", G_CALLBACK(+[](GtkWidget* widget, cairo_t* cr, gpointer data) -> gboolean {
                    // Clear the window with transparent background
                    cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, 0.0);
                    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
                    cairo_paint(cr);
                    
                    // Let child widgets draw themselves
                    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
                    return FALSE;  // Continue with default drawing
                }), nullptr);
                
                printf("GTK: Created transparent window\n");
            } else {
                printf("GTK WARNING: Transparency not supported (no RGBA visual or compositor)\n");
            }
        }
        
        // Create container with callbacks
        auto container = std::make_shared<ContainerView>(window, windowId, closeCallback, shouldCloseCallback, moveCallback, resizeCallback, focusCallback, blurCallback, keyCallback);
      
        {
            std::lock_guard<std::mutex> lock(g_containersMutex);
            g_containers[windowId] = container;
        }

        // Apply application menu to new window if one is configured
        applyApplicationMenuToWindow(window);

        // Connect window delete event to handle X button clicks properly
        g_signal_connect(window, "delete-event", G_CALLBACK(onWindowDeleteEvent), container.get());

        // Connect destroy signal to clean up the container.
        // Note: cleanupWebviewsForWindow() may have already erased the container from
        // g_containers. We guard with windowId > 0 and hold g_containersMutex so the
        // erase is safe and idempotent.
        g_signal_connect(window, "destroy", G_CALLBACK(+[](GtkWidget* widget, gpointer user_data) {
            ContainerView* container = static_cast<ContainerView*>(user_data);
            if (container && container->windowId > 0) {
                std::lock_guard<std::mutex> lock(g_containersMutex);
                g_containers.erase(container->windowId);
            }
        }), container.get());

        // Connect window focus event
        g_signal_connect(window, "focus-in-event", G_CALLBACK(+[](GtkWidget* widget, GdkEventFocus* event, gpointer user_data) -> gboolean {
            ContainerView* container = static_cast<ContainerView*>(user_data);
            if (container && container->focusCallback) {
                container->focusCallback(container->windowId);
            }
            return FALSE; // Allow event to propagate
        }), container.get());

        g_signal_connect(window, "focus-out-event", G_CALLBACK(+[](GtkWidget* widget, GdkEventFocus* event, gpointer user_data) -> gboolean {
            ContainerView* container = static_cast<ContainerView*>(user_data);
            if (container && container->blurCallback) {
                container->blurCallback(container->windowId);
            }
            return FALSE; // Allow event to propagate
        }), container.get());

        // Note: Removed gtk_main_quit as default behavior - let the app decide whether to exit


        // Connect window resize signal for auto-resize functionality
        g_signal_connect(window, "configure-event", G_CALLBACK(onWindowConfigure), container.get());
      
        
        // Connect mouse motion event for debugging
        gtk_widget_add_events(window, GDK_POINTER_MOTION_MASK | GDK_KEY_PRESS_MASK | GDK_KEY_RELEASE_MASK);
        g_signal_connect(window, "motion-notify-event", G_CALLBACK(onMouseMove), container.get());
        
        // Connect keyboard events
        g_signal_connect(window, "key-press-event", G_CALLBACK(+[](GtkWidget* widget, GdkEventKey* event, gpointer user_data) -> gboolean {
            ContainerView* container = static_cast<ContainerView*>(user_data);
            if (container && container->keyCallback) {
                // Convert GDK modifiers to our format
                uint32_t modifiers = 0;
                if (event->state & GDK_SHIFT_MASK) modifiers |= (1 << 0);
                if (event->state & GDK_CONTROL_MASK) modifiers |= (1 << 1);
                if (event->state & GDK_MOD1_MASK) modifiers |= (1 << 2); // Alt
                if (event->state & GDK_SUPER_MASK) modifiers |= (1 << 3); // Super/Windows key
                
                // GDK uses hardware keycodes which should match X11 keycodes
                container->keyCallback(container->windowId, event->hardware_keycode, modifiers, 1u, 0u);
            }
            return FALSE; // Allow event to propagate
        }), container.get());
        
        g_signal_connect(window, "key-release-event", G_CALLBACK(+[](GtkWidget* widget, GdkEventKey* event, gpointer user_data) -> gboolean {
            ContainerView* container = static_cast<ContainerView*>(user_data);
            if (container && container->keyCallback) {
                // Convert GDK modifiers to our format
                uint32_t modifiers = 0;
                if (event->state & GDK_SHIFT_MASK) modifiers |= (1 << 0);
                if (event->state & GDK_CONTROL_MASK) modifiers |= (1 << 1);
                if (event->state & GDK_MOD1_MASK) modifiers |= (1 << 2); // Alt
                if (event->state & GDK_SUPER_MASK) modifiers |= (1 << 3); // Super/Windows key
                
                // GDK uses hardware keycodes which should match X11 keycodes
                container->keyCallback(container->windowId, event->hardware_keycode, modifiers, 0u, 0u);
            }
            return FALSE; // Allow event to propagate
        }), container.get());
   
        
        return (void*)window;
   
        
    });
    
  
    
    return result;
}

// Mac-compatible function for Linux
ELECTROBUN_EXPORT void* createWindowWithFrameAndStyleFromWorker(uint32_t windowId, double x, double y, double width, double height,
                                             uint32_t styleMask, const char* titleBarStyle, bool transparent,
                                             double trafficLightOffsetX, double trafficLightOffsetY,
                                             WindowCloseCallback closeCallback, WindowMoveCallback moveCallback, WindowResizeCallback resizeCallback, WindowFocusCallback focusCallback, WindowBlurCallback blurCallback, WindowKeyHandler keyCallback, WindowShouldCloseHandler shouldCloseCallback) {
    (void)trafficLightOffsetX;
    (void)trafficLightOffsetY;

    // CEF supports custom frames and transparency, GTK doesn't
    if (isCEFAvailable()) {
        return createX11Window(windowId, x, y, width, height, "Window", closeCallback, moveCallback, resizeCallback, focusCallback, blurCallback, keyCallback, shouldCloseCallback, titleBarStyle, transparent);
    } else {
        // Pass titleBarStyle and transparent to GTK window creation
        return createGTKWindow(windowId, x, y, width, height, "Window", closeCallback, moveCallback, resizeCallback, focusCallback, blurCallback, keyCallback, shouldCloseCallback, titleBarStyle, transparent);
    }

}

void setX11WindowTitle(void* window, const char* title) {
    dispatch_sync_main_void([&]() {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (x11win && x11win->display && x11win->window) {
            XStoreName(x11win->display, x11win->window, title);
            XFlush(x11win->display);
            x11win->title = title;
        }
    });
}

void setGTKWindowTitle(void* window, const char* title) {
    dispatch_sync_main_void([&]() {
        gtk_window_set_title(GTK_WINDOW(window), title);
    });
}

// Cross-platform compatible function for Linux
ELECTROBUN_EXPORT void setWindowTitle(void* window, const char* title) {
    if (!usesGtkWindow(window)) {
        setX11WindowTitle(window, title);
    } else {
        setGTKWindowTitle(window, title);
    }
}

void showX11Window(void* window) {
    dispatch_sync_main_void([&]() {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (x11win && x11win->display && x11win->window) {
            // Automatically set icon from standard location
            autoSetWindowIcon(window);
            XMapWindow(x11win->display, x11win->window);
            
            // Raise the window to the front
            XRaiseWindow(x11win->display, x11win->window);
            
            // Set input focus to the window
            XSetInputFocus(x11win->display, x11win->window, RevertToParent, CurrentTime);
            
            XFlush(x11win->display);
            
            // Apply application menu when window is shown
            applyApplicationMenuToX11Window(x11win);
        }
    });
}

void showX11WindowWithoutActivating(void* window) {
    dispatch_sync_main_void([&]() {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (x11win && x11win->display && x11win->window) {
            autoSetWindowIcon(window);
            XMapWindow(x11win->display, x11win->window);
            XRaiseWindow(x11win->display, x11win->window);
            XFlush(x11win->display);
            applyApplicationMenuToX11Window(x11win);
        }
    });
}

void activateX11Window(void* window) {
    dispatch_sync_main_void([&]() {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (x11win && x11win->display && x11win->window) {
            XWindowAttributes attrs;
            if (XGetWindowAttributes(x11win->display, x11win->window, &attrs) == 0 ||
                attrs.map_state == IsUnmapped) {
                return;
            }

            XRaiseWindow(x11win->display, x11win->window);
            XSetInputFocus(x11win->display, x11win->window, RevertToParent, CurrentTime);
            XFlush(x11win->display);
        }
    });
}

void showGTKWindow(void* window) {
    dispatch_sync_main_void([&]() {
        // Automatically set icon from standard location
        autoSetWindowIcon(window);
        gtk_widget_show_all(GTK_WIDGET(window));
        
        // Bring the window to the front and give it focus
        gtk_window_present(GTK_WINDOW(window));
    });
}

void showGTKWindowWithoutActivating(void* window) {
    dispatch_sync_main_void([&]() {
        autoSetWindowIcon(window);
        gtk_widget_show_all(GTK_WIDGET(window));
    });
}

void activateGTKWindow(void* window) {
    dispatch_sync_main_void([&]() {
        if (!gtk_widget_get_visible(GTK_WIDGET(window))) {
            return;
        }
        gtk_window_present(GTK_WINDOW(window));
    });
}

ELECTROBUN_EXPORT void showWindow(void* window, bool activate) {
    if (!usesGtkWindow(window)) {
        if (activate) {
            showX11Window(window);
        } else {
            showX11WindowWithoutActivating(window);
        }
    } else {
        if (activate) {
            showGTKWindow(window);
        } else {
            showGTKWindowWithoutActivating(window);
        }
    }
}

ELECTROBUN_EXPORT void activateWindow(void* window) {
    if (!usesGtkWindow(window)) {
        activateX11Window(window);
    } else {
        activateGTKWindow(window);
    }
}

void hideX11Window(void* window) {
    dispatch_sync_main_void([&]() {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (x11win && x11win->display && x11win->window) {
            XUnmapWindow(x11win->display, x11win->window);
            XFlush(x11win->display);
        }
    });
}

void hideGTKWindow(void* window) {
    dispatch_sync_main_void([&]() {
        gtk_widget_hide(GTK_WIDGET(window));
    });
}

ELECTROBUN_EXPORT void hideWindow(void* window) {
    if (!usesGtkWindow(window)) {
        hideX11Window(window);
    } else {
        hideGTKWindow(window);
    }
}

bool isX11WindowVisible(void* window) {
    return dispatch_sync_main([&]() -> bool {
        X11Window* x11win = static_cast<X11Window*>(window);
        if (!x11win || !x11win->display || !x11win->window) {
            return false;
        }

        XWindowAttributes attributes = {};
        return XGetWindowAttributes(x11win->display, x11win->window, &attributes) != 0 &&
               attributes.map_state != IsUnmapped;
    });
}

bool isGTKWindowVisible(void* window) {
    return dispatch_sync_main([&]() -> bool {
        return window && gtk_widget_get_visible(GTK_WIDGET(window));
    });
}

ELECTROBUN_EXPORT bool isWindowVisible(void* window) {
    return !usesGtkWindow(window) ? isX11WindowVisible(window) : isGTKWindowVisible(window);
}

// Cross-platform compatible function for Linux - return dummy style mask
ELECTROBUN_EXPORT uint32_t getWindowStyle(bool borderless, bool titled, bool closable, bool miniaturizable,
                        bool resizable, bool unifiedTitleAndToolbar, bool fullScreen,
                        bool fullSizeContentView, bool utilityWindow, bool docModalWindow,
                        bool nonactivatingPanel, bool hudWindow) {
    // Linux doesn't use style masks like macOS, so just return a dummy value
    // The actual window styling is handled in createWindow
    return 0;
}



// Webview functions


AbstractView* initCEFWebview(uint32_t webviewId,
                         void* window,
                         const char* renderer,
                         const char* url,
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         const char* partitionIdentifier,
                         DecideNavigationCallback navigationCallback,
                         WebviewEventHandler webviewEventHandler,
                         HandlePostMessage eventBridgeHandler,
                         HandlePostMessage bunBridgeHandler,
                         HandlePostMessage internalBridgeHandler,
                         const char* electrobunPreloadScript,
                         const char* customPreloadScript,
                         const char* viewsRoot,
                         bool sandbox,
                         bool startTransparent,
                         bool startPassthrough) {
    
    AbstractView* result = dispatch_sync_main([&]() -> AbstractView* {
        try {
            std::shared_ptr<AbstractView> webview;
            
            webview = std::make_shared<CEFWebViewImpl>(
                webviewId, (GtkWidget*)window,  // window is now X11Window* cast to void*
                url, x, y, width, height, autoResize,
                partitionIdentifier, navigationCallback, webviewEventHandler,
                eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                electrobunPreloadScript, customPreloadScript, sandbox,
                startTransparent, startPassthrough
            );
            
            if (webview->creationFailed) {
                printf("CEF webview creation failed\n");
                fflush(stdout);
                return nullptr;
            }
            
            // Store the viewsRoot for views:// protocol resolution
            if (viewsRoot && strlen(viewsRoot) > 0) {
                webview->viewsRoot = std::string(viewsRoot);
                // Also store in the separate map for access by handlers
                {
                    std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
                    g_webviewViewsRoot[webviewId] = std::string(viewsRoot);
                }
            }
        
            // For CEF, we need to manually trigger position sync since there's no container       
            CEFWebViewImpl* cefView = dynamic_cast<CEFWebViewImpl*>(webview.get());
            if (cefView) {
                // Defer positioning until CEF window is ready
                LogicalRect frame = {x, y, width, height};
                if (cefView->fullSize) {
                    cefView->queryParentPhysicalBounds(frame);
                }
                
                // Store the frame for later positioning
                cefView->pendingFrame = frame;
                cefView->hasPendingFrame = true;
                
                // Try immediate positioning, but if it fails, the OnAfterCreated callback will retry
                cefView->syncCEFPositionWithFrame(frame);   
            }
           
            
            // Store the webview in global map to keep it alive
            {
                std::lock_guard<std::mutex> lock(g_webviewMapMutex);
                webviewHTML.attach(webviewId, webview.get());
                g_webviewMap[webviewId] = webview;
            }

            // Apply deferred initial transparent/passthrough state now that view is ready
            if (webview->pendingStartTransparent) {
                webview->setTransparent(true);
            }
            if (webview->pendingStartPassthrough) {
                webview->setPassthrough(true);
            }

            return webview.get();
        } catch (const std::exception& e) {
            printf("ERROR: Failed to create webview: %s\n", e.what());
            fflush(stdout);
            return nullptr;
        }
    });

    return result;
}

// Global flags set by setNextWebviewFlags, consumed by initWebview
static struct {
    bool startTransparent;
    bool startPassthrough;
} g_nextWebviewFlags = {false, false};
static AllowedProtocols g_nextAllowedProtocols = {true, false};

AbstractView* initGTKWebkitWebview(uint32_t webviewId,
                         void* window,
                         const char* renderer,
                         const char* url,
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         const char* partitionIdentifier,
                         DecideNavigationCallback navigationCallback,
                         WebviewEventHandler webviewEventHandler,
                         HandlePostMessage eventBridgeHandler,
                         HandlePostMessage bunBridgeHandler,
                         HandlePostMessage internalBridgeHandler,
                         const char* electrobunPreloadScript,
                         const char* customPreloadScript,
                         const char* viewsRoot,
                         bool sandbox,
                         bool startTransparent,
                         bool startPassthrough) {
    
    // Flags are passed from the main initWebview function
    
    AbstractView* result = dispatch_sync_main([&]() -> AbstractView* {
        try {
            
            auto webview = std::make_shared<WebKitWebViewImpl>(
                webviewId, GTK_WIDGET(window),
                url, x, y, width, height, autoResize,
                partitionIdentifier, navigationCallback, webviewEventHandler,
                eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                electrobunPreloadScript, customPreloadScript, sandbox,
                startTransparent, startPassthrough
            );
            
            // Set fullSize flag for auto-resize functionality
            webview->fullSize = autoResize;
            
            // Store the viewsRoot for views:// protocol resolution
            if (viewsRoot && strlen(viewsRoot) > 0) {
                webview->viewsRoot = std::string(viewsRoot);
                // Also store in the separate map for access by handlers
                {
                    std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
                    g_webviewViewsRoot[webviewId] = std::string(viewsRoot);
                }
            }
            
            // Store the webview in global map to keep it alive and for navigation rules
            {
                std::lock_guard<std::mutex> lock(g_webviewMapMutex);
                webviewHTML.attach(webviewId, webview.get());
                g_webviewMap[webviewId] = webview;
            }
            
            // Webview created successfully
            
            {
                std::lock_guard<std::mutex> lock(g_containersMutex);
                for (auto& [id, container] : g_containers) {
                    if (container->window == GTK_WIDGET(window)) {
                        container->addWebview(webview, x, y);
                        break;
                    }
                }
            }

            // Flags are now set in the constructor

            return webview.get();
        } catch (const std::exception& e) {
            return nullptr;
        }
    });

    return result;
}

ELECTROBUN_EXPORT void setNextWebviewFlags(bool startTransparent, bool startPassthrough) {
    g_nextWebviewFlags.startTransparent = startTransparent;
    g_nextWebviewFlags.startPassthrough = startPassthrough;
}

ELECTROBUN_EXPORT void setNextWebviewAllowedProtocols(bool allowViews, bool allowAppData) {
    g_nextAllowedProtocols = {allowViews, allowAppData};
}

ELECTROBUN_EXPORT AbstractView* initWebview(uint32_t webviewId,
                         void* window,
                         const char* renderer,
                         const char* url,
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         const char* partitionIdentifier,
                         DecideNavigationCallback navigationCallback,
                         WebviewEventHandler webviewEventHandler,
                         HandlePostMessage eventBridgeHandler,
                         HandlePostMessage bunBridgeHandler,
                         HandlePostMessage internalBridgeHandler,
                         const char* electrobunPreloadScript,
                         const char* customPreloadScript,
                         const char* viewsRoot,
                         bool transparent,
                         bool sandbox) {
    // Read and clear pre-set flags
    bool startTransparent = g_nextWebviewFlags.startTransparent;
    bool startPassthrough = g_nextWebviewFlags.startPassthrough;
    g_nextWebviewFlags = {false, false};
    const AllowedProtocols allowedProtocols = g_nextAllowedProtocols;
    g_nextAllowedProtocols = {true, false};
    {
        std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
        g_allowedProtocols[webviewId] = allowedProtocols;
    }

    // TODO: Implement transparent handling for Linux

    // Null pointer checks
    if (!window) {
        fprintf(stderr, "ERROR: initWebview called with null window pointer\n");
        return nullptr;
    }

    // Wait for GTK initialization to complete before creating any webviews
    waitForGTKInit();

    AbstractView* view = nullptr;
    if (isCEFAvailable()) {
        if (!sessionNetwork.use(partitionIdentifier ? partitionIdentifier : "", nullptr)) {
            std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
            g_allowedProtocols.erase(webviewId);
            return nullptr;
        }
        view = initCEFWebview(webviewId, window, renderer, url, x, y, width, height, autoResize,
                              partitionIdentifier, navigationCallback, webviewEventHandler,
                              eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                              electrobunPreloadScript, customPreloadScript, viewsRoot, sandbox,
                              startTransparent, startPassthrough);
    } else {
        view = initGTKWebkitWebview(webviewId, window, renderer, url, x, y, width, height, autoResize,
                                    partitionIdentifier, navigationCallback, webviewEventHandler,
                                    eventBridgeHandler, bunBridgeHandler, internalBridgeHandler,
                                    electrobunPreloadScript, customPreloadScript, viewsRoot, sandbox,
                                    startTransparent, startPassthrough);
    }

    // Flags are now set in the constructor, no need to set them here

    return view;

}

ELECTROBUN_EXPORT AbstractView* initWGPUView(uint32_t webviewId,
                         void* window,
                         double x, double y,
                         double width, double height,
                         bool autoResize,
                         bool startTransparent,
                         bool startPassthrough) {
    if (!window) {
        fprintf(stderr, "ERROR: initWGPUView called with null window pointer\n");
        return nullptr;
    }

    waitForGTKInit();

    auto view = std::make_shared<WGPUViewImpl>(webviewId);
    view->fullSize = autoResize;
    view->pendingStartTransparent = startTransparent;
    view->pendingStartPassthrough = startPassthrough;

    dispatch_sync_main_void([&]() {
        GdkRectangle frame = {(int)x, (int)y, (int)width, (int)height};
        if (isCEFAvailable()) {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (!x11win || !x11win->display || !x11win->window) {
                fprintf(stderr, "ERROR: Failed to create X11-backed WGPUView\n");
                view->creationFailed = true;
                return;
            }

            view->connection = x11win->connection;
            if (!view->createX11Child(
                x11win->display,
                x11win->window,
                x,
                y,
                width,
                height,
                "CEF"
            )) {
                view->creationFailed = true;
                return;
            }
            if (!view->createX11InputChild(
                x11win->display,
                x11win->window,
                x,
                y,
                width,
                height,
                "CEF"
            )) {
                fprintf(stderr, "WARNING: WGPUView will use drawing-window input for CEF\n");
            }

            {
                std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                g_x11_child_window_to_parent_id[view->xWindow] = x11win->windowId;
                if (view->inputXWindow) {
                    g_x11_child_window_to_parent_id[view->inputXWindow] = x11win->windowId;
                }
            }

            XMapRaised(x11win->display, view->xWindow);
            if (view->inputXWindow) {
                XMapRaised(x11win->display, view->inputXWindow);
            }
            view->resize(frame, "");

            if (startPassthrough) {
                view->setPassthrough(true);
                view->pendingStartPassthrough = false;
            }
            XFlush(x11win->display);
            return;
        }

        GtkWidget* windowWidget = static_cast<GtkWidget*>(window);
        auto container = getContainerViewForWindow(windowWidget);
        if (!container) {
            fprintf(stderr, "ERROR: Failed to create container for WGPUView\n");
            view->creationFailed = true;
            return;
        }

        // GTK transparent toplevels use an RGBA visual, while Dawn/Vulkan expects
        // the WGPU surface window to support opaque alpha. Use a default-visual
        // X11 child for every GTK WGPU view so transparent and non-transparent
        // Linux renderers share the same masking/passthrough behavior.
        if (!gtk_widget_get_realized(windowWidget)) {
            gtk_widget_realize(windowWidget);
        }

        GdkWindow* parentGdkWindow = gtk_widget_get_window(windowWidget);
        if (parentGdkWindow) {
            Display* display = gdk_x11_display_get_xdisplay(gdk_window_get_display(parentGdkWindow));
            Window parentXWindow = GDK_WINDOW_XID(parentGdkWindow);
            view->xScale = std::max(1, gdk_window_get_scale_factor(parentGdkWindow));

            if (view->createX11Child(display, parentXWindow, x, y, width, height, "GTK")) {
                file_drag::observePresses(display);
                if (!view->createX11InputChild(display, parentXWindow, x, y, width, height, "GTK")) {
                    fprintf(stderr, "WARNING: WGPUView will use drawing-window input for GTK\n");
                }
                container->abstractViews.insert(container->abstractViews.begin(), view);
                // a native-UI view takes keyboard focus with its window
                g_signal_connect(windowWidget, "focus-in-event", G_CALLBACK(uiOnToplevelFocusIn),
                                 GUINT_TO_POINTER(webviewId));
                XMapRaised(display, view->xWindow);
                if (view->inputXWindow) {
                    XMapRaised(display, view->inputXWindow);
                }
                view->resize(frame, "");

                if (startTransparent) {
                    view->setTransparent(true);
                    view->pendingStartTransparent = false;
                }
                if (startPassthrough) {
                    view->setPassthrough(true);
                    view->pendingStartPassthrough = false;
                }
                XFlush(display);
                return;
            }
        }

        if (parentGdkWindow) {
            fprintf(stderr, "WARNING: Falling back to GtkDrawingArea-backed WGPUView\n");
        } else {
            fprintf(stderr, "WARNING: Failed to get GTK parent window for WGPUView; falling back to GtkDrawingArea\n");
        }

        view->xDisplay = nullptr;
        view->parentXWindow = 0;
        view->xWindow = 0;
        view->viewWidget = gtk_drawing_area_new();
        view->widget = view->viewWidget;

        gtk_widget_set_size_request(
            view->viewWidget,
            autoResize ? -1 : (int)width,
            autoResize ? -1 : (int)height
        );
        container->addWebview(view, x, y);
        view->resize(frame, "");

        if (startTransparent) {
            view->setTransparent(true);
            view->pendingStartTransparent = false;
        }
        if (startPassthrough) {
            view->setPassthrough(true);
            view->pendingStartPassthrough = false;
        }
    });

    if (view->creationFailed) {
        return nullptr;
    }

    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        g_wgpuViewMap[webviewId] = view;
    }

    return view.get();
}

ELECTROBUN_EXPORT void loadURLInWebView(AbstractView* abstractView, const char* urlString) {
    if (abstractView && urlString) {
        std::string urlStr(urlString);  // Copy the string to ensure it survives
        dispatch_sync_main_void([abstractView, urlStr]() {  // Capture by value
            abstractView->loadURL(urlStr.c_str());
        });
    }
}

ELECTROBUN_EXPORT void wgpuViewSetFrame(AbstractView* abstractView, double x, double y, double width, double height) {
    if (!abstractView) return;
    LogicalRect frame = {x, y, width, height};
    abstractView->storePendingResize(frame, "");
    g_pendingResizeQueue.enqueue(abstractView);
    schedulePendingResizeDrain();
}

ELECTROBUN_EXPORT void wgpuViewSetTransparent(AbstractView* abstractView, bool transparent) {
    if (!abstractView) return;
    dispatch_sync_main_void([&]() {
        abstractView->setTransparent(transparent);
    });
}

ELECTROBUN_EXPORT void wgpuViewSetPassthrough(AbstractView* abstractView, bool enablePassthrough) {
    if (!abstractView) return;
    dispatch_sync_main_void([&]() {
        abstractView->setPassthrough(enablePassthrough);
    });
}

ELECTROBUN_EXPORT void wgpuViewSetHidden(AbstractView* abstractView, bool hidden) {
    if (!abstractView) return;
    dispatch_sync_main_void([&]() {
        abstractView->setHidden(hidden);
    });
}

ELECTROBUN_EXPORT void wgpuViewRemove(AbstractView* abstractView) {
    if (!abstractView) return;
    dispatch_sync_main_void([abstractView]() {
        std::shared_ptr<AbstractView> retainedView;
        {
            std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
            auto it = std::find_if(
                g_wgpuViewMap.begin(),
                g_wgpuViewMap.end(),
                [abstractView](const auto& entry) {
                    return entry.second.get() == abstractView;
                });
            if (it == g_wgpuViewMap.end()) {
                return;
            }
            retainedView = it->second;
            g_wgpuViewMap.erase(it);
        }

        g_pendingResizeQueue.remove(retainedView.get());

        WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(retainedView.get());
        if (view && view->xWindow) {
            std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
            g_x11_child_window_to_parent_id.erase(view->xWindow);
            if (view->inputXWindow) {
                g_x11_child_window_to_parent_id.erase(view->inputXWindow);
            }
        }
        retainedView->remove();
    });
}

ELECTROBUN_EXPORT void* wgpuViewGetNativeHandle(AbstractView* abstractView) {
    if (!abstractView) return nullptr;
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return nullptr;
    if (view->xWindow) {
        return reinterpret_cast<void*>(static_cast<uintptr_t>(view->xWindow));
    }
    if (view->viewWidget) {
        GdkWindow* gdkWindow = gtk_widget_get_window(view->viewWidget);
        if (gdkWindow) {
            return reinterpret_cast<void*>(static_cast<uintptr_t>(GDK_WINDOW_XID(gdkWindow)));
        }
    }
    return nullptr;
}

ELECTROBUN_EXPORT void* wgpuViewGetNativeDisplay(AbstractView* abstractView) {
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return nullptr;
    if (view->xDisplay) return view->xDisplay;
    if (view->viewWidget) {
        GdkWindow* gdkWindow = gtk_widget_get_window(view->viewWidget);
        if (gdkWindow) return gdk_x11_display_get_xdisplay(gdk_window_get_display(gdkWindow));
    }
    return nullptr;
}

// ----------------------- Native UI core host -----------------------
//
// Input for a UI view arrives on its X11 input window (an InputOnly child
// stacked over the drawing window). GTK windows share GDK's Display, so a
// global GDK filter sees those events; CEF windows own their Display and
// their event loop forwards them (see uiHostIsInputWindow). Everything here
// runs on the main thread unless noted.

static std::atomic<int> g_uiHostViewCount{0};

static double uiMonotonicSeconds() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// The view's device scale: GDK_SCALE (times GDK_DPI_SCALE) when set, else
// Xft.dpi / 96 (what GNOME and KDE publish for the X11 display scale).
static double uiScaleFactor(Display* display) {
    const char* gdkScale = getenv("GDK_SCALE");
    if (gdkScale && *gdkScale) {
        double scale = atof(gdkScale);
        const char* dpiScale = getenv("GDK_DPI_SCALE");
        if (dpiScale && *dpiScale) scale *= atof(dpiScale);
        if (scale >= 0.5 && scale <= 8) return scale;
    }
    if (display) {
        const char* resources = XResourceManagerString(display);
        const char* dpi = resources ? strstr(resources, "Xft.dpi:") : nullptr;
        if (dpi) {
            double value = atof(dpi + strlen("Xft.dpi:"));
            if (value >= 48 && value <= 768) return value / 96.0;
        }
    }
    return 1.0;
}

static double uiRefreshInterval() {
    static double interval = 0;
    if (interval > 0) return interval;
    interval = 1.0 / 60.0;
    GdkDisplay* display = gdk_display_get_default();
    if (display) {
        GdkMonitor* monitor = gdk_display_get_primary_monitor(display);
        if (!monitor && gdk_display_get_n_monitors(display) > 0)
            monitor = gdk_display_get_monitor(display, 0);
        int mhz = monitor ? gdk_monitor_get_refresh_rate(monitor) : 0;
        if (mhz >= 20000 && mhz <= 500000) interval = 1000.0 / mhz;
    }
    return interval;
}

static WGPUViewImpl* uiViewById(uint32_t webviewId) {
    std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
    auto it = g_wgpuViewMap.find(webviewId);
    if (it == g_wgpuViewMap.end()) return nullptr;
    return dynamic_cast<WGPUViewImpl*>(it->second.get());
}

static Window uiInputWindowOf(WGPUViewImpl* view) {
    return view->inputXWindow ? view->inputXWindow : view->xWindow;
}

static UIViewHandlers uiHandlersOf(WGPUViewImpl* view) {
    std::lock_guard<std::mutex> lock(view->ui.mutex);
    return view->ui.handlers;
}

static WGPUViewImpl* uiViewForInputWindow(Window window) {
    if (!window || g_uiHostViewCount.load() == 0) return nullptr;
    std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
    for (auto& [id, abstractView] : g_wgpuViewMap) {
        auto* view = dynamic_cast<WGPUViewImpl*>(abstractView.get());
        if (view && view->ui.installed && view->xDisplay && uiInputWindowOf(view) == window) return view;
    }
    return nullptr;
}

static bool uiHostIsInputWindow(Window window) {
    return uiViewForInputWindow(window) != nullptr;
}

static double uiScaleOf(WGPUViewImpl* view) {
    return uiScaleFactor(view->xDisplay);
}

static bool uiFileTarget(Display* display, Window parent, Window child, int dx, int dy,
                         file_drag::Target& target) {
    std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
    for (const auto& [id, entry] : g_wgpuViewMap) {
        auto* view = dynamic_cast<WGPUViewImpl*>(entry.get());
        if (!view || view->isRemoved || view->xDisplay != display ||
            view->parentXWindow != parent || uiInputWindowOf(view) != child) continue;
        const auto h = uiHandlersOf(view);
        const double scale = uiScaleOf(view);
        target = {view->fileDrop, id, h.ctx, h.fileDrop, dx / scale, dy / scale};
        return target.registration.deliver || (view->ui.installed && h.fileDrop);
    }
    return false;
}
static void uiInstallFileDestination(WGPUViewImpl* view) {
    if (auto* w = file_drag::toplevel(view->xDisplay, view->parentXWindow))
        file_drag::install(w, uiFileTarget);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetFileDrop(
    void* raw, uint32_t id, uint64_t generation, file_drag::Deliver deliver) {
    if (g_eventLoopStopping.load()) return 9;
    return dispatch_sync_main([=]() -> uint32_t {
        auto* view = uiViewById(id);
        if (!view || view != raw || view->isRemoved) return 6;
        if (deliver) {
            auto* w = file_drag::toplevel(view->xDisplay, view->parentXWindow);
            if (!w) return 1;
            file_drag::install(w, uiFileTarget);
        }
        view->fileDrop = {generation, deliver};
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeDragFiles(
    void* raw, uint32_t id, const char* const* paths, uint32_t count,
    uint32_t actions, uint64_t token, file_drag::Done done) {
    if (g_eventLoopStopping.load()) return 9;
    return dispatch_sync_main([=]() -> uint32_t {
        auto* view = uiViewById(id);
        if (!view || view != raw || view->isRemoved) return 6;
        auto* w = file_drag::toplevel(view->xDisplay, view->parentXWindow);
        if (!w) return 1;
        const auto result = file_drag::begin(w, uiInputWindowOf(view), paths, count, actions, token, done);
        if (!result) view->ui.pressValid = false;
        return result;
    });
}

// ---- frames ----

static gboolean uiFrameTick(gpointer data) {
    WGPUViewImpl* view = uiViewById(GPOINTER_TO_UINT(data));
    if (!view || view->isRemoved) return G_SOURCE_REMOVE;
    UIViewHandlers h;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        if (!view->ui.frames.consume()) return G_SOURCE_REMOVE;
        h = view->ui.handlers;
    }
    view->ui.lastFrameStart = uiMonotonicSeconds();
    if (h.frame) h.frame(h.ctx, view->ui.lastFrameStart);
    return G_SOURCE_REMOVE;
}

static bool uiScheduleFrame(WGPUViewImpl* view, uint32_t delayMs, guint64 queuedFor) {
    if (view->isRemoved) return false;
    const double wait = view->ui.lastFrameStart + uiRefreshInterval() - uiMonotonicSeconds();
    // An overdue frame must still yield to GTK. A continuously ready default
    // priority timeout starves resize and layout on slower renderers.
    const guint ms = wait > 0 ? (guint)std::ceil(wait * 1000.0) : 1;
    std::lock_guard<std::mutex> lock(view->ui.mutex);
    return view->ui.handlers.frame && view->ui.frames.request(view->webviewId, ms, delayMs, uiFrameTick, queuedFor);
}

// ---- input method (XIM, on-the-spot preedit) ----

// GDK's connection is process-wide. A private CEF connection owns its own
// cache so a recycled Display address can never pick up a stale XIM.
static std::vector<UIXim> g_uiXims;

static XIM uiXimFor(WGPUViewImpl* view, XIMStyle* style) {
    auto* display = view->xDisplay;
    if (view->connection) {
        const auto& x = view->connection->xim;
        if (x.display) {
            *style = x.style;
            return x.im;
        }
    } else {
        for (const auto& x : g_uiXims) {
            if (x.display == display) {
                *style = x.style;
                return x.im;
            }
        }
    }
    UIXim entry = {display, nullptr, 0};
    // An input method converts its text with the locale current when it is
    // opened. The process locale may be "C" (GTK's setlocale is disabled for
    // CEF), which would turn every non-ASCII preedit and commit into nothing,
    // so open it under a UTF-8 LC_CTYPE and restore the process locale after.
    const char* current = setlocale(LC_CTYPE, nullptr);
    const std::string savedCtype = current ? current : "C";
    auto isUtf8 = [](const char* l) {
        return l && (strcasestr(l, "utf-8") || strcasestr(l, "utf8"));
    };
    if (!isUtf8(savedCtype.c_str())) {
        if (!isUtf8(setlocale(LC_CTYPE, ""))) setlocale(LC_CTYPE, "C.UTF-8");
    }
    if (XSupportsLocale()) {
        XSetLocaleModifiers("");  // honours XMODIFIERS (@im=ibus, @im=fcitx)
        entry.im = XOpenIM(display, nullptr, nullptr, nullptr);
        if (!entry.im) {
            XSetLocaleModifiers("@im=none");
            entry.im = XOpenIM(display, nullptr, nullptr, nullptr);
        }
    }
    setlocale(LC_CTYPE, savedCtype.c_str());
    if (entry.im) {
        XIMStyles* styles = nullptr;
        if (!XGetIMValues(entry.im, XNQueryInputStyle, &styles, nullptr) && styles) {
            const XIMStyle preferred[] = {
                XIMPreeditCallbacks | XIMStatusNothing,
                XIMPreeditCallbacks | XIMStatusNone,
                XIMPreeditNothing | XIMStatusNothing,
                XIMPreeditNothing | XIMStatusNone,
                XIMPreeditNone | XIMStatusNone,
            };
            for (XIMStyle want : preferred) {
                for (unsigned short i = 0; i < styles->count_styles && !entry.style; i++) {
                    if (styles->supported_styles[i] == want) entry.style = want;
                }
                if (entry.style) break;
            }
            XFree(styles);
        }
        if (!entry.style) {
            XCloseIM(entry.im);
            entry.im = nullptr;
        }
    }
    if (view->connection) view->connection->xim = entry;
    else g_uiXims.push_back(entry);
    *style = entry.style;
    return entry.im;
}

static std::string uiUtf8(const std::u32string& s, size_t count) {
    std::string out;
    for (size_t i = 0; i < s.size() && i < count; i++) {
        char32_t c = s[i];
        if (c < 0x80) {
            out += (char)c;
        } else if (c < 0x800) {
            out += (char)(0xC0 | (c >> 6));
            out += (char)(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out += (char)(0xE0 | (c >> 12));
            out += (char)(0x80 | ((c >> 6) & 0x3F));
            out += (char)(0x80 | (c & 0x3F));
        } else {
            out += (char)(0xF0 | (c >> 18));
            out += (char)(0x80 | ((c >> 12) & 0x3F));
            out += (char)(0x80 | ((c >> 6) & 0x3F));
            out += (char)(0x80 | (c & 0x3F));
        }
    }
    return out;
}

static std::u32string uiDecodeUtf8(const char* s) {
    std::u32string out;
    if (!s) return out;
    const unsigned char* p = (const unsigned char*)s;
    while (*p) {
        char32_t c = *p;
        int extra = c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : 0;
        c &= extra == 3 ? 0x07 : extra == 2 ? 0x0F : extra == 1 ? 0x1F : 0x7F;
        p++;
        for (int i = 0; i < extra && (*p & 0xC0) == 0x80; i++, p++) c = (c << 6) | (*p & 0x3F);
        out += c;
    }
    return out;
}

static void uiSendPreedit(WGPUViewImpl* view, size_t caret) {
    UIViewHandlers h = uiHandlersOf(view);
    if (!h.text) return;
    const std::string text = uiUtf8(view->ui.preedit, view->ui.preedit.size());
    const std::string prefix = uiUtf8(view->ui.preedit, caret);
    h.text(h.ctx, 1, text.c_str(), (uint32_t)prefix.size());
}

static int uiPreeditStart(XIC, XPointer clientData, XPointer) {
    if (WGPUViewImpl* view = uiViewById((uint32_t)(uintptr_t)clientData)) view->ui.preedit.clear();
    return -1;
}

static void uiPreeditDone(XIC, XPointer clientData, XPointer) {
    WGPUViewImpl* view = uiViewById((uint32_t)(uintptr_t)clientData);
    if (!view || view->ui.preedit.empty()) return;
    view->ui.preedit.clear();
    uiSendPreedit(view, 0);
}

// Never carry an unfinished XIM session across an editor or view change.
// Xutf8ResetIC can itself deliver a preedit-done callback.
static void uiResetPreedit(WGPUViewImpl* view) {
    if (view->ui.preedit.empty()) return;
    if (view->ui.xic) {
        if (char* pending = Xutf8ResetIC(view->ui.xic)) XFree(pending);
    }
    if (!view->ui.preedit.empty()) {
        view->ui.preedit.clear();
        uiSendPreedit(view, 0);
    }
}

static void uiPreeditDraw(XIC, XPointer clientData, XPointer callData) {
    WGPUViewImpl* view = uiViewById((uint32_t)(uintptr_t)clientData);
    auto* draw = (XIMPreeditDrawCallbackStruct*)callData;
    if (!view || !draw) return;
    std::u32string& preedit = view->ui.preedit;
    const size_t first = std::min((size_t)std::max(0, draw->chg_first), preedit.size());
    const size_t length = std::min((size_t)std::max(0, draw->chg_length), preedit.size() - first);
    std::u32string inserted;
    if (draw->text) {
        if (draw->text->encoding_is_wchar) {
            const wchar_t* w = draw->text->string.wide_char;
            for (unsigned short i = 0; w && i < draw->text->length; i++) inserted += (char32_t)w[i];
        } else {
            inserted = uiDecodeUtf8(draw->text->string.multi_byte);
        }
    }
    preedit.replace(first, length, inserted);
    uiSendPreedit(view, std::min((size_t)std::max(0, draw->caret), preedit.size()));
}

static void uiPreeditCaret(XIC, XPointer clientData, XPointer callData) {
    WGPUViewImpl* view = uiViewById((uint32_t)(uintptr_t)clientData);
    auto* caret = (XIMPreeditCaretCallbackStruct*)callData;
    if (!view || !caret) return;
    if (caret->direction == XIMAbsolutePosition) {
        caret->position = std::min(std::max(0, caret->position), (int)view->ui.preedit.size());
        uiSendPreedit(view, caret->position);
    }
}

static void uiUpdateImeSpot(WGPUViewImpl* view) {
    if (!view->ui.xic) return;
    const double scale = uiScaleOf(view);
    XPoint spot;
    spot.x = (short)std::lround(view->ui.imeX * scale);
    spot.y = (short)std::lround((view->ui.imeY + view->ui.imeH) * scale);
    XVaNestedList attrs = XVaCreateNestedList(0, XNSpotLocation, &spot, nullptr);
    XSetICValues(view->ui.xic, XNPreeditAttributes, attrs, nullptr);
    XFree(attrs);
}

static void uiCreateXic(WGPUViewImpl* view, Window window, long* filterMask) {
    *filterMask = 0;
    XIMStyle style = 0;
    XIM im = uiXimFor(view, &style);
    if (!im) return;
    XPointer client = (XPointer)(uintptr_t)view->webviewId;
    XIMCallback start = {client, (XIMProc)uiPreeditStart};
    XIMCallback done = {client, (XIMProc)uiPreeditDone};
    XIMCallback draw = {client, (XIMProc)uiPreeditDraw};
    XIMCallback caret = {client, (XIMProc)uiPreeditCaret};
    XPoint spot = {0, 0};
    XVaNestedList preedit = nullptr;
    if (style & XIMPreeditCallbacks) {
        preedit = XVaCreateNestedList(0, XNPreeditStartCallback, &start, XNPreeditDoneCallback, &done,
                                      XNPreeditDrawCallback, &draw, XNPreeditCaretCallback, &caret,
                                      XNSpotLocation, &spot, nullptr);
    }
    view->ui.xic = preedit
        ? XCreateIC(im, XNInputStyle, style, XNClientWindow, window, XNFocusWindow, window,
                    XNPreeditAttributes, preedit, nullptr)
        : XCreateIC(im, XNInputStyle, style, XNClientWindow, window, XNFocusWindow, window, nullptr);
    if (preedit) XFree(preedit);
    if (view->ui.xic) {
        XGetICValues(view->ui.xic, XNFilterEvents, filterMask, nullptr);
    }
}

// ---- keyboard ----

// DOM `key` names for X keysyms that do not produce text.
static const char* uiNamedKey(KeySym keysym) {
    switch (keysym) {
    case XK_Return: case XK_KP_Enter: case XK_ISO_Enter: return "Enter";
    case XK_Tab: case XK_ISO_Left_Tab: case XK_KP_Tab: return "Tab";
    case XK_BackSpace: return "Backspace";
    case XK_Escape: return "Escape";
    case XK_Delete: case XK_KP_Delete: return "Delete";
    case XK_Insert: case XK_KP_Insert: return "Insert";
    case XK_Home: case XK_KP_Home: return "Home";
    case XK_End: case XK_KP_End: return "End";
    case XK_Page_Up: case XK_KP_Page_Up: return "PageUp";
    case XK_Page_Down: case XK_KP_Page_Down: return "PageDown";
    case XK_Left: case XK_KP_Left: return "ArrowLeft";
    case XK_Right: case XK_KP_Right: return "ArrowRight";
    case XK_Up: case XK_KP_Up: return "ArrowUp";
    case XK_Down: case XK_KP_Down: return "ArrowDown";
    case XK_Menu: return "ContextMenu";
    case XK_F1: return "F1"; case XK_F2: return "F2"; case XK_F3: return "F3";
    case XK_F4: return "F4"; case XK_F5: return "F5"; case XK_F6: return "F6";
    case XK_F7: return "F7"; case XK_F8: return "F8"; case XK_F9: return "F9";
    case XK_F10: return "F10"; case XK_F11: return "F11"; case XK_F12: return "F12";
    default: return nullptr;
    }
}

static bool uiIsModifierKeysym(KeySym keysym) {
    return IsModifierKey(keysym) || keysym == XK_ISO_Level3_Shift || keysym == XK_ISO_Level5_Shift ||
           keysym == XK_Super_L || keysym == XK_Super_R || keysym == XK_Hyper_L || keysym == XK_Hyper_R;
}

static std::string uiKeysymText(KeySym keysym) {
    const guint32 c = gdk_keyval_to_unicode((guint)keysym);
    if (c < 0x20 || c == 0x7F) return "";
    return uiUtf8(std::u32string(1, (char32_t)c), 1);
}

static bool uiIsPrintable(const std::string& text) {
    for (unsigned char c : text) {
        if (c < 0x20 || c == 0x7F) return false;
    }
    return !text.empty();
}

static void uiHandleKey(WGPUViewImpl* view, XKeyEvent* ev, bool marked) {
    UIViewHandlers h = uiHandlersOf(view);
    const bool down = ev->type == KeyPress;
    char buf[256];
    KeySym keysym = NoSymbol;
    std::string text;
    if (down && view->ui.xic) {
        Status status = 0;
        int n = Xutf8LookupString(view->ui.xic, ev, buf, sizeof(buf) - 1, &keysym, &status);
        if (status == XBufferOverflow) {
            if (n <= 0) return;
            std::vector<char> big((size_t)n + 1);
            n = Xutf8LookupString(view->ui.xic, ev, big.data(), n, &keysym, &status);
            if (status == XLookupChars || status == XLookupBoth)
                text.assign(big.data(), std::max(0, n));
        } else if (status == XLookupChars || status == XLookupBoth) {
            text.assign(buf, std::max(0, n));
        }
        if (status != XLookupKeySym && status != XLookupBoth) keysym = NoSymbol;
        // A named key (often Return) can accompany the commit. Dispatch
        // only the text, even if XIM ended preedit inside XFilterEvent.
        if (electrobun::ime::lookupCommit(marked, keysym == NoSymbol, ev->keycode == 0, text)) {
            view->ui.preedit.clear();
            if (h.text) h.text(h.ctx, 0, text.c_str(), 1);
            return;
        }
    } else {
        XLookupString(ev, buf, sizeof(buf) - 1, &keysym, nullptr);
        if (down) text = uiKeysymText(keysym);
    }
    if (keysym == NoSymbol || uiIsModifierKeysym(keysym)) return;
    if (!h.key) return;

    // DOM key: the named key, else the character with Shift/AltGr applied
    // but Ctrl/Alt/Super ignored (what Ctrl+C reports as "c").
    std::string key;
    if (const char* named = uiNamedKey(keysym)) {
        key = named;
    } else {
        XKeyEvent plain = *ev;
        plain.state &= ~(ControlMask | Mod1Mask | Mod4Mask);
        KeySym plainSym = NoSymbol;
        XLookupString(&plain, buf, sizeof(buf) - 1, &plainSym, nullptr);
        key = uiKeysymText(plainSym);
        if (key.empty()) key = "Unidentified";
    }
    const uint32_t mods = modifiersFromX11State(ev->state);
    const unsigned int keycode = ev->keycode;
    const bool repeat = down && view->ui.keysDown.count(keycode) > 0;
    if (down) {
        view->ui.keysDown.insert(keycode);
    } else {
        view->ui.keysDown.erase(keycode);
    }
    if (!uiIsPrintable(text)) text.clear();
    const uint32_t handled = h.key(h.ctx, 0, mods, down ? 1 : 0, repeat ? 1 : 0,
                                   down ? text.c_str() : "", key.c_str());
    if (down && !handled && !text.empty() && h.text) {
        h.text(h.ctx, 0, text.c_str(), 0);
    }
}

// ---- pointer ----

static void uiPointer(WGPUViewImpl* view, uint32_t kind, int x, int y, double a, double b, unsigned int state) {
    UIViewHandlers h = uiHandlersOf(view);
    if (!h.pointer) return;
    const double scale = uiScaleOf(view);
    h.pointer(h.ctx, kind, x / scale, y / scale, a, b, modifiersFromX11State(state));
}

// One wheel notch, in logical px (positive = towards the top/left, as on macOS).
static const double kUIWheelStep = 48.0;

// Give X keyboard focus back to the toplevel when a UI view had it and the
// user clicked elsewhere in the window (another view, a webview).
static void uiReleaseFocusOnPressElsewhere(Window pressed) {
    std::vector<std::pair<Display*, Window>> refocus;
    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (auto& [id, abstractView] : g_wgpuViewMap) {
            auto* view = dynamic_cast<WGPUViewImpl*>(abstractView.get());
            if (!view || !view->ui.wantsFocus || uiInputWindowOf(view) == pressed) continue;
            view->ui.wantsFocus = false;
            refocus.push_back({view->xDisplay, view->parentXWindow});
        }
    }
    for (auto& [display, window] : refocus) {
        if (display && window) XSetInputFocus(display, window, RevertToParent, CurrentTime);
    }
}

// When a toplevel (or the toolkit's focus window inside it) gains keyboard
// focus, hand it to the UI view that wants it. CEF windows report core
// FocusIn; GTK tracks focus with XInput2, so GTK windows call this from their
// focus-in-event (uiOnToplevelFocusIn).
static void uiRedirectFocus(XFocusChangeEvent* focus) {
    if (focus->mode != NotifyNormal && focus->mode != NotifyWhileGrabbed) return;
    if (focus->detail == NotifyInferior || focus->detail == NotifyPointer || focus->detail == NotifyPointerRoot)
        return;
    Window parent = 0;
    Window root = 0;
    Window* children = nullptr;
    unsigned int count = 0;
    if (XQueryTree(focus->display, focus->window, &root, &parent, &children, &count) && children) XFree(children);
    std::shared_ptr<AbstractView> retained;
    {
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (auto& [id, abstractView] : g_wgpuViewMap) {
            auto* view = dynamic_cast<WGPUViewImpl*>(abstractView.get());
            if (!view || !view->ui.installed || !view->ui.wantsFocus || view->isRemoved) continue;
            if (view->xDisplay != focus->display) continue;
            if (view->parentXWindow != focus->window && view->parentXWindow != parent) continue;
            retained = abstractView;
            break;
        }
    }
    if (auto* view = dynamic_cast<WGPUViewImpl*>(retained.get())) {
        electrobun::focusChildOfCurrentToplevel(view->xDisplay, view->parentXWindow, uiInputWindowOf(view));
    }
}

static gboolean uiOnToplevelFocusIn(GtkWidget*, GdkEvent*, gpointer data) {
    WGPUViewImpl* view = uiViewById(GPOINTER_TO_UINT(data));
    if (view && view->ui.installed && view->ui.wantsFocus && view->xDisplay) {
        electrobun::focusChildOfCurrentToplevel(view->xDisplay, view->parentXWindow, uiInputWindowOf(view));
    }
    return FALSE;
}

// The toolkit moved focus from the UI view to another window of the same
// toplevel (GDK refocuses its own focus window when the window is activated
// while it already has focus, without a focus-in-event): take it back,
// unless the user clicked into another view (wantsFocus is then false).
static gboolean uiReclaimFocus(gpointer data) {
    WGPUViewImpl* view = uiViewById(GPOINTER_TO_UINT(data));
    if (!view || !view->ui.installed || !view->ui.wantsFocus || !view->xDisplay) return G_SOURCE_REMOVE;
    electrobun::focusChildOfCurrentToplevel(view->xDisplay, view->parentXWindow, uiInputWindowOf(view));
    return G_SOURCE_REMOVE;
}

static bool uiHostHandleXEvent(XEvent* event) {
    if (g_uiHostViewCount.load() == 0) return false;
    WGPUViewImpl* view = uiViewForInputWindow(event->xany.window);
    if (!view) {
        if (event->type == ButtonPress) uiReleaseFocusOnPressElsewhere(event->xany.window);
        if (event->type == FocusIn) uiRedirectFocus(&event->xfocus);
        return false;
    }
    switch (event->type) {
    case MotionNotify: {
        // coalesce consecutive queued motion (never across other events)
        while (XEventsQueued(view->xDisplay, QueuedAlready) > 0) {
            XEvent next;
            XPeekEvent(view->xDisplay, &next);
            if (next.type != MotionNotify || next.xany.window != event->xany.window) break;
            XNextEvent(view->xDisplay, event);
        }
        uiPointer(view, 0, event->xmotion.x, event->xmotion.y, 0, 0, event->xmotion.state);
        return true;
    }
    case ButtonPress:
    case ButtonRelease: {
        const XButtonEvent& b = event->xbutton;
        if (b.button >= 4 && b.button <= 7) {
            if (event->type == ButtonPress) {
                const double dx = b.button == 6 ? kUIWheelStep : b.button == 7 ? -kUIWheelStep : 0;
                const double dy = b.button == 4 ? kUIWheelStep : b.button == 5 ? -kUIWheelStep : 0;
                uiPointer(view, 3, b.x, b.y, dx, dy, b.state);
            }
            return true;
        }
        // DOM button numbers: 0 primary, 1 middle... macOS sends right = 1,
        // other = 2 through this contract; keep that.
        const double button = b.button == 1 ? 0 : b.button == 3 ? 1 : 2;
        if (event->type == ButtonPress) {
            uiResetPreedit(view);
            uiReleaseFocusOnPressElsewhere(event->xany.window);
            view->ui.wantsFocus = true;
            electrobun::WebKitFocus::focusGPU(view->xDisplay, view->parentXWindow);
            XSetInputFocus(view->xDisplay, event->xany.window, RevertToParent, b.time);
            view->ui.pressTime = b.time;
            view->ui.pressRootX = b.x_root;
            view->ui.pressRootY = b.y_root;
            view->ui.pressValid = b.button == 1;
        } else if (b.button == 1) {
            view->ui.pressValid = false;
        }
        uiPointer(view, event->type == ButtonPress ? 1 : 2, b.x, b.y, button, 0, b.state);
        return true;
    }
    case EnterNotify:
        if (event->xcrossing.mode == NotifyNormal)
            uiPointer(view, 4, event->xcrossing.x, event->xcrossing.y, 0, 0, event->xcrossing.state);
        return true;
    case LeaveNotify:
        if (event->xcrossing.mode == NotifyNormal)
            uiPointer(view, 5, event->xcrossing.x, event->xcrossing.y, 0, 0, event->xcrossing.state);
        return true;
    case KeyPress:
    case KeyRelease: {
        const bool marked = !view->ui.preedit.empty();
        // Consumed by the input method, except Xlib's fabricated commit event
        // (keycode 0): Xlib recognizes it by a one-shot flag that an
        // intervening forwarded key event can clear, so never drop it.
        if (XFilterEvent(event, None) && event->xkey.keycode != 0) return true;
        uiHandleKey(view, &event->xkey, marked);
        return true;
    }
    case FocusIn:
        if (view->ui.xic) XSetICFocus(view->ui.xic);
        return true;
    case FocusOut:
        if (event->xfocus.mode == NotifyNormal) uiResetPreedit(view);
        if (view->ui.xic) XUnsetICFocus(view->ui.xic);
        view->ui.keysDown.clear();
        if (event->xfocus.mode == NotifyNormal && view->ui.wantsFocus)
            g_idle_add(uiReclaimFocus, GUINT_TO_POINTER(view->webviewId));
        return true;
    default:
        return false;
    }
}

static GdkFilterReturn uiGdkFilter(GdkXEvent* xevent, GdkEvent*, gpointer) {
    return uiHostHandleXEvent((XEvent*)xevent) ? GDK_FILTER_REMOVE : GDK_FILTER_CONTINUE;
}

// Select pointer/keyboard input on the view's input window and create its
// input context. Main thread.
static void uiInstallInput(WGPUViewImpl* view) {
    if (view->ui.installed || !view->xDisplay || view->isRemoved) return;
    const Window window = uiInputWindowOf(view);
    if (!window) return;
    static bool filterAdded = false;
    if (!filterAdded) {
        filterAdded = true;
        gdk_window_add_filter(nullptr, uiGdkFilter, nullptr);
    }
    Bool detectable = False;
    XkbSetDetectableAutoRepeat(view->xDisplay, True, &detectable);
    long imMask = 0;
    uiCreateXic(view, window, &imMask);
    XWindowAttributes attrs;
    long mask = 0;
    if (XGetWindowAttributes(view->xDisplay, window, &attrs)) mask = attrs.your_event_mask;
    mask |= ButtonPressMask | ButtonReleaseMask | PointerMotionMask | EnterWindowMask | LeaveWindowMask |
            KeyPressMask | KeyReleaseMask | FocusChangeMask | imMask;
    XSelectInput(view->xDisplay, window, mask);
    XFlush(view->xDisplay);
    view->ui.installed = true;
    g_uiHostViewCount.fetch_add(1);
    // the toplevel may already be focused
    Window focused = 0;
    int revert = 0;
    XGetInputFocus(view->xDisplay, &focused, &revert);
    if (focused != None && focused != PointerRoot) {
        XFocusChangeEvent focus = {};
        focus.type = FocusIn;
        focus.display = view->xDisplay;
        focus.window = focused;
        focus.mode = NotifyNormal;
        focus.detail = NotifyNonlinear;
        uiRedirectFocus(&focus);
    }
}

static void uiUninstallInput(WGPUViewImpl* view) {
    if (!view->ui.installed) return;
    view->ui.installed = false;
    g_uiHostViewCount.fetch_sub(1);
    if (view->ui.xic) {
        XDestroyIC(view->ui.xic);
        view->ui.xic = nullptr;
    }
    view->ui.preedit.clear();
    view->ui.keysDown.clear();
    view->ui.wantsFocus = true;
}

static void uiHostViewRemoved(WGPUViewImpl* view) {
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        view->ui.frames.bind(false);
        view->ui.handlers = {};
    }
    view->fileDrop = {};
    file_drag::cancel(file_drag::toplevel(view->xDisplay, view->parentXWindow), uiInputWindowOf(view));
    // Retire the UI attachment while its native surface is still valid. Both
    // registration and removal run on the event thread. Clear the hook before
    // invoking it, and hold no mutex: detach reenters the handler setters.
    const auto destroy = view->ui.destroy;
    void* destroyCtx = view->ui.destroyCtx;
    view->ui.destroy = nullptr;
    view->ui.destroyCtx = nullptr;
    if (destroy) destroy(destroyCtx);
    uiUninstallInput(view);
}

// Synthetic UI input enters the event thread before taking the UI core lock:
// clipboard and window-drag operations may synchronously call GTK/X11 here.
ELECTROBUN_EXPORT void uiRunOnMainThread(void (*callback)(void*), void* ctx) {
    if (!callback) return;
    dispatch_sync_main_void([callback, ctx]() { callback(ctx); });
}

// Called on the native event thread by the UI host, outside the UI core lock.
ELECTROBUN_EXPORT void wgpuViewSetUIDestroyHandler(AbstractView* abstractView, void* ctx,
                                                   UIViewDestroyCallback destroy) {
    auto* view = dynamic_cast<WGPUViewImpl*>(abstractView);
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
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        view->ui.frames.bind(frame != nullptr);
        view->ui.handlers = {ctx, pointer, key, text, frame};
    }
    const uint32_t id = view->webviewId;
    dispatch_async_main_void([id]() {
        WGPUViewImpl* view = uiViewById(id);
        if (!view) return;
        const auto h = uiHandlersOf(view);
        if (h.pointer || h.key || h.text || h.frame) {
            uiInstallInput(view);
        } else {
            uiUninstallInput(view);
        }
    });
}

ELECTROBUN_EXPORT void wgpuViewSetUIFileDropHandler(AbstractView* abstractView, void* ctx,
                                                     UIFileDropCallback callback) {
    auto* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return;
    {
        std::lock_guard<std::mutex> lock(view->ui.mutex);
        if (ctx != view->ui.handlers.ctx || !view->ui.handlers.pointer) return;
        view->ui.handlers.fileDrop = callback;
    }
    dispatch_async_main_void([id = view->webviewId, ctx]() {
        auto* current = uiViewById(id);
        if (current && uiHandlersOf(current).ctx == ctx) uiInstallFileDestination(current);
    });
}

// Request one frame callback at the next refresh tick (any thread).
ELECTROBUN_EXPORT void wgpuViewRequestFrame(AbstractView* abstractView) {
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return;
    const uint32_t id = view->webviewId;
    const auto token = view->ui.frames.token();
    if (!token) return;
    dispatch_async_main_void([id, token]() {
        if (WGPUViewImpl* view = uiViewById(id)) uiScheduleFrame(view, 0, token);
    });
}

// Optional Dawn caret deadline. Called at the end of a frame on the event
// thread, so the caller can fall back immediately if scheduling fails.
ELECTROBUN_EXPORT bool wgpuViewRequestFrameAfter(AbstractView* abstractView, uint32_t delayMs) {
    if (!delayMs || !isEventLoopThread()) return false;
    auto* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    return view && uiScheduleFrame(view, delayMs);
}

// View size in logical px and the device scale. Main thread.
ELECTROBUN_EXPORT void wgpuViewGetMetrics(AbstractView* abstractView, double* width, double* height,
                                          double* scale) {
    *width = 0;
    *height = 0;
    *scale = 1;
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view || !view->xDisplay) return;
    *scale = uiScaleOf(view);
    *width = view->visualBounds.width / *scale;
    *height = view->visualBounds.height / *scale;
}

// Caret rectangle (view coordinates, logical px) for the IME candidate window.
ELECTROBUN_EXPORT void wgpuViewSetImeRect(AbstractView* abstractView, double x, double y, double w,
                                          double h) {
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view) return;
    const uint32_t id = view->webviewId;
    dispatch_async_main_void([id, x, y, w, h]() {
        WGPUViewImpl* view = uiViewById(id);
        if (!view) return;
        view->ui.imeX = x;
        view->ui.imeY = y;
        view->ui.imeW = w;
        view->ui.imeH = h;
        uiUpdateImeSpot(view);
    });
}

// Begin a window move from the current primary-button press (main thread,
// from the pointer callback). Like the macOS version it is modal: it waits
// until the pointer moves past the drag threshold (then hands the move to
// the window manager via _NET_WM_MOVERESIZE and returns true) or the button
// is released (returns false, so the press still counts as a click).
ELECTROBUN_EXPORT bool wgpuViewBeginWindowDrag(AbstractView* abstractView) {
    WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
    if (!view || !view->xDisplay || !view->ui.pressValid) return false;
    Display* display = view->xDisplay;
    const Window window = uiInputWindowOf(view);
    const int threshold = 4;
    int rootX = view->ui.pressRootX;
    int rootY = view->ui.pressRootY;
    for (;;) {
        XEvent ev;
        if (XCheckTypedWindowEvent(display, window, ButtonRelease, &ev) && ev.xbutton.button == 1) {
            view->ui.pressValid = false;
            return false;
        }
        bool moved = false;
        while (XCheckTypedWindowEvent(display, window, MotionNotify, &ev)) {
            rootX = ev.xmotion.x_root;
            rootY = ev.xmotion.y_root;
            moved = std::abs(rootX - view->ui.pressRootX) > threshold ||
                    std::abs(rootY - view->ui.pressRootY) > threshold;
            if (moved) break;
        }
        if (moved) break;
        // the release may have gone elsewhere (grab broken): check the button
        Window root, child;
        int rx, ry, wx, wy;
        unsigned int state = 0;
        if (XQueryPointer(display, window, &root, &child, &rx, &ry, &wx, &wy, &state) && !(state & Button1Mask)) {
            view->ui.pressValid = false;
            return false;
        }
        struct pollfd pfd = {ConnectionNumber(display), POLLIN, 0};
        poll(&pfd, 1, 50);
    }
    view->ui.pressValid = false;
    XUngrabPointer(display, CurrentTime);
    XEvent msg = {};
    msg.xclient.type = ClientMessage;
    msg.xclient.window = view->parentXWindow;
    msg.xclient.message_type = XInternAtom(display, "_NET_WM_MOVERESIZE", False);
    msg.xclient.format = 32;
    msg.xclient.data.l[0] = rootX;
    msg.xclient.data.l[1] = rootY;
    msg.xclient.data.l[2] = 8;  // _NET_WM_MOVERESIZE_MOVE
    msg.xclient.data.l[3] = Button1;
    msg.xclient.data.l[4] = 1;  // source: application
    XSendEvent(display, DefaultRootWindow(display), False,
               SubstructureRedirectMask | SubstructureNotifyMask, &msg);
    XFlush(display);
    return true;
}

// Set the mouse cursor (CSS cursor name) on the UI view under the pointer.
// GDK resolves the name in the cursor theme; X cursors are server
// resources, so the XID also works on CEF windows' own Display.
ELECTROBUN_EXPORT void uiSetCursor(const char* name) {
    std::string css = name && *name ? name : "default";
    dispatch_async_main_void([css]() {
        static std::map<std::string, Cursor> cache;
        GdkDisplay* gdkDisplay = gdk_display_get_default();
        Cursor cursor = 0;
        auto it = cache.find(css);
        if (it != cache.end()) {
            cursor = it->second;
        } else if (gdkDisplay && GDK_IS_X11_DISPLAY(gdkDisplay)) {
            GdkCursor* c = gdk_cursor_new_from_name(gdkDisplay, css.c_str());
            if (!c && css == "grab") c = gdk_cursor_new_from_name(gdkDisplay, "openhand");
            if (!c && css == "grabbing") c = gdk_cursor_new_from_name(gdkDisplay, "closedhand");
            if (!c) c = gdk_cursor_new_from_name(gdkDisplay, "default");
            // cached cursors (and their XIDs) live for the process
            if (c) cursor = gdk_x11_cursor_get_xcursor(c);
            cache[css] = cursor;
        }
        Window root, child;
        int rx, ry, wx, wy;
        unsigned int mask;
        std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
        for (auto& [id, abstractView] : g_wgpuViewMap) {
            auto* view = dynamic_cast<WGPUViewImpl*>(abstractView.get());
            if (!view || !view->ui.installed || !view->xDisplay) continue;
            const Window window = uiInputWindowOf(view);
            // only the view that has the pointer
            if (!XQueryPointer(view->xDisplay, window, &root, &child, &rx, &ry, &wx, &wy, &mask)) continue;
            if (wx < 0 || wy < 0 || wx >= view->visualBounds.width || wy >= view->visualBounds.height) continue;
            if (cursor) {
                XDefineCursor(view->xDisplay, window, cursor);
            } else {
                XUndefineCursor(view->xDisplay, window);
            }
            XFlush(view->xDisplay);
        }
    });
}

// ----------------------- WGPU Main-Thread Shims -----------------------

typedef void* (*PFN_wgpuInstanceCreateSurface)(void* instance, const void* descriptor);
typedef void (*PFN_wgpuSurfaceConfigure)(void* surface, const void* config);
typedef void (*PFN_wgpuSurfaceGetCurrentTexture)(void* surface, void* surfaceTexture);
typedef int32_t (*PFN_wgpuSurfacePresent)(void* surface);
typedef WGPUFuture (*PFN_wgpuQueueOnSubmittedWorkDone)(WGPUQueue queue, WGPUQueueWorkDoneCallbackInfo callbackInfo);
typedef WGPUFuture (*PFN_wgpuBufferMapAsync)(WGPUBuffer buffer, WGPUMapMode mode, size_t offset, size_t size, WGPUBufferMapCallbackInfo callbackInfo);
typedef WGPUWaitStatus (*PFN_wgpuInstanceWaitAny)(WGPUInstance instance, size_t futureCount, WGPUFutureWaitInfo* futures, uint64_t timeoutNS);
typedef void* (*PFN_wgpuBufferGetMappedRange)(WGPUBuffer buffer, size_t offset, size_t size);
typedef void* (*PFN_wgpuBufferGetConstMappedRange)(WGPUBuffer buffer, size_t offset, size_t size);
typedef void (*PFN_wgpuBufferUnmap)(WGPUBuffer buffer);

static void* wgpuLibHandle = nullptr;
static PFN_wgpuInstanceCreateSurface p_wgpuInstanceCreateSurface = nullptr;
static PFN_wgpuSurfaceConfigure p_wgpuSurfaceConfigure = nullptr;
static PFN_wgpuSurfaceGetCurrentTexture p_wgpuSurfaceGetCurrentTexture = nullptr;
static PFN_wgpuSurfacePresent p_wgpuSurfacePresent = nullptr;
static PFN_wgpuQueueOnSubmittedWorkDone p_wgpuQueueOnSubmittedWorkDone = nullptr;
static PFN_wgpuBufferMapAsync p_wgpuBufferMapAsync = nullptr;
static PFN_wgpuInstanceWaitAny p_wgpuInstanceWaitAny = nullptr;
static PFN_wgpuBufferGetMappedRange p_wgpuBufferGetMappedRange = nullptr;
static PFN_wgpuBufferGetConstMappedRange p_wgpuBufferGetConstMappedRange = nullptr;
static PFN_wgpuBufferUnmap p_wgpuBufferUnmap = nullptr;

static void* loadWgpuLibrary() {
    if (wgpuLibHandle) return wgpuLibHandle;
    std::string execDir = getExecutableDir();
    std::vector<std::string> candidates = {
        execDir + "/libwebgpu_dawn.so",
        execDir + "/../Resources/libwebgpu_dawn.so",
    };
    for (const auto& path : candidates) {
        wgpuLibHandle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (wgpuLibHandle) break;
    }
    if (!wgpuLibHandle) {
        wgpuLibHandle = dlopen("libwebgpu_dawn.so", RTLD_NOW | RTLD_LOCAL);
    }
    if (!wgpuLibHandle) {
        fprintf(stderr, "WGPU: failed to load libwebgpu_dawn.so: %s\n", dlerror());
    }
    return wgpuLibHandle;
}

static bool ensureWgpuSymbols() {
    if (p_wgpuInstanceCreateSurface && p_wgpuSurfaceConfigure && p_wgpuSurfaceGetCurrentTexture && p_wgpuSurfacePresent
        && p_wgpuQueueOnSubmittedWorkDone && p_wgpuBufferMapAsync && p_wgpuInstanceWaitAny
        && p_wgpuBufferGetMappedRange && p_wgpuBufferUnmap) {
        return true;
    }
    void* handle = loadWgpuLibrary();
    if (!handle) return false;
    p_wgpuInstanceCreateSurface = (PFN_wgpuInstanceCreateSurface)dlsym(handle, "wgpuInstanceCreateSurface");
    p_wgpuSurfaceConfigure = (PFN_wgpuSurfaceConfigure)dlsym(handle, "wgpuSurfaceConfigure");
    p_wgpuSurfaceGetCurrentTexture = (PFN_wgpuSurfaceGetCurrentTexture)dlsym(handle, "wgpuSurfaceGetCurrentTexture");
    p_wgpuSurfacePresent = (PFN_wgpuSurfacePresent)dlsym(handle, "wgpuSurfacePresent");
    p_wgpuQueueOnSubmittedWorkDone = (PFN_wgpuQueueOnSubmittedWorkDone)dlsym(handle, "wgpuQueueOnSubmittedWorkDone");
    p_wgpuBufferMapAsync = (PFN_wgpuBufferMapAsync)dlsym(handle, "wgpuBufferMapAsync");
    p_wgpuInstanceWaitAny = (PFN_wgpuInstanceWaitAny)dlsym(handle, "wgpuInstanceWaitAny");
    p_wgpuBufferGetMappedRange = (PFN_wgpuBufferGetMappedRange)dlsym(handle, "wgpuBufferGetMappedRange");
    p_wgpuBufferGetConstMappedRange = (PFN_wgpuBufferGetConstMappedRange)dlsym(handle, "wgpuBufferGetConstMappedRange");
    p_wgpuBufferUnmap = (PFN_wgpuBufferUnmap)dlsym(handle, "wgpuBufferUnmap");
    if (!p_wgpuInstanceCreateSurface || !p_wgpuSurfaceConfigure || !p_wgpuSurfaceGetCurrentTexture || !p_wgpuSurfacePresent
        || !p_wgpuQueueOnSubmittedWorkDone || !p_wgpuBufferMapAsync || !p_wgpuInstanceWaitAny
        || !p_wgpuBufferGetMappedRange || !p_wgpuBufferUnmap) {
        fprintf(stderr, "WGPU: missing symbols (create=%p configure=%p getTexture=%p present=%p)\n",
                p_wgpuInstanceCreateSurface, p_wgpuSurfaceConfigure, p_wgpuSurfaceGetCurrentTexture, p_wgpuSurfacePresent);
        return false;
    }
    return true;
}

static void wgpu_log(const char* fmt, ...) {
    char buffer[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buffer, sizeof(buffer), fmt, args);
    va_end(args);
    fprintf(stderr, "[WGPU] %s\n", buffer);
    fflush(stderr);
}

typedef WGPUInstance (*PFN_wgpuCreateInstance)(WGPUInstanceDescriptor const* descriptor);
typedef WGPUFuture (*PFN_wgpuInstanceRequestAdapter)(WGPUInstance instance, WGPURequestAdapterOptions const* options, WGPURequestAdapterCallbackInfo callbackInfo);
typedef WGPUFuture (*PFN_wgpuAdapterRequestDevice)(WGPUAdapter adapter, WGPUDeviceDescriptor const* descriptor, WGPURequestDeviceCallbackInfo callbackInfo);
typedef WGPUQueue (*PFN_wgpuDeviceGetQueue)(WGPUDevice device);
typedef void (*PFN_wgpuSurfaceGetCapabilities2)(WGPUSurface surface, WGPUAdapter adapter, WGPUSurfaceCapabilities* capabilities);
typedef void (*PFN_wgpuSurfaceCapabilitiesFreeMembers2)(WGPUSurfaceCapabilities capabilities);
typedef WGPUShaderModule (*PFN_wgpuDeviceCreateShaderModule)(WGPUDevice device, WGPUShaderModuleDescriptor const* descriptor);
typedef WGPURenderPipeline (*PFN_wgpuDeviceCreateRenderPipeline)(WGPUDevice device, WGPURenderPipelineDescriptor const* descriptor);
typedef void (*PFN_wgpuDeviceSetLabel)(WGPUDevice device, WGPUStringView label);
typedef WGPUBuffer (*PFN_wgpuDeviceCreateBuffer)(WGPUDevice device, WGPUBufferDescriptor const* descriptor);
typedef void (*PFN_wgpuQueueWriteBuffer)(WGPUQueue queue, WGPUBuffer buffer, uint64_t bufferOffset, void const* data, size_t size);
typedef WGPUCommandEncoder (*PFN_wgpuDeviceCreateCommandEncoder)(WGPUDevice device, WGPUCommandEncoderDescriptor const* descriptor);
typedef WGPURenderPassEncoder (*PFN_wgpuCommandEncoderBeginRenderPass)(WGPUCommandEncoder encoder, WGPURenderPassDescriptor const* descriptor);
typedef void (*PFN_wgpuRenderPassEncoderSetPipeline)(WGPURenderPassEncoder pass, WGPURenderPipeline pipeline);
typedef void (*PFN_wgpuRenderPassEncoderSetVertexBuffer)(WGPURenderPassEncoder pass, uint32_t slot, WGPUBuffer buffer, uint64_t offset, uint64_t size);
typedef void (*PFN_wgpuRenderPassEncoderDraw)(WGPURenderPassEncoder pass, uint32_t vertexCount, uint32_t instanceCount, uint32_t firstVertex, uint32_t firstInstance);
typedef void (*PFN_wgpuRenderPassEncoderEnd)(WGPURenderPassEncoder pass);
typedef WGPUCommandBuffer (*PFN_wgpuCommandEncoderFinish)(WGPUCommandEncoder encoder, WGPUCommandBufferDescriptor const* descriptor);
typedef void (*PFN_wgpuQueueSubmit)(WGPUQueue queue, size_t commandCount, WGPUCommandBuffer const* commands);
typedef WGPUTextureView (*PFN_wgpuTextureCreateView)(WGPUTexture texture, WGPUTextureViewDescriptor const* descriptor);
typedef void (*PFN_wgpuTextureViewRelease)(WGPUTextureView view);
typedef void (*PFN_wgpuTextureRelease)(WGPUTexture texture);
typedef void (*PFN_wgpuCommandBufferRelease)(WGPUCommandBuffer buffer);
typedef void (*PFN_wgpuCommandEncoderRelease)(WGPUCommandEncoder encoder);

static PFN_wgpuCreateInstance p_wgpuCreateInstance = nullptr;
static PFN_wgpuInstanceRequestAdapter p_wgpuInstanceRequestAdapter = nullptr;
static PFN_wgpuAdapterRequestDevice p_wgpuAdapterRequestDevice = nullptr;
static PFN_wgpuDeviceGetQueue p_wgpuDeviceGetQueue = nullptr;
static PFN_wgpuSurfaceGetCapabilities2 p_wgpuSurfaceGetCapabilities = nullptr;
static PFN_wgpuSurfaceCapabilitiesFreeMembers2 p_wgpuSurfaceCapabilitiesFreeMembers = nullptr;
static PFN_wgpuDeviceCreateShaderModule p_wgpuDeviceCreateShaderModule = nullptr;
static PFN_wgpuDeviceCreateRenderPipeline p_wgpuDeviceCreateRenderPipeline = nullptr;
static PFN_wgpuDeviceSetLabel p_wgpuDeviceSetLabel = nullptr;
static PFN_wgpuDeviceCreateBuffer p_wgpuDeviceCreateBuffer = nullptr;
static PFN_wgpuQueueWriteBuffer p_wgpuQueueWriteBuffer = nullptr;
static PFN_wgpuDeviceCreateCommandEncoder p_wgpuDeviceCreateCommandEncoder = nullptr;
static PFN_wgpuCommandEncoderBeginRenderPass p_wgpuCommandEncoderBeginRenderPass = nullptr;
static PFN_wgpuRenderPassEncoderSetPipeline p_wgpuRenderPassEncoderSetPipeline = nullptr;
static PFN_wgpuRenderPassEncoderSetVertexBuffer p_wgpuRenderPassEncoderSetVertexBuffer = nullptr;
static PFN_wgpuRenderPassEncoderDraw p_wgpuRenderPassEncoderDraw = nullptr;
static PFN_wgpuRenderPassEncoderEnd p_wgpuRenderPassEncoderEnd = nullptr;
static PFN_wgpuCommandEncoderFinish p_wgpuCommandEncoderFinish = nullptr;
static PFN_wgpuQueueSubmit p_wgpuQueueSubmit = nullptr;
static PFN_wgpuTextureCreateView p_wgpuTextureCreateView = nullptr;
static PFN_wgpuTextureViewRelease p_wgpuTextureViewRelease = nullptr;
static PFN_wgpuTextureRelease p_wgpuTextureRelease = nullptr;
static PFN_wgpuCommandBufferRelease p_wgpuCommandBufferRelease = nullptr;
static PFN_wgpuCommandEncoderRelease p_wgpuCommandEncoderRelease = nullptr;

static bool ensureWgpuTestSymbols() {
    if (!ensureWgpuSymbols()) return false;
    void* handle = loadWgpuLibrary();
    if (!handle) return false;
#define LOAD_TEST_SYM(name) \
    p_##name = (decltype(p_##name))dlsym(handle, #name); \
    if (!p_##name) { \
        wgpu_log("missing symbol: " #name); \
        return false; \
    }
    LOAD_TEST_SYM(wgpuCreateInstance);
    LOAD_TEST_SYM(wgpuInstanceRequestAdapter);
    LOAD_TEST_SYM(wgpuAdapterRequestDevice);
    LOAD_TEST_SYM(wgpuDeviceGetQueue);
    LOAD_TEST_SYM(wgpuSurfaceGetCapabilities);
    LOAD_TEST_SYM(wgpuSurfaceCapabilitiesFreeMembers);
    LOAD_TEST_SYM(wgpuDeviceCreateShaderModule);
    LOAD_TEST_SYM(wgpuDeviceCreateRenderPipeline);
    LOAD_TEST_SYM(wgpuDeviceSetLabel);
    LOAD_TEST_SYM(wgpuDeviceCreateBuffer);
    LOAD_TEST_SYM(wgpuQueueWriteBuffer);
    LOAD_TEST_SYM(wgpuDeviceCreateCommandEncoder);
    LOAD_TEST_SYM(wgpuCommandEncoderBeginRenderPass);
    LOAD_TEST_SYM(wgpuRenderPassEncoderSetPipeline);
    LOAD_TEST_SYM(wgpuRenderPassEncoderSetVertexBuffer);
    LOAD_TEST_SYM(wgpuRenderPassEncoderDraw);
    LOAD_TEST_SYM(wgpuRenderPassEncoderEnd);
    LOAD_TEST_SYM(wgpuCommandEncoderFinish);
    LOAD_TEST_SYM(wgpuQueueSubmit);
    LOAD_TEST_SYM(wgpuTextureCreateView);
    LOAD_TEST_SYM(wgpuTextureViewRelease);
    LOAD_TEST_SYM(wgpuTextureRelease);
    LOAD_TEST_SYM(wgpuCommandBufferRelease);
    LOAD_TEST_SYM(wgpuCommandEncoderRelease);
#undef LOAD_TEST_SYM
    return true;
}

ELECTROBUN_EXPORT void wgpuSurfaceCapabilitiesFreeMembersShim(void* capabilitiesPtr) {
    if (!capabilitiesPtr || !ensureWgpuTestSymbols()) return;
    WGPUSurfaceCapabilities* capabilities = (WGPUSurfaceCapabilities*)capabilitiesPtr;
    p_wgpuSurfaceCapabilitiesFreeMembers(*capabilities);
    *capabilities = {};
}

struct GPUTestState {
    WGPUInstance instance = nullptr;
    WGPUSurface surface = nullptr;
    WGPUAdapter adapter = nullptr;
    WGPUDevice device = nullptr;
    WGPUQueue queue = nullptr;
    WGPURenderPipeline pipelineA = nullptr;
    WGPURenderPipeline pipelineB = nullptr;
    WGPUBuffer vertexBuffer = nullptr;
    WGPUTextureFormat surfaceFormat = WGPUTextureFormat_BGRA8Unorm;
    WGPUCompositeAlphaMode alphaMode = WGPUCompositeAlphaMode_Opaque;
    Display* display = nullptr;
    Window window = 0;
    guint timerId = 0;
    float angle = 0.0f;
    uint32_t lastWidth = 0;
    uint32_t lastHeight = 0;
    bool surfaceConfigured = false;
    bool useAlt = false;
    bool running = false;
    WGPUViewImpl* view = nullptr;
};

static GPUTestState g_gpuTest;

static const float kCubeVertices[] = {
    -0.5f,-0.5f, 0.5f,  0.5f,-0.5f, 0.5f,  0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f, 0.5f,  0.5f, 0.5f, 0.5f, -0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f, 0.5f,-0.5f,  0.5f, 0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f, 0.5f,-0.5f,  0.5f,-0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f,-0.5f, 0.5f, -0.5f, 0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f, -0.5f, 0.5f, 0.5f, -0.5f, 0.5f,-0.5f,
     0.5f,-0.5f,-0.5f,  0.5f, 0.5f,-0.5f,  0.5f, 0.5f, 0.5f,
     0.5f,-0.5f,-0.5f,  0.5f, 0.5f, 0.5f,  0.5f,-0.5f, 0.5f,
    -0.5f, 0.5f,-0.5f, -0.5f, 0.5f, 0.5f,  0.5f, 0.5f, 0.5f,
    -0.5f, 0.5f,-0.5f,  0.5f, 0.5f, 0.5f,  0.5f, 0.5f,-0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f,-0.5f,-0.5f,  0.5f,-0.5f, 0.5f,
    -0.5f,-0.5f,-0.5f,  0.5f,-0.5f, 0.5f, -0.5f,-0.5f, 0.5f,
};

static constexpr size_t kCubeFloatCount = sizeof(kCubeVertices) / sizeof(float);
static constexpr size_t kCubeVertexCount = kCubeFloatCount / 3;
static constexpr size_t kGpuTestStrideFloats = 7;

static void buildRotatedVertices(float angle, float* out, size_t count) {
    const float sinY = sinf(angle);
    const float cosY = cosf(angle);
    const float sinX = sinf(angle * 0.7f);
    const float cosX = cosf(angle * 0.7f);
    for (size_t i = 0; i < count; i += 3) {
        float x = kCubeVertices[i];
        float y = kCubeVertices[i + 1];
        float z = kCubeVertices[i + 2];
        float x1 = x * cosY + z * sinY;
        float z1 = -x * sinY + z * cosY;
        float y1 = y * cosX - z1 * sinX;
        float z2 = y * sinX + z1 * cosX;
        float depth = z2 + 2.5f;
        float proj = 1.2f / depth;
        out[i] = x1 * proj;
        out[i + 1] = y1 * proj;
        out[i + 2] = 0.0f;
    }
}

static float clamp01f(float value) {
    if (value < 0.0f) return 0.0f;
    if (value > 1.0f) return 1.0f;
    return value;
}

static void gpuTestGetMouseState(GPUTestState* state, float* outX, float* outY, float* outDown) {
    if (outX) *outX = 0.5f;
    if (outY) *outY = 0.5f;
    if (outDown) *outDown = 0.0f;
    if (!state || !state->display || !state->window) return;

    Window root = 0;
    Window child = 0;
    int rootX = 0;
    int rootY = 0;
    int winX = 0;
    int winY = 0;
    unsigned int mask = 0;
    if (!XQueryPointer(state->display, state->window, &root, &child, &rootX, &rootY, &winX, &winY, &mask)) {
        return;
    }

    const uint32_t width = std::max(1u, state->lastWidth);
    const uint32_t height = std::max(1u, state->lastHeight);
    if (outX) *outX = clamp01f((float)winX / (float)width);
    if (outY) *outY = clamp01f((float)winY / (float)height);
    if (outDown) *outDown = (mask & Button1Mask) ? 1.0f : 0.0f;
}

static void buildInterleavedVertices(
    float angle,
    float mouseX,
    float mouseY,
    float mouseDown,
    float timeValue,
    float* out
) {
    float positions[kCubeFloatCount];
    buildRotatedVertices(angle, positions, kCubeFloatCount);
    for (size_t vertexIndex = 0; vertexIndex < kCubeVertexCount; vertexIndex++) {
        const size_t positionIndex = vertexIndex * 3;
        const size_t outputIndex = vertexIndex * kGpuTestStrideFloats;
        out[outputIndex] = positions[positionIndex];
        out[outputIndex + 1] = positions[positionIndex + 1];
        out[outputIndex + 2] = positions[positionIndex + 2];
        out[outputIndex + 3] = mouseX;
        out[outputIndex + 4] = mouseY;
        out[outputIndex + 5] = mouseDown;
        out[outputIndex + 6] = timeValue;
    }
}

static bool gpuTestGetWindowSize(Display* display, Window window, uint32_t* outWidth, uint32_t* outHeight) {
    XWindowAttributes attrs;
    if (!x11GetWindowAttributesSafe(display, window, &attrs)) {
        return false;
    }
    if (outWidth) *outWidth = (uint32_t)std::max(1, attrs.width);
    if (outHeight) *outHeight = (uint32_t)std::max(1, attrs.height);
    return true;
}

void stopWgpuTestForWindow(Window window) {
    if (window && g_gpuTest.window != window) return;
    if (g_gpuTest.timerId) {
        g_source_remove(g_gpuTest.timerId);
        g_gpuTest.timerId = 0;
    }
    g_gpuTest.running = false;
    if (!window || g_gpuTest.window == window) {
        g_gpuTest.window = 0;
        g_gpuTest.display = nullptr;
        g_gpuTest.view = nullptr;
    }
}

static void gpuTestConfigureSurface(GPUTestState* state) {
    if (!state || !state->surface || !state->device || !state->display || !state->window) return;
    state->surfaceConfigured = false;

    WGPUSurfaceCapabilities caps = {};
    p_wgpuSurfaceGetCapabilities(state->surface, state->adapter, &caps);
    if (caps.formatCount > 0 && caps.formats) {
        state->surfaceFormat = caps.formats[0];
    }
    if (caps.alphaModeCount > 0 && caps.alphaModes) {
        state->alphaMode = caps.alphaModes[0];
        for (size_t i = 0; i < caps.alphaModeCount; i++) {
            if (caps.alphaModes[i] == WGPUCompositeAlphaMode_Opaque) {
                state->alphaMode = WGPUCompositeAlphaMode_Opaque;
                break;
            }
        }
    }
    p_wgpuSurfaceCapabilitiesFreeMembers(caps);

    uint32_t width = 1;
    uint32_t height = 1;
    if (!gpuTestGetWindowSize(state->display, state->window, &width, &height)) {
        stopWgpuTestForWindow(state->window);
        return;
    }
    state->lastWidth = width;
    state->lastHeight = height;

    WGPUSurfaceConfiguration config = {};
    config.device = state->device;
    config.format = state->surfaceFormat;
    config.usage = WGPUTextureUsage_RenderAttachment;
    config.width = width;
    config.height = height;
    config.presentMode = WGPUPresentMode_Fifo;
    config.alphaMode = state->alphaMode;
    p_wgpuSurfaceConfigure(state->surface, &config);
    state->surfaceConfigured = true;
}

static WGPURenderPipeline gpuTestCreatePipeline(GPUTestState* state, const char* shaderSrc) {
    if (!state || !state->device) return nullptr;
    WGPUShaderSourceWGSL wgsl = {};
    wgsl.chain.sType = WGPUSType_ShaderSourceWGSL;
    wgsl.code.data = shaderSrc;
    wgsl.code.length = WGPU_STRLEN;

    WGPUShaderModuleDescriptor shaderDesc = {};
    shaderDesc.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&wgsl);
    WGPUShaderModule shader = p_wgpuDeviceCreateShaderModule(state->device, &shaderDesc);
    if (!shader) {
        wgpu_log("failed to create shader module");
        return nullptr;
    }

    WGPUStringView vsEntry = {"vs_main", WGPU_STRLEN};
    WGPUStringView fsEntry = {"fs_main", WGPU_STRLEN};

    WGPUVertexAttribute attrs[2] = {};
    attrs[0].format = WGPUVertexFormat_Float32x3;
    attrs[0].offset = 0;
    attrs[0].shaderLocation = 0;
    attrs[1].format = WGPUVertexFormat_Float32x4;
    attrs[1].offset = sizeof(float) * 3;
    attrs[1].shaderLocation = 1;

    WGPUVertexBufferLayout vbuf = {};
    vbuf.arrayStride = sizeof(float) * kGpuTestStrideFloats;
    vbuf.attributeCount = 2;
    vbuf.attributes = attrs;
    vbuf.stepMode = WGPUVertexStepMode_Vertex;

    WGPUVertexState vstate = {};
    vstate.module = shader;
    vstate.entryPoint = vsEntry;
    vstate.bufferCount = 1;
    vstate.buffers = &vbuf;

    WGPUColorTargetState colorTarget = {};
    colorTarget.format = state->surfaceFormat;
    colorTarget.writeMask = WGPUColorWriteMask_All;

    WGPUFragmentState fstate = {};
    fstate.module = shader;
    fstate.entryPoint = fsEntry;
    fstate.targetCount = 1;
    fstate.targets = &colorTarget;

    WGPUPrimitiveState prim = {};
    prim.topology = WGPUPrimitiveTopology_TriangleList;
    prim.stripIndexFormat = WGPUIndexFormat_Undefined;
    prim.frontFace = WGPUFrontFace_CCW;
    prim.cullMode = WGPUCullMode_None;

    WGPUMultisampleState ms = {};
    ms.count = 1;
    ms.mask = 0xFFFFFFFF;
    ms.alphaToCoverageEnabled = false;

    WGPURenderPipelineDescriptor rpDesc = {};
    rpDesc.vertex = vstate;
    rpDesc.primitive = prim;
    rpDesc.multisample = ms;
    rpDesc.fragment = &fstate;

    WGPURenderPipeline pipeline = p_wgpuDeviceCreateRenderPipeline(state->device, &rpDesc);
    if (!pipeline) {
        wgpu_log("failed to create render pipeline");
        return nullptr;
    }
    return pipeline;
}

static void gpuTestSetupPipeline(GPUTestState* state) {
    if (!state || !state->device) return;

    const char* shaderSrcA = R"WGSL(
struct VSOut {
  @builtin(position) position : vec4<f32>,
};

@vertex
fn vs_main(@location(0) position: vec3<f32>) -> VSOut {
  var out: VSOut;
  out.position = vec4<f32>(position, 1.0);
  return out;
}

@fragment
fn fs_main() -> @location(0) vec4<f32> {
  return vec4<f32>(0.1, 0.9, 0.4, 1.0);
}
)WGSL";

    const char* shaderSrcB = R"WGSL(
struct VSOut {
  @builtin(position) position : vec4<f32>,
  @location(0) local_pos : vec3<f32>,
  @location(1) mouse_state : vec4<f32>,
};

@vertex
fn vs_main(
  @location(0) position: vec3<f32>,
  @location(1) mouse_state: vec4<f32>
) -> VSOut {
  var out: VSOut;
  out.position = vec4<f32>(position, 1.0);
  out.local_pos = position;
  out.mouse_state = mouse_state;
  return out;
}

@fragment
fn fs_main(
  @location(0) local_pos: vec3<f32>,
  @location(1) mouse_state: vec4<f32>
) -> @location(0) vec4<f32> {
  let cursor = vec2<f32>(mouse_state.x * 2.0 - 1.0, (1.0 - mouse_state.y) * 2.0 - 1.0);
  let dist = distance(local_pos.xy, cursor);
  let wave = 0.5 + 0.5 * sin(mouse_state.w * 3.0 - dist * 14.0);
  let pulse = select(wave, 1.0 - wave, mouse_state.z > 0.5);
  let base = vec3<f32>(0.25 + cursor.x * 0.35, 0.35 + cursor.y * 0.25, 0.75);
  let highlight = vec3<f32>(1.0, 0.45, 0.15);
  let color = max(mix(base, highlight, pulse), vec3<f32>(0.05));
  let alpha = 0.7 + 0.3 * pulse;
  return vec4<f32>(color, alpha);
}
)WGSL";

    state->pipelineA = gpuTestCreatePipeline(state, shaderSrcA);
    state->pipelineB = gpuTestCreatePipeline(state, shaderSrcB);

    WGPUBufferDescriptor bufDesc = {};
    bufDesc.usage = WGPUBufferUsage_Vertex | WGPUBufferUsage_CopyDst;
    bufDesc.size = kCubeVertexCount * kGpuTestStrideFloats * sizeof(float);
    bufDesc.mappedAtCreation = false;
    state->vertexBuffer = p_wgpuDeviceCreateBuffer(state->device, &bufDesc);
    if (!state->vertexBuffer) {
        wgpu_log("failed to create vertex buffer");
        return;
    }

    float initialVerts[kCubeVertexCount * kGpuTestStrideFloats];
    buildInterleavedVertices(0.0f, 0.5f, 0.5f, 0.0f, 0.0f, initialVerts);
    p_wgpuQueueWriteBuffer(state->queue, state->vertexBuffer, 0, initialVerts, sizeof(initialVerts));
}

static void gpuTestRenderFrame(GPUTestState* state) {
    if (!state || !state->device || !state->surface || !state->queue) return;
    WGPURenderPipeline pipeline = state->useAlt && state->pipelineB ? state->pipelineB : state->pipelineA;
    if (!pipeline) return;

    uint32_t width = 1;
    uint32_t height = 1;
    if (!gpuTestGetWindowSize(state->display, state->window, &width, &height)) {
        stopWgpuTestForWindow(state->window);
        return;
    }
    if (width != state->lastWidth || height != state->lastHeight) {
        gpuTestConfigureSurface(state);
    }
    if (!state->surfaceConfigured) {
        gpuTestConfigureSurface(state);
        if (!state->surfaceConfigured) return;
    }

    state->angle += 0.02f;
    float mouseX = 0.5f;
    float mouseY = 0.5f;
    float mouseDown = 0.0f;
    gpuTestGetMouseState(state, &mouseX, &mouseY, &mouseDown);
    float verts[kCubeVertexCount * kGpuTestStrideFloats];
    buildInterleavedVertices(state->angle, mouseX, mouseY, mouseDown, state->angle * 1.5f, verts);
    p_wgpuQueueWriteBuffer(state->queue, state->vertexBuffer, 0, verts, sizeof(verts));

    WGPUSurfaceTexture surfaceTexture = {};
    p_wgpuSurfaceGetCurrentTexture(state->surface, &surfaceTexture);
    if (surfaceTexture.status != WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal &&
        surfaceTexture.status != WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
        state->surfaceConfigured = false;
        gpuTestConfigureSurface(state);
        return;
    }
    if (!surfaceTexture.texture) return;

    WGPUTextureView view = p_wgpuTextureCreateView(surfaceTexture.texture, nullptr);

    WGPURenderPassColorAttachment colorAtt = {};
    colorAtt.view = view;
    colorAtt.depthSlice = WGPU_DEPTH_SLICE_UNDEFINED;
    colorAtt.loadOp = WGPULoadOp_Clear;
    colorAtt.storeOp = WGPUStoreOp_Store;
    colorAtt.clearValue = {0.05, 0.05, 0.1, 1.0};

    WGPURenderPassDescriptor passDesc = {};
    passDesc.colorAttachmentCount = 1;
    passDesc.colorAttachments = &colorAtt;

    WGPUCommandEncoder encoder = p_wgpuDeviceCreateCommandEncoder(state->device, nullptr);
    WGPURenderPassEncoder pass = p_wgpuCommandEncoderBeginRenderPass(encoder, &passDesc);
    p_wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    p_wgpuRenderPassEncoderSetVertexBuffer(
        pass,
        0,
        state->vertexBuffer,
        0,
        kCubeVertexCount * kGpuTestStrideFloats * sizeof(float)
    );
    p_wgpuRenderPassEncoderDraw(pass, (uint32_t)kCubeVertexCount, 1, 0, 0);
    p_wgpuRenderPassEncoderEnd(pass);

    WGPUCommandBuffer cmd = p_wgpuCommandEncoderFinish(encoder, nullptr);
    p_wgpuQueueSubmit(state->queue, 1, &cmd);
    p_wgpuSurfacePresent(state->surface);

    p_wgpuTextureViewRelease(view);
    p_wgpuTextureRelease(surfaceTexture.texture);
    p_wgpuCommandBufferRelease(cmd);
    p_wgpuCommandEncoderRelease(encoder);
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

static void gpuTestUncapturedErrorCallback(WGPUDevice const* /*device*/, WGPUErrorType type, WGPUStringView message, void* /*userdata1*/, void* /*userdata2*/) {
    char prefix[64];
    snprintf(prefix, sizeof(prefix), "uncaptured error type=%d:", (int)type);
    logWgpuStringView(prefix, message);
}

static gboolean gpuTestTimerProc(gpointer data) {
    GPUTestState* state = static_cast<GPUTestState*>(data);
    if (!state || !state->running) return G_SOURCE_REMOVE;
    gpuTestRenderFrame(state);
    return state->running ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

static void gpuTestRequestDeviceCallback(WGPURequestDeviceStatus status, WGPUDevice device, WGPUStringView message, void* userdata1, void* userdata2);

static void gpuTestRequestAdapterCallback(WGPURequestAdapterStatus status, WGPUAdapter adapter, WGPUStringView message, void* userdata1, void* userdata2) {
    (void)userdata2;
    GPUTestState* state = (GPUTestState*)userdata1;
    if (status != WGPURequestAdapterStatus_Success) {
        logWgpuStringView("adapter error:", message);
    }
    if (!state || status != WGPURequestAdapterStatus_Success || !adapter) {
        return;
    }
    state->adapter = adapter;

    WGPURequestDeviceCallbackInfo cbInfo = {};
    cbInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    cbInfo.callback = gpuTestRequestDeviceCallback;
    cbInfo.userdata1 = state;
    WGPUDeviceDescriptor deviceDesc = {};
    deviceDesc.uncapturedErrorCallbackInfo.callback = gpuTestUncapturedErrorCallback;
    deviceDesc.uncapturedErrorCallbackInfo.userdata1 = state;
    p_wgpuAdapterRequestDevice(adapter, &deviceDesc, cbInfo);
}

static void gpuTestRequestDeviceCallback(WGPURequestDeviceStatus status, WGPUDevice device, WGPUStringView message, void* userdata1, void* userdata2) {
    (void)userdata2;
    GPUTestState* state = (GPUTestState*)userdata1;
    if (status != WGPURequestDeviceStatus_Success) {
        logWgpuStringView("device error:", message);
    }
    if (!state || status != WGPURequestDeviceStatus_Success || !device) {
        return;
    }
    // Match the public WGPU bridge path: surface lifecycle calls must stay on the GTK/X11 main thread.
    dispatch_sync_main_void([state, device]() {
        state->device = device;
        if (p_wgpuDeviceSetLabel) {
            WGPUStringView label = {"Electrobun WGPU Device", WGPU_STRLEN};
            p_wgpuDeviceSetLabel(device, label);
        }
        state->queue = p_wgpuDeviceGetQueue(device);

        gpuTestConfigureSurface(state);
        gpuTestSetupPipeline(state);
        if (state->timerId) {
            g_source_remove(state->timerId);
            state->timerId = 0;
        }
        state->running = true;
        state->timerId = g_timeout_add(16, gpuTestTimerProc, state);
        gpuTestRenderFrame(state);
    });
}

static void* runOnMainThreadSyncPtr(std::function<void*()> fn) {
    return dispatch_sync_main([&]() -> void* { return fn(); });
}

static void runOnMainThreadSyncVoid(std::function<void()> fn) {
    dispatch_sync_main_void([&]() { fn(); });
}

static void runOnMainThreadAsyncVoid(std::function<void()> fn) {
    dispatch_async_main_void([fn = std::move(fn)]() { fn(); });
}

ELECTROBUN_EXPORT void* wgpuInstanceCreateSurfaceMainThread(void* instance, void* descriptor) {
    if (!ensureWgpuSymbols()) return nullptr;
    return runOnMainThreadSyncPtr([&]() -> void* {
        return p_wgpuInstanceCreateSurface(instance, descriptor);
    });
}

ELECTROBUN_EXPORT void* wgpuCreateSurfaceForView(void* wgpuInstance, AbstractView* abstractView) {
    if (!wgpuInstance || !abstractView) return nullptr;
    if (!ensureWgpuSymbols()) return nullptr;

    return runOnMainThreadSyncPtr([&]() -> void* {
        WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>(abstractView);
        if (!view) return nullptr;

        Display* display = nullptr;
        Window window = 0;

        if (view->xDisplay && view->xWindow) {
            display = view->xDisplay;
            window = view->xWindow;
        } else if (view->viewWidget) {
            GdkWindow* gdkWindow = gtk_widget_get_window(view->viewWidget);
            if (!gdkWindow) return nullptr;
            display = gdk_x11_display_get_xdisplay(gdk_window_get_display(gdkWindow));
            window = GDK_WINDOW_XID(gdkWindow);
        }

        if (!display || !window) return nullptr;

        WGPUSurfaceSourceXlibWindow xlibSource = {};
        xlibSource.chain.sType = WGPUSType_SurfaceSourceXlibWindow;
        xlibSource.display = display;
        xlibSource.window = static_cast<uint64_t>(window);

        WGPUSurfaceDescriptor surfaceDesc = {};
        surfaceDesc.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&xlibSource);
        return p_wgpuInstanceCreateSurface(wgpuInstance, &surfaceDesc);
    });
}

ELECTROBUN_EXPORT void wgpuSurfaceConfigureMainThread(void* surface, void* config) {
    if (!ensureWgpuSymbols()) return;
    runOnMainThreadSyncVoid([&]() { p_wgpuSurfaceConfigure(surface, config); });
}

ELECTROBUN_EXPORT void wgpuSurfaceGetCurrentTextureMainThread(void* surface, void* surfaceTexture) {
    if (!ensureWgpuSymbols()) return;
    runOnMainThreadSyncVoid([&]() { p_wgpuSurfaceGetCurrentTexture(surface, surfaceTexture); });
}

ELECTROBUN_EXPORT int32_t wgpuSurfacePresentMainThread(void* surface) {
    if (!ensureWgpuSymbols()) return 0;
    return (int32_t)(intptr_t)runOnMainThreadSyncPtr([&]() -> void* {
        return (void*)(intptr_t)p_wgpuSurfacePresent(surface);
    });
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

ELECTROBUN_EXPORT uint8_t* wgpuBufferReadSyncShim(
    void* instance,
    void* buffer,
    uint64_t offset,
    uint64_t size,
    uint64_t timeoutNS,
    uint64_t* outSize
) {
    if (!ensureWgpuSymbols()) return nullptr;
    if (!instance || !buffer || size == 0) return nullptr;

    WGPUBufferMapCallbackInfo mapInfo = {};
    mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    mapInfo.callback = nullptr;
    mapInfo.userdata1 = nullptr;
    mapInfo.userdata2 = nullptr;

    WGPUFuture mapFuture = p_wgpuBufferMapAsync(
        (WGPUBuffer)buffer,
        WGPUMapMode_Read,
        (size_t)offset,
        (size_t)size,
        mapInfo
    );

    WGPUFutureWaitInfo waitInfo;
    waitInfo.future = mapFuture;
    waitInfo.completed = WGPU_FALSE;
    WGPUWaitStatus status = p_wgpuInstanceWaitAny(
        (WGPUInstance)instance,
        1,
        &waitInfo,
        timeoutNS
    );

    if (status != WGPUWaitStatus_Success || !waitInfo.completed) {
        return nullptr;
    }

    void* mapped = nullptr;
    if (p_wgpuBufferGetConstMappedRange) {
        mapped = p_wgpuBufferGetConstMappedRange((WGPUBuffer)buffer, (size_t)offset, (size_t)size);
    }
    if (!mapped) {
        mapped = p_wgpuBufferGetMappedRange((WGPUBuffer)buffer, (size_t)offset, (size_t)size);
    }
    if (!mapped) return nullptr;

    uint8_t* out = (uint8_t*)malloc((size_t)size);
    if (!out) return nullptr;
    memcpy(out, mapped, (size_t)size);
    p_wgpuBufferUnmap((WGPUBuffer)buffer);

    if (outSize) *outSize = size;
    return out;
}

ELECTROBUN_EXPORT int32_t wgpuBufferReadSyncIntoShim(
    void* instance,
    void* buffer,
    uint64_t offset,
    uint64_t size,
    uint64_t timeoutNS,
    void* dst
) {
    if (!ensureWgpuSymbols()) return 0;
    if (!instance || !buffer || !dst || size == 0) return 0;

    WGPUBufferMapCallbackInfo mapInfo = {};
    mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    mapInfo.callback = nullptr;
    mapInfo.userdata1 = nullptr;
    mapInfo.userdata2 = nullptr;

    WGPUFuture mapFuture = p_wgpuBufferMapAsync(
        (WGPUBuffer)buffer,
        WGPUMapMode_Read,
        (size_t)offset,
        (size_t)size,
        mapInfo
    );

    WGPUFutureWaitInfo waitInfo;
    waitInfo.future = mapFuture;
    waitInfo.completed = WGPU_FALSE;
    WGPUWaitStatus status = p_wgpuInstanceWaitAny(
        (WGPUInstance)instance,
        1,
        &waitInfo,
        timeoutNS
    );

    if (status != WGPUWaitStatus_Success || !waitInfo.completed) {
        return 0;
    }

    void* mapped = nullptr;
    if (p_wgpuBufferGetConstMappedRange) {
        mapped = p_wgpuBufferGetConstMappedRange((WGPUBuffer)buffer, (size_t)offset, (size_t)size);
    }
    if (!mapped) {
        mapped = p_wgpuBufferGetMappedRange((WGPUBuffer)buffer, (size_t)offset, (size_t)size);
    }
    if (!mapped) return 0;
    memcpy(dst, mapped, (size_t)size);
    p_wgpuBufferUnmap((WGPUBuffer)buffer);
    return 1;
}

struct WGPUReadbackJob {
    std::atomic<int> done;
    std::atomic<int> ok;
    std::atomic<int> status;
    uint8_t* dst;
    size_t size;
    WGPUBuffer buffer;
    size_t offset;
};

static void wgpuReadbackCallback(
    WGPUMapAsyncStatus status,
    WGPUStringView /*message*/,
    void* userdata1,
    void* /*userdata2*/
) {
    WGPUReadbackJob* job = (WGPUReadbackJob*)userdata1;
    if (!job) return;
    if (status != WGPUMapAsyncStatus_Success) {
        job->ok.store(0);
        job->status.store(2);
        job->done.store(1);
        return;
    }
    void* mapped = nullptr;
    if (p_wgpuBufferGetConstMappedRange) {
        mapped = p_wgpuBufferGetConstMappedRange(job->buffer, job->offset, job->size);
    }
    if (!mapped) {
        mapped = p_wgpuBufferGetMappedRange(job->buffer, job->offset, job->size);
    }
    if (mapped && job->dst) {
        memcpy(job->dst, mapped, job->size);
        job->ok.store(1);
        job->status.store(1);
    } else {
        job->ok.store(0);
        job->status.store(3);
    }
    p_wgpuBufferUnmap(job->buffer);
    job->done.store(1);
}

ELECTROBUN_EXPORT void* wgpuBufferReadbackBeginShim(
    void* buffer,
    uint64_t offset,
    uint64_t size,
    void* dst
) {
    if (!ensureWgpuSymbols()) return nullptr;
    if (!buffer || !dst || size == 0) return nullptr;

    WGPUReadbackJob* job = (WGPUReadbackJob*)malloc(sizeof(WGPUReadbackJob));
    if (!job) return nullptr;
    job->done.store(0);
    job->ok.store(0);
    job->status.store(0);
    job->dst = (uint8_t*)dst;
    job->size = (size_t)size;
    job->buffer = (WGPUBuffer)buffer;
    job->offset = (size_t)offset;

    WGPUBufferMapCallbackInfo mapInfo = {};
    mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    mapInfo.callback = wgpuReadbackCallback;
    mapInfo.userdata1 = job;
    mapInfo.userdata2 = nullptr;

    p_wgpuBufferMapAsync(
        (WGPUBuffer)buffer,
        WGPUMapMode_Read,
        (size_t)offset,
        (size_t)size,
        mapInfo
    );

    return job;
}

ELECTROBUN_EXPORT int32_t wgpuBufferReadbackStatusShim(void* jobPtr) {
    if (!jobPtr) return 2;
    WGPUReadbackJob* job = (WGPUReadbackJob*)jobPtr;
    if (job->done.load() == 0) return 0;
    return job->status.load();
}

ELECTROBUN_EXPORT void wgpuBufferReadbackFreeShim(void* jobPtr) {
    if (!jobPtr) return;
    WGPUReadbackJob* job = (WGPUReadbackJob*)jobPtr;
    free(job);
}

ELECTROBUN_EXPORT void wgpuRunGPUTest(void* abstractView) {
    if (!abstractView) return;
    if (!ensureWgpuTestSymbols()) return;

    runOnMainThreadSyncVoid([&]() {
        WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>((AbstractView*)abstractView);
        if (!view) {
            wgpu_log("run test called with non-WGPU view");
            return;
        }

        Display* display = nullptr;
        Window window = 0;
        if (view->xDisplay && view->xWindow) {
            display = view->xDisplay;
            window = view->xWindow;
        } else if (view->viewWidget) {
            GdkWindow* gdkWindow = gtk_widget_get_window(view->viewWidget);
            if (gdkWindow) {
                display = gdk_x11_display_get_xdisplay(gdk_window_get_display(gdkWindow));
                window = GDK_WINDOW_XID(gdkWindow);
            }
        }

        if (!display || !window) {
            wgpu_log("failed to resolve native window for test");
            return;
        }

        stopWgpuTestForWindow(0);
        g_gpuTest = GPUTestState{};
        g_gpuTest.display = display;
        g_gpuTest.window = window;
        g_gpuTest.view = view;
        g_gpuTest.useAlt = false;

        if (!g_gpuTest.instance) {
            g_gpuTest.instance = p_wgpuCreateInstance(nullptr);
        }
        if (!g_gpuTest.instance) {
            wgpu_log("failed to create WGPU instance");
            return;
        }

        WGPUSurfaceSourceXlibWindow xlibSource = {};
        xlibSource.chain.sType = WGPUSType_SurfaceSourceXlibWindow;
        xlibSource.display = display;
        xlibSource.window = static_cast<uint64_t>(window);

        WGPUSurfaceDescriptor surfaceDesc = {};
        surfaceDesc.nextInChain = reinterpret_cast<WGPUChainedStruct*>(&xlibSource);
        g_gpuTest.surface = (WGPUSurface)p_wgpuInstanceCreateSurface(g_gpuTest.instance, &surfaceDesc);
        if (!g_gpuTest.surface) {
            wgpu_log("failed to create surface");
            return;
        }

        WGPURequestAdapterOptions opts = {};
        opts.compatibleSurface = g_gpuTest.surface;
        WGPURequestAdapterCallbackInfo cbInfo = {};
        cbInfo.mode = WGPUCallbackMode_AllowSpontaneous;
        cbInfo.callback = gpuTestRequestAdapterCallback;
        cbInfo.userdata1 = &g_gpuTest;
        p_wgpuInstanceRequestAdapter(g_gpuTest.instance, &opts, cbInfo);
    });
}

ELECTROBUN_EXPORT void wgpuToggleGPUTestShader(void* abstractView) {
    if (!abstractView) return;
    if (!ensureWgpuTestSymbols()) return;

    runOnMainThreadSyncVoid([abstractView]() {
        WGPUViewImpl* view = dynamic_cast<WGPUViewImpl*>((AbstractView*)abstractView);
        if (!view || !g_gpuTest.view) return;
        if (g_gpuTest.view == view) {
            g_gpuTest.useAlt = !g_gpuTest.useAlt;
        }
    });
}

ELECTROBUN_EXPORT void wgpuCreateAdapterDeviceMainThread(void* instancePtr, void* surfacePtr, void* outAdapterDevice) {
    if (!ensureWgpuTestSymbols()) return;
    runOnMainThreadSyncVoid([&]() {
        WGPUInstance instance = (WGPUInstance)instancePtr;
        WGPUSurface surface = (WGPUSurface)surfacePtr;
        if (!instance) return;

        struct AdapterRequestCtx {
            std::mutex* mutex;
            std::condition_variable* cv;
            bool* done;
            WGPUAdapter* adapter;
        };
        struct DeviceRequestCtx {
            std::mutex* mutex;
            std::condition_variable* cv;
            bool* done;
            WGPUDevice* device;
        };

        WGPUAdapter adapter = nullptr;
        WGPUDevice device = nullptr;

        std::mutex adapterMutex;
        std::condition_variable adapterCv;
        bool adapterDone = false;

        WGPURequestAdapterOptions opts = {};
        // Only set compatibleSurface if we have a valid surface (for rendering)
        // For compute-only operations, surface can be null
        if (surface) {
            opts.compatibleSurface = surface;
        }
        WGPURequestAdapterCallbackInfo adapterInfo = {};
        adapterInfo.mode = WGPUCallbackMode_AllowSpontaneous;
        adapterInfo.callback = [](WGPURequestAdapterStatus status, WGPUAdapter cbAdapter, WGPUStringView /*message*/, void* userdata1, void* /*userdata2*/) {
            AdapterRequestCtx* ctx = (AdapterRequestCtx*)userdata1;
            {
                std::lock_guard<std::mutex> lock(*ctx->mutex);
                if (status == WGPURequestAdapterStatus_Success) {
                    *ctx->adapter = cbAdapter;
                }
                *ctx->done = true;
            }
            ctx->cv->notify_one();
        };
        AdapterRequestCtx adapterCtx = {&adapterMutex, &adapterCv, &adapterDone, &adapter};
        adapterInfo.userdata1 = &adapterCtx;
        p_wgpuInstanceRequestAdapter(instance, &opts, adapterInfo);

        {
            std::unique_lock<std::mutex> lock(adapterMutex);
            adapterCv.wait(lock, [&]() { return adapterDone; });
        }
        if (!adapter) {
            return;
        }

        std::mutex deviceMutex;
        std::condition_variable deviceCv;
        bool deviceDone = false;

        WGPURequestDeviceCallbackInfo deviceInfo = {};
        deviceInfo.mode = WGPUCallbackMode_AllowSpontaneous;
        deviceInfo.callback = [](WGPURequestDeviceStatus status, WGPUDevice cbDevice, WGPUStringView /*message*/, void* userdata1, void* /*userdata2*/) {
            DeviceRequestCtx* ctx = (DeviceRequestCtx*)userdata1;
            {
                std::lock_guard<std::mutex> lock(*ctx->mutex);
                if (status == WGPURequestDeviceStatus_Success) {
                    *ctx->device = cbDevice;
                }
                *ctx->done = true;
            }
            ctx->cv->notify_one();
        };
        DeviceRequestCtx deviceCtx = {&deviceMutex, &deviceCv, &deviceDone, &device};
        deviceInfo.userdata1 = &deviceCtx;

        WGPUDeviceDescriptor deviceDesc = {};
        deviceDesc.uncapturedErrorCallbackInfo.callback = gpuTestUncapturedErrorCallback;
        deviceDesc.uncapturedErrorCallbackInfo.userdata1 = &deviceCtx;
        p_wgpuAdapterRequestDevice(adapter, &deviceDesc, deviceInfo);

        {
            std::unique_lock<std::mutex> lock(deviceMutex);
            deviceCv.wait(lock, [&]() { return deviceDone; });
        }

        if (outAdapterDevice) {
            uint64_t* out = (uint64_t*)outAdapterDevice;
            out[0] = (uint64_t)adapter;
            out[1] = (uint64_t)device;
        }
    });
}

ELECTROBUN_EXPORT void loadHTMLInWebView(AbstractView* abstractView, const char* htmlString) {
    if (abstractView && htmlString) {
        std::string htmlStr(htmlString);  // Copy the string to ensure it survives
        dispatch_sync_main_void([abstractView, htmlStr]() {  // Capture by value
            abstractView->loadHTML(htmlStr.c_str());
        });
    }
}

ELECTROBUN_EXPORT void webviewFocus(AbstractView* abstractView) {
    if (abstractView) dispatch_sync_main_void([&]() { abstractView->focusPage(); });
}

ELECTROBUN_EXPORT void webviewGoBack(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->goBack();
        });
    }
}

ELECTROBUN_EXPORT void webviewGoForward(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->goForward();
        });
    }
}

ELECTROBUN_EXPORT void webviewReload(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->reload();
        });
    }
}

ELECTROBUN_EXPORT void webviewRemove(AbstractView* abstractView) {
    if (abstractView) {
        // Get the webview ID before scheduling async removal
        uint32_t webviewId = abstractView->webviewId;
        {
            std::lock_guard<std::mutex> lock(g_allowedProtocolsMutex);
            g_allowedProtocols.erase(webviewId);
        }
        {
            std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
            g_webviewViewsRoot.erase(webviewId);
        }
        
        // Find the shared_ptr for this view to keep it alive during async removal
        std::shared_ptr<AbstractView> viewPtr;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            auto it = g_webviewMap.find(webviewId);
            if (it != g_webviewMap.end() && it->second.get() == abstractView) {
                viewPtr = it->second;
            } else {
                return;
            }
        }

        // Retire focus delivery now, before the asynchronous GTK removal.
        if (auto* page = dynamic_cast<WebKitWebViewImpl*>(viewPtr.get())) {
            page->focusRetired.store(true);
            page->output.retire();
        }
        g_pendingResizeQueue.remove(viewPtr.get());

        // Use g_idle_add to remove the webview asynchronously on the main thread
        // Pass the shared_ptr to keep the object alive
        struct RemoveData {
            std::shared_ptr<AbstractView> view;
        };
        
        RemoveData* data = new RemoveData{viewPtr};
        
        g_idle_add([](gpointer user_data) -> gboolean {
            RemoveData* data = static_cast<RemoveData*>(user_data);
            
            if (data && data->view) {
                data->view->remove();
            }
            
            delete data;
            return G_SOURCE_REMOVE; // Only run once
        }, data);
    }
}

ELECTROBUN_EXPORT bool webviewCanGoBack(AbstractView* abstractView) {
    if (abstractView) {
        return abstractView->canGoBack();
    }
    return false;
}

ELECTROBUN_EXPORT bool webviewCanGoForward(AbstractView* abstractView) {
    if (abstractView) {
        return abstractView->canGoForward();
    }
    return false;
}

void updateActiveWebviewForMousePosition(uint32_t windowId, int mouseX, int mouseY) {
    // Find the container for this window
    auto containerIt = g_containers.find(windowId);
    if (containerIt == g_containers.end()) {
        return;
    }
    
    auto container = containerIt->second;
    
    // Iterate through webviews in reverse order (topmost webview first)
    for (auto it = container->abstractViews.rbegin(); it != container->abstractViews.rend(); ++it) {
        auto webview = *it;
        
        // Skip removed webviews
        if (webview->isRemoved) {
            continue;
        }
        
        // Check if mouse is within the webview bounds
        if (mouseX >= webview->visualBounds.x && 
            mouseX < webview->visualBounds.x + webview->visualBounds.width &&
            mouseY >= webview->visualBounds.y && 
            mouseY < webview->visualBounds.y + webview->visualBounds.height) {
            
            // Check if the mouse is in a masked area
            if (!webview->maskJSON.empty()) {
                std::vector<MaskRect> masks = parseMaskJson(webview->maskJSON);
                
                // Convert mouse position to webview-relative coordinates
                int relativeX = mouseX - webview->visualBounds.x;
                int relativeY = mouseY - webview->visualBounds.y;
                
                if (isPointInMask(relativeX, relativeY, masks)) {
                    // Mouse is in a masked area, continue to next webview
                    continue;
                }
            }
            
            // This webview should be active
            if (container->activeWebView != webview.get()) {
                // Disable input for all webviews first
                for (auto& view : container->abstractViews) {
                    view->toggleMirrorMode(true);
                }
                
                // Enable input for this webview
                webview->toggleMirrorMode(false);
                container->activeWebView = webview.get();
            }
            return;
        }
    }
    
    // Mouse is not over any webview, disable input for all
    for (auto& view : container->abstractViews) {
        view->toggleMirrorMode(true);
    }
    container->activeWebView = nullptr;
}

ELECTROBUN_EXPORT void resizeWebview(AbstractView* abstractView, double x, double y, double width, double height, const char* masksJson) {
    if (!abstractView) {
        return;
    }
    
    if (abstractView->isRemoved) {
        return;
    }

    LogicalRect frame = {x, y, width, height};
    abstractView->storePendingResize(frame, masksJson);
    g_pendingResizeQueue.enqueue(abstractView);
    schedulePendingResizeDrain();
}

ELECTROBUN_EXPORT void evaluateJavaScriptWithNoCompletion(AbstractView* abstractView, const char* js) {
    if (abstractView && js) {
        std::string jsString(js);  // Copy the string to ensure it survives
        dispatch_sync_main_void([abstractView, jsString]() {  // Capture by value
            
            // Verify the abstractView is still valid
            if (abstractView) {
                abstractView->evaluateJavaScriptWithNoCompletion(jsString.c_str());
            } else {
                printf("evaluateJavaScriptWithNoCompletion: abstractView became NULL in dispatch!\n");
            }
        });
    } else {
        printf("evaluateJavaScriptWithNoCompletion: FFI entry, abstractView=%p, js=%p\n", abstractView, js);
    }
}

void webviewSetTransparent(AbstractView* abstractView, bool transparent) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->setTransparent(transparent);
        });
    }
}

void webviewSetPassthrough(AbstractView* abstractView, bool enablePassthrough) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->setPassthrough(enablePassthrough);
        });
    }
}

void webviewSetHidden(AbstractView* abstractView, bool hidden) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->setHidden(hidden);
        });
    }
}

ELECTROBUN_EXPORT bool webviewSetSpellCheck(AbstractView* abstractView, bool enabled) {
    (void)abstractView;
    (void)enabled;
    // This option intentionally targets macOS WKWebView, not WebKitGTK or CEF.
    return false;
}

// Neither GTK's permission/script messages nor the CEF browser-side bridge
// bind the sender to a particular committed document across same-URL reloads.
// Never infer that identity from the active URL or retain partial callbacks.
using PolicyCurrentDocument = uint64_t (*)(uint32_t, const char*, bool);
using PolicyGrant = uint32_t (*)(uint32_t, uint64_t, const char*, bool, const char*);
using PolicyRequest = uint32_t (*)(uint32_t, uint64_t, const char*, bool, uint64_t, const char*, const char*);

ELECTROBUN_EXPORT uint32_t installWebviewPolicy(
    uint32_t, const char*, uint32_t, PolicyCurrentDocument, PolicyGrant, PolicyRequest) {
    return 1; // unavailable
}

ELECTROBUN_EXPORT uint32_t replyWebviewRequest(
    uint32_t, uint64_t, uint64_t, bool, const char*) {
    return 1;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeInstallWebviewResources(
    uint32_t id, const char* origin, EBResourceOpen open, EBResourceRead read, EBResourceClose close) {
    if (!origin || !open || !read || !close) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    return dispatch_sync_main([=, source = std::string(origin)]() -> uint32_t {
        std::shared_ptr<AbstractView> owner;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            auto it = g_webviewMap.find(id);
            if (it != g_webviewMap.end()) owner = it->second;
        }
        if (!owner || owner->isRemoved) return 6;
        // WebKitURISchemeRequest identifies only the page, not the initiating
        // frame/document or whether this is a top-level navigation.
        auto* view = dynamic_cast<CEFWebViewImpl*>(owner.get());
        if (!view) return 1;
        if (!view->client) return 6;
        if (!view->isSandboxed || !view->resourceBootstrap ||
            !view->electrobunPreloadScript.empty() || !view->customPreloadScript.empty()) return 2;
        {
            std::lock_guard<std::mutex> lock(g_webviewViewsRootMutex);
            auto root = g_webviewViewsRoot.find(id);
            if (root != g_webviewViewsRoot.end() && !root->second.empty()) return 2;
        }
        return view->client->resources.install(id, source.c_str(), open, read, close);
    });
}

static uint32_t withDownloadView(uint32_t id, const std::function<uint32_t(WebKitWebView*)>& perform) {
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    return dispatch_sync_main([=]() -> uint32_t {
        std::shared_ptr<AbstractView> owner;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            auto it = g_webviewMap.find(id);
            if (it != g_webviewMap.end()) owner = it->second;
        }
        if (!owner || owner->isRemoved) return 6;
        auto* view = dynamic_cast<WebKitWebViewImpl*>(owner.get());
        if (!view) return 1; // CEF
        if (!view->webview || view->focusRetired.load()) return 6;
        return perform(WEBKIT_WEB_VIEW(view->webview));
    });
}

ELECTROBUN_EXPORT uint32_t installWebviewDownloads(uint32_t view, DownloadObserver observer) {
    return withDownloadView(view, [observer](WebKitWebView* page) {
        return WebKitDownloads::install(page, observer);
    });
}

ELECTROBUN_EXPORT uint32_t controlWebviewDownload(
    uint32_t view, uint32_t id, uint32_t action, const char* destination) {
    std::string path = destination ? destination : "";
    const bool hasPath = destination != nullptr;
    return withDownloadView(view, [=](WebKitWebView* page) {
        return WebKitDownloads::control(page, id, action, hasPath ? path.c_str() : nullptr);
    });
}

ELECTROBUN_EXPORT uint32_t installWebviewNavigationGuard(
    AbstractView* raw, const char* rules, DecideNavigationCallback guard) {
    if (!raw) return 6;
    if (!guard || !rules) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    return dispatch_sync_main([=]() -> uint32_t {
        std::shared_ptr<AbstractView> owner;
        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            for (const auto& entry : g_webviewMap) {
                if (entry.second.get() == raw) { owner = entry.second; break; }
            }
        }
        if (!owner || owner->isRemoved) return 6;
        // CEF's resource redirect notification cannot veto every hop.
        auto* view = dynamic_cast<WebKitWebViewImpl*>(owner.get());
        if (!view) return 1;
        if (!view->webview || view->focusRetired.load()) return 6;
        const auto status = view->navigationGuard.install(
            WEBKIT_WEB_VIEW(view->webview), view->isSandboxed, guard);
        if (status == 0) view->setNavigationRulesFromJSON(rules);
        return status;
    });
}

static uint32_t outputView(uint32_t id, std::shared_ptr<WebKitWebViewImpl>& view) {
    std::lock_guard<std::mutex> lock(g_webviewMapMutex);
    auto it = g_webviewMap.find(id);
    if (it == g_webviewMap.end() || !it->second || it->second->isRemoved) return 6;
    view = std::dynamic_pointer_cast<WebKitWebViewImpl>(it->second);
    if (!view) return 1; // CEF
    return view->webview && !view->focusRetired.load() ? 0 : 6;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeWebviewOutputCapabilities(uint32_t id, uint32_t* flags) {
    if (!flags) return 5;
    *flags = 0;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 9;
        std::shared_ptr<WebKitWebViewImpl> view;
        if (auto status = outputView(id, view)) return status;
        *flags = WebKitOutput::capabilities;
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeGetWebviewOutputDocument(uint32_t id, uint64_t* document) {
    if (!document) return 5;
    *document = 0;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 9;
        std::shared_ptr<WebKitWebViewImpl> view;
        if (auto status = outputView(id, view)) return status;
        return view->output.document(WEBKIT_WEB_VIEW(view->webview), document);
    });
}

static uint32_t startWebKitOutput(uint32_t id, uint64_t document, uint32_t kind,
    const EBPageSettings* settings, uint64_t token, EBWebviewOutputDone done) {
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 9;
        std::shared_ptr<WebKitWebViewImpl> view;
        if (auto status = outputView(id, view)) return status;
        return view->output.start(WEBKIT_WEB_VIEW(view->webview), kind, settings, token, done, document);
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeStartWebviewOutput(
    uint32_t id, uint32_t kind, const EBPageSettings* settings, uint64_t token, EBWebviewOutputDone done) {
    return startWebKitOutput(id, 0, kind, settings, token, done);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeStartWebviewOutputForDocument(
    uint32_t id, uint64_t document, uint32_t kind, const EBPageSettings* settings,
    uint64_t token, EBWebviewOutputDone done) {
    if (!document) return 5;
    return startWebKitOutput(id, document, kind, settings, token, done);
}

ELECTROBUN_EXPORT void electrobunNativeCancelWebviewOutput(uint64_t token) {
    WebKitOutput::cancel(token);
}

ELECTROBUN_EXPORT void setWebviewNavigationRules(AbstractView* abstractView, const char* rulesJson) {
    if (abstractView) {
        std::string rulesStr(rulesJson ? rulesJson : "");  // Copy the string to ensure it survives
        dispatch_sync_main_void([abstractView, rulesStr]() {
            abstractView->setNavigationRulesFromJSON(rulesStr.c_str());
        });
    }
}

ELECTROBUN_EXPORT void webviewFindInPage(AbstractView* abstractView, const char* searchText, bool forward, bool matchCase) {
    if (abstractView) {
        std::string text(searchText ? searchText : "");
        dispatch_sync_main_void([abstractView, text, forward, matchCase]() {
            abstractView->findInPage(text.c_str(), forward, matchCase);
        });
    }
}

ELECTROBUN_EXPORT void webviewStopFind(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([abstractView]() {
            abstractView->stopFindInPage();
        });
    }
}

ELECTROBUN_EXPORT void webviewOpenDevTools(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([abstractView]() {
            abstractView->openDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewCloseDevTools(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([abstractView]() {
            abstractView->closeDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewToggleDevTools(AbstractView* abstractView) {
    if (abstractView) {
        dispatch_sync_main_void([abstractView]() {
            abstractView->toggleDevTools();
        });
    }
}

ELECTROBUN_EXPORT void webviewSetPageZoom(AbstractView* abstractView, double zoomLevel) {
    if (!abstractView || !std::isfinite(zoomLevel) || zoomLevel <= 0) return;

    dispatch_sync_main_void([abstractView, zoomLevel]() {
        auto* webKitView = dynamic_cast<WebKitWebViewImpl*>(abstractView);
        if (webKitView && webKitView->webview) {
            webkit_web_view_set_zoom_level(WEBKIT_WEB_VIEW(webKitView->webview), zoomLevel);
            return;
        }
        auto* cefView = dynamic_cast<CEFWebViewImpl*>(abstractView);
        if (cefView && zoomLevel > 0) {
            // The browser is created asynchronously and navigations reset
            // Chromium's zoom, so keep the request and apply it when possible.
            cefView->requestedPageZoom = zoomLevel;
            cefView->applyRequestedPageZoom();
        }
    });
}

ELECTROBUN_EXPORT double webviewGetPageZoom(AbstractView* abstractView) {
    if (!abstractView) return 1.0;

    double zoomLevel = 1.0;
    dispatch_sync_main_void([abstractView, &zoomLevel]() {
        auto* webKitView = dynamic_cast<WebKitWebViewImpl*>(abstractView);
        if (webKitView && webKitView->webview) {
            zoomLevel = webkit_web_view_get_zoom_level(WEBKIT_WEB_VIEW(webKitView->webview));
            return;
        }
        auto* cefView = dynamic_cast<CEFWebViewImpl*>(abstractView);
        if (cefView && cefView->browser) {
            zoomLevel = std::pow(1.2, cefView->browser->GetHost()->GetZoomLevel());
        } else if (cefView && cefView->requestedPageZoom > 0) {
            zoomLevel = cefView->requestedPageZoom;
        }
    });
    return zoomLevel;
}

ELECTROBUN_EXPORT void updatePreloadScriptToWebView(AbstractView* abstractView, const char* scriptIdentifier, const char* scriptContent, bool forMainFrameOnly) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->updateCustomPreloadScript(scriptContent);
        });
    }
}

// Forward declaration
void stopWindowMove();

// Window drag motion handler
static gboolean onWindowDragMotion(GtkWidget* widget, GdkEventMotion* event, gpointer user_data) {
    if (!g_draggedWindow || widget != g_draggedWindow || !event || !event->device) {
        return FALSE;
    }
    
    // Validate widget and its window
    GdkWindow* gdkWindow = gtk_widget_get_window(widget);
    if (!gdkWindow) {
        return FALSE;
    }
    
    // Get the current mouse position using the event data directly (more reliable)
    gint rootX = (gint)event->x_root;
    gint rootY = (gint)event->y_root;
    
    // Calculate new window position
    gint newX = rootX - g_dragStartX;
    gint newY = rootY - g_dragStartY;
    
    // Move the window
    gtk_window_move(GTK_WINDOW(widget), newX, newY);
    
    return FALSE; // Let other handlers process the event
}

// Window drag button release handler
static gboolean onWindowDragButtonRelease(GtkWidget* widget, GdkEventButton* event, gpointer user_data) {
    if (!event) {
        return FALSE;
    }
    
    if (event->button == 1) { // Left mouse button
        printf("Button release detected, stopping window move\n");
        fflush(stdout);
        stopWindowMove();
    }
    return FALSE; // Let other handlers process the event
}

ELECTROBUN_EXPORT void startWindowMove(void *window) {
  dispatch_sync_main_void([&]() {
    if (!usesGtkWindow(window)) {
      // CEF is always forced to X11 mode (--ozone-platform=x11 / --use-x11),
      // so _NET_WM_MOVERESIZE works even on Wayland via XWayland.
      X11Window *x11win = static_cast<X11Window *>(window);
      if (!x11win || !x11win->display || !x11win->window)
        return;

      Window root, child;
      int rootX, rootY, winX, winY;
      unsigned int mask;
      XQueryPointer(x11win->display, x11win->window, &root, &child, &rootX,
                    &rootY, &winX, &winY, &mask);

      XEvent xev;
      memset(&xev, 0, sizeof(xev));
      xev.xclient.type = ClientMessage;
      xev.xclient.window = x11win->window;
      xev.xclient.message_type =
          XInternAtom(x11win->display, "_NET_WM_MOVERESIZE", False);
      xev.xclient.format = 32;
      xev.xclient.data.l[0] = rootX;
      xev.xclient.data.l[1] = rootY;
      xev.xclient.data.l[2] = 8; // _NET_WM_MOVERESIZE_MOVE
      xev.xclient.data.l[3] = Button1;
      xev.xclient.data.l[4] = 1;

      XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                 SubstructureRedirectMask | SubstructureNotifyMask, &xev);
      XFlush(x11win->display);
    } else {
      // GTK path: delegate to the compositor/WM on both X11 and Wayland.
      // gtk_window_begin_move_drag works natively on both — no manual grab
      // needed.
      GtkWidget *gtkWindow = GTK_WIDGET(window);
      if (!gtkWindow || !GTK_IS_WINDOW(gtkWindow)) {
        fprintf(stderr, "startWindowMove: invalid GTK window\n");
        return;
      }

      if (!gtk_widget_get_realized(gtkWindow)) {
        fprintf(stderr, "startWindowMove: window not realized\n");
        return;
      }

      GdkDisplay *display = gdk_display_get_default();
      GdkSeat *seat = display ? gdk_display_get_default_seat(display) : nullptr;
      GdkDevice *device = seat ? gdk_seat_get_pointer(seat) : nullptr;

      if (!device) {
        fprintf(stderr, "startWindowMove: no pointer device\n");
        return;
      }

      gint rootX, rootY;
      gdk_device_get_position(device, nullptr, &rootX, &rootY);

      gtk_window_begin_move_drag(GTK_WINDOW(gtkWindow), GDK_BUTTON_PRIMARY,
                                 rootX, rootY, gtk_get_current_event_time());

      printf("Window drag started\n");
      fflush(stdout);
    }
  });
}

ELECTROBUN_EXPORT void stopWindowMove() {
  // gtk_window_begin_move_drag is handled entirely by the WM/compositor —
  // there's nothing to clean up on our side.
  printf("stopWindowMove called\n");
  fflush(stdout);
}

ELECTROBUN_EXPORT void addPreloadScriptToWebView(AbstractView* abstractView, const char* scriptContent, bool forMainFrameOnly) {
    if (abstractView) {
        dispatch_sync_main_void([&]() {
            abstractView->addPreloadScriptToWebView(scriptContent);
        });
    }
}

ELECTROBUN_EXPORT void callAsyncJavaScript(const char* messageId, const char* jsString, uint32_t webviewId, uint32_t hostWebviewId, void* completionHandler) {
    std::shared_ptr<AbstractView> browserView;
    {
        std::lock_guard<std::mutex> lock(g_webviewMapMutex);
        auto it = g_webviewMap.find(webviewId);
        if (it != g_webviewMap.end()) {
            browserView = it->second;
        }
    }

    if (browserView) {
        browserView->callAsyncJavascript(
            messageId, jsString, webviewId, hostWebviewId, completionHandler);
    }
}

void* addScriptMessageHandlerWithReply(void* webView, uint32_t webviewId, const char* name, void* callback) {
    // TODO: Implement script message handler with reply
    return nullptr;
}

void testFFI(void* ptr) {
    // Test function for FFI
}

void testFFI2(void (*completionHandler)()) {
    printf("testFFI2 called from FFI! Callback pointer: %p\n", completionHandler);
    fflush(stdout);
    
    // Write to log file as well
    FILE* logFile = fopen("/tmp/tray_debug.log", "a");
    if (logFile) {
        fprintf(logFile, "testFFI2 called from FFI! Callback pointer: %p\n", completionHandler);
        fflush(logFile);
        fclose(logFile);
    }
    
    if (completionHandler) {
        completionHandler();
    }
}

ELECTROBUN_EXPORT int simpleTest() {
    printf("simpleTest called successfully\n");
    fflush(stdout);
    return 42;
}

ELECTROBUN_EXPORT const char* getUrlFromNavigationAction(void* navigationAction) {
    // TODO: Implement URL extraction from navigation action
    return nullptr;
}

ELECTROBUN_EXPORT const char* getBodyFromScriptMessage(void* message) {
    // TODO: Implement body extraction from script message
    return nullptr;
}

void invokeDecisionHandler(void* decisionHandler, uint32_t policy) {
    // TODO: Implement decision handler invocation
}

ELECTROBUN_EXPORT bool moveToTrash(char* pathString) {
    if (!pathString) return false;
    
    // Use GIO to move file to trash
    GFile* file = g_file_new_for_path(pathString);
    GError* error = nullptr;
    
    gboolean result = g_file_trash(file, nullptr, &error);
    
    if (error) {
        fprintf(stderr, "Failed to move to trash: %s\n", error->message);
        g_error_free(error);
    }
    
    g_object_unref(file);
    return result == TRUE;
}

// Pass the URI as one argument. A filename must never become shell syntax.
static bool launchFileUri(gchar* uri) {
    if (g_app_info_launch_default_for_uri(uri, nullptr, nullptr)) return true;
    gchar opener[] = "xdg-open";
    gchar* args[] = {opener, uri, nullptr};
    return g_spawn_async(nullptr, args, nullptr, G_SPAWN_SEARCH_PATH, nullptr, nullptr, nullptr, nullptr);
}

void showItemInFolder(char* path) {
    if (!path) return;
    
    // Check if path exists
    struct stat sb;
    if (stat(path, &sb) != 0) {
        fprintf(stderr, "Path does not exist: %s\n", path);
        return;
    }
    
    // Get the parent directory if it's a file
    gchar* parentDir = nullptr;
    if (S_ISREG(sb.st_mode)) {
        parentDir = g_path_get_dirname(path);
    } else {
        parentDir = g_strdup(path);
    }
    
    // Try to open with the default file manager
    // Most Linux desktop environments support xdg-open
    gchar* uri = g_filename_to_uri(parentDir, nullptr, nullptr);
    if (uri) {
        if (!launchFileUri(uri)) {
            fprintf(stderr, "Failed to open file manager for: %s\n", path);
        }
        g_free(uri);
    }
    
    g_free(parentDir);
}

// Open a URL in the default browser or appropriate application
ELECTROBUN_EXPORT bool openExternal(const char* urlString) {
    if (!urlString) {
        fprintf(stderr, "ERROR: NULL URL passed to openExternal\n");
        return false;
    }

    std::string url(urlString);
    if (url.empty()) {
        fprintf(stderr, "ERROR: Empty URL passed to openExternal\n");
        return false;
    }

    GError* error = nullptr;

    // Use g_app_info_launch_default_for_uri to open the URL with default app
    gboolean result = g_app_info_launch_default_for_uri(urlString, nullptr, &error);

    if (error) {
        fprintf(stderr, "GIO failed to open URL: %s - trying xdg-open\n", error->message);
        g_error_free(error);

        // Fallback to xdg-open
        gchar* command = g_strdup_printf("xdg-open \"%s\"", urlString);
        int sysResult = system(command);
        g_free(command);

        if (sysResult != 0) {
            fprintf(stderr, "ERROR: Failed to open external URL: %s\n", urlString);
            return false;
        }
        return true;
    }

    return result == TRUE;
}

// Open a file or folder with the default application
ELECTROBUN_EXPORT bool openPath(const char* pathString) {
    if (!pathString) {
        fprintf(stderr, "ERROR: NULL path passed to openPath\n");
        return false;
    }

    std::string path(pathString);
    if (path.empty()) {
        fprintf(stderr, "ERROR: Empty path passed to openPath\n");
        return false;
    }

    // Convert path to URI
    gchar* uri = g_filename_to_uri(pathString, nullptr, nullptr);
    if (!uri) {
        fprintf(stderr, "ERROR: Failed to convert path to URI: %s\n", pathString);
        return false;
    }

    const bool result = launchFileUri(uri);
    g_free(uri);
    return result;
}

static electrobun::notifications::Controller notificationController;

ELECTROBUN_EXPORT void setNotificationHandler(electrobun::notifications::Handler handler) {
    notificationController.listen(g_eventLoopStopping.load() ? nullptr : handler);
}

ELECTROBUN_EXPORT bool showNotificationWithOptions(const char *json) {
    if (g_eventLoopStopping.load() || !json) return false;
    return dispatch_sync_main([&]() {
        if (g_eventLoopStopping.load()) return false;
        GList *windows = gtk_window_list_toplevels();
        bool focused = false;
        for (GList *it = windows; it; it = it->next) {
            if (gtk_window_is_active(GTK_WINDOW(it->data))) { focused = true; break; }
        }
        g_list_free(windows);
        return notificationController.submit(json,
            g_electrobunName.empty() ? "Electrobun" : g_electrobunName.c_str(), focused);
    });
}

// Show a native desktop notification using notify-send
void showNotification(const char* title, const char* body, const char* subtitle, bool silent) {
    if (!title) {
        fprintf(stderr, "ERROR: NULL title passed to showNotification\n");
        return;
    }

    std::string titleStr(title);
    std::string bodyStr;

    // Combine subtitle and body if both exist
    if (subtitle && strlen(subtitle) > 0) {
        bodyStr = std::string(subtitle);
        if (body && strlen(body) > 0) {
            bodyStr += "\n" + std::string(body);
        }
    } else if (body) {
        bodyStr = std::string(body);
    }

    gchar program[] = "notify-send", low[] = "--urgency=low", separator[] = "--";
    gchar* args[6] = {};
    size_t i = 0;
    args[i++] = program;
    if (silent) args[i++] = low;
    args[i++] = separator;
    args[i++] = titleStr.data();
    if (!bodyStr.empty()) args[i++] = bodyStr.data();
    if (!g_spawn_async(nullptr, args, nullptr, G_SPAWN_SEARCH_PATH, nullptr, nullptr, nullptr, nullptr)) {
        fprintf(stderr, "Warning: notify-send failed (is libnotify-bin installed?)\n");
    }
}

static LinuxSaveAs saveAsDialogs([](void* raw, uint32_t id, GtkWindow** owner) -> uint32_t {
    if (g_eventLoopStopping.load()) return LinuxSaveAs::closed;
    const auto window = ManagedLinuxWindow::lookup(raw, id);
    // CEF uses a raw X11 owner. GtkFileChooserNative requires a GtkWindow
    // transient parent, so never open an unowned modal on that backend.
    if (window.x11) return LinuxSaveAs::unavailable;
    if (!window.gtk) return LinuxSaveAs::invalidHandle;
    *owner = window.gtk;
    return LinuxSaveAs::ok;
});

ELECTROBUN_EXPORT uint32_t electrobunNativeSaveAs(
    void* window, uint32_t windowId, const char* folder, const char* filename,
    const char* extensions, uint64_t token, LinuxSaveAs::Done done) {
    if (g_eventLoopStopping.load()) return LinuxSaveAs::closed;
    return saveAsDialogs.start(window, windowId, folder, filename, extensions, token, done);
}

ELECTROBUN_EXPORT void electrobunNativeCancelSaveAs(uint64_t token) {
    saveAsDialogs.cancel(token);
}

ELECTROBUN_EXPORT const char* openFileDialog(const char* startingFolder, const char* allowedFileTypes, int canChooseFiles, int canChooseDirectories, int allowsMultipleSelection) {
    // This function needs to run on the main thread
    return dispatch_sync_main([&]() -> const char* {
        // Determine the file chooser action based on parameters
        GtkFileChooserAction action;
        const char* buttonLabel;
        
        if (canChooseFiles && canChooseDirectories) {
            action = GTK_FILE_CHOOSER_ACTION_OPEN;
            buttonLabel = "_Open";
        } else if (canChooseDirectories) {
            action = GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER;
            buttonLabel = "_Select";
        } else {
            action = GTK_FILE_CHOOSER_ACTION_OPEN;
            buttonLabel = "_Open";
        }
        
        LinuxNativeFileDialog dialog(
            "Open File",
            nullptr, // No parent window for now
            action,
            buttonLabel
        );
        if (!dialog.valid()) {
            static std::string emptyResult = "[]";
            return emptyResult.c_str();
        }
        
        // Set starting folder if provided
        if (startingFolder && strlen(startingFolder) > 0) {
            dialog.setCurrentFolder(startingFolder);
        }
        
        // Allow multiple selection if requested
        dialog.setSelectMultiple(allowsMultipleSelection != 0);
        
        // Set up file filters if provided
        if (allowedFileTypes && strlen(allowedFileTypes) > 0) {
            // Parse the allowed file types string (expected format: "*.jpg,*.png" or "Images|*.jpg;*.png|Documents|*.pdf;*.doc")
            std::string typesStr(allowedFileTypes);
            
            // Simple parsing - just handle comma-separated extensions for now
            GtkFileFilter* filter = gtk_file_filter_new();
            gtk_file_filter_set_name(filter, "Allowed files");
            
            // Split by comma or semicolon
            size_t pos = 0;
            std::string delimiter = ",";
            while ((pos = typesStr.find(delimiter)) != std::string::npos) {
                std::string pattern = typesStr.substr(0, pos);
                // Trim whitespace
                pattern.erase(0, pattern.find_first_not_of(" \t"));
                pattern.erase(pattern.find_last_not_of(" \t") + 1);
                
                gtk_file_filter_add_pattern(filter, pattern.c_str());
                typesStr.erase(0, pos + delimiter.length());
            }
            // Add the last pattern
            if (!typesStr.empty()) {
                typesStr.erase(0, typesStr.find_first_not_of(" \t"));
                typesStr.erase(typesStr.find_last_not_of(" \t") + 1);
                gtk_file_filter_add_pattern(filter, typesStr.c_str());
            }
            
            dialog.addFilter(filter);
            
            // Also add "All files" filter
            GtkFileFilter* allFilter = gtk_file_filter_new();
            gtk_file_filter_set_name(allFilter, "All files");
            gtk_file_filter_add_pattern(allFilter, "*");
            dialog.addFilter(allFilter);
        }
        
        // Run the dialog
        std::vector<std::string> paths;

        if (dialog.run() == GTK_RESPONSE_ACCEPT) {
            paths = dialog.selectedPaths();
        }

        static std::string resultString; // Static to persist after function returns.
        resultString = serializeDialogPaths(paths);
        return resultString.c_str();
    });
}

ELECTROBUN_EXPORT int showMessageBox(const char *type,
                   const char *title,
                   const char *message,
                   const char *detail,
                   const char *buttons,
                   int defaultId,
                   int cancelId) {
    return dispatch_sync_main([&]() -> int {
        // Determine message type for GTK
        GtkMessageType messageType = GTK_MESSAGE_INFO;
        if (type) {
            std::string typeStr(type);
            if (typeStr == "warning") {
                messageType = GTK_MESSAGE_WARNING;
            } else if (typeStr == "error" || typeStr == "critical") {
                messageType = GTK_MESSAGE_ERROR;
            } else if (typeStr == "question") {
                messageType = GTK_MESSAGE_QUESTION;
            }
        }

        // Create dialog with no default buttons - we'll add custom ones
        GtkWidget* dialog = gtk_message_dialog_new(
            nullptr, // No parent window
            GTK_DIALOG_MODAL,
            messageType,
            GTK_BUTTONS_NONE,
            "%s",
            message ? message : ""
        );

        // Set title
        if (title && strlen(title) > 0) {
            gtk_window_set_title(GTK_WINDOW(dialog), title);
        }

        // Add secondary text (detail)
        if (detail && strlen(detail) > 0) {
            gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(dialog), "%s", detail);
        }

        // Parse and add custom buttons
        std::vector<std::string> buttonLabels;
        if (buttons && strlen(buttons) > 0) {
            std::string buttonsStr(buttons);
            std::stringstream ss(buttonsStr);
            std::string buttonLabel;
            while (std::getline(ss, buttonLabel, ',')) {
                // Trim whitespace
                size_t start = buttonLabel.find_first_not_of(" \t");
                size_t end = buttonLabel.find_last_not_of(" \t");
                if (start != std::string::npos) {
                    buttonLabels.push_back(buttonLabel.substr(start, end - start + 1));
                }
            }
        }
        if (buttonLabels.empty()) {
            buttonLabels.push_back("OK");
        }

        // Add buttons in order (response IDs start at 0)
        for (size_t i = 0; i < buttonLabels.size(); i++) {
            gtk_dialog_add_button(GTK_DIALOG(dialog), buttonLabels[i].c_str(), static_cast<int>(i));
        }

        // Set default button
        if (defaultId >= 0 && defaultId < static_cast<int>(buttonLabels.size())) {
            gtk_dialog_set_default_response(GTK_DIALOG(dialog), defaultId);
        }

        // Run dialog and get response
        int response = gtk_dialog_run(GTK_DIALOG(dialog));
        gtk_widget_destroy(dialog);

        // Handle GTK response codes
        if (response == GTK_RESPONSE_DELETE_EVENT) {
            // User closed the dialog via window manager
            return cancelId >= 0 ? cancelId : -1;
        }
        if (response >= 0 && response < static_cast<int>(buttonLabels.size())) {
            return response;
        }

        return -1;
    });
}

// ============================================================================
// Clipboard API
// ============================================================================

ELECTROBUN_EXPORT uint32_t electrobunNativeWriteClipboard(
    const char* text, const char* html, const uint8_t* png, uint32_t length,
    const char* const* paths, uint32_t count) {
    if (g_eventLoopStopping.load() || g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 1;
        return clipboard_formats::write(text, html, png, length, paths, count);
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeReadClipboard(
    uint32_t format, void* context, clipboard_formats::Emit emit) {
    if (g_eventLoopStopping.load() || g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 1;
        return clipboard_formats::read(format, context, emit);
    });
}

// clipboardReadText - Read text from the system clipboard
// Returns: UTF-8 string (caller must free) or NULL if no text available
ELECTROBUN_EXPORT const char* clipboardReadText() {
    return dispatch_sync_main([&]() -> const char* {
        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gchar* text = gtk_clipboard_wait_for_text(clipboard);
        if (text) {
            const char* result = strdup(text);
            g_free(text);
            return result;
        }
        return nullptr;
    });
}

// clipboardWriteText - Write text to the system clipboard
ELECTROBUN_EXPORT void clipboardWriteText(const char* text) {
    if (!text) return;

    // Make a copy of the text since we need it to persist
    std::string textCopy(text);

    dispatch_sync_main_void([&]() {
        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gtk_clipboard_set_text(clipboard, textCopy.c_str(), -1);
        // Store the clipboard data so it persists after the app exits
        gtk_clipboard_store(clipboard);
    });
}

// clipboardReadImage - Read image from clipboard as PNG data
// Returns: PNG data (caller must free) and sets outSize, or NULL if no image
const uint8_t* clipboardReadImage(size_t* outSize) {
    return dispatch_sync_main([&]() -> const uint8_t* {
        if (outSize) *outSize = 0;

        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        GdkPixbuf* pixbuf = gtk_clipboard_wait_for_image(clipboard);

        if (!pixbuf) {
            return nullptr;
        }

        // Save pixbuf to PNG in memory
        gchar* buffer = nullptr;
        gsize bufferSize = 0;
        GError* error = nullptr;

        gboolean success = gdk_pixbuf_save_to_buffer(
            pixbuf, &buffer, &bufferSize, "png", &error, NULL
        );

        g_object_unref(pixbuf);

        if (!success || !buffer) {
            if (error) g_error_free(error);
            return nullptr;
        }

        // Copy to malloc'd buffer (caller will free)
        uint8_t* result = static_cast<uint8_t*>(malloc(bufferSize));
        memcpy(result, buffer, bufferSize);
        g_free(buffer);

        if (outSize) *outSize = bufferSize;
        return result;
    });
}

ELECTROBUN_EXPORT void clipboardFreeImage(const void* data) {
    free(const_cast<void*>(data));
}

// clipboardWriteImage - Write PNG image data to clipboard
ELECTROBUN_EXPORT void clipboardWriteImage(const uint8_t* pngData, size_t size) {
    if (!pngData || size == 0) return;

    // Copy the data since we need it to persist
    std::vector<uint8_t> dataCopy(pngData, pngData + size);

    dispatch_sync_main_void([&]() {
        // Load PNG data into a GdkPixbuf
        GInputStream* stream = g_memory_input_stream_new_from_data(
            dataCopy.data(), dataCopy.size(), nullptr
        );

        GError* error = nullptr;
        GdkPixbuf* pixbuf = gdk_pixbuf_new_from_stream(stream, nullptr, &error);
        g_object_unref(stream);

        if (!pixbuf) {
            if (error) {
                std::cerr << "Failed to load PNG: " << error->message << std::endl;
                g_error_free(error);
            }
            return;
        }

        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gtk_clipboard_set_image(clipboard, pixbuf);
        gtk_clipboard_store(clipboard);

        g_object_unref(pixbuf);
    });
}

// clipboardClear - Clear the clipboard
ELECTROBUN_EXPORT void clipboardClear() {
    dispatch_sync_main_void([&]() {
        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gtk_clipboard_clear(clipboard);
    });
}

// clipboardAvailableFormats - Get available formats in clipboard
// Returns: comma-separated list of formats (caller must free)
ELECTROBUN_EXPORT const char* clipboardAvailableFormats() {
    return dispatch_sync_main([&]() -> const char* {
        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        std::vector<std::string> formats;

        // Check for text
        if (gtk_clipboard_wait_is_text_available(clipboard)) {
            formats.push_back("text");
        }

        // Check for image
        if (gtk_clipboard_wait_is_image_available(clipboard)) {
            formats.push_back("image");
        }

        // Check for URIs (files)
        if (gtk_clipboard_wait_is_uris_available(clipboard)) {
            formats.push_back("files");
        }

        // Join formats with comma
        std::string result;
        for (size_t i = 0; i < formats.size(); i++) {
            if (i > 0) result += ",";
            result += formats[i];
        }

        return strdup(result.c_str());
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeImageDecode(
    const uint8_t* encoded, uint32_t length, uint32_t maxEdge, void* context, images::Emit emit) {
    return images::decode(encoded, length, maxEdge, context, emit);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeImageEncode(
    const uint8_t* rgba, uint32_t width, uint32_t height, uint32_t format, uint32_t quality,
    void* context, images::Emit emit) {
    return images::encode(rgba, width, height, format, quality, context, emit);
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetTrayImage(
    void* raw, const uint8_t* rgba, uint32_t width, uint32_t height,
    uint32_t scale, uint32_t isTemplate) {
#ifdef NO_APPINDICATOR
    return 1;
#else
    if (!raw) return 6;
    if (!scale || scale > 16000 || isTemplate > 1) return 5;
    if (g_eventLoopStopping.load() || g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    images::TrayImage staged;
    if (auto status = staged.stage(rgba, width, height)) return status;
    return dispatch_sync_main([&]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 1;
        for (const auto& [id, tray] : g_trays) {
            if (tray.get() != raw) continue;
            if (!tray->indicator) return 1;
            return tray->nativeImage.replace(tray->indicator, staged) ? 0 : 4;
        }
        return 6;
    });
#endif
}

// NOTE: Removed deferred tray creation code - now creating TrayItem synchronously
// The TrayItem constructor handles deferred AppIndicator creation internally

#ifndef NO_APPINDICATOR
ELECTROBUN_EXPORT void* createTray(uint32_t trayId, const char* title, const char* pathToImage, bool isTemplate, uint32_t width, uint32_t height, void* clickHandler) {
    // NOTE: width and height parameters are ignored on Linux since AppIndicator doesn't support custom sizing
    // These parameters are included for FFI consistency across platforms (macOS and Windows use them)
    
    // Wait for GTK initialization to complete
    waitForGTKInit();
    
    return dispatch_sync_main([&]() -> void* {
        // Create the TrayItem on main thread
        try {
            auto tray = std::make_unique<TrayItem>(
                trayId,
                title ? title : "",
                pathToImage ? pathToImage : "",
                isTemplate,
                reinterpret_cast<ZigStatusItemHandler>(clickHandler)
            );
            
            TrayItem* trayPtr = tray.get();
            g_trays[trayId] = std::move(tray);
            
            return trayPtr;
        } catch (const std::exception& e) {
            return nullptr;
        } catch (...) {
            return nullptr;
        }
    });
}

ELECTROBUN_EXPORT void setTrayTitle(void* statusItem, const char* title) {
    dispatch_sync_main_void([&]() {
        // Find the tray by statusItem pointer
        for (auto& [id, tray] : g_trays) {
            if (tray.get() == statusItem) {
                tray->setTitle(title);
                break;
            }
        }
    });
}

ELECTROBUN_EXPORT void setTrayImage(void* statusItem, const char* image) {
    dispatch_sync_main_void([&]() {
        // Find the tray by statusItem pointer
        for (auto& [id, tray] : g_trays) {
            if (tray.get() == statusItem) {
                tray->setImage(image);
                break;
            }
        }
    });
}

// AppIndicator exposes a mutable menu, but the desktop panel owns the
// activation gesture, tooltip, popup placement and icon geometry. Omit
// those optional exports rather than reporting unobservable state.
ELECTROBUN_EXPORT uint32_t electrobunUpdateTrayMenu(void* statusItem, const char* json) {
    if (!statusItem) return 6;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 9;
        for (auto& entry : g_trays) {
            if (entry.second.get() != statusItem) continue;
            auto owner = entry.second;
            return tray::replaceMenu(owner->indicator, owner->menu, json, [&](const auto& items) {
                return createMenuFromParsedItems(items, owner->clickHandler, owner->trayId);
            });
        }
        return 6;
    });
}

ELECTROBUN_EXPORT void setTrayMenuFromJSON(void* statusItem, const char* jsonString) {
    dispatch_sync_main_void([&]() {
        // Find the tray by statusItem pointer
        for (auto& [id, tray] : g_trays) {
            if (tray.get() == statusItem) {
                tray->setMenu(jsonString);
                break;
            }
        }
    });
}

ELECTROBUN_EXPORT void setTrayMenu(void* statusItem, const char* menuConfig) {
    setTrayMenuFromJSON(statusItem, menuConfig);
}

ELECTROBUN_EXPORT void removeTray(void* statusItem) {
    dispatch_sync_main_void([&]() {
        // Find the tray by statusItem pointer and remove it
        for (auto it = g_trays.begin(); it != g_trays.end(); ++it) {
            if (it->second.get() == statusItem) {
                g_trays.erase(it);
                break;
            }
        }
    });
}

ELECTROBUN_EXPORT const char* getTrayBounds(void* statusItem) {
    (void)statusItem;
    return strdup("{\"x\":0,\"y\":0,\"width\":0,\"height\":0}");
}
#else // NO_APPINDICATOR
// Stub implementations when AppIndicator is not available
ELECTROBUN_EXPORT void* createTray(uint32_t trayId, const char* title, const char* pathToImage, bool isTemplate, uint32_t width, uint32_t height, void* clickHandler) {
    return nullptr;
}

ELECTROBUN_EXPORT void setTrayTitle(void* statusItem, const char* title) {}
ELECTROBUN_EXPORT void setTrayImage(void* statusItem, const char* image) {}
ELECTROBUN_EXPORT void setTrayMenuFromJSON(void* statusItem, const char* jsonString) {}
ELECTROBUN_EXPORT void setTrayMenu(void* statusItem, const char* menuConfig) {}
ELECTROBUN_EXPORT void removeTray(void* statusItem) {}
ELECTROBUN_EXPORT const char* getTrayBounds(void* statusItem) { return strdup("{\"x\":0,\"y\":0,\"width\":0,\"height\":0}"); }
#endif // NO_APPINDICATOR

ELECTROBUN_EXPORT void setApplicationMenu(const char* jsonString, void* applicationMenuHandler) {
    if (!jsonString || strlen(jsonString) == 0) {
        return;
    }
    
    // Wait for GTK initialization to complete
    waitForGTKInit();
    
    dispatch_sync_main_void([&]() {
        try {
            // Store the menu config globally so it can be applied to future windows
            g_applicationMenuConfig = std::string(jsonString);
            g_applicationMenuHandler = reinterpret_cast<ZigStatusItemHandler>(applicationMenuHandler);
            
            std::vector<MenuJsonValue> menuItems = parseMenuJson(g_applicationMenuConfig);
            
            // Apply menu to all existing GTK windows  
            for (auto& containerPair : g_containers) {
                auto container = containerPair.second;
                if (container && container->window) {
                    applyApplicationMenuToWindow(container->window);
                }
            }
            
            // Apply menu to all existing X11 windows
            for (auto& x11Pair : g_x11_windows) {
                auto x11win = x11Pair.second;
                if (x11win) {
                    applyApplicationMenuToX11Window(x11win.get());
                }
            }
        } catch (const std::exception& e) {
            // Handle exception silently
        }
    });
}

// Spark and other SDKs post requests after leaving the input callback.
// There may be no current GdkEvent to anchor gtk_menu_popup_at_pointer.
static void popupContextMenu(const char* jsonString, ZigStatusItemHandler handler) {
    const auto items = parseMenuJson(jsonString);
    if (items.empty()) return;
    GtkWidget* menu = createMenuFromParsedItems(items, handler, 0);
    g_object_ref_sink(menu);
    g_signal_connect(menu, "selection-done", G_CALLBACK(+[](GtkWidget* popup, gpointer) {
        // The activation signal may still be on the stack.
        g_idle_add([](gpointer data) -> gboolean {
            gtk_widget_destroy(GTK_WIDGET(data));
            g_object_unref(data);
            return G_SOURCE_REMOVE;
        }, popup);
    }), nullptr);
    gtk_widget_show_all(menu);
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    gtk_menu_popup(GTK_MENU(menu), nullptr, nullptr, nullptr, nullptr, 0, GDK_CURRENT_TIME);
    G_GNUC_END_IGNORE_DEPRECATIONS
}

ELECTROBUN_EXPORT void showContextMenu(const char* jsonString, void* contextMenuHandler) {
    if (!jsonString || !*jsonString) return;
    waitForGTKInit();
    dispatch_sync_main_void([&]() {
        try {
            popupContextMenu(jsonString, reinterpret_cast<ZigStatusItemHandler>(contextMenuHandler));
        } catch (const std::exception& e) {
            g_warning("Failed to show context menu: %s", e.what());
        }
    });
}

ELECTROBUN_EXPORT void getWebviewSnapshot(uint32_t hostId, uint32_t webviewId, double x, double y, double width, double height, void* completionHandler) {
    // TODO: Implement webview snapshot
}

void setJSUtils(void* getMimeType, void* getHTMLForWebviewSync) {
    printf("setJSUtils called but using map-based approach instead of callbacks\n");
    fflush(stdout);
}

extern "C" void setWebviewHTMLContent(uint32_t webviewId, const char* htmlContent) {
    webviewHTML.set(webviewId, htmlContent);
}

extern "C" const char* getWebviewHTMLContent(uint32_t webviewId) {
    return webviewHTML.copyForFFI(webviewId);
}

// Forward declaration - stopEventLoop is defined after startEventLoop
ELECTROBUN_EXPORT void stopEventLoop();

ELECTROBUN_EXPORT void startEventLoop(const char* identifier, const char* name, const char* channel) {
    // Store app identity before any native windows or renderer contexts are made.
    if (identifier && identifier[0]) {
        g_electrobunIdentifier = std::string(identifier);
    }
    if (name && name[0]) {
        g_electrobunName = std::string(name);
    }
    if (channel && channel[0]) {
        g_electrobunChannel = std::string(channel);
    }
    g_electrobunWindowClass = deriveLinuxWindowClass(
        g_electrobunName,
        g_electrobunChannel);

    // Linux uses runEventLoop instead
    runEventLoop();
}

ELECTROBUN_EXPORT void stopEventLoop() {
    if (g_eventLoopStopping.exchange(true)) {
        return;
    }
    g_shuttingDown.store(true);
#ifndef NO_APPINDICATOR
    images::TrayImage::shutdown();
#endif
    shortcutController.stop();
    notificationController.listen(nullptr);
    printf("[stopEventLoop] Initiating clean event loop exit\n");

    runOnMainThreadAsyncVoid([]() {
        displayWake = nullptr;
        displayObserver.stop();
        appearanceObserver.stop();
        WebKitOutput::stop();
        powerObserver.stop();
        saveAsDialogs.stop();
        notificationController.stop();
        wayland_screen_capture::shutdown();
        if (g_cefInitialized.load()) {
            stopX11EventSources();
            beginCEFShutdownOnMainThread();
        } else {
            gtk_main_quit();
        }
    });
}

ELECTROBUN_EXPORT void killApp() {
    // Deprecated - delegates to stopEventLoop for backward compatibility
    stopEventLoop();
}

ELECTROBUN_EXPORT void waitForShutdownComplete(int timeoutMs) {
    int waited = 0;
    while (!g_shutdownComplete.load() && waited < timeoutMs) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
        waited += 10;
    }
}

ELECTROBUN_EXPORT void forceExit(int code) {
#ifndef NO_APPINDICATOR
    images::TrayImage::shutdown();
#endif
    _exit(code);
}

// C signal handler for SIGINT/SIGTERM - writes to self-pipe (async-signal-safe)
static void linux_signal_writer(int sig) {
    int saved_errno = errno;
    write(g_signal_pipe[1], &sig, sizeof(sig));
    errno = saved_errno;
}

// GLib IO watch callback - reads from self-pipe and dispatches quit logic
static gboolean linux_signal_pipe_read(GIOChannel* source, GIOCondition condition, gpointer data) {
    int sig;
    if (read(g_signal_pipe[0], &sig, sizeof(sig)) != sizeof(sig)) {
        return G_SOURCE_CONTINUE;
    }

    if (sig == SIGINT) {
        g_sigint_count++;
        if (g_sigint_count == 1) {
            if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
                g_quitRequestedHandler();
            } else {
                stopEventLoop();
            }
        } else {
            // Second Ctrl+C: force kill entire process group
            kill(0, SIGKILL);
        }
    } else if (sig == SIGTERM) {
        if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
            g_quitRequestedHandler();
        } else {
            stopEventLoop();
        }
    }

    return G_SOURCE_CONTINUE;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSecret(
    uint32_t operation, const char* service, const char* account,
    uint8_t* data, uint32_t length, uint32_t* used) {
    return secrets::run(isEventLoopThread(), operation, service, account, data, length, used);
}

ELECTROBUN_EXPORT void setWebviewLifecycleHandler(lifecycle::Handler handler) {
    lifecycle::setHandler(handler);
}

ELECTROBUN_EXPORT void setQuitRequestedHandler(QuitRequestedHandler handler) {
    g_quitRequestedHandler = handler;

    // Set up signal handling via self-pipe + GLib IO watch.
    // This MUST be done here (not in startEventLoop) because bun's Worker sets up
    // its own SIGINT handler via process.on("SIGINT") before calling this function.
    // By installing our sigaction handler here, we override bun's handler.
    // bun's handler can't forward signals to the Worker when the main thread is
    // blocked in gtk_main(), so we handle signals ourselves.
    if (g_signal_pipe[0] == -1) {
        if (pipe(g_signal_pipe) == 0) {
            fcntl(g_signal_pipe[0], F_SETFL, O_NONBLOCK);
            fcntl(g_signal_pipe[1], F_SETFL, O_NONBLOCK);

            GIOChannel* channel = g_io_channel_unix_new(g_signal_pipe[0]);
            g_io_add_watch(channel, G_IO_IN, linux_signal_pipe_read, nullptr);
            g_io_channel_unref(channel);
        }
    }

    // Install our signal handlers, overriding bun's
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = linux_signal_writer;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    sigaction(SIGINT, &sa, nullptr);
    sigaction(SIGTERM, &sa, nullptr);
}

ELECTROBUN_EXPORT void shutdownApplication() {
    // Deprecated - use stopEventLoop() instead
    stopEventLoop();
}

void* createNSRectWrapper(double x, double y, double width, double height) {
    // TODO: Return appropriate rectangle structure
    return nullptr;
}


// Helper function to clean up webviews when a window is closed
void cleanupWebviewsForWindow(uint32_t windowId) {
    // Check if we're shutting down to avoid cleanup races
    if (g_shuttingDown.load()) {
        return;
    }
    
    // Prevent double cleanup for the same window
    static std::set<uint32_t> s_cleaningWindows;
    static std::mutex s_cleanupMutex;
    
    {
        std::lock_guard<std::mutex> cleanup_lock(s_cleanupMutex);
        if (s_cleaningWindows.count(windowId) > 0) {
            return;
        }
        s_cleaningWindows.insert(windowId);
    }
    
    // Find and remove the container
    std::shared_ptr<ContainerView> container;
    {
        std::lock_guard<std::mutex> lock(g_containersMutex);
        auto it = g_containers.find(windowId);
        if (it != g_containers.end()) {
            container = it->second;
            g_containers.erase(it);
        }
    }
    
    if (container) {
        // Clean up all webviews in this container
        for (auto& webview : container->abstractViews) {
            if (webview) {
                if (auto* page = dynamic_cast<WebKitWebViewImpl*>(webview.get())) {
                    page->focusRetired.store(true);
                    page->output.retire();
                }
                g_pendingResizeQueue.remove(webview.get());
            }
        }

        dispatch_sync_main_void([container]() {
            for (auto& webview : container->abstractViews) {
                if (auto* webKitView = dynamic_cast<WebKitWebViewImpl*>(webview.get())) {
                    webKitView->releasePartitionContextIfNeeded();
                }
            }
        });

        {
            std::lock_guard<std::mutex> lock(g_webviewMapMutex);
            for (auto& webview : container->abstractViews) {
                if (webview && !dynamic_cast<WGPUViewImpl*>(webview.get())) {
                    g_webviewMap.erase(webview->webviewId);
                }
            }
        }
        {
            std::lock_guard<std::mutex> lock(g_wgpuViewMapMutex);
            for (auto& webview : container->abstractViews) {
                if (webview && dynamic_cast<WGPUViewImpl*>(webview.get())) {
                    auto it = g_wgpuViewMap.find(webview->webviewId);
                    if (it != g_wgpuViewMap.end() &&
                        it->second.get() == webview.get()) {
                        g_wgpuViewMap.erase(it);
                    }
                }
            }
        }
    }
    
    // Mark cleanup as complete
    {
        std::lock_guard<std::mutex> cleanup_lock(s_cleanupMutex);
        s_cleaningWindows.erase(windowId);
    }
}

ELECTROBUN_EXPORT void closeWindow(void* window) {
    if (!window) return;
    
    // Check if we're shutting down
    if (g_shuttingDown.load()) {
        return;
    }
    
    // Prevent double-close for the same window pointer
    static std::set<void*> s_closingWindows;
    static std::mutex s_closeWindowMutex;
    
    {
        std::lock_guard<std::mutex> close_lock(s_closeWindowMutex);
        if (s_closingWindows.count(window) > 0) {
            return;
        }
        s_closingWindows.insert(window);
    }
    
    dispatch_sync_main_void([&]() {
        // Check if it's a GTK window first
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            
            // Find the container for this window to get the windowId and callback.
            // Hold a shared_ptr so the ContainerView stays alive through gtk_widget_destroy
            // (the "destroy" signal handler accesses it via raw pointer).
            uint32_t windowId = 0;
            WindowCloseCallback closeCallback = nullptr;
            std::shared_ptr<ContainerView> containerRef;
            {
                std::lock_guard<std::mutex> lock(g_containersMutex);
                for (auto& [id, container] : g_containers) {
                    if (container->window == gtkWindow) {
                        windowId = id;
                        closeCallback = container->closeCallback;
                        containerRef = container; // keep alive
                        break;
                    }
                }
            }
            
            windows::closing(GTK_WINDOW(gtkWindow));
            // Call the close callback before destroying the widget.
            if (closeCallback && windowId > 0) {
                closeCallback(windowId);
            }
            
            // gtk_widget_destroy fires the "destroy" signal synchronously.
            // containerRef keeps the ContainerView alive so the signal handler's
            // raw ContainerView* user_data is valid for the duration of the call.
            gtk_widget_destroy(gtkWindow);
        } else {
            // It's an X11 window
            X11Window* x11win = static_cast<X11Window*>(window);
            
            // Validate the X11 window pointer and check if it's still in our maps
            std::shared_ptr<X11Window> retained;
            uint32_t windowId = 0;
            {
                std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                for (auto& [id, win] : g_x11_windows) {
                    if (win.get() == x11win && x11win->display && x11win->window) {
                        retained = win;
                        windowId = id;
                        break;
                    }
                }
            }
            
            if (retained) {
                retained->events.stop();
                closingX11Window(*x11win);
                // Store callback and window info before any cleanup
                auto callback = x11win->closeCallback;
                auto display = x11win->display;
                auto x11_window = x11win->window;
                
                // Call the close callback BEFORE removing from maps.
                if (callback) {
                    callback(windowId);
                }

                // Shared-core callers normally remove child views from their
                // close callback. Also cover native adapters and abnormal window
                // teardown before destroying the X11 parent.
                removeCEFViewsForParentWindow(x11_window);
                removeWGPUViewsForParentWindow(x11_window);
                
                // Remove the X11 window from global maps.
                {
                    std::lock_guard<std::mutex> lock(g_x11WindowsMutex);
                    g_x11_window_to_id.erase(x11_window);
                    // The callback may already have reused the SDK id.
                    auto current = g_x11_windows.find(windowId);
                    if (current != g_x11_windows.end() && current->second == retained) {
                        for (auto it = g_x11_child_window_to_parent_id.begin(); it != g_x11_child_window_to_parent_id.end();) {
                            if (it->second == windowId) {
                                it = g_x11_child_window_to_parent_id.erase(it);
                            } else {
                                ++it;
                            }
                        }
                        g_x11_windows.erase(current);
                    }
                }
                
                XDestroyWindow(display, x11_window);
                XFlush(display);

                // The parent drops its connection after the X11 source stops.
                // Pending OSR and child teardown retain their own references.
            }
        }
    });
    
    // Mark close as complete
    {
        std::lock_guard<std::mutex> close_lock(s_closeWindowMutex);
        s_closingWindows.erase(window);
    }
}

ELECTROBUN_EXPORT void requestWindowClose(void* window) {
    if (!window || g_shuttingDown.load()) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            gtk_window_close(GTK_WINDOW(window));
            return;
        }

        X11Window* x11win = static_cast<X11Window*>(window);
        if (!x11win->display || !x11win->window) return;

        Atom wmProtocols = XInternAtom(x11win->display, "WM_PROTOCOLS", False);
        Atom wmDelete = XInternAtom(x11win->display, "WM_DELETE_WINDOW", False);
        XEvent event = {};
        event.xclient.type = ClientMessage;
        event.xclient.window = x11win->window;
        event.xclient.message_type = wmProtocols;
        event.xclient.format = 32;
        event.xclient.data.l[0] = wmDelete;
        event.xclient.data.l[1] = CurrentTime;
        XSendEvent(x11win->display, x11win->window, False, NoEventMask, &event);
        XFlush(x11win->display);
    });
}

ELECTROBUN_EXPORT void minimizeWindow(void* window) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_iconify(GTK_WINDOW(gtkWindow));
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                XIconifyWindow(x11win->display, x11win->window, DefaultScreen(x11win->display));
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT void restoreWindow(void* window) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_deiconify(GTK_WINDOW(gtkWindow));
                gtk_window_present(GTK_WINDOW(gtkWindow));
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                // First, map the window
                XMapWindow(x11win->display, x11win->window);
                
                // Send a client message to change the WM_STATE from IconicState to NormalState
                XEvent event;
                memset(&event, 0, sizeof(event));
                event.type = ClientMessage;
                event.xclient.window = x11win->window;
                event.xclient.message_type = XInternAtom(x11win->display, "WM_CHANGE_STATE", False);
                event.xclient.format = 32;
                event.xclient.data.l[0] = 1; // NormalState
                
                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                          SubstructureNotifyMask | SubstructureRedirectMask, &event);
                
                // Also use _NET_WM_STATE to ensure the window is not minimized
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom wmStateHidden = XInternAtom(x11win->display, "_NET_WM_STATE_HIDDEN", False);
                
                XEvent xev;
                memset(&xev, 0, sizeof(xev));
                xev.type = ClientMessage;
                xev.xclient.window = x11win->window;
                xev.xclient.message_type = wmState;
                xev.xclient.format = 32;
                xev.xclient.data.l[0] = 0; // _NET_WM_STATE_REMOVE
                xev.xclient.data.l[1] = wmStateHidden;
                xev.xclient.data.l[2] = 0;
                
                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                          SubstructureRedirectMask | SubstructureNotifyMask, &xev);

                // _NET_WM_STATE_HIDDEN is WM-owned (EWMH), so the removal
                // above is only advisory; EWMH WMs (Mutter included)
                // de-iconify on _NET_ACTIVE_WINDOW. Source indication 2
                // (pager) bypasses focus-stealing prevention for this
                // explicit restore.
                XEvent activate;
                memset(&activate, 0, sizeof(activate));
                activate.type = ClientMessage;
                activate.xclient.window = x11win->window;
                activate.xclient.message_type =
                    XInternAtom(x11win->display, "_NET_ACTIVE_WINDOW", False);
                activate.xclient.format = 32;
                activate.xclient.data.l[0] = 2;
                activate.xclient.data.l[1] = CurrentTime;
                activate.xclient.data.l[2] = 0;
                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                          SubstructureRedirectMask | SubstructureNotifyMask, &activate);

                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT bool isWindowMinimized(void* window) {
    if (!window) return false;

    bool result = false;
    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                GdkWindow* gdkWindow = gtk_widget_get_window(gtkWindow);
                if (gdkWindow) {
                    GdkWindowState state = gdk_window_get_state(gdkWindow);
                    result = (state & GDK_WINDOW_STATE_ICONIFIED) != 0;
                }
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "WM_STATE", True);
                if (wmState != None) {
                    Atom actualType;
                    int actualFormat;
                    unsigned long nItems, bytesAfter;
                    unsigned char* propData = nullptr;

                    if (XGetWindowProperty(x11win->display, x11win->window, wmState,
                            0, 2, False, wmState, &actualType, &actualFormat,
                            &nItems, &bytesAfter, &propData) == Success && propData) {
                        // WM_STATE first element: WithdrawnState=0, NormalState=1, IconicState=3
                        if (nItems > 0) {
                            result = (propData[0] == 3); // IconicState
                        }
                        XFree(propData);
                    }
                    
                    // Also check _NET_WM_STATE_HIDDEN as a fallback
                    if (!result) {
                        Atom netWmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                        Atom netWmStateHidden = XInternAtom(x11win->display, "_NET_WM_STATE_HIDDEN", False);
                        
                        if (netWmState != None) {
                            Atom actualType2;
                            int actualFormat2;
                            unsigned long nItems2, bytesAfter2;
                            unsigned char* propData2 = nullptr;
                            
                            if (XGetWindowProperty(x11win->display, x11win->window, netWmState,
                                    0, 1024, False, XA_ATOM, &actualType2, &actualFormat2,
                                    &nItems2, &bytesAfter2, &propData2) == Success && propData2) {
                                Atom* atoms = (Atom*)propData2;
                                for (unsigned long i = 0; i < nItems2; i++) {
                                    if (atoms[i] == netWmStateHidden) {
                                        result = true;
                                        break;
                                    }
                                }
                                XFree(propData2);
                            }
                        }
                    }
                }
            }
        }
    });
    return result;
}

ELECTROBUN_EXPORT void maximizeWindow(void* window) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_maximize(GTK_WINDOW(gtkWindow));
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom maxH = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_HORZ", False);
                Atom maxV = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_VERT", False);

                XEvent xev = {};
                xev.type = ClientMessage;
                xev.xclient.window = x11win->window;
                xev.xclient.message_type = wmState;
                xev.xclient.format = 32;
                xev.xclient.data.l[0] = 1; // _NET_WM_STATE_ADD
                xev.xclient.data.l[1] = maxH;
                xev.xclient.data.l[2] = maxV;
                xev.xclient.data.l[3] = 0;

                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                    SubstructureRedirectMask | SubstructureNotifyMask, &xev);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT void unmaximizeWindow(void* window) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_unmaximize(GTK_WINDOW(gtkWindow));
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom maxH = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_HORZ", False);
                Atom maxV = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_VERT", False);

                XEvent xev = {};
                xev.type = ClientMessage;
                xev.xclient.window = x11win->window;
                xev.xclient.message_type = wmState;
                xev.xclient.format = 32;
                xev.xclient.data.l[0] = 0; // _NET_WM_STATE_REMOVE
                xev.xclient.data.l[1] = maxH;
                xev.xclient.data.l[2] = maxV;
                xev.xclient.data.l[3] = 0;

                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                    SubstructureRedirectMask | SubstructureNotifyMask, &xev);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT bool isWindowMaximized(void* window) {
    if (!window) return false;

    bool result = false;
    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                result = gtk_window_is_maximized(GTK_WINDOW(gtkWindow));
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom maxH = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_HORZ", False);
                Atom maxV = XInternAtom(x11win->display, "_NET_WM_STATE_MAXIMIZED_VERT", False);

                Atom actualType;
                int actualFormat;
                unsigned long nItems, bytesAfter;
                unsigned char* propData = nullptr;

                if (XGetWindowProperty(x11win->display, x11win->window, wmState,
                        0, (~0L), False, XA_ATOM, &actualType, &actualFormat,
                        &nItems, &bytesAfter, &propData) == Success && propData) {
                    Atom* atoms = reinterpret_cast<Atom*>(propData);
                    bool hasMaxH = false, hasMaxV = false;
                    for (unsigned long i = 0; i < nItems; i++) {
                        if (atoms[i] == maxH) hasMaxH = true;
                        if (atoms[i] == maxV) hasMaxV = true;
                    }
                    result = hasMaxH && hasMaxV;
                    XFree(propData);
                }
            }
        }
    });
    return result;
}

ELECTROBUN_EXPORT void setWindowFullScreen(void* window, bool fullScreen) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                if (fullScreen) {
                    gtk_window_fullscreen(GTK_WINDOW(gtkWindow));
                } else {
                    gtk_window_unfullscreen(GTK_WINDOW(gtkWindow));
                }
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom fullscreenAtom = XInternAtom(x11win->display, "_NET_WM_STATE_FULLSCREEN", False);

                XEvent xev = {};
                xev.type = ClientMessage;
                xev.xclient.window = x11win->window;
                xev.xclient.message_type = wmState;
                xev.xclient.format = 32;
                xev.xclient.data.l[0] = fullScreen ? 1 : 0; // _NET_WM_STATE_ADD or REMOVE
                xev.xclient.data.l[1] = fullscreenAtom;
                xev.xclient.data.l[2] = 0;
                xev.xclient.data.l[3] = 0;

                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                    SubstructureRedirectMask | SubstructureNotifyMask, &xev);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT bool isWindowFullScreen(void* window) {
    if (!window) return false;

    bool result = false;
    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                GdkWindow* gdkWindow = gtk_widget_get_window(gtkWindow);
                if (gdkWindow) {
                    GdkWindowState state = gdk_window_get_state(gdkWindow);
                    result = (state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
                }
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom fullscreenAtom = XInternAtom(x11win->display, "_NET_WM_STATE_FULLSCREEN", False);

                Atom actualType;
                int actualFormat;
                unsigned long nItems, bytesAfter;
                unsigned char* propData = nullptr;

                if (XGetWindowProperty(x11win->display, x11win->window, wmState,
                        0, (~0L), False, XA_ATOM, &actualType, &actualFormat,
                        &nItems, &bytesAfter, &propData) == Success && propData) {
                    Atom* atoms = reinterpret_cast<Atom*>(propData);
                    for (unsigned long i = 0; i < nItems; i++) {
                        if (atoms[i] == fullscreenAtom) {
                            result = true;
                            break;
                        }
                    }
                    XFree(propData);
                }
            }
        }
    });
    return result;
}

ELECTROBUN_EXPORT void setWindowAlwaysOnTop(void* window, bool alwaysOnTop) {
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_set_keep_above(GTK_WINDOW(gtkWindow), alwaysOnTop ? TRUE : FALSE);
                // Focus the window when setting always on top to ensure visibility
                if (alwaysOnTop) {
                    gtk_window_present(GTK_WINDOW(gtkWindow));
                }
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom aboveAtom = XInternAtom(x11win->display, "_NET_WM_STATE_ABOVE", False);

                XEvent xev = {};
                xev.type = ClientMessage;
                xev.xclient.window = x11win->window;
                xev.xclient.message_type = wmState;
                xev.xclient.format = 32;
                xev.xclient.data.l[0] = alwaysOnTop ? 1 : 0; // _NET_WM_STATE_ADD or REMOVE
                xev.xclient.data.l[1] = aboveAtom;
                xev.xclient.data.l[2] = 0;
                xev.xclient.data.l[3] = 0;

                XSendEvent(x11win->display, DefaultRootWindow(x11win->display), False,
                    SubstructureRedirectMask | SubstructureNotifyMask, &xev);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT bool isWindowAlwaysOnTop(void* window) {
    if (!window) return false;

    bool result = false;
    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                GdkWindow* gdkWindow = gtk_widget_get_window(gtkWindow);
                if (gdkWindow) {
                    GdkWindowState state = gdk_window_get_state(gdkWindow);
                    result = (state & GDK_WINDOW_STATE_ABOVE) != 0;
                }
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                Atom wmState = XInternAtom(x11win->display, "_NET_WM_STATE", False);
                Atom aboveAtom = XInternAtom(x11win->display, "_NET_WM_STATE_ABOVE", False);

                Atom actualType;
                int actualFormat;
                unsigned long nItems, bytesAfter;
                unsigned char* propData = nullptr;

                if (XGetWindowProperty(x11win->display, x11win->window, wmState,
                        0, (~0L), False, XA_ATOM, &actualType, &actualFormat,
                        &nItems, &bytesAfter, &propData) == Success && propData) {
                    Atom* atoms = reinterpret_cast<Atom*>(propData);
                    for (unsigned long i = 0; i < nItems; i++) {
                        if (atoms[i] == aboveAtom) {
                            result = true;
                            break;
                        }
                    }
                    XFree(propData);
                }
            }
        }
    });
    return result;
}

ELECTROBUN_EXPORT void setWindowVisibleOnAllWorkspaces(void* window, bool visible) {
    // Not applicable on Linux - no-op
}

ELECTROBUN_EXPORT bool isWindowVisibleOnAllWorkspaces(void* window) {
    // Not applicable on Linux
    return false;
}

ELECTROBUN_EXPORT void setWindowPosition(void* window, double x, double y) {
    if (!window) return;

    dispatch_sync_main_void([=]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_move(GTK_WINDOW(gtkWindow), (int)x, (int)y);
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                // Set window position, accounting for window manager
                XMoveWindow(x11win->display, x11win->window, (int)x, (int)y);
                x11win->requestPosition(x, y);
                
                // Also send a ConfigureRequest event to ensure window manager compliance
                XEvent event;
                memset(&event, 0, sizeof(event));
                event.xconfigure.type = ConfigureNotify;
                event.xconfigure.window = x11win->window;
                event.xconfigure.x = (int)x;
                event.xconfigure.y = (int)y;
                XSendEvent(x11win->display, x11win->window, False, StructureNotifyMask, &event);
                
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT void centerWindow(void* window) {
    if (!window) return;

    dispatch_sync_main_void([=]() {
        GdkDisplay* gdkDisplay = gdk_display_get_default();
        if (!gdkDisplay) return;
        GdkMonitor* monitor = gdk_display_get_primary_monitor(gdkDisplay);
        if (!monitor && gdk_display_get_n_monitors(gdkDisplay) > 0) {
            monitor = gdk_display_get_monitor(gdkDisplay, 0);
        }
        if (!monitor) return;

        GdkRectangle workarea{};
        gdk_monitor_get_workarea(monitor, &workarea);

        if (!usesGtkWindow(window)) {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (!x11win || !x11win->display || !x11win->window) return;
            XWindowAttributes attributes{};
            if (!XGetWindowAttributes(x11win->display, x11win->window, &attributes)) return;
            const int x = workarea.x + std::max(0, (workarea.width - attributes.width) / 2);
            const int y = workarea.y + std::max(0, (workarea.height - attributes.height) / 2);
            XMoveWindow(x11win->display, x11win->window, x, y);
            x11win->requestPosition(x, y);
            XFlush(x11win->display);
            return;
        }

        if (GTK_IS_WINDOW(window)) {
            int width = 0;
            int height = 0;
            gtk_window_get_size(GTK_WINDOW(window), &width, &height);
            const int x = workarea.x + std::max(0, (workarea.width - width) / 2);
            const int y = workarea.y + std::max(0, (workarea.height - height) / 2);
            gtk_window_move(GTK_WINDOW(window), x, y);
        }
    });
}

ELECTROBUN_EXPORT void setWindowButtonPosition(void* window, double x, double y) {
    (void)window;
    (void)x;
    (void)y;
    // Not applicable on Linux - no-op
}

ELECTROBUN_EXPORT void getWindowButtonPosition(void* window, double* x, double* y) {
    (void)window;
    if (x) *x = 0;
    if (y) *y = 0;
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowContentLimits(
        void* raw, uint32_t id, double minW, double minH, double maxW, double maxH) {
    for (double n : {minW, minH, maxW, maxH})
        if (!std::isfinite(n) || n < 0 || n > 1000000) return 5;
    if ((maxW && minW > maxW) || (maxH && minH > maxH)) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    using windows::Limits;
    const Limits limits{Limits::pixels(minW), Limits::pixels(minH),
                        Limits::pixels(maxW), Limits::pixels(maxH)};
    return dispatch_sync_main([=]() -> uint32_t {
        auto window = ManagedLinuxWindow::lookup(raw, id);
        if (window.gtk) {
            limits.apply(window.gtk);
            return 0;
        }
        auto& x = window.x11;
        if (!x) return 6;
        if (limits.minWidth > 65535 || limits.minHeight > 65535) return 1;
        auto policy = x->policy;
        policy.limits = limits;
        if (!policy.apply(x->display, x->window)) return 4;
        x->policy = policy;
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowResizable(void* raw, uint32_t id, bool enabled) {
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    return dispatch_sync_main([=]() -> uint32_t {
        auto window = ManagedLinuxWindow::lookup(raw, id);
        if (window.gtk) {
            gtk_window_set_resizable(window.gtk, enabled);
            return 0;
        }
        auto& x = window.x11;
        if (!x) return 6;
        auto policy = x->policy;
        policy.resizable = enabled;
        if (!policy.apply(x->display, x->window)) return 4;
        x->policy = policy;
        return 0;
    });
}

ELECTROBUN_EXPORT uint32_t electrobunNativeSetWindowParent(
        void* childPtr, uint32_t childId, void* parentPtr, uint32_t parentId, bool modal) {
    if ((!parentPtr && (parentId || modal)) || (parentPtr && (!parentId || parentId == childId)))
        return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 6;
    return dispatch_sync_main([=]() -> uint32_t {
        auto child = ManagedLinuxWindow::lookup(childPtr, childId);
        auto parent = ManagedLinuxWindow::lookup(parentPtr, parentId);
        if (child.gtk && (!parentPtr || parent.gtk)) {
            windows::setParent(child.gtk, parent.gtk, modal);
            return 0;
        }
        if (child.x11 && (!parentPtr || parent.x11)) {
            return child.x11->policy.setParent(child.x11->display, child.x11->window,
                                                parent.x11 ? parent.x11->window : None, modal);
        }
        return 6;
    });
}

ELECTROBUN_EXPORT void setWindowSize(void* window, double width, double height) {
    if (!window) return;

    dispatch_sync_main_void([=]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_resize(GTK_WINDOW(gtkWindow), (int)width, (int)height);
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                int w = static_cast<int>(width), h = static_cast<int>(height);
                x11win->policy.constrain(x11win->display, x11win->window, w, h);
                XResizeWindow(x11win->display, x11win->window, w, h);
                x11win->requestSize(w, h);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT void setWindowFrame(void* window, double x, double y, double width, double height) {
    if (!window) return;

    dispatch_sync_main_void([=]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gtk_window_move(GTK_WINDOW(gtkWindow), (int)x, (int)y);
                gtk_window_resize(GTK_WINDOW(gtkWindow), (int)width, (int)height);
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                int w = static_cast<int>(width), h = static_cast<int>(height);
                x11win->policy.constrain(x11win->display, x11win->window, w, h);
                XMoveResizeWindow(x11win->display, x11win->window, (int)x, (int)y, w, h);
                x11win->requestPosition(x, y);
                x11win->requestSize(w, h);
                XFlush(x11win->display);
            }
        }
    });
}

ELECTROBUN_EXPORT void getWindowFrame(void* window, double* outX, double* outY, double* outWidth, double* outHeight) {
    if (!window) {
        *outX = 0;
        *outY = 0;
        *outWidth = 0;
        *outHeight = 0;
        return;
    }

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                gint wx, wy, ww, wh;
                gtk_window_get_position(GTK_WINDOW(gtkWindow), &wx, &wy);
                gtk_window_get_size(GTK_WINDOW(gtkWindow), &ww, &wh);
                *outX = (double)wx;
                *outY = (double)wy;
                *outWidth = (double)ww;
                *outHeight = (double)wh;
            }
        } else {
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                XWindowAttributes attrs;
                if (XGetWindowAttributes(x11win->display, x11win->window, &attrs)) {
                    // Get the absolute position of the window
                    int abs_x = 0, abs_y = 0;
                    Window child;
                    
                    // Translate from window coordinates (0,0) to root window coordinates
                    XTranslateCoordinates(x11win->display, x11win->window,
                        DefaultRootWindow(x11win->display), 
                        0, 0, &abs_x, &abs_y, &child);
                    
                    // For windows with decorations, we need to get the frame extents
                    Atom actualType;
                    int actualFormat;
                    unsigned long nItems, bytesAfter;
                    unsigned char* data = nullptr;
                    
                    Atom frameExtents = XInternAtom(x11win->display, "_NET_FRAME_EXTENTS", False);
                    if (frameExtents != None) {
                        if (XGetWindowProperty(x11win->display, x11win->window, frameExtents,
                                             0, 4, False, XA_CARDINAL,
                                             &actualType, &actualFormat, &nItems, &bytesAfter,
                                             &data) == Success && data) {
                            if (nItems == 4 && actualFormat == 32) {
                                long* extents = (long*)data;
                                // Adjust position by left and top frame extents
                                abs_x -= extents[0]; // left
                                abs_y -= extents[2]; // top
                            }
                            XFree(data);
                        }
                    }
                    
                    *outX = (double)abs_x;
                    *outY = (double)abs_y;
                    *outWidth = (double)attrs.width;
                    *outHeight = (double)attrs.height;
                    const auto& requested = x11win->requestedGeometry;
                    if (requested.hasPosition) {
                        *outX = requested.x;
                        *outY = requested.y;
                    }
                    if (requested.hasSize) {
                        *outWidth = requested.width;
                        *outHeight = requested.height;
                    }
                } else {
                    *outX = 0;
                    *outY = 0;
                    *outWidth = 0;
                    *outHeight = 0;
                }
            }
        }
    });
}

ELECTROBUN_EXPORT void getWindowContentSize(void* window, double* outWidth, double* outHeight) {
    if (!outWidth || !outHeight) return;
    *outWidth = 0;
    *outHeight = 0;
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            auto* widget = static_cast<GtkWidget*>(window);
            if (!GTK_IS_WINDOW(widget)) return;
            gint w = 0, h = 0;
            gtk_window_get_size(GTK_WINDOW(widget), &w, &h);
            *outWidth = w;
            *outHeight = h;
            return;
        }
        auto* x11 = static_cast<X11Window*>(window);
        XWindowAttributes attrs{};
        if (x11->display && x11->window && XGetWindowAttributes(x11->display, x11->window, &attrs)) {
            *outWidth = attrs.width;
            *outHeight = attrs.height;
        }
    });
}

// Return the drawable client area's screen-space origin. Unlike
// getWindowFrame(), this intentionally excludes window-manager decorations so
// screen-space pointer coordinates can be translated into content coordinates.
ELECTROBUN_EXPORT void getWindowContentOrigin(void* window, double* outX, double* outY) {
    if (!outX || !outY) return;

    *outX = 0;
    *outY = 0;
    if (!window) return;

    dispatch_sync_main_void([&]() {
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (!GTK_IS_WINDOW(gtkWindow)) return;

            GdkWindow* contentWindow = gtk_widget_get_window(gtkWindow);
            if (contentWindow) {
                gint contentX = 0;
                gint contentY = 0;
                gdk_window_get_origin(contentWindow, &contentX, &contentY);
                *outX = static_cast<double>(contentX);
                *outY = static_cast<double>(contentY);
                return;
            }

            // A not-yet-realized GTK window has no client GdkWindow. Preserve
            // the best available position until it is realized.
            gint windowX = 0;
            gint windowY = 0;
            gtk_window_get_position(GTK_WINDOW(gtkWindow), &windowX, &windowY);
            *outX = static_cast<double>(windowX);
            *outY = static_cast<double>(windowY);
            return;
        }

        X11Window* x11win = static_cast<X11Window*>(window);
        if (!x11win || !x11win->display || !x11win->window) return;

        int contentX = 0;
        int contentY = 0;
        Window child = None;
        if (XTranslateCoordinates(
                x11win->display,
                x11win->window,
                DefaultRootWindow(x11win->display),
                0,
                0,
                &contentX,
                &contentY,
                &child)) {
            *outX = static_cast<double>(contentX);
            *outY = static_cast<double>(contentY);
        }
    });
}

ELECTROBUN_EXPORT void getWindowPosition(void* window, double* outX, double* outY) {
    double width, height;
    getWindowFrame(window, outX, outY, &width, &height);
}

ELECTROBUN_EXPORT void getWindowSize(void* window, double* outWidth, double* outHeight) {
    double x, y;
    getWindowFrame(window, &x, &y, outWidth, outHeight);
}

ELECTROBUN_EXPORT void setWindowIcon(void* window, const char* iconPath) {
    if (!window || !iconPath) return;

    dispatch_sync_main_void([=]() {
        std::string actualPath(iconPath);
        
        // Handle views:// protocol
        if (actualPath.substr(0, 8) == "views://") {
            std::string viewPath = normalizeViewsRelativePath(actualPath);
            
            // Try to load from ASAR archive first if available
            if (g_asarArchive) {
                size_t fileSize = 0;
                const uint8_t* fileData = nullptr;
                
                // Protect ASAR read operations with mutex
                {
                    std::lock_guard<std::mutex> lock(g_asarReadMutex);
                    fileData = asar_read_file(g_asarArchive, 
                        ("views/" + viewPath).c_str(), &fileSize);
                }
                
                if (fileData && fileSize > 0) {
                    // Create pixbuf from memory
                    GError* error = nullptr;
                    GdkPixbufLoader* loader = gdk_pixbuf_loader_new();
                    
                    if (gdk_pixbuf_loader_write(loader, fileData, fileSize, &error)) {
                        gdk_pixbuf_loader_close(loader, nullptr);
                        GdkPixbuf* pixbuf = gdk_pixbuf_loader_get_pixbuf(loader);
                        
                        if (pixbuf) {
                            g_object_ref(pixbuf); // Keep a reference
                            
                            if (usesGtkWindow(window)) {
                                gtk_window_set_icon(GTK_WINDOW(window), pixbuf);
                            } else {
                                // Handle X11 window icon setting (moved to separate function)
                                setX11WindowIcon(static_cast<X11Window*>(window), pixbuf);
                            }
                            
                            g_object_unref(pixbuf);
                        }
                    }
                    
                    g_object_unref(loader);
                    
                    // Free ASAR buffer with mutex protection
                    {
                        std::lock_guard<std::mutex> lock(g_asarReadMutex);
                        asar_free_buffer(fileData, fileSize);
                    }
                    
                    if (error) g_error_free(error);
                    return;
                }
            }
            
            // Fallback to file system
            actualPath = "Resources/app/views/" + viewPath;
        }
        
        if (usesGtkWindow(window)) {
            GtkWidget* gtkWindow = static_cast<GtkWidget*>(window);
            if (GTK_IS_WINDOW(gtkWindow)) {
                GError* error = nullptr;
                
                // Load icon from file
                GdkPixbuf* pixbuf = gdk_pixbuf_new_from_file(actualPath.c_str(), &error);
                if (pixbuf) {
                    gtk_window_set_icon(GTK_WINDOW(gtkWindow), pixbuf);
                    g_object_unref(pixbuf);
                } else {
                    fprintf(stderr, "Failed to load icon from %s: %s\n", actualPath.c_str(), 
                            error ? error->message : "Unknown error");
                    if (error) g_error_free(error);
                }
            }
        } else {
            // For X11/CEF windows
            X11Window* x11win = static_cast<X11Window*>(window);
            if (x11win && x11win->display && x11win->window) {
                GError* error = nullptr;
                GdkPixbuf* pixbuf = gdk_pixbuf_new_from_file(actualPath.c_str(), &error);
                
                if (pixbuf) {
                    setX11WindowIcon(x11win, pixbuf);
                    g_object_unref(pixbuf);
                } else {
                    fprintf(stderr, "Failed to load icon from %s: %s\n", actualPath.c_str(), 
                            error ? error->message : "Unknown error");
                    if (error) g_error_free(error);
                }
            }
        }
    });
}

/*
 * =============================================================================
 * GLOBAL KEYBOARD SHORTCUTS
 * =============================================================================
 */

using GlobalShortcutCallback = electrobun::shortcuts::Controller::Callback;

ELECTROBUN_EXPORT void setGlobalShortcutCallback(GlobalShortcutCallback callback) {
    shortcutController.listen(callback);
}

ELECTROBUN_EXPORT bool registerGlobalShortcut(const char* accelerator) {
    return shortcutController.add(accelerator);
}

ELECTROBUN_EXPORT bool unregisterGlobalShortcut(const char* accelerator) {
    return shortcutController.remove(accelerator);
}

ELECTROBUN_EXPORT void unregisterAllGlobalShortcuts() {
    shortcutController.clear();
}

ELECTROBUN_EXPORT bool isGlobalShortcutRegistered(const char* accelerator) {
    return shortcutController.contains(accelerator);
}

/*
 * =============================================================================
 * SCREEN API
 * =============================================================================
 */

ELECTROBUN_EXPORT const char* getAllDisplays() {
    waitForGTKInit();
    return dispatch_sync_main([]() -> const char* {
        return strdup(screens::json(gdk_display_get_default()).c_str());
    });
}

ELECTROBUN_EXPORT const char* getPrimaryDisplay() {
    waitForGTKInit();
    return dispatch_sync_main([]() -> const char* {
        return strdup(screens::json(gdk_display_get_default(), true).c_str());
    });
}

ELECTROBUN_EXPORT void freeDisplayJSON(const char* json) {
    free(const_cast<char*>(json));
}

ELECTROBUN_EXPORT uint32_t getPowerState(uint32_t* available, uint32_t* flags, uint32_t* percent) {
    if (!available || !flags || !percent) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        return g_eventLoopStopping.load() ? 9 : powerObserver.get(available, flags, percent);
    });
}

ELECTROBUN_EXPORT uint32_t setPowerEventHandler(power::Handler handler) {
    if (g_eventLoopStopping.load()) return handler ? 9 : 0;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return handler ? 1 : 0;
    return dispatch_sync_main([handler]() -> uint32_t {
        if (g_eventLoopStopping.load()) return handler ? 9 : 0;
        return powerObserver.set(handler);
    });
}

ELECTROBUN_EXPORT uint32_t acquireSleepInhibitor(uint32_t kind, const char* reason, uint64_t* handle) {
    if (g_eventLoopStopping.load()) return 9;
    return power::acquire(kind, reason, handle);
}

ELECTROBUN_EXPORT uint32_t releaseSleepInhibitor(uint64_t handle) {
    return power::release(handle);
}

ELECTROBUN_EXPORT uint32_t getSystemAppearance(uint32_t* available, uint32_t* flags, uint32_t* accentRGBA) {
    if (!available || !flags || !accentRGBA) return 5;
    if (g_eventLoopStopping.load()) return 9;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return 1;
    return dispatch_sync_main([=]() -> uint32_t {
        if (g_eventLoopStopping.load()) return 9;
        return appearanceObserver.get(available, flags, accentRGBA);
    });
}

ELECTROBUN_EXPORT uint32_t setSystemAppearanceChangeHandler(appearance::Handler handler) {
    if (g_eventLoopStopping.load()) return handler ? 9 : 0;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return handler ? 1 : 0;
    return dispatch_sync_main([handler]() -> uint32_t {
        if (g_eventLoopStopping.load()) return handler ? 9 : 0;
        return appearanceObserver.set(handler);
    });
}

ELECTROBUN_EXPORT uint32_t setDisplayChangeHandler(screens::Observer::Wake wake) {
    if (g_eventLoopStopping.load()) return wake ? 9 : 0;
    if (g_eventLoopThreadId.load() == std::thread::id{}) return wake ? 1 : 0;
    return dispatch_sync_main([wake]() -> uint32_t {
        if (g_eventLoopStopping.load()) return wake ? 9 : 0;
        const auto status = displayObserver.set(wake ? deliverDisplayChange : nullptr);
        if (!status) displayWake = wake;
        return status;
    });
}

// Get current cursor position as JSON: {"x": 123, "y": 456}
ELECTROBUN_EXPORT const char* getCursorScreenPoint() {
    static thread_local std::string resultStorage;

    resultStorage = dispatch_sync_main([&]() -> std::string {
        if (wayland_screen_capture::isWaylandSession()) {
            double portalX = 0;
            double portalY = 0;
            if (wayland_screen_capture::getCursorScreenPoint(
                    &portalX, &portalY)) {
                std::ostringstream result;
                result << "{\"x\":" << portalX << ",\"y\":" << portalY << "}";
                return result.str();
            }
        }

        GdkDisplay* display = gdk_display_get_default();
        if (!display) {
            return "{\"x\":0,\"y\":0}";
        }

        GdkSeat* seat = gdk_display_get_default_seat(display);
        if (!seat) {
            return "{\"x\":0,\"y\":0}";
        }

        GdkDevice* pointer = gdk_seat_get_pointer(seat);
        if (!pointer) {
            return "{\"x\":0,\"y\":0}";
        }

        int x = 0;
        int y = 0;
        gdk_device_get_position(pointer, NULL, &x, &y);

        std::ostringstream result;
        result << "{\"x\":" << x << ",\"y\":" << y << "}";
        return result.str();
    });

    return resultStorage.c_str();
}

ELECTROBUN_EXPORT bool captureScreenRegion(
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

    const uint64_t logicalWidth = static_cast<uint64_t>(width);
    const uint64_t logicalHeight = static_cast<uint64_t>(height);
    if (logicalWidth > std::numeric_limits<uint64_t>::max() / logicalHeight) {
        return false;
    }
    const uint64_t logicalPixels = logicalWidth * logicalHeight;
    if (logicalPixels > std::numeric_limits<uint64_t>::max() / 4) {
        return false;
    }
    const uint64_t requiredOutputBytes = logicalPixels * 4;
    if (out_len != requiredOutputBytes ||
        requiredOutputBytes > std::numeric_limits<size_t>::max() ||
        width > static_cast<uint32_t>(G_MAXINT) ||
        height > static_cast<uint32_t>(G_MAXINT)) {
        return false;
    }

    // Keep the conversion well-defined even for hostile FFI inputs. Screen
    // coordinates ultimately have gint-sized GDK bounds; use int64_t while
    // validating before narrowing them for the GDK call.
    const long double roundedX = std::round(static_cast<long double>(x));
    const long double roundedY = std::round(static_cast<long double>(y));
    if (roundedX < static_cast<long double>(std::numeric_limits<int64_t>::min()) ||
        roundedX > static_cast<long double>(std::numeric_limits<int64_t>::max()) ||
        roundedY < static_cast<long double>(std::numeric_limits<int64_t>::min()) ||
        roundedY > static_cast<long double>(std::numeric_limits<int64_t>::max())) {
        return false;
    }
    const int64_t requestedLeft = static_cast<int64_t>(roundedX);
    const int64_t requestedTop = static_cast<int64_t>(roundedY);

    return dispatch_sync_main([=]() -> bool {
        if (wayland_screen_capture::isWaylandSession()) {
            return wayland_screen_capture::captureRegion(
                static_cast<double>(requestedLeft),
                static_cast<double>(requestedTop),
                width,
                height,
                out_rgba,
                out_len);
        }

        GdkDisplay* display = gdk_display_get_default();
        if (!display || !GDK_IS_X11_DISPLAY(display)) {
            // GTK is intentionally initialized with GDK_BACKEND=x11. Do not
            // pretend capture succeeded if that contract ever changes (for
            // example, on a native Wayland backend without portal capture).
            return false;
        }

        GdkWindow* root = gdk_get_default_root_window();
        if (!root || gdk_window_is_destroyed(root)) {
            return false;
        }

        const int rootWidth = gdk_window_get_width(root);
        const int rootHeight = gdk_window_get_height(root);
        if (rootWidth <= 0 || rootHeight <= 0) {
            return false;
        }

        const int64_t requestedWidth = static_cast<int64_t>(width);
        const int64_t requestedHeight = static_cast<int64_t>(height);
        // Screen.getCursorScreenPoint(), display bounds, and GDK's root
        // drawable share this coordinate space. Negative/clipped XRandR CRTC
        // coordinates are outside the drawable and therefore fail cleanly.
        if (requestedLeft < 0 || requestedTop < 0 ||
            requestedLeft > rootWidth || requestedTop > rootHeight ||
            requestedWidth > static_cast<int64_t>(rootWidth) - requestedLeft ||
            requestedHeight > static_cast<int64_t>(rootHeight) - requestedTop) {
            return false;
        }

        GdkPixbuf* pixbuf = gdk_pixbuf_get_from_window(
            root,
            static_cast<int>(requestedLeft),
            static_cast<int>(requestedTop),
            static_cast<int>(width),
            static_cast<int>(height));
        if (!pixbuf) {
            return false;
        }

        const int pixbufWidth = gdk_pixbuf_get_width(pixbuf);
        const int pixbufHeight = gdk_pixbuf_get_height(pixbuf);
        const int channels = gdk_pixbuf_get_n_channels(pixbuf);
        const int rowstride = gdk_pixbuf_get_rowstride(pixbuf);
        const bool validFormat =
            gdk_pixbuf_get_colorspace(pixbuf) == GDK_COLORSPACE_RGB &&
            gdk_pixbuf_get_bits_per_sample(pixbuf) == 8 &&
            channels >= 3 &&
            pixbufWidth > 0 && pixbufHeight > 0 &&
            pixbufWidth % static_cast<int>(width) == 0 &&
            pixbufHeight % static_cast<int>(height) == 0;
        if (!validFormat) {
            g_object_unref(pixbuf);
            return false;
        }

        const int scaleX = pixbufWidth / static_cast<int>(width);
        const int scaleY = pixbufHeight / static_cast<int>(height);
        if (scaleX <= 0 || scaleX != scaleY) {
            g_object_unref(pixbuf);
            return false;
        }

        const uint64_t packedRowBytes =
            static_cast<uint64_t>(pixbufWidth) * static_cast<uint64_t>(channels);
        if (rowstride <= 0 || static_cast<uint64_t>(rowstride) < packedRowBytes) {
            g_object_unref(pixbuf);
            return false;
        }

        guint sourceLength = 0;
        const guchar* source =
            gdk_pixbuf_get_pixels_with_length(pixbuf, &sourceLength);
        const uint64_t requiredSourceBytes =
            static_cast<uint64_t>(pixbufHeight - 1) *
                static_cast<uint64_t>(rowstride) +
            packedRowBytes;
        if (!source || requiredSourceBytes > static_cast<uint64_t>(sourceLength)) {
            g_object_unref(pixbuf);
            return false;
        }

        // The pixbuf is device-resolution (logical dimensions multiplied by
        // the root window's integer scale). Sample the center device pixel for
        // each requested logical pixel and always expose opaque RGBA.
        const int sampleOffset = scaleX / 2;
        for (uint32_t destinationY = 0; destinationY < height; ++destinationY) {
            const int sourceY =
                static_cast<int>(destinationY) * scaleY + sampleOffset;
            const uint64_t sourceRow =
                static_cast<uint64_t>(sourceY) * static_cast<uint64_t>(rowstride);
            const uint64_t destinationRow =
                static_cast<uint64_t>(destinationY) * logicalWidth * 4;

            for (uint32_t destinationX = 0; destinationX < width; ++destinationX) {
                const int sourceX =
                    static_cast<int>(destinationX) * scaleX + sampleOffset;
                const uint64_t sourceOffset =
                    sourceRow + static_cast<uint64_t>(sourceX) *
                        static_cast<uint64_t>(channels);
                const uint64_t destinationOffset =
                    destinationRow + static_cast<uint64_t>(destinationX) * 4;

                out_rgba[destinationOffset] = source[sourceOffset];
                out_rgba[destinationOffset + 1] = source[sourceOffset + 1];
                out_rgba[destinationOffset + 2] = source[sourceOffset + 2];
                out_rgba[destinationOffset + 3] = 255;
            }
        }

        g_object_unref(pixbuf);
        return true;
    });
}

ELECTROBUN_EXPORT uint64_t getMouseButtons() {
    return dispatch_sync_main([&]() -> uint64_t {
        GdkDisplay* display = gdk_display_get_default();
        if (!display) {
            return 0;
        }

        GdkSeat* seat = gdk_display_get_default_seat(display);
        if (!seat) {
            return 0;
        }

        GdkDevice* pointer = gdk_seat_get_pointer(seat);
        if (!pointer) {
            return 0;
        }

        GdkWindow* root = gdk_get_default_root_window();
        if (!root) {
            return 0;
        }

        GdkModifierType modifiers = (GdkModifierType)0;
        gdk_device_get_state(pointer, root, NULL, &modifiers);
        return mouseButtonsFromGdkModifiers(modifiers);
    });
}

/*
 * =============================================================================
 * COOKIE MANAGEMENT API
 * =============================================================================
 */

// Store for partition-specific data managers (for cookie access)
static std::map<std::string, WebKitWebsiteDataManager*> g_partitionDataManagers;

ELECTROBUN_EXPORT uint32_t installSessionNetwork(
    const char* partition, const char* proxy, const ElectrobunNetworkRule* rules,
    uint32_t count, uint32_t, ElectrobunNetworkHit) {
    return sessionNetwork.install(partition, proxy, rules, count);
}

// Get or create a data manager for a partition
static WebKitWebsiteDataManager* getDataManagerForPartition(const char* partitionIdentifier) {
    std::string partition = partitionIdentifier ? partitionIdentifier : "";

    auto it = g_partitionDataManagers.find(partition);
    if (it != g_partitionDataManagers.end()) {
        return it->second;
    }

    WebKitWebsiteDataManager* dataManager = nullptr;

    if (partition.empty()) {
        // Default: use default context's data manager
        WebKitWebContext* context = webkit_web_context_get_default();
        dataManager = webkit_web_context_get_website_data_manager(context);
    } else {
        bool isPersistent = partition.substr(0, 8) == "persist:";

        if (isPersistent) {
            std::string partitionName = partition.substr(8);

            // Build paths with identifier/channel structure (consistent with CLI and updater)
            char* home = getenv("HOME");
            std::string homeStr = home ? std::string(home) : "/tmp";
            std::string dataPath = buildPartitionPath(homeStr + "/.local/share", g_electrobunIdentifier, g_electrobunChannel, "WebKit", partitionName);
            std::string cachePath = buildPartitionPath(homeStr + "/.cache", g_electrobunIdentifier, g_electrobunChannel, "WebKit", partitionName);

            g_mkdir_with_parents(dataPath.c_str(), 0755);
            g_mkdir_with_parents(cachePath.c_str(), 0755);

            dataManager = webkit_website_data_manager_new(
                "base-data-directory", dataPath.c_str(),
                "base-cache-directory", cachePath.c_str(),
                NULL
            );

            // Enable persistent cookie storage (SQLite-backed)
            WebKitCookieManager* cookieManager = webkit_website_data_manager_get_cookie_manager(dataManager);
            if (cookieManager) {
                std::string cookiePath = dataPath + "/cookies.sqlite";
                webkit_cookie_manager_set_persistent_storage(
                    cookieManager,
                    cookiePath.c_str(),
                    WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE
                );
            }
        } else {
            dataManager = webkit_website_data_manager_new_ephemeral();
        }

        sessionNetwork.use(partition, dataManager);
        g_partitionDataManagers[partition] = dataManager;
    }

    return dataManager;
}


// Helper struct for async cookie operations
struct CookieCallbackData {
    std::string* result;
    bool* done;
    GMainLoop* loop;
};

// Callback for getting cookies
static void onGetCookiesFinished(GObject* source, GAsyncResult* result, gpointer user_data) {
    CookieCallbackData* data = static_cast<CookieCallbackData*>(user_data);
    GError* error = nullptr;
    GList* cookies = webkit_cookie_manager_get_cookies_finish(
        WEBKIT_COOKIE_MANAGER(source), result, &error);

    std::ostringstream json;
    json << "[";

    if (!error && cookies) {
        GList* item = cookies;
        bool first = true;
        while (item) {
            SoupCookie* cookie = static_cast<SoupCookie*>(item->data);
            if (!first) json << ",";
            first = false;

            json << "{";
            json << "\"name\":\"" << (soup_cookie_get_name(cookie) ?: "") << "\",";
            json << "\"value\":\"" << (soup_cookie_get_value(cookie) ?: "") << "\",";
            json << "\"domain\":\"" << (soup_cookie_get_domain(cookie) ?: "") << "\",";
            json << "\"path\":\"" << (soup_cookie_get_path(cookie) ?: "") << "\",";
            json << "\"secure\":" << (soup_cookie_get_secure(cookie) ? "true" : "false") << ",";
            json << "\"httpOnly\":" << (soup_cookie_get_http_only(cookie) ? "true" : "false");

            GDateTime* expires = soup_cookie_get_expires(cookie);
            if (expires) {
                json << ",\"expirationDate\":" << g_date_time_to_unix(expires);
            }

            json << "}";

            item = item->next;
        }
        g_list_free_full(cookies, (GDestroyNotify)soup_cookie_free);
    }

    if (error) {
        g_error_free(error);
    }

    json << "]";
    *(data->result) = json.str();
    *(data->done) = true;

    if (data->loop) {
        g_main_loop_quit(data->loop);
    }
}

// Get cookies for a partition (WebKit2GTK)
ELECTROBUN_EXPORT const char* sessionGetCookies(const char* partitionIdentifier, const char* filterJson) {
    // Copy arguments before dispatching to main thread
    std::string partitionStr = partitionIdentifier ? partitionIdentifier : "";
    std::string filterStr = filterJson ? filterJson : "{}";

    return dispatch_sync_main([partitionStr, filterStr]() -> const char* {
        WebKitWebsiteDataManager* dataManager = getDataManagerForPartition(partitionStr.c_str());
        if (!dataManager) {
            return strdup("[]");
        }

        WebKitCookieManager* cookieManager = webkit_website_data_manager_get_cookie_manager(dataManager);
        if (!cookieManager) {
            return strdup("[]");
        }

        // Parse filter for URL
        std::string filterUrl;

        size_t urlPos = filterStr.find("\"url\"");
        if (urlPos != std::string::npos) {
            size_t colonPos = filterStr.find(':', urlPos);
            size_t quoteStart = filterStr.find('"', colonPos);
            size_t quoteEnd = filterStr.find('"', quoteStart + 1);
            if (quoteStart != std::string::npos && quoteEnd != std::string::npos) {
                filterUrl = filterStr.substr(quoteStart + 1, quoteEnd - quoteStart - 1);
            }
        }

        std::string result = "[]";
        bool done = false;

        CookieCallbackData callbackData;
        callbackData.result = &result;
        callbackData.done = &done;
        callbackData.loop = g_main_loop_new(NULL, FALSE);

        const char* uri = filterUrl.empty() ? "https://localhost" : filterUrl.c_str();
        webkit_cookie_manager_get_cookies(cookieManager, uri, nullptr, onGetCookiesFinished, &callbackData);

        // Run main loop until done or timeout
        GSource* timeout = g_timeout_source_new(5000);
        g_source_set_callback(timeout, [](gpointer data) -> gboolean {
            g_main_loop_quit(static_cast<GMainLoop*>(data));
            return G_SOURCE_REMOVE;
        }, callbackData.loop, nullptr);
        g_source_attach(timeout, g_main_loop_get_context(callbackData.loop));

        g_main_loop_run(callbackData.loop);
        g_source_destroy(timeout);
        g_source_unref(timeout);
        g_main_loop_unref(callbackData.loop);

        return strdup(result.c_str());
    });
}

// Callback for setting cookie
static void onSetCookieFinished(GObject* source, GAsyncResult* result, gpointer user_data) {
    CookieCallbackData* data = static_cast<CookieCallbackData*>(user_data);
    GError* error = nullptr;
    gboolean success = webkit_cookie_manager_add_cookie_finish(
        WEBKIT_COOKIE_MANAGER(source), result, &error);

    *(data->result) = success ? "true" : "false";
    *(data->done) = true;

    if (error) {
        g_error_free(error);
    }

    if (data->loop) {
        g_main_loop_quit(data->loop);
    }
}

// Set a cookie (WebKit2GTK)
ELECTROBUN_EXPORT bool sessionSetCookie(const char* partitionIdentifier, const char* cookieJson) {
    // Copy arguments before dispatching to main thread
    std::string partitionStr = partitionIdentifier ? partitionIdentifier : "";
    std::string jsonStr = cookieJson ? cookieJson : "{}";

    return dispatch_sync_main([partitionStr, jsonStr]() -> bool {
        WebKitWebsiteDataManager* dataManager = getDataManagerForPartition(partitionStr.c_str());
        if (!dataManager) {
            return false;
        }

        WebKitCookieManager* cookieManager = webkit_website_data_manager_get_cookie_manager(dataManager);
        if (!cookieManager) {
            return false;
        }

        // Parse JSON (simple parsing)
        auto extractString = [&jsonStr](const std::string& key) -> std::string {
            std::string searchKey = "\"" + key + "\"";
            size_t pos = jsonStr.find(searchKey);
            if (pos == std::string::npos) return "";
            size_t colonPos = jsonStr.find(':', pos);
            size_t quoteStart = jsonStr.find('"', colonPos);
            size_t quoteEnd = jsonStr.find('"', quoteStart + 1);
            if (quoteStart != std::string::npos && quoteEnd != std::string::npos) {
                return jsonStr.substr(quoteStart + 1, quoteEnd - quoteStart - 1);
            }
            return "";
        };

        auto extractBool = [&jsonStr](const std::string& key) -> bool {
            std::string searchKey = "\"" + key + "\"";
            size_t pos = jsonStr.find(searchKey);
            if (pos == std::string::npos) return false;
            size_t commaPos = jsonStr.find(',', pos);
            size_t truePos = jsonStr.find("true", pos);
            return truePos != std::string::npos && (commaPos == std::string::npos || truePos < commaPos);
        };

        auto extractDouble = [&jsonStr](const std::string& key) -> double {
            std::string searchKey = "\"" + key + "\"";
            size_t pos = jsonStr.find(searchKey);
            if (pos == std::string::npos) return 0;
            size_t colonPos = jsonStr.find(':', pos);
            size_t numStart = colonPos + 1;
            while (numStart < jsonStr.size() && (jsonStr[numStart] == ' ' || jsonStr[numStart] == '\t')) numStart++;
            try {
                return std::stod(jsonStr.substr(numStart));
            } catch (...) {
                return 0;
            }
        };

        std::string name = extractString("name");
        std::string value = extractString("value");
        std::string domain = extractString("domain");
        std::string path = extractString("path");
        std::string url = extractString("url");
        bool secure = extractBool("secure");
        bool httpOnly = extractBool("httpOnly");
        double expirationDate = extractDouble("expirationDate");

        if (name.empty()) {
            return false;
        }

        // Derive domain from URL if not provided
        if (domain.empty() && !url.empty()) {
            size_t start = url.find("://");
            if (start != std::string::npos) {
                start += 3;
                size_t end = url.find('/', start);
                domain = url.substr(start, end - start);
            }
        }

        if (domain.empty()) {
            return false;
        }

        if (path.empty()) path = "/";

        // Create SoupCookie
        SoupCookie* cookie = soup_cookie_new(name.c_str(), value.c_str(), domain.c_str(), path.c_str(), -1);
        if (!cookie) {
            return false;
        }

        soup_cookie_set_secure(cookie, secure);
        soup_cookie_set_http_only(cookie, httpOnly);

        if (expirationDate > 0) {
            GDateTime* expires = g_date_time_new_from_unix_utc((gint64)expirationDate);
            soup_cookie_set_expires(cookie, expires);
            g_date_time_unref(expires);
        }

        std::string result = "false";
        bool done = false;

        CookieCallbackData callbackData;
        callbackData.result = &result;
        callbackData.done = &done;
        callbackData.loop = g_main_loop_new(NULL, FALSE);

        webkit_cookie_manager_add_cookie(cookieManager, cookie, nullptr, onSetCookieFinished, &callbackData);

        // Run main loop until done or timeout
        GSource* timeout = g_timeout_source_new(5000);
        g_source_set_callback(timeout, [](gpointer data) -> gboolean {
            g_main_loop_quit(static_cast<GMainLoop*>(data));
            return G_SOURCE_REMOVE;
        }, callbackData.loop, nullptr);
        g_source_attach(timeout, g_main_loop_get_context(callbackData.loop));

        g_main_loop_run(callbackData.loop);
        g_source_destroy(timeout);
        g_source_unref(timeout);
        g_main_loop_unref(callbackData.loop);

        soup_cookie_free(cookie);

        return result == "true";
    });
}

// Callback for deleting cookie
static void onDeleteCookieFinished(GObject* source, GAsyncResult* result, gpointer user_data) {
    CookieCallbackData* data = static_cast<CookieCallbackData*>(user_data);
    GError* error = nullptr;
    gboolean success = webkit_cookie_manager_delete_cookie_finish(
        WEBKIT_COOKIE_MANAGER(source), result, &error);

    *(data->result) = success ? "true" : "false";
    *(data->done) = true;

    if (error) {
        g_error_free(error);
    }

    if (data->loop) {
        g_main_loop_quit(data->loop);
    }
}

// Remove a specific cookie (WebKit2GTK)
ELECTROBUN_EXPORT bool sessionRemoveCookie(const char* partitionIdentifier, const char* urlStr, const char* cookieName) {
    if (!urlStr || !cookieName) return false;

    // Copy arguments before dispatching to main thread
    std::string partitionStr = partitionIdentifier ? partitionIdentifier : "";
    std::string urlString = urlStr;
    std::string nameString = cookieName;

    return dispatch_sync_main([partitionStr, urlString, nameString]() -> bool {
        WebKitWebsiteDataManager* dataManager = getDataManagerForPartition(partitionStr.c_str());
        if (!dataManager) {
            return false;
        }

        WebKitCookieManager* cookieManager = webkit_website_data_manager_get_cookie_manager(dataManager);
        if (!cookieManager) {
            return false;
        }

        // First get all cookies for the URL, then delete the matching one
        std::string result = "[]";
        bool done = false;

        CookieCallbackData callbackData;
        callbackData.result = &result;
        callbackData.done = &done;
        callbackData.loop = g_main_loop_new(NULL, FALSE);

        // Get cookies first
        webkit_cookie_manager_get_cookies(cookieManager, urlString.c_str(), nullptr,
            [](GObject* source, GAsyncResult* result, gpointer user_data) {
                CookieCallbackData* data = static_cast<CookieCallbackData*>(user_data);
                GError* error = nullptr;
                GList* cookies = webkit_cookie_manager_get_cookies_finish(
                    WEBKIT_COOKIE_MANAGER(source), result, &error);

                if (cookies) {
                    // Store cookies list in result for now
                    *(data->result) = std::to_string(reinterpret_cast<uintptr_t>(cookies));
                } else {
                    *(data->result) = "0";
                }
                *(data->done) = true;

                if (error) {
                    g_error_free(error);
                }

                if (data->loop) {
                    g_main_loop_quit(data->loop);
                }
            }, &callbackData);

        GSource* timeout = g_timeout_source_new(5000);
        g_source_set_callback(timeout, [](gpointer data) -> gboolean {
            g_main_loop_quit(static_cast<GMainLoop*>(data));
            return G_SOURCE_REMOVE;
        }, callbackData.loop, nullptr);
        g_source_attach(timeout, g_main_loop_get_context(callbackData.loop));

        g_main_loop_run(callbackData.loop);
        g_source_destroy(timeout);
        g_source_unref(timeout);
        g_main_loop_unref(callbackData.loop);

        // Parse the cookies list pointer
        GList* cookies = reinterpret_cast<GList*>(std::stoull(result));
        bool found = false;

        if (cookies) {
            GList* item = cookies;
            while (item) {
                SoupCookie* cookie = static_cast<SoupCookie*>(item->data);
                if (std::string(soup_cookie_get_name(cookie)) == nameString) {
                    // Delete this cookie
                    done = false;
                    result = "false";
                    callbackData.loop = g_main_loop_new(NULL, FALSE);

                    webkit_cookie_manager_delete_cookie(cookieManager, cookie, nullptr, onDeleteCookieFinished, &callbackData);

                    timeout = g_timeout_source_new(5000);
                    g_source_set_callback(timeout, [](gpointer data) -> gboolean {
                        g_main_loop_quit(static_cast<GMainLoop*>(data));
                        return G_SOURCE_REMOVE;
                    }, callbackData.loop, nullptr);
                    g_source_attach(timeout, g_main_loop_get_context(callbackData.loop));

                    g_main_loop_run(callbackData.loop);
                    g_source_destroy(timeout);
                    g_source_unref(timeout);
                    g_main_loop_unref(callbackData.loop);

                    found = (result == "true");
                    break;
                }
                item = item->next;
            }
            g_list_free_full(cookies, (GDestroyNotify)soup_cookie_free);
        }

        return found;
    });
}

// Clear all cookies (WebKit2GTK)
// Clear all cookies (WebKit2GTK) - STUB implementation to prevent crashes
ELECTROBUN_EXPORT void sessionClearCookies(const char* partitionIdentifier) {
    // Stub implementation: do nothing and return immediately
    // This prevents crashes from complex WebKit async patterns during tests
    // while maintaining API compatibility
    (void)partitionIdentifier; // Suppress unused parameter warning
    return;
}

// Clear storage data (WebKit2GTK)
ELECTROBUN_EXPORT void sessionClearStorageData(const char* partitionIdentifier, const char* storageTypesJson) {
    // Copy arguments before dispatching to main thread
    std::string partitionStr = partitionIdentifier ? partitionIdentifier : "";
    std::string typesStr = storageTypesJson ? storageTypesJson : "";

    dispatch_sync_main_void([partitionStr, typesStr]() {
        WebKitWebsiteDataManager* dataManager = getDataManagerForPartition(partitionStr.c_str());
        if (!dataManager) {
            return;
        }

        unsigned int typesFlags = 0;

        if (typesStr.length() > 2) {
            if (typesStr.find("cookies") != std::string::npos) {
                typesFlags |= WEBKIT_WEBSITE_DATA_COOKIES;
            }
            if (typesStr.find("localStorage") != std::string::npos) {
                typesFlags |= WEBKIT_WEBSITE_DATA_LOCAL_STORAGE;
            }
            if (typesStr.find("indexedDB") != std::string::npos) {
                typesFlags |= WEBKIT_WEBSITE_DATA_INDEXEDDB_DATABASES;
            }
            if (typesStr.find("cache") != std::string::npos) {
                typesFlags |= WEBKIT_WEBSITE_DATA_DISK_CACHE;
                typesFlags |= WEBKIT_WEBSITE_DATA_MEMORY_CACHE;
            }
            if (typesStr.find("serviceWorkers") != std::string::npos) {
                typesFlags |= WEBKIT_WEBSITE_DATA_SERVICE_WORKER_REGISTRATIONS;
            }
        } else {
            // Clear all
            typesFlags = WEBKIT_WEBSITE_DATA_ALL;
        }

        if (typesFlags == 0) {
            return;
        }

        WebKitWebsiteDataTypes types = static_cast<WebKitWebsiteDataTypes>(typesFlags);

        GMainLoop* loop = g_main_loop_new(NULL, FALSE);

        webkit_website_data_manager_clear(dataManager, types, 0, nullptr,
            [](GObject* source, GAsyncResult* result, gpointer user_data) {
                GMainLoop* loop = static_cast<GMainLoop*>(user_data);
                GError* error = nullptr;
                webkit_website_data_manager_clear_finish(WEBKIT_WEBSITE_DATA_MANAGER(source), result, &error);
                if (error) {
                    g_error_free(error);
                }
                g_main_loop_quit(loop);
            }, loop);

        GSource* timeout = g_timeout_source_new(10000);
        g_source_set_callback(timeout, [](gpointer data) -> gboolean {
            g_main_loop_quit(static_cast<GMainLoop*>(data));
            return G_SOURCE_REMOVE;
        }, loop, nullptr);
        g_source_attach(timeout, g_main_loop_get_context(loop));

        g_main_loop_run(loop);
        g_source_destroy(timeout);
        g_source_unref(timeout);
        g_main_loop_unref(loop);
    });
}

ELECTROBUN_EXPORT void setURLOpenHandler(void (*callback)(const char*)) {
    (void)callback;
    // Not supported on Linux - stub to prevent dlopen failure
    // Linux URL protocol handling is done via desktop file associations
}

ELECTROBUN_EXPORT void setAppReopenHandler(void (*callback)()) {
    (void)callback;
    // Not supported on Linux - stub to prevent dlopen failure
}

ELECTROBUN_EXPORT void setDockIconVisible(bool visible) {
    (void)visible;
    // Not supported on Linux - stub to prevent dlopen failure
}

ELECTROBUN_EXPORT bool isDockIconVisible() {
    // Not supported on Linux
    return true;
}

// Graceful shutdown function to coordinate cleanup
ELECTROBUN_EXPORT void shutdownNativeWrapper() {
    printf("Starting graceful shutdown of native wrapper...\n");

    // Use the same coordinated path as Utils.quit. Calling CefShutdown here
    // while browser close callbacks are pending can tear down profile services
    // that those browsers still reference.
    stopEventLoop();
}

}
