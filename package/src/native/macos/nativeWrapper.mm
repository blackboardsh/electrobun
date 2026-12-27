/*
 * =============================================================================
 * 1. IMPORTS
 * =============================================================================
 */

#include "dawn/webgpu.h"
#import <Cocoa/Cocoa.h>
#import <CommonCrypto/CommonCrypto.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <math.h>
#import <objc/runtime.h>

static bool wgpuDebugEnabled() {
  static int cached = -1;
  if (cached >= 0)
    return cached == 1;
  const char *val = getenv("ELECTROBUN_WGPU_DEBUG");
  cached = (val && strcmp(val, "1") == 0) ? 1 : 0;
  return cached == 1;
}
#include "pending_resize_queue.h"
#include "url_open_queue.h"
#include "frame_policy.h"
#include "webview_lifecycle.h"
#include "webview_creation.h"
#include "webview_downloads.h"
#include "cookie_properties.h"
#include "session_network.h"
#include "global_shortcuts.h"
#include "inspector_layout.h"
#include "mirror_geometry.h"
#include "overlay_mask.h"
#include "spell_check.h"
#include "notifications.h"
#include "login_item.h"
#include "secret.h"
#include "screen_api.h"
#include "system_appearance.h"
#include "power.h"
#include "clipboard.h"
#include "native_image.h"
#include "menu_builder.h"
#include "tray.h"
#include "dock.h"
#include "window_geometry.h"
#include "window_controls.h"
#include "save_as.h"
#include "webview_output.h"
#include "window_input.h"
#include "text_drag.h"
#import <UserNotifications/UserNotifications.h>
#include <atomic>
#include <mutex>
#include <netinet/in.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

// CEF includes
#include "include/base/cef_logging.h"
#include "include/base/cef_ref_counted.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_base.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_cookie.h"
#include "include/cef_dialog_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_permission_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_handler.h"
#include "include/cef_scheme.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <limits>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// Shared cross-platform utilities
#include "../shared/accelerator_parser.h"
#include "../shared/app_paths.h"
#include "../shared/asar.h"
#include "../shared/cache_migration.h"
#include "../shared/callbacks.h"
#include "../shared/menu_callbacks.h"
#include "../shared/chromium_flags.h"
#include "../shared/config.h"
#include "../shared/console_forwarding.h"
#include "../shared/dialog_paths.h"
#include "../shared/download_event.h"
#include "../shared/ffi_helpers.h"
#include "../shared/glob_match.h"
#include "../shared/mime_types.h"
#include "../shared/navigation_rules.h"
#include "../shared/partition_context.h"
#include "../shared/permissions.h"
#include "../shared/permissions_cef.h"
#include "../shared/cef_capture_consent.h"
#include "../shared/preload_script.h"
#include "../shared/shutdown_guard.h"
#include "../shared/thread_safe_map.h"
#include "../shared/views_url.h"
#include "../shared/webview_html.h"
#include "../shared/webview_init.h"
#include "../shared/webview_output_cef.h"
#include "../shared/webview_resources_cef.h"

using namespace electrobun;

extern "C" void setMenuCallbackDispatcher(electrobun::MenuCallbackDispatcher dispatcher) {
    electrobun::configureMenuCallbackDispatcher(dispatcher);
}



/*
 * =============================================================================
 * 2. CONSTANTS, GLOBAL VARIABLES, FORWARD DECLARATIONS & TYPE DEFINITIONS
 * =============================================================================
 */

BOOL useCEF = false;
std::string g_electrobunChannel = "";
std::string g_electrobunIdentifier = "";

static int g_remoteDebugPort = 0;

// Menu role to selector mapping
// This maps Electrobun role strings to their corresponding Objective-C
// selectors. Roles are grouped by category for easier maintenance.
static NSDictionary<NSString *, NSString *> *getMenuRoleToSelectorMap() {
  static NSDictionary<NSString *, NSString *> *map = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    map = @{
      // Application roles
      @"about" : @"orderFrontStandardAboutPanel:",
      @"quit" : @"terminate:",
      @"hide" : @"hide:",
      @"hideOthers" : @"hideOtherApplications:",
      @"showAll" : @"unhideAllApplications:",

      // Window roles
      @"minimize" : @"performMiniaturize:",
      @"zoom" : @"performZoom:",
      @"close" : @"performClose:",
      @"bringAllToFront" : @"arrangeInFront:",
      @"cycleThroughWindows" : @"selectNextKeyView:",
      @"enterFullScreen" : @"enterFullScreen:",
      @"exitFullScreen" : @"exitFullScreen:",
      @"toggleFullScreen" : @"toggleFullScreen:",

      // Standard edit roles
      @"undo" : @"undo:",
      @"redo" : @"redo:",
      @"cut" : @"cut:",
      @"copy" : @"copy:",
      @"paste" : @"paste:",
      @"pasteAndMatchStyle" : @"pasteAsPlainText:",
      @"delete" : @"delete:",
      @"selectAll" : @"selectAll:",

      // Speech roles
      @"startSpeaking" : @"startSpeaking:",
      @"stopSpeaking" : @"stopSpeaking:",

      // Help
      @"showHelp" : @"showHelp:",

      // Movement - basic
      @"moveForward" : @"moveForward:",
      @"moveBackward" : @"moveBackward:",
      @"moveLeft" : @"moveLeft:",
      @"moveRight" : @"moveRight:",
      @"moveUp" : @"moveUp:",
      @"moveDown" : @"moveDown:",

      // Movement - by word
      @"moveWordForward" : @"moveWordForward:",
      @"moveWordBackward" : @"moveWordBackward:",
      @"moveWordLeft" : @"moveWordLeft:",
      @"moveWordRight" : @"moveWordRight:",

      // Movement - by line
      @"moveToBeginningOfLine" : @"moveToBeginningOfLine:",
      @"moveToEndOfLine" : @"moveToEndOfLine:",
      @"moveToLeftEndOfLine" : @"moveToLeftEndOfLine:",
      @"moveToRightEndOfLine" : @"moveToRightEndOfLine:",

      // Movement - by paragraph
      @"moveToBeginningOfParagraph" : @"moveToBeginningOfParagraph:",
      @"moveToEndOfParagraph" : @"moveToEndOfParagraph:",
      @"moveParagraphForward" : @"moveParagraphForward:",
      @"moveParagraphBackward" : @"moveParagraphBackward:",

      // Movement - by document
      @"moveToBeginningOfDocument" : @"moveToBeginningOfDocument:",
      @"moveToEndOfDocument" : @"moveToEndOfDocument:",

      // Movement with selection - basic
      @"moveForwardAndModifySelection" : @"moveForwardAndModifySelection:",
      @"moveBackwardAndModifySelection" : @"moveBackwardAndModifySelection:",
      @"moveLeftAndModifySelection" : @"moveLeftAndModifySelection:",
      @"moveRightAndModifySelection" : @"moveRightAndModifySelection:",
      @"moveUpAndModifySelection" : @"moveUpAndModifySelection:",
      @"moveDownAndModifySelection" : @"moveDownAndModifySelection:",

      // Movement with selection - by word
      @"moveWordForwardAndModifySelection" :
          @"moveWordForwardAndModifySelection:",
      @"moveWordBackwardAndModifySelection" :
          @"moveWordBackwardAndModifySelection:",
      @"moveWordLeftAndModifySelection" : @"moveWordLeftAndModifySelection:",
      @"moveWordRightAndModifySelection" : @"moveWordRightAndModifySelection:",

      // Movement with selection - by line
      @"moveToBeginningOfLineAndModifySelection" :
          @"moveToBeginningOfLineAndModifySelection:",
      @"moveToEndOfLineAndModifySelection" :
          @"moveToEndOfLineAndModifySelection:",
      @"moveToLeftEndOfLineAndModifySelection" :
          @"moveToLeftEndOfLineAndModifySelection:",
      @"moveToRightEndOfLineAndModifySelection" :
          @"moveToRightEndOfLineAndModifySelection:",

      // Movement with selection - by paragraph
      @"moveToBeginningOfParagraphAndModifySelection" :
          @"moveToBeginningOfParagraphAndModifySelection:",
      @"moveToEndOfParagraphAndModifySelection" :
          @"moveToEndOfParagraphAndModifySelection:",
      @"moveParagraphForwardAndModifySelection" :
          @"moveParagraphForwardAndModifySelection:",
      @"moveParagraphBackwardAndModifySelection" :
          @"moveParagraphBackwardAndModifySelection:",

      // Movement with selection - by document
      @"moveToBeginningOfDocumentAndModifySelection" :
          @"moveToBeginningOfDocumentAndModifySelection:",
      @"moveToEndOfDocumentAndModifySelection" :
          @"moveToEndOfDocumentAndModifySelection:",

      // Page movement
      @"pageUp" : @"pageUp:",
      @"pageDown" : @"pageDown:",
      @"pageUpAndModifySelection" : @"pageUpAndModifySelection:",
      @"pageDownAndModifySelection" : @"pageDownAndModifySelection:",

      // Scrolling
      @"scrollLineUp" : @"scrollLineUp:",
      @"scrollLineDown" : @"scrollLineDown:",
      @"scrollPageUp" : @"scrollPageUp:",
      @"scrollPageDown" : @"scrollPageDown:",
      @"scrollToBeginningOfDocument" : @"scrollToBeginningOfDocument:",
      @"scrollToEndOfDocument" : @"scrollToEndOfDocument:",
      @"centerSelectionInVisibleArea" : @"centerSelectionInVisibleArea:",

      // Deletion - character
      @"deleteBackward" : @"deleteBackward:",
      @"deleteForward" : @"deleteForward:",
      @"deleteBackwardByDecomposingPreviousCharacter" :
          @"deleteBackwardByDecomposingPreviousCharacter:",

      // Deletion - word
      @"deleteWordBackward" : @"deleteWordBackward:",
      @"deleteWordForward" : @"deleteWordForward:",

      // Deletion - line
      @"deleteToBeginningOfLine" : @"deleteToBeginningOfLine:",
      @"deleteToEndOfLine" : @"deleteToEndOfLine:",

      // Deletion - paragraph
      @"deleteToBeginningOfParagraph" : @"deleteToBeginningOfParagraph:",
      @"deleteToEndOfParagraph" : @"deleteToEndOfParagraph:",

      // Selection
      @"selectWord" : @"selectWord:",
      @"selectLine" : @"selectLine:",
      @"selectParagraph" : @"selectParagraph:",
      @"selectToMark" : @"selectToMark:",
      @"setMark" : @"setMark:",
      @"swapWithMark" : @"swapWithMark:",
      @"deleteToMark" : @"deleteToMark:",

      // Text transformation
      @"capitalizeWord" : @"capitalizeWord:",
      @"uppercaseWord" : @"uppercaseWord:",
      @"lowercaseWord" : @"lowercaseWord:",
      @"transpose" : @"transpose:",
      @"transposeWords" : @"transposeWords:",

      // Insertion
      @"insertNewline" : @"insertNewline:",
      @"insertLineBreak" : @"insertLineBreak:",
      @"insertParagraphSeparator" : @"insertParagraphSeparator:",
      @"insertTab" : @"insertTab:",
      @"insertBacktab" : @"insertBacktab:",
      @"insertTabIgnoringFieldEditor" : @"insertTabIgnoringFieldEditor:",
      @"insertNewlineIgnoringFieldEditor" :
          @"insertNewlineIgnoringFieldEditor:",

      // Kill ring (Emacs-style)
      @"yank" : @"yank:",
      @"yankAndSelect" : @"yankAndSelect:",

      // Completion
      @"complete" : @"complete:",
      @"cancelOperation" : @"cancelOperation:",

      // Indentation
      @"indent" : @"indent:",
    };
  });
  return map;
}

static bool IsPortAvailable(int port) {
  int sock = socket(AF_INET, SOCK_STREAM, 0);
  if (sock < 0) {
    return false;
  }

  int opt = 1;
  setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

  sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);

  int result = bind(sock, (struct sockaddr *)&addr, sizeof(addr));
  close(sock);
  return result == 0;
}

// Forward declare the CEF classes
class CefApp;
class CefClient;
class CefLifeSpanHandler;
class CefBrowser;
class ElectrobunSchemeHandler;
class ElectrobunSchemeHandlerFactory;
class ElectrobunClient;

typedef void (*RemoteDevToolsClosedCallback)(void *ctx, int target_id);
void RemoteDevToolsClosed(void *ctx, int target_id);

class RemoteDevToolsClient : public CefClient, public CefLifeSpanHandler {
public:
  RemoteDevToolsClient(RemoteDevToolsClosedCallback callback, void *ctx,
                       int target_id)
      : callback_(callback), ctx_(ctx), target_id_(target_id) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    if (callback_) {
      RemoteDevToolsClosedCallback cb = callback_;
      void *ctx = ctx_;
      int target_id = target_id_;
      dispatch_async(dispatch_get_main_queue(), ^{
        cb(ctx, target_id);
      });
    }
  }

private:
  RemoteDevToolsClosedCallback callback_ = nullptr;
  void *ctx_ = nullptr;
  int target_id_ = 0;

  IMPLEMENT_REFCOUNTING(RemoteDevToolsClient);
};

@interface RemoteDevToolsWindowDelegate : NSObject <NSWindowDelegate> {
@public
  RemoteDevToolsClosedCallback callback;
  void *ctx;
  int target_id;
}
@end

@implementation RemoteDevToolsWindowDelegate
- (BOOL)windowShouldClose:(id)sender {
  if (callback) {
    callback(ctx, target_id);
  }
  // Prevent NSWindow from actually closing to avoid CEF teardown crashes.
  return NO;
}
@end

// Type definitions
// Core callback types are defined in shared/callbacks.h
// Platform-specific aliases for Objective-C compatibility
typedef void (*HandlePostMessageObjC)(uint32_t webviewId, const char *message);
typedef void (*callAsyncJavascriptCompletionHandler)(const char *messageId,
                                                     uint32_t webviewId,
                                                     uint32_t hostWebviewId,
                                                     const char *responseJSON);

static dispatch_queue_t jsWorkerQueue = NULL;

static electrobun::WebviewHTML webviewHTML;
static std::atomic<bool> webviewHTMLReady{false};

// Forward declarations for HTML content management
extern "C" const char *getWebviewHTMLContent(uint32_t webviewId);
extern "C" void setWebviewHTMLContent(uint32_t webviewId,
                                      const char *htmlContent);

// MIME type detection function is in shared/mime_types.h

// Deadlock prevention for callJsCallbackFromMainSync
static BOOL isInSyncCallback = NO;
static NSMutableArray *queuedCallbacks = nil;

// this lets you call non-threadsafe JSCallbacks on the bun worker thread, from
// the main thread and wait for the response. use it like: REMOVED:
// jsUtils.getHTMLForWebviewSync callback (now using webviewHTML)
// });
//
// DEADLOCK PREVENTION: If called recursively (e.g., during URL scheme
// handling), queues the callback for later execution to prevent deadlocks.
static const char *callJsCallbackFromMainSync(const char * (^callback)(void)) {
  NSLog(@"callJSCallbackFromMainSync 1");
  if (!jsWorkerQueue) {
    NSLog(@"Error: JS worker queue not initialized");
    return NULL;
  }

  // Initialize queue if needed
  if (!queuedCallbacks) {
    NSLog(@"callJSCallbackFromMainSync 2");
    queuedCallbacks = [[NSMutableArray alloc] init];
  }

  NSLog(@"callJSCallbackFromMainSync 3");

  // Prevent recursive calls that can cause deadlocks
  if (isInSyncCallback) {
    NSLog(@"callJSCallbackFromMainSync 4");
    NSLog(@"callJsCallbackFromMainSync: Preventing deadlock - queueing "
          @"callback for later execution");
    // For queued callbacks, we can't return a meaningful result since they're
    // async This is fine since recursive calls are typically RPC sends that
    // don't need return values
    [queuedCallbacks addObject:[callback copy]];
    NSLog(@"callJSCallbackFromMainSync 5");
    return NULL;
  }
  NSLog(@"callJSCallbackFromMainSync 6");

  isInSyncCallback = YES;

  __block const char *result = NULL;
  __block char *resultCopy = NULL;
  NSLog(@"callJSCallbackFromMainSync 7");
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  NSLog(@"callJSCallbackFromMainSync 8");
  dispatch_async(jsWorkerQueue, ^{
    NSLog(@"callJSCallbackFromMainSync 9");

    @try {
      // Call the provided block (which executes the JS callback)
      result = callback();
      NSLog(@"callJSCallbackFromMainSync 10");
    } @catch (NSException *exception) {
      NSLog(@"callJSCallbackFromMainSync: Exception caught during callback "
            @"execution: %@",
            exception);
      result = NULL;
    } @catch (...) {
      NSLog(@"callJSCallbackFromMainSync: Unknown exception caught during "
            @"callback execution");
      result = NULL;
    }

    // Duplicate the result so it won't be garbage collected.
    if (result != NULL) {
      NSLog(@"callJSCallbackFromMainSync 11");
      resultCopy = strdup(result);
    }
    NSLog(@"callJSCallbackFromMainSync 12");

    dispatch_semaphore_signal(semaphore);
    NSLog(@"callJSCallbackFromMainSync 13");
  });

  // Add timeout to prevent indefinite blocking during process failures
  dispatch_time_t timeout =
      dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC); // 5 second timeout
  long result_wait = dispatch_semaphore_wait(semaphore, timeout);

  if (result_wait != 0) {
    NSLog(@"callJSCallbackFromMainSync: Timeout waiting for callback "
          @"completion - possible process failure");
    isInSyncCallback = NO;
    return NULL;
  }

  NSLog(@"callJSCallbackFromMainSync 14");

  // Process any queued callbacks (these are typically fire-and-forget RPC
  // calls)
  while (queuedCallbacks.count > 0) {
    NSLog(@"callJSCallbackFromMainSync 15");
    NSLog(@"callJsCallbackFromMainSync: Processing %lu queued callback(s)",
          (unsigned long)queuedCallbacks.count);
    const char * (^queuedCallback)(void) = queuedCallbacks[0];
    [queuedCallbacks removeObjectAtIndex:0];
    NSLog(@"callJSCallbackFromMainSync 16");
    // Execute queued callback asynchronously (these don't need return values)
    dispatch_async(jsWorkerQueue, ^{
      NSLog(@"callJSCallbackFromMainSync 17");
      @try {
        queuedCallback();
      } @catch (NSException *exception) {
        NSLog(@"callJSCallbackFromMainSync: Exception in queued callback: %@",
              exception);
      } @catch (...) {
        NSLog(@"callJSCallbackFromMainSync: Unknown exception in queued "
              @"callback");
      }
      NSLog(@"callJSCallbackFromMainSync 18");
    });
  }

  isInSyncCallback = NO;
  NSLog(@"callJSCallbackFromMainSync 19");
  return resultCopy; // Caller is responsible for freeing this memory.
}

typedef struct {
  NSRect frame;
  uint32_t styleMask;
  const char *titleBarStyle;
  double trafficLightOffsetX;
  double trafficLightOffsetY;
} createNSWindowWithFrameAndStyleParams;

static const void *kTrafficLightOffsetXKey = &kTrafficLightOffsetXKey;
static const void *kTrafficLightOffsetYKey = &kTrafficLightOffsetYKey;
static const void *kTrafficLightDefaultPositionXKey =
    &kTrafficLightDefaultPositionXKey;
static const void *kTrafficLightDefaultPositionYKey =
    &kTrafficLightDefaultPositionYKey;

static const void *kTrafficLightTitleBarStyleKey =
    &kTrafficLightTitleBarStyleKey;

static void applyWindowButtonPosition(NSWindow *window, double x, double y);

static bool shouldManageTrafficLights(NSWindow *window) {
  if (!window) {
    return false;
  }

  NSString *titleBarStyle =
      objc_getAssociatedObject(window, kTrafficLightTitleBarStyleKey);
  return [titleBarStyle isEqualToString:@"hiddenInset"];
}

static void applyTrafficLightOffset(NSWindow *window) {
  if (!shouldManageTrafficLights(window)) {
    return;
  }

  NSNumber *offsetXValue =
      objc_getAssociatedObject(window, kTrafficLightOffsetXKey);
  NSNumber *offsetYValue =
      objc_getAssociatedObject(window, kTrafficLightOffsetYKey);
  const double offsetX = offsetXValue ? offsetXValue.doubleValue : 0;
  const double offsetY = offsetYValue ? offsetYValue.doubleValue : 0;

  if (offsetX == 0 && offsetY == 0) {
    return;
  }

  NSButton *closeButton = [window standardWindowButton:NSWindowCloseButton];
  NSView *titlebarView = closeButton.superview;
  if (!closeButton || !titlebarView) {
    return;
  }

  NSNumber *defaultXValue =
      objc_getAssociatedObject(window, kTrafficLightDefaultPositionXKey);
  NSNumber *defaultYValue =
      objc_getAssociatedObject(window, kTrafficLightDefaultPositionYKey);
  const double defaultX =
      defaultXValue ? defaultXValue.doubleValue : NSMinX(closeButton.frame);
  const double defaultY =
      defaultYValue ? defaultYValue.doubleValue
                    : NSHeight(titlebarView.bounds) - NSMaxY(closeButton.frame);

  if (!defaultXValue) {
    objc_setAssociatedObject(window, kTrafficLightDefaultPositionXKey,
                             @(defaultX), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  if (!defaultYValue) {
    objc_setAssociatedObject(window, kTrafficLightDefaultPositionYKey,
                             @(defaultY), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }

  applyWindowButtonPosition(window, defaultX + offsetX, defaultY + offsetY);
}

static void applyTrafficLightOffsetFromDefault(NSWindow *window) {
  applyTrafficLightOffset(window);
}

static void applyWindowButtonPosition(NSWindow *window, double x, double y) {
  NSButton *closeBtn = [window standardWindowButton:NSWindowCloseButton];
  NSButton *minimizeBtn =
      [window standardWindowButton:NSWindowMiniaturizeButton];
  NSButton *zoomBtn = [window standardWindowButton:NSWindowZoomButton];

  if (!closeBtn || !minimizeBtn || !zoomBtn)
    return;

  NSView *titlebarView = [closeBtn superview];
  if (!titlebarView)
    return;

  NSView *titlebarContainerView = [titlebarView superview];
  if (!titlebarContainerView)
    return;

  const CGFloat normalizedX = MAX(0, x);
  const CGFloat normalizedY = MAX(0, y);
  CGFloat buttonSpacing = 20.0;
  CGFloat buttonHeight = closeBtn.frame.size.height;
  CGFloat requiredHeight =
      MAX(NSHeight(titlebarView.frame), normalizedY + buttonHeight);

  NSRect containerFrame = titlebarContainerView.frame;
  const CGFloat containerTop = NSMaxY(containerFrame);
  containerFrame.size.height = requiredHeight;
  containerFrame.origin.y = containerTop - requiredHeight;
  [titlebarContainerView setFrame:containerFrame];

  NSRect titlebarFrame = titlebarView.frame;
  titlebarFrame.size.height = requiredHeight;
  titlebarFrame.origin.y = 0;
  [titlebarView setFrame:titlebarFrame];

  CGFloat adjustedY = requiredHeight - normalizedY - buttonHeight;
  [closeBtn setFrameOrigin:NSMakePoint(normalizedX, adjustedY)];
  [minimizeBtn
      setFrameOrigin:NSMakePoint(normalizedX + buttonSpacing, adjustedY)];
  [zoomBtn
      setFrameOrigin:NSMakePoint(normalizedX + 2 * buttonSpacing, adjustedY)];
}

// Window, tray, menu, and snapshot callbacks are defined in shared/callbacks.h
// Platform-specific aliases
typedef SnapshotCallback zigSnapshotCallback;
typedef StatusItemHandler ZigStatusItemHandler;
static MacURLOpenQueue g_urlOpens;
static AppReopenHandler g_appReopenHandler = nullptr;
static QuitRequestedHandler g_quitRequestedHandler = nullptr;
static std::atomic<bool> g_shutdownComplete{false};
extern "C" void setWebviewLifecycleHandler(electrobun::lifecycle::Handler handler) {
  electrobun::lifecycle::setHandler(handler);
}

static std::atomic<bool> g_eventLoopStopping{false};
static electrobun::MacDisplayChanges g_displayChanges(g_eventLoopStopping);
static electrobun::MacAppearanceChanges g_appearanceChanges(g_eventLoopStopping);
static electrobun::MacPowerChanges g_powerChanges(g_eventLoopStopping);
static const electrobun::MacSleepAssertions g_sleepAssertions;

typedef struct {
} MenuItemConfig;

// Permission cache types and functions are defined in shared/permissions.h

/*
 * =============================================================================
 * 3. UTILITY FUNCTIONS
 * =============================================================================
 */

bool isCEFAvailable() {
  NSBundle *mainBundle = [NSBundle mainBundle];
  NSString *frameworkPath = [mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:
          @"Chromium Embedded Framework.framework/Chromium Embedded Framework"];
  return [[NSFileManager defaultManager] fileExistsAtPath:frameworkPath];
}

extern "C" uint32_t getWindowStyle(bool Borderless, bool Titled, bool Closable,
                                   bool Miniaturizable, bool Resizable,
                                   bool UnifiedTitleAndToolbar, bool FullScreen,
                                   bool FullSizeContentView, bool UtilityWindow,
                                   bool DocModalWindow, bool NonactivatingPanel,
                                   bool HUDWindow) {
  uint32_t mask = 0;
  if (Borderless)
    mask |= NSWindowStyleMaskBorderless;
  if (Titled)
    mask |= NSWindowStyleMaskTitled;
  if (Closable)
    mask |= NSWindowStyleMaskClosable;
  if (Miniaturizable)
    mask |= NSWindowStyleMaskMiniaturizable;
  if (Resizable)
    mask |= NSWindowStyleMaskResizable;
  if (UnifiedTitleAndToolbar)
    mask |= NSWindowStyleMaskUnifiedTitleAndToolbar;
  if (FullScreen)
    mask |= NSWindowStyleMaskFullScreen;
  if (FullSizeContentView)
    mask |= NSWindowStyleMaskFullSizeContentView;
  if (UtilityWindow)
    mask |= NSWindowStyleMaskUtilityWindow;
  if (DocModalWindow)
    mask |= NSWindowStyleMaskDocModalWindow;
  if (NonactivatingPanel)
    mask |= NSWindowStyleMaskNonactivatingPanel;
  if (HUDWindow)
    mask |= NSWindowStyleMaskHUDWindow;
  return mask;
}

std::string GetScriptExecutionUrl(const std::string &frameUrl) {
  // List of URL schemes that should use about:blank for script execution
  static const std::vector<std::string> specialSchemes = {
      "data:", "blob:", "file:"
      // Add other schemes as needed
  };

  for (const auto &scheme : specialSchemes) {
    if (frameUrl.substr(0, scheme.length()) == scheme) {
      return "data://___preload.js";
    }
  }

  return frameUrl;
}

WKWebsiteDataStore *
createDataStoreForPartition(const char *partitionIdentifier) {
  return electrobun::macOSDataStoreForPartition(partitionIdentifier);
}

static NSString *normalizeViewsRelativePath(NSString *urlString) {
  if (!urlString || ![urlString hasPrefix:@"views://"]) {
    return nil;
  }

  std::string relativePath;
  if (!electrobun::normalizeViewsRelativePath(
          std::string([urlString UTF8String]), relativePath)) {
    return nil;
  }
  return [NSString stringWithUTF8String:relativePath.c_str()];
}

static NSString *normalizeAppDataRelativePath(NSString *urlString) {
  if (!urlString || ![urlString hasPrefix:@"appdata://"]) {
    return nil;
  }

  NSString *asViewsURL =
      [@"views://" stringByAppendingString:[urlString substringFromIndex:10]];
  return normalizeViewsRelativePath(asViewsURL);
}

static NSString *canonicalContainedPath(NSString *root,
                                        NSString *relativePath) {
  if (!root || !relativePath)
    return nil;

  NSString *canonicalRoot =
      [[root stringByStandardizingPath] stringByResolvingSymlinksInPath];
  NSString *candidate = [[[root stringByAppendingPathComponent:relativePath]
      stringByStandardizingPath] stringByResolvingSymlinksInPath];
  NSString *rootPrefix = [canonicalRoot stringByAppendingString:@"/"];
  if (![candidate hasPrefix:rootPrefix]) {
    return nil;
  }
  return candidate;
}

static NSString *appDataRootPath(const std::string& identifier, const std::string& channel) {
  NSString *appSupportPath = [NSSearchPathForDirectoriesInDomains(
      NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
  if (!appSupportPath)
    return nil;

  std::string root = electrobun::buildAppDataPath(
      [appSupportPath UTF8String], identifier, channel);
  NSString *rootPath = [NSString stringWithUTF8String:root.c_str()];
  [[NSFileManager defaultManager] createDirectoryAtPath:rootPath
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return rootPath;
}

static NSData *readAppDataPath(NSString *relativePath, const std::string& identifier,
                               const std::string& channel) {
  if (!relativePath) return nil;
  NSString *candidate = canonicalContainedPath(appDataRootPath(identifier, channel), relativePath);
  if (!candidate)
    return nil;

  BOOL isDirectory = NO;
  if (![[NSFileManager defaultManager] fileExistsAtPath:candidate
                                            isDirectory:&isDirectory] ||
      isDirectory) {
    return nil;
  }
  return [NSData dataWithContentsOfFile:candidate];
}

static NSData *readAppDataFile(const char *appDataUrl) {
  if (!appDataUrl) return nil;
  return readAppDataPath(normalizeAppDataRelativePath([NSString stringWithUTF8String:appDataUrl]),
                         g_electrobunIdentifier, g_electrobunChannel);
}

// libasar allocates each result for the caller, but the archive carries
// mutable read state. Give CEF workers their own lazily opened handle so
// WebKit and preload work on the UI thread never wait for a CEF read.
class __attribute__((visibility("hidden"))) MacViewsArchive {
public:
  ~MacViewsArchive() {
    if (archive_) asar_close(archive_);
  }

  template <typename Copy>
  bool read(NSString *resources, NSString *relative, Copy copy) {
    NSString *path = [resources stringByAppendingPathComponent:@"app.asar"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return false;
    NSString *entry = [@"views/" stringByAppendingString:relative];
    std::lock_guard<std::mutex> lock(mutex_);
    if (![path_ isEqualToString:path]) {
      if (archive_) asar_close(archive_);
      archive_ = asar_open(path.UTF8String);
      path_ = path;
    }
    if (!archive_) return false;
    size_t size = 0;
    const uint8_t *bytes = asar_read_file(archive_, entry.UTF8String, &size);
    if (!bytes) return false;
    auto release = [size](const uint8_t *p) { asar_free_buffer(p, size); };
    std::unique_ptr<const uint8_t, decltype(release)> buffer(bytes, release);
    // Empty archive entries historically fall back to the loose file.
    if (size) copy(buffer.get(), size);
    return size != 0;
  }

private:
  std::mutex mutex_;
  AsarArchive *archive_ = nullptr;
  NSString *path_ = nil;
};

static MacViewsArchive uiViewsArchive;
static MacViewsArchive cefViewsArchive;

static NSString *packagedResources() {
  return [NSFileManager.defaultManager.currentDirectoryPath
      stringByAppendingPathComponent:@"../Resources"];
}

static NSData *readLooseView(NSString *resources, NSString *relative) {
  NSString *viewsDir = [resources stringByAppendingPathComponent:@"app/views"];
  return [NSData dataWithContentsOfFile:[viewsDir stringByAppendingPathComponent:relative]];
}

static NSData *readPackagedView(const char *viewsUrl, NSString *resources) {
  if (!viewsUrl) return nil;
  NSString *relative = normalizeViewsRelativePath([NSString stringWithUTF8String:viewsUrl]);
  if (!relative) return nil;
  NSData *data = nil;
  if (uiViewsArchive.read(resources, relative, [&](const uint8_t *bytes, size_t size) {
        data = [NSData dataWithBytes:bytes length:size];
      })) return data;
  return readLooseView(resources, relative);
}

NSData *readViewsFile(const char *viewsUrl) {
  return readPackagedView(viewsUrl, packagedResources());
}

// A browser owns one immutable grant. A handler keeps that generation, not
// just the numeric WebView ID which another view may later claim.
struct __attribute__((visibility("hidden"))) MacCEFAssets {
  const uint32_t view;
  const bool views, appData;
  const void *const owner;
  const std::string identifier, channel;
  NSString *const resources;
  std::atomic<bool> live{true};

  MacCEFAssets(uint32_t id, bool allowViews, bool allowAppData, const void *identity)
      : view(id), views(allowViews), appData(allowAppData), owner(identity),
        identifier(g_electrobunIdentifier), channel(g_electrobunChannel),
        resources(packagedResources()) {}
};

using MacCEFGrant = std::shared_ptr<MacCEFAssets>;
static std::map<int, MacCEFGrant> browserAssets;
static std::mutex browserAssetsMutex;

static void publishBrowserAssets(int browser, const MacCEFGrant& grant) {
  std::lock_guard<std::mutex> lock(browserAssetsMutex);
  auto& entry = browserAssets[browser];
  if (entry) entry->live.store(false);
  entry = grant;
}

static MacCEFGrant assetsForBrowser(int browser) {
  std::lock_guard<std::mutex> lock(browserAssetsMutex);
  auto it = browserAssets.find(browser);
  return it == browserAssets.end() ? nullptr : it->second;
}

static void revokeBrowserAssets(int browser) {
  std::lock_guard<std::mutex> lock(browserAssetsMutex);
  auto it = browserAssets.find(browser);
  if (it == browserAssets.end()) return;
  it->second->live.store(false);
  browserAssets.erase(it);
}

static void revokeViewAssets(uint32_t id, const void *owner = nullptr) {
  std::lock_guard<std::mutex> lock(browserAssetsMutex);
  for (auto it = browserAssets.begin(); it != browserAssets.end();) {
    if (it->second->view == id && (!owner || it->second->owner == owner)) {
      it->second->live.store(false);
      it = browserAssets.erase(it);
    } else {
      ++it;
    }
  }
}

NSData *readViewsFileWithRoot(const char *viewsUrl, NSString *viewsRoot) {
  if (!viewsRoot || viewsRoot.length == 0) {
    return readViewsFile(viewsUrl);
  }

  if (!viewsUrl)
    return nil;

  NSString *urlString = [NSString stringWithUTF8String:viewsUrl];
  NSString *relativePath = normalizeViewsRelativePath(urlString);
  if (!relativePath) {
    return nil;
  }

  NSString *candidatePath = canonicalContainedPath(viewsRoot, relativePath);
  if (!candidatePath)
    return nil;
  return [NSData dataWithContentsOfFile:candidatePath];
}

// Convenience functions for manual memory management
void retainObjCObject(id objcObject) {
  CFRetain((__bridge CFTypeRef)objcObject);
}
void releaseObjCObject(id objcObject) {
  CFRelease((__bridge CFTypeRef)objcObject);
}

/*
 * =============================================================================
 * 4. OBJECTIVE-C @INTERFACES
 * =============================================================================
 */

// ----------------------- Abstract Base Classes -----------------------

@interface AbstractView : NSObject <ElectrobunWindowSizedView, ElectrobunMirrorPresentationOwner>
@property(nonatomic, assign) uint32_t webviewId;
@property(nonatomic, assign) NSView *nsView;
@property(nonatomic, assign) BOOL isMousePassthroughEnabled;
@property(nonatomic, readonly) BOOL mirrorModeEnabled;
@property(nonatomic, strong) ElectrobunMirrorGeometry *mirrorGeometry;
@property(nonatomic, assign) BOOL fullSize;
@property(nonatomic, assign) BOOL isRemoved;
@property(nonatomic, assign) BOOL isInFullscreen;
@property(nonatomic, assign)
    BOOL isSandboxed; // When true, only eventBridge is active (no RPC)
@property(nonatomic, assign) BOOL pendingStartTransparent;
@property(nonatomic, assign) BOOL pendingHidden;
@property(nonatomic, assign) BOOL pendingKeyboardFocus;
@property(nonatomic, assign) BOOL pendingStartPassthrough;
@property(nonatomic, assign) BOOL pendingSpellCheckConfigured;
@property(nonatomic, assign) BOOL pendingSpellCheckEnabled;
@property(nonatomic, strong) CALayer *storedLayerMask;
@property(nonatomic, copy) NSArray *overlayCutouts;
@property(nonatomic, strong) NSArray<NSString *> *navigationRules;
@property(atomic, assign) uint32_t resizeGeneration;
// Only the main thread writes this. Workers can sample the attachment
// without accessing nsView or a borrowed callback context.
@property(atomic, assign) uint64_t uiFrameGeneration;

- (void)loadURL:(const char *)urlString;
- (void)loadHTML:(const char *)htmlString;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)remove;

- (void)setTransparent:(BOOL)transparent;
- (void)setAlphaBlending:(BOOL)enabled;
- (void)setPassthrough:(BOOL)enable;
- (void)setHidden:(BOOL)hidden;
- (void)toggleMirrorMode:(BOOL)enable;
- (NSRect)renderFrame;
- (void)repairMirrorPresentation;
- (BOOL)shouldSuppressMirrorMode;
- (BOOL)setSpellCheck:(BOOL)enabled;

- (BOOL)canGoBack;
- (BOOL)canGoForward;

- (void)evaluateJavaScriptWithNoCompletion:(const char *)jsString;
- (void)callAsyncJavascript:(const char *)messageId
                   jsString:(const char *)jsString
                  webviewId:(uint32_t)webviewId
              hostWebviewId:(uint32_t)hostWebviewId
          completionHandler:
              (callAsyncJavascriptCompletionHandler)completionHandler;
- (void)addPreloadScriptToWebView:(const char *)jsString;
- (void)updateCustomPreloadScript:(const char *)jsString;

- (void)resize:(NSRect)frame withMasksJSON:(const char *)masksJson;
- (void)resizeWithFrame:(NSRect)frame parsedMasks:(NSArray *)parsedMasks;

- (void)setNavigationRulesFromJSON:(const char *)rulesJson;
- (BOOL)shouldAllowNavigationToURL:(NSString *)url;

- (void)findInPage:(const char *)searchText
           forward:(BOOL)forward
         matchCase:(BOOL)matchCase;
- (void)stopFindInPage;

// Developer tools methods
- (void)openDevTools;
- (void)closeDevTools;
- (void)toggleDevTools;
@end

@interface AbstractView () {
@public
  std::mutex pendingResizeMutex;
  std::atomic<uint64_t> pendingResizeGeneration;
  uint64_t appliedResizeGeneration;
  BOOL hasPendingResize;
  BOOL pendingResizeCancelled;
  NSRect pendingResizeFrame;
  NSArray *pendingResizeMasks;
}
- (BOOL)storePendingResize:(NSRect)frame parsedMasks:(NSArray *)parsedMasks;
- (void)cancelPendingResize;
- (void)applyPendingResizeIfNeeded;
@end

// Core allocates browser and WGPU IDs independently, even within one window.
// Keep this registry exclusive to WebKit and CEF.
static NSMutableDictionary<NSNumber *, AbstractView *> *globalAbstractViews =
    nil;

static void trackBrowserView(AbstractView *view);

// OSR (Off-Screen Rendering) View for transparent CEF windows
@interface CEFOSRView : NSView {
@private
  NSLock *_bufferLock;
  void *_pixelBuffer;
  void *_renderBuffer; // Double buffer for thread safety
  size_t _pixelBufferSize;
  int _bufferWidth;
  int _bufferHeight;
  BOOL _hasNewFrame;
}
@property(nonatomic, assign)
    void *cefBrowser; // CefRefPtr<CefBrowser> stored as void*
@property(nonatomic, strong) NSTrackingArea *trackingArea;

- (void)updateBuffer:(const void *)buffer width:(int)width height:(int)height;
- (void)setCefBrowser:(void *)browser;
@end

@interface ContainerView : NSView
/// An reverse ordered array of abstractViews (newest first)
@property(nonatomic, strong) NSMutableArray<AbstractView *> *abstractViews;
- (void)addAbstractView:(AbstractView *)webview;
- (void)removeAbstractView:(AbstractView *)view;
- (void)updateActiveWebviewForMousePosition:(NSPoint)mouseLocation;
@end

// ----------------------- URL Scheme & Navigation -----------------------

@interface MyURLSchemeHandler : NSObject <WKURLSchemeHandler>
@property(nonatomic, assign) uint32_t webviewId;
@property(nonatomic, copy) NSString *viewsRoot;
@property(nonatomic, assign) BOOL allowViews;
@property(nonatomic, assign) BOOL allowAppData;
@end

@class WKWebViewImpl;
@interface MyNavigationDelegate : EBOutputNavigation <WKDownloadDelegate>
@property(nonatomic, weak) WKWebViewImpl *focusOwner;
- (BOOL)isLiveFocusSource;
@property(nonatomic, assign) DecideNavigationCallback zigCallback;
@property(nonatomic, assign) WebviewEventHandler zigEventHandler;
@property(nonatomic, strong)
    NSMutableDictionary<NSValue *, NSString *> *downloadPaths;
@property(nonatomic, strong) NSMutableSet<WKDownload *> *observedDownloads;
- (void)retireLegacyDownloads;
@property(nonatomic, assign) BOOL spellCheckConfigured;
@property(nonatomic, assign) BOOL spellCheckEnabled;
@property(nonatomic, assign) BOOL hasFinishedNavigation;
@end

@interface MyWebViewUIDelegate : NSObject <WKUIDelegate>
@property(nonatomic) BOOL restricted;
@property(nonatomic) BOOL guarded;
@property(nonatomic, assign) WebviewEventHandler zigEventHandler;
@property(nonatomic, assign) uint32_t webviewId;
@end

@interface MyScriptMessageHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, assign) HandlePostMessage zigCallback;
@property(nonatomic, assign) uint32_t webviewId;
@end

@interface MyScriptMessageHandlerWithReply
    : NSObject <WKScriptMessageHandlerWithReply>
@property(nonatomic, assign) HandlePostMessageWithReply zigCallback;
@property(nonatomic, assign) uint32_t webviewId;
@end

@interface ConsoleScriptMessageHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, assign) uint32_t webviewId;
@end

// ----------------------- Webview Implementations -----------------------
@interface WKWebViewImpl : AbstractView
@property(nonatomic, strong) EBDownloads *downloads;
@property(nonatomic) BOOL downloadsClosed;
- (BOOL)canDownload;
- (void)closeDownloads;
@property(nonatomic) BOOL policyEligible;
@property(nonatomic, copy) BOOL (^navigationGuard)(NSString *url);
@property(nonatomic, strong) EBWebviewPolicy *strictPolicy;
- (void)attachPolicy;
@property(nonatomic, strong) WKWebView *webView;

- (void)loadURLOnMainThread:(NSString *)urlString;

- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                              url:(const char *)url
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize
              partitionIdentifier:(const char *)partitionIdentifier
               navigationCallback:(DecideNavigationCallback)navigationCallback
              webviewEventHandler:(WebviewEventHandler)webviewEventHandler
               eventBridgeHandler:(HandlePostMessage)eventBridgeHandler
                 bunBridgeHandler:(HandlePostMessage)bunBridgeHandler
            internalBridgeHandler:(HandlePostMessage)internalBridgeHandler
          electrobunPreloadScript:(const char *)electrobunPreloadScript
              customPreloadScript:(const char *)customPreloadScript
                        viewsRoot:(const char *)viewsRoot
                      transparent:(bool)transparent
                          sandbox:(bool)sandbox
               allowViewsProtocol:(bool)allowViewsProtocol
             allowAppDataProtocol:(bool)allowAppDataProtocol;
@end

@interface ElectrobunWindow : ElectrobunInputWindow
@property(nonatomic, weak) MyNavigationDelegate *reportedWebFocus;
@property(nonatomic, assign) BOOL webFocusClosing;
- (void)syncWebFocus;
@end

static void syncWKWebFocus(NSWindow *window) {
  if ([window isKindOfClass:ElectrobunWindow.class])
    [(ElectrobunWindow *)window syncWebFocus];
}

typedef void (*UIViewDestroyCallback)(void *);

@interface WGPUViewImpl : AbstractView
@property(nonatomic, strong) EBFileReceiver *pendingFileReceiver;
@property(nonatomic, assign) void *uiDestroyCtx;
@property(nonatomic, assign) UIViewDestroyCallback uiDestroy;
- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize;
@end

// Main-thread ownership also covers the deferred interval before attachment.
static NSMutableDictionary<NSNumber *, WGPUViewImpl *> *globalWGPUViews = nil;

// ----------------------- Application & Window Delegates
// -----------------------

@interface ElectrobunNSApplication : NSApplication <CefAppProtocol> {
@private
  BOOL handlingSendEvent_;
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@end

@interface WindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic, assign) WindowCloseHandler closeHandler;
@property(nonatomic, assign) WindowShouldCloseHandler shouldCloseHandler;
@property(nonatomic, assign) WindowMoveHandler moveHandler;
@property(nonatomic, assign) WindowResizeHandler resizeHandler;
@property(nonatomic, assign) WindowFocusHandler focusHandler;
@property(nonatomic, assign) WindowBlurHandler blurHandler;
@property(nonatomic, assign) WindowKeyHandler keyHandler;
@property(nonatomic, assign) uint32_t windowId;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, assign) BOOL hasCustomButtonPosition;
@property(nonatomic, assign) BOOL fullscreenTransitioning;
@property(nonatomic, assign) BOOL hasPendingFullscreenTarget;
@property(nonatomic, assign) BOOL pendingFullscreenTarget;
@property(nonatomic, assign) NSTimeInterval lastFullscreenDiagnosticTime;
- (void)requestFullscreen:(BOOL)fullscreen forWindow:(NSWindow *)window;
- (void)finishFullscreenTransitionForWindow:(NSWindow *)window;
@property(nonatomic, assign) double buttonPositionX;
@property(nonatomic, assign) double buttonPositionY;
@end

static bool fullscreenDebugEnabled() {
  static const bool enabled = [] {
    const char *value = getenv("ELECTROBUN_DEBUG_FULLSCREEN");
    return value && strcmp(value, "1") == 0;
  }();
  return enabled;
}

static void traceFullscreenState(const char *event, WindowDelegate *delegate,
                                 NSWindow *window, int target = -1) {
  if (!fullscreenDebugEnabled())
    return;
  NSLog(@"[electrobun fullscreen] t=%.6f event=%s id=%u window=%p "
        @"delegate=%p attached=%p target=%d style=0x%lx fullscreen=%d "
        @"transitioning=%d pending=%d pendingTarget=%d main=%d mode=%@ "
        @"visible=%d key=%d active=%d",
        NSProcessInfo.processInfo.systemUptime, event, delegate.windowId,
        (__bridge void *)window, (__bridge void *)delegate,
        (__bridge void *)window.delegate, target,
        (unsigned long)window.styleMask,
        (window.styleMask & NSWindowStyleMaskFullScreen) != 0,
        (int)delegate.fullscreenTransitioning,
        (int)delegate.hasPendingFullscreenTarget,
        (int)delegate.pendingFullscreenTarget, (int)NSThread.isMainThread,
        NSRunLoop.currentRunLoop.currentMode ?: @"none",
        (int)window.visible, (int)window.keyWindow, (int)NSApp.active);
}

@interface StatusItemTarget : NSObject
@property(nonatomic, assign) ZigStatusItemHandler zigHandler;
@property(nonatomic, assign) uint32_t trayId;
- (void)menuItemClicked:(id)sender;
@end

static NSMenu *createMenuFromConfig(NSArray *menuConfig, StatusItemTarget *target) {
  return electrobunCreateMenuFromConfig(menuConfig, target, getMenuRoleToSelectorMap());
}

/*
 * =============================================================================
 * 5. OBJECTIVE-C @IMPLEMENTATIONS
 * =============================================================================
 */

// ----------------------- AbstractView & ContainerView -----------------------
@implementation AbstractView

- (instancetype)init {
  self = [super init];
  if (self) {
    self.isRemoved = NO;
    self.mirrorGeometry = [ElectrobunMirrorGeometry new];
    self.mirrorGeometry.presentationOwner = self;
    pendingResizeGeneration = 0;
    appliedResizeGeneration = 0;
    hasPendingResize = NO;
    pendingResizeCancelled = NO;
    pendingResizeFrame = NSZeroRect;
    pendingResizeMasks = nil;
  }
  return self;
}

- (void)loadURL:(const char *)urlString {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)loadHTML:(const char *)htmlString {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)goBack {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)goForward {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)reload {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)remove {
  [self doesNotRecognizeSelector:_cmd];
}

- (BOOL)canGoBack {
  [self doesNotRecognizeSelector:_cmd];
  return NO;
}
- (BOOL)canGoForward {
  [self doesNotRecognizeSelector:_cmd];
  return NO;
}

- (void)evaluateJavaScriptWithNoCompletion:(const char *)jsString {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)callAsyncJavascript:(const char *)messageId
                   jsString:(const char *)jsString
                  webviewId:(uint32_t)webviewId
              hostWebviewId:(uint32_t)hostWebviewId
          completionHandler:
              (callAsyncJavascriptCompletionHandler)completionHandler {
  [self doesNotRecognizeSelector:_cmd];
}
// todo: we don't need this to be public since it's only used to set the
// internal electrobun preview script
- (void)addPreloadScriptToWebView:(const char *)jsString {
  [self doesNotRecognizeSelector:_cmd];
}
- (void)updateCustomPreloadScript:(const char *)jsString {
  [self doesNotRecognizeSelector:_cmd];
}

// todo: rename to toggleOffscreen / isOffscreen
// then create isInteractive that returns !isOffscreen && isPassthrough

- (void)setHidden:(BOOL)hidden {
  self.pendingHidden = hidden;
  if (hidden) self.pendingKeyboardFocus = NO;
  [self.nsView setHidden:hidden];
}

- (void)setPassthrough:(BOOL)enable {
  self.isMousePassthroughEnabled = enable;
  // Re-evaluate active view immediately so passthrough takes effect without
  // mouse movement
  if (self.nsView && self.nsView.window &&
      [self.nsView.superview isKindOfClass:[ContainerView class]]) {
    ContainerView *containerView = (ContainerView *)self.nsView.superview;
    NSPoint currentMousePosition =
        [self.nsView.window mouseLocationOutsideOfEventStream];
    [containerView updateActiveWebviewForMousePosition:currentMousePosition];
  }
}

- (void)setTransparent:(BOOL)transparent {
  if (self.nsView) {
    [self.nsView setWantsLayer:YES];
    self.nsView.layer.opacity = transparent ? 0 : 1;
  }
}

// Alpha compositing: unlike setTransparent (which hides the layer for the
// webview-tag show/hide dance), this keeps the layer visible and lets the
// surface's alpha channel composite against whatever is behind the view —
// what a transparent GPU-rendered window needs for rounded corners.
- (void)setAlphaBlending:(BOOL)enabled {
  if (!self.nsView)
    return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.nsView setWantsLayer:YES];
    self.nsView.layer.opacity = 1;
    self.nsView.layer.opaque = enabled ? NO : YES;
    self.nsView.layer.backgroundColor = [[NSColor clearColor] CGColor];
    if ([self.nsView.layer isKindOfClass:[CAMetalLayer class]]) {
      CAMetalLayer *metalLayer = (CAMetalLayer *)self.nsView.layer;
      metalLayer.opaque = enabled ? NO : YES;
      metalLayer.backgroundColor = [[NSColor clearColor] CGColor];
    }
  });
}

- (BOOL)shouldSuppressMirrorMode {
  return NO;
}

- (BOOL)setSpellCheck:(BOOL)enabled {
  (void)enabled;
  return NO;
}

- (BOOL)mirrorModeEnabled {
  return self.mirrorGeometry.mirrored;
}

- (NSRect)renderFrame {
  return [self.mirrorGeometry renderFrameForView:self.nsView];
}

- (BOOL)allowsMirrorPresentationRepairForView:(NSView *)view {
  return !self.isRemoved && !self.isInFullscreen && view && view == self.nsView &&
      [view.superview isKindOfClass:[ContainerView class]] &&
      ![self shouldSuppressMirrorMode];
}

- (void)repairMirrorPresentation {
  [self.mirrorGeometry repairPresentationForView:self.nsView];
}

- (void)toggleMirrorMode:(BOOL)enable {
  NSView *subview = self.nsView;

  if ([self shouldSuppressMirrorMode]) {
    enable = NO;
  }

  if (self.mirrorModeEnabled == enable) {
    [self repairMirrorPresentation];
    return;
  }
  BOOL isLeftMouseButtonDown = ([NSEvent pressedMouseButtons] & (1 << 0)) != 0;
  if (isLeftMouseButtonDown) {
    return;
  }
  [self.mirrorGeometry setMirrored:enable forView:subview];
}

// Internal callers (e.g. fullSize resize on window resize) use this entry point
- (void)resize:(NSRect)frame withMasksJSON:(const char *)masksJson {
  NSArray *parsedMasks = nil;
  if (masksJson && strlen(masksJson) > 0) {
    NSString *jsonString = [NSString stringWithUTF8String:masksJson ?: ""];
    NSData *jsonData = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    if (jsonData) {
      NSError *error = nil;
      parsedMasks = [NSJSONSerialization JSONObjectWithData:jsonData
                                                    options:0
                                                      error:&error];
      if (error)
        parsedMasks = nil;
    }
  }
  // Internal full-size refits carry no new masking instruction. An
  // explicit [] from a caller still clears the previous cutouts.
  if (!masksJson || !*masksJson) parsedMasks = self.overlayCutouts;
  [self resizeWithFrame:frame parsedMasks:parsedMasks];
}

// Optimized resize — accepts pre-parsed masks (JSON parsing done off main
// thread)
- (void)resizeWithFrame:(NSRect)frame parsedMasks:(NSArray *)parsedMasks {
  NSView *subview = self.nsView;
  if (!subview) {
    return;
  }

  CGFloat adjustedX = floor(frame.origin.x);
  CGFloat adjustedWidth = ceilf(frame.size.width);
  CGFloat adjustedHeight = ceilf(frame.size.height);
  CGFloat adjustedY = floor(subview.superview.bounds.size.height -
                            ceilf(frame.origin.y) - adjustedHeight);

  [CATransaction begin];
  [CATransaction setDisableActions:YES];

  [self.mirrorGeometry setRenderFrame:
      NSMakeRect(adjustedX, adjustedY, adjustedWidth, adjustedHeight)
      forView:subview];

  self.overlayCutouts = parsedMasks;
  self.nsView.layer.mask = electrobun::createOverlayMask(
      self.nsView.layer.bounds, self.nsView.layer.geometryFlipped, parsedMasks);

  [CATransaction commit];

  if (self.nsView && [self.nsView.layer isKindOfClass:[CAMetalLayer class]]) {
    CAMetalLayer *layer = (CAMetalLayer *)self.nsView.layer;
    CGFloat scale = self.nsView.window.backingScaleFactor;
    layer.contentsScale = scale;
    CGSize size = self.nsView.bounds.size;
    layer.drawableSize = CGSizeMake(size.width * scale, size.height * scale);
    if (wgpuDebugEnabled()) {
      NSLog(@"WGPUView resize: bounds=%.1fx%.1f scale=%.2f drawable=%.1fx%.1f",
            size.width, size.height, scale, layer.drawableSize.width,
            layer.drawableSize.height);
    }
  }

  NSPoint currentMousePosition =
      [self.nsView.window mouseLocationOutsideOfEventStream];
  ContainerView *containerView = (ContainerView *)self.nsView.superview;
  [containerView updateActiveWebviewForMousePosition:currentMousePosition];
}

- (void)setNavigationRulesFromJSON:(const char *)rulesJson {
  if (!rulesJson || strlen(rulesJson) == 0) {
    self.navigationRules = @[];
    return;
  }

  NSString *jsonString = [NSString stringWithUTF8String:rulesJson];
  NSData *jsonData = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
  if (!jsonData) {
    self.navigationRules = @[];
    return;
  }

  NSError *error = nil;
  NSArray *rulesArray = [NSJSONSerialization JSONObjectWithData:jsonData
                                                        options:0
                                                          error:&error];
  if (error || ![rulesArray isKindOfClass:[NSArray class]]) {
    NSLog(@"Failed to parse navigation rules JSON: %@", error);
    self.navigationRules = @[];
    return;
  }

  self.navigationRules = rulesArray;
}

- (BOOL)shouldAllowNavigationToURL:(NSString *)url {
  NSArray<NSString *> *rules = self.navigationRules;
  if (!rules.count) return YES;
  std::string_view urlStr = url.UTF8String ?: "";
  for (NSString *rule in rules.reverseObjectEnumerator) {
    if (auto decision = electrobun::navigationDecision(rule.UTF8String ?: "", urlStr))
      return *decision;
  }
  return YES;
}

- (void)findInPage:(const char *)searchText
           forward:(BOOL)forward
         matchCase:(BOOL)matchCase {
  [self doesNotRecognizeSelector:_cmd];
}

- (void)stopFindInPage {
  [self doesNotRecognizeSelector:_cmd];
}

- (void)openDevTools {
  [self doesNotRecognizeSelector:_cmd];
}

- (void)closeDevTools {
  [self doesNotRecognizeSelector:_cmd];
}

- (void)toggleDevTools {
  [self doesNotRecognizeSelector:_cmd];
}

- (BOOL)storePendingResize:(NSRect)frame parsedMasks:(NSArray *)parsedMasks {
  std::lock_guard<std::mutex> lock(pendingResizeMutex);
  if (pendingResizeCancelled) return NO;
  // A mask-only change must not overwrite a coalesced explicit frame.
  if (!hasPendingResize || !NSEqualRects(frame, NSZeroRect))
    pendingResizeFrame = frame;
  pendingResizeMasks = parsedMasks;
  hasPendingResize = YES;
  pendingResizeGeneration++;
  return YES;
}

- (void)cancelPendingResize {
  std::lock_guard<std::mutex> lock(pendingResizeMutex);
  pendingResizeCancelled = YES;
  hasPendingResize = NO;
  pendingResizeMasks = nil;
}

- (void)applyPendingResizeIfNeeded {
  // Removal and draining both run on the main thread. Retaining the queue's
  // batch keeps the wrapper alive, but must not resize its retired resources.
  if (self.isRemoved || !self.nsView) return;
  NSRect frame = NSZeroRect;
  NSArray *masks = nil;
  uint64_t gen = 0;
  {
    std::lock_guard<std::mutex> lock(pendingResizeMutex);
    if (pendingResizeCancelled || !hasPendingResize) {
      return;
    }
    gen = pendingResizeGeneration.load();
    if (gen == appliedResizeGeneration) {
      return;
    }
    frame = pendingResizeFrame;
    masks = pendingResizeMasks;
    appliedResizeGeneration = gen;
    hasPendingResize = NO;
    pendingResizeMasks = nil;
  }
  if (NSEqualRects(frame, NSZeroRect)) {
    frame = [self renderFrame];
    frame.origin.y = self.nsView.superview.bounds.size.height - NSMaxY(frame);
  }
  [self resizeWithFrame:frame parsedMasks:masks];
}
@end

// Pending resize queue (cross-thread)
static PendingViewResizeQueue g_pendingResizeQueue;
static std::atomic<bool> g_pendingResizeScheduled{false};
static CFRunLoopSourceRef g_pendingResizeSource = nullptr;

static void drainPendingResizes() {
  g_pendingResizeScheduled.store(false);
  auto items = g_pendingResizeQueue.drain();
  for (AbstractView *view in items) {
    if (!view || view.isRemoved)
      continue;
    [view applyPendingResizeIfNeeded];
  }
}

static void pendingResizeSourcePerform(void *info) {
  (void)info;
  drainPendingResizes();
}

static void ensurePendingResizeSource() {
  if (g_pendingResizeSource)
    return;
  CFRunLoopSourceContext ctx = {};
  ctx.perform = pendingResizeSourcePerform;
  g_pendingResizeSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx);
  CFRunLoopAddSource(CFRunLoopGetMain(), g_pendingResizeSource,
                     kCFRunLoopCommonModes);
}

static void schedulePendingResizeDrain() {
  if (g_pendingResizeScheduled.exchange(true))
    return;
  dispatch_async(dispatch_get_main_queue(), ^{
    ensurePendingResizeSource();
    CFRunLoopSourceSignal(g_pendingResizeSource);
    CFRunLoopWakeUp(CFRunLoopGetMain());
  });
}

@implementation ContainerView
- (instancetype)initWithFrame:(NSRect)frameRect {
  self = [super initWithFrame:frameRect];
  if (self) {
    self.abstractViews = [NSMutableArray array];
    [self updateTrackingAreas];
  }
  return self;
}

- (void)updateTrackingAreas {
  for (NSTrackingArea *area in self.trackingAreas) {
    [self removeTrackingArea:area];
  }
  NSTrackingArea *mouseTrackingArea = [[NSTrackingArea alloc]
      initWithRect:self.bounds
           options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow
             owner:self
          userInfo:nil];
  [self addTrackingArea:mouseTrackingArea];
}

- (void)mouseMoved:(NSEvent *)event {
  NSPoint mouseLocation = [self convertPoint:[event locationInWindow]
                                    fromView:nil];
  [self updateActiveWebviewForMousePosition:mouseLocation];
}

// This function tries to figure out which "abstractView" should be interactive
// vs mirrored, based on mouse position and layering.
- (void)updateActiveWebviewForMousePosition:(NSPoint)mouseLocation {
  BOOL stillSearching = YES;

  for (AbstractView *abstractView in self.abstractViews) {
    NSView *subview = abstractView.nsView;
    if (abstractView.isRemoved || !subview || subview.hidden || subview.superview != self)
      continue;
    [abstractView repairMirrorPresentation];

    if (abstractView.isMousePassthroughEnabled) {
      [abstractView toggleMirrorMode:YES];
      continue;
    }

    if (stillSearching) {
      NSRect subviewRenderLayerFrame = [abstractView renderFrame];
      if (NSPointInRect(mouseLocation,
                        subviewRenderLayerFrame)) { // && !subview.hidden) {
        CAShapeLayer *maskLayer = (CAShapeLayer *)subview.layer.mask;
        CGPathRef maskPath = maskLayer ? maskLayer.path : NULL;
        if (maskPath) {
          CGFloat mouseXInWebview =
              mouseLocation.x - subviewRenderLayerFrame.origin.x;
          CGFloat mouseYInWebview =
              mouseLocation.y - subviewRenderLayerFrame.origin.y;

          // Note: WKWebkit uses geometryFlipped so the y coordinate is from the
          // top not the bottom (the default on osx is from the bottom). The
          // mouse y coordinate is from the bottom so we need to invert it to
          // match the layer geometry
          if (subview.layer.geometryFlipped) {
            mouseYInWebview =
                subviewRenderLayerFrame.size.height -
                (mouseLocation.y - subviewRenderLayerFrame.origin.y);
          }

          CGPoint mousePositionInMaskPath =
              CGPointMake(mouseXInWebview, mouseYInWebview);

          if (!CGPathContainsPoint(maskPath, NULL, mousePositionInMaskPath,
                                   true)) {
            [abstractView toggleMirrorMode:YES];
            continue;
          }
        }

        [abstractView toggleMirrorMode:NO];
        stillSearching = NO;
        continue;
      }
    }
    [abstractView toggleMirrorMode:YES];
  }
}

- (void)addAbstractView:(AbstractView *)abstractView {
  // Add to front of array so it's top-most first
  [self.abstractViews insertObject:abstractView atIndex:0];
}

- (void)removeAbstractView:(AbstractView *)view {
  NSUInteger index = [self.abstractViews indexOfObjectIdenticalTo:view];
  if (index == NSNotFound) return;
  [view cancelPendingResize];
  g_pendingResizeQueue.remove(view);
  [self.abstractViews removeObjectAtIndex:index];
}

- (void)dealloc {
  for (AbstractView *view in self.abstractViews) {
    [view cancelPendingResize];
    g_pendingResizeQueue.remove(view);
  }
}
@end

// ----------------------- CEF OSR View Implementation -----------------------

@implementation CEFOSRView

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
  (void)event;
  return YES;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
  self = [super initWithFrame:frameRect];
  if (self) {
    self.wantsLayer = YES;
    self.layer.backgroundColor = [[NSColor clearColor] CGColor];
    self.layer.opaque = NO;

    _bufferLock = [[NSLock alloc] init];
    _pixelBuffer = NULL;
    _renderBuffer = NULL;
    _pixelBufferSize = 0;
    _bufferWidth = 0;
    _bufferHeight = 0;
    _hasNewFrame = NO;

    // Set up tracking area for mouse events
    [self updateTrackingAreas];
  }
  return self;
}

- (void)dealloc {
  [_bufferLock lock];
  if (_pixelBuffer) {
    free(_pixelBuffer);
    _pixelBuffer = NULL;
  }
  if (_renderBuffer) {
    free(_renderBuffer);
    _renderBuffer = NULL;
  }
  [_bufferLock unlock];

  // Clean up the heap-allocated browser pointer
  if (_cefBrowser) {
    CefRefPtr<CefBrowser> *browserPtr = (CefRefPtr<CefBrowser> *)_cefBrowser;
    delete browserPtr;
    _cefBrowser = NULL;
  }
}

- (void)updateTrackingAreas {
  if (self.trackingArea) {
    [self removeTrackingArea:self.trackingArea];
  }
  self.trackingArea = [[NSTrackingArea alloc]
      initWithRect:self.bounds
           options:(NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                    NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
             owner:self
          userInfo:nil];
  [self addTrackingArea:self.trackingArea];
}

- (BOOL)isFlipped {
  return YES; // CEF uses top-left origin
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)canBecomeKeyView {
  return YES;
}

- (void)setCefBrowser:(void *)browser {
  _cefBrowser =
      browser; // Use backing ivar directly to avoid recursive setter call
}

- (void)updateBuffer:(const void *)buffer width:(int)width height:(int)height {
  NSLog(@"DEBUG OSR updateBuffer: Enter, buffer=%p, width=%d, height=%d",
        buffer, width, height);

  if (!buffer || width <= 0 || height <= 0) {
    NSLog(@"DEBUG OSR updateBuffer: Invalid params, returning");
    return;
  }

  // Sanity check for reasonable buffer sizes (max 8K resolution)
  if (width > 8192 || height > 8192) {
    NSLog(@"DEBUG OSR updateBuffer: Size too large, returning");
    return;
  }

  size_t requiredSize = (size_t)width * (size_t)height * 4; // BGRA

  // Sanity check for allocation size (max 256MB)
  if (requiredSize > 256 * 1024 * 1024) {
    NSLog(@"DEBUG OSR updateBuffer: Required size too large, returning");
    return;
  }

  NSLog(@"DEBUG OSR updateBuffer: About to lock, _bufferLock=%p", _bufferLock);
  [_bufferLock lock];
  NSLog(@"DEBUG OSR updateBuffer: Lock acquired");

  // Reallocate buffer if needed
  if (_pixelBufferSize < requiredSize) {
    NSLog(@"DEBUG OSR updateBuffer: Reallocating buffer from %zu to %zu",
          _pixelBufferSize, requiredSize);
    if (_pixelBuffer) {
      free(_pixelBuffer);
      _pixelBuffer = NULL;
    }
    _pixelBuffer = malloc(requiredSize);
    if (_pixelBuffer) {
      _pixelBufferSize = requiredSize;
      NSLog(@"DEBUG OSR updateBuffer: Buffer allocated at %p", _pixelBuffer);
    } else {
      _pixelBufferSize = 0;
      NSLog(@"DEBUG OSR updateBuffer: Buffer allocation failed!");
      [_bufferLock unlock];
      return;
    }
  }

  NSLog(@"DEBUG OSR updateBuffer: About to memcpy %zu bytes", requiredSize);
  memcpy(_pixelBuffer, buffer, requiredSize);
  _bufferWidth = width;
  _bufferHeight = height;
  _hasNewFrame = YES;

  [_bufferLock unlock];
  NSLog(@"DEBUG OSR updateBuffer: Lock released, requesting redraw");

  // Request redraw on main thread
  dispatch_async(dispatch_get_main_queue(), ^{
    [self setNeedsDisplay:YES];
  });
  NSLog(@"DEBUG OSR updateBuffer: Exit");
}

- (void)drawRect:(NSRect)dirtyRect {
  NSLog(@"DEBUG OSR drawRect: Enter");
  [_bufferLock lock];

  if (!_pixelBuffer || _bufferWidth == 0 || _bufferHeight == 0) {
    [_bufferLock unlock];
    NSLog(@"DEBUG OSR drawRect: No buffer, returning");
    return;
  }

  // Copy to render buffer to minimize lock time
  size_t bufferSize = (size_t)_bufferWidth * (size_t)_bufferHeight * 4;
  if (!_renderBuffer || _hasNewFrame) {
    if (_renderBuffer)
      free(_renderBuffer);
    _renderBuffer = malloc(bufferSize);
    if (_renderBuffer) {
      memcpy(_renderBuffer, _pixelBuffer, bufferSize);
    }
    _hasNewFrame = NO;
  }

  int width = _bufferWidth;
  int height = _bufferHeight;
  void *renderData = _renderBuffer;

  [_bufferLock unlock];

  if (!renderData) {
    NSLog(@"DEBUG OSR drawRect: No render data, returning");
    return;
  }

  CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
  if (!context) {
    NSLog(@"DEBUG OSR drawRect: No context, returning");
    return;
  }

  NSLog(@"DEBUG OSR drawRect: Creating bitmap context %dx%d", width, height);

  // Create a CGImage from the pixel buffer (BGRA format)
  CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
  CGContextRef bitmapContext =
      CGBitmapContextCreate(renderData, width, height,
                            8,         // bits per component
                            width * 4, // bytes per row
                            colorSpace,
                            (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
                                kCGBitmapByteOrder32Little // BGRA
      );

  if (bitmapContext) {
    CGImageRef image = CGBitmapContextCreateImage(bitmapContext);
    if (image) {
      // CGContextDrawImage draws with origin at bottom-left, but CEF renders
      // with origin at top-left We need to flip the context to draw correctly
      CGContextSaveGState(context);

      // Flip the context: translate to bottom and scale y by -1
      CGContextTranslateCTM(context, 0, self.bounds.size.height);
      CGContextScaleCTM(context, 1.0, -1.0);

      CGRect drawRect =
          CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);
      CGContextDrawImage(context, drawRect, image);

      CGContextRestoreGState(context);
      CGImageRelease(image);
    }
    CGContextRelease(bitmapContext);
  }
  CGColorSpaceRelease(colorSpace);
  NSLog(@"DEBUG OSR drawRect: Exit");
}

// Mouse event handling - forward to CEF
- (void)sendMouseEvent:(NSEvent *)event type:(int)type {
  if (!self.cefBrowser)
    return;

  CefRefPtr<CefBrowser> *browserPtr = (CefRefPtr<CefBrowser> *)self.cefBrowser;
  if (!browserPtr || !(*browserPtr))
    return;

  CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
  if (!host)
    return;

  NSPoint point = [self convertPoint:[event locationInWindow] fromView:nil];

  CefMouseEvent cefEvent;
  cefEvent.x = (int)point.x;
  cefEvent.y = (int)point.y;
  cefEvent.modifiers = 0;

  if ([event modifierFlags] & NSEventModifierFlagShift)
    cefEvent.modifiers |= EVENTFLAG_SHIFT_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagControl)
    cefEvent.modifiers |= EVENTFLAG_CONTROL_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagOption)
    cefEvent.modifiers |= EVENTFLAG_ALT_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagCommand)
    cefEvent.modifiers |= EVENTFLAG_COMMAND_DOWN;

  CefBrowserHost::MouseButtonType buttonType = MBT_LEFT;
  if ([event type] == NSEventTypeRightMouseDown ||
      [event type] == NSEventTypeRightMouseUp) {
    buttonType = MBT_RIGHT;
  } else if ([event type] == NSEventTypeOtherMouseDown ||
             [event type] == NSEventTypeOtherMouseUp) {
    buttonType = MBT_MIDDLE;
  }

  if (type == 0) { // Move
    host->SendMouseMoveEvent(cefEvent, false);
  } else if (type == 1) { // Down
    host->SendMouseClickEvent(cefEvent, buttonType, false,
                             static_cast<int>(event.clickCount));
  } else if (type == 2) { // Up
    host->SendMouseClickEvent(cefEvent, buttonType, true,
                             static_cast<int>(event.clickCount));
  }
}

- (void)mouseDown:(NSEvent *)event {
  [self sendMouseEvent:event type:1];
}
- (void)mouseUp:(NSEvent *)event {
  [self sendMouseEvent:event type:2];
}
- (void)mouseMoved:(NSEvent *)event {
  [self sendMouseEvent:event type:0];
}
- (void)mouseDragged:(NSEvent *)event {
  [self sendMouseEvent:event type:0];
}
- (void)rightMouseDown:(NSEvent *)event {
  [self sendMouseEvent:event type:1];
}
- (void)rightMouseUp:(NSEvent *)event {
  [self sendMouseEvent:event type:2];
}
- (void)rightMouseDragged:(NSEvent *)event {
  [self sendMouseEvent:event type:0];
}

- (void)scrollWheel:(NSEvent *)event {
  if (!self.cefBrowser)
    return;

  CefRefPtr<CefBrowser> *browserPtr = (CefRefPtr<CefBrowser> *)self.cefBrowser;
  if (!browserPtr || !(*browserPtr))
    return;

  CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
  if (!host)
    return;

  NSPoint point = [self convertPoint:[event locationInWindow] fromView:nil];

  CefMouseEvent cefEvent;
  cefEvent.x = (int)point.x;
  cefEvent.y = (int)point.y;
  cefEvent.modifiers = 0;

  int deltaX = (int)([event scrollingDeltaX] * 10);
  int deltaY = (int)([event scrollingDeltaY] * 10);

  host->SendMouseWheelEvent(cefEvent, deltaX, deltaY);
}

// Keyboard event handling
- (void)keyDown:(NSEvent *)event {
  if (!self.cefBrowser)
    return;

  CefRefPtr<CefBrowser> *browserPtr = (CefRefPtr<CefBrowser> *)self.cefBrowser;
  if (!browserPtr || !(*browserPtr))
    return;

  CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
  if (!host)
    return;

  CefKeyEvent cefEvent;
  cefEvent.type = KEYEVENT_RAWKEYDOWN;
  cefEvent.native_key_code = [event keyCode];
  cefEvent.windows_key_code = [event keyCode];
  cefEvent.modifiers = 0;

  if ([event modifierFlags] & NSEventModifierFlagShift)
    cefEvent.modifiers |= EVENTFLAG_SHIFT_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagControl)
    cefEvent.modifiers |= EVENTFLAG_CONTROL_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagOption)
    cefEvent.modifiers |= EVENTFLAG_ALT_DOWN;
  if ([event modifierFlags] & NSEventModifierFlagCommand)
    cefEvent.modifiers |= EVENTFLAG_COMMAND_DOWN;

  host->SendKeyEvent(cefEvent);

  // Also send char event for text input
  NSString *chars = [event characters];
  if ([chars length] > 0) {
    cefEvent.type = KEYEVENT_CHAR;
    cefEvent.character = [chars characterAtIndex:0];
    cefEvent.unmodified_character = cefEvent.character;
    host->SendKeyEvent(cefEvent);
  }
}

- (void)keyUp:(NSEvent *)event {
  if (!self.cefBrowser)
    return;

  CefRefPtr<CefBrowser> *browserPtr = (CefRefPtr<CefBrowser> *)self.cefBrowser;
  if (!browserPtr || !(*browserPtr))
    return;

  CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
  if (!host)
    return;

  CefKeyEvent cefEvent;
  cefEvent.type = KEYEVENT_KEYUP;
  cefEvent.native_key_code = [event keyCode];
  cefEvent.windows_key_code = [event keyCode];
  cefEvent.modifiers = 0;

  host->SendKeyEvent(cefEvent);
}

- (void)flagsChanged:(NSEvent *)event {
  // Handle modifier key changes if needed
}

- (BOOL)becomeFirstResponder {
  BOOL result = [super becomeFirstResponder];
  if (result && self.cefBrowser) {
    CefRefPtr<CefBrowser> *browserPtr =
        (CefRefPtr<CefBrowser> *)self.cefBrowser;
    if (browserPtr && *browserPtr) {
      CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
      if (host) {
        host->SetFocus(true);
      }
    }
  }
  return result;
}

- (BOOL)resignFirstResponder {
  if (self.cefBrowser) {
    CefRefPtr<CefBrowser> *browserPtr =
        (CefRefPtr<CefBrowser> *)self.cefBrowser;
    if (browserPtr && *browserPtr) {
      CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
      if (host) {
        host->SetFocus(false);
      }
    }
  }
  return [super resignFirstResponder];
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (self.window) {
    // Request focus when added to window
    [self.window makeFirstResponder:self];
  }
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];

  // Notify CEF of size change
  if (self.cefBrowser) {
    CefRefPtr<CefBrowser> *browserPtr =
        (CefRefPtr<CefBrowser> *)self.cefBrowser;
    if (browserPtr && *browserPtr) {
      CefRefPtr<CefBrowserHost> host = (*browserPtr)->GetHost();
      if (host) {
        host->WasResized();
      }
    }
  }
}

@end

// ----------------------- URL Scheme & Navigation Delegates
// -----------------------

static NSData *inlineHTMLData(uint32_t webviewId) {
  const auto html = webviewHTML.snapshot(webviewId);
  if (!html) return [@"<html><body>No content set</body></html>" dataUsingEncoding:NSUTF8StringEncoding];
  // WebKit may retain the response after replacement or removal. Capture the
  // immutable document in NSData's deallocator to keep its bytes alive.
  return [[NSData alloc] initWithBytesNoCopy:(void *)html->data() length:html->size()
      deallocator:^(void *, NSUInteger) { (void)html; }];
}

@implementation MyURLSchemeHandler
- (void)webView:(WKWebView *)webView
    startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
  NSURL *url = urlSchemeTask.request.URL;
  NSString *urlString = url.absoluteString;
  NSString *relativePath = nil;
  NSData *data = nil;

  if ([urlString hasPrefix:@"views://"] && self.allowViews) {
    relativePath = normalizeViewsRelativePath(urlString);
    if ([relativePath isEqualToString:@"internal/index.html"]) {
      data = inlineHTMLData(self.webviewId);
    } else {
      data = readViewsFileWithRoot(urlString.UTF8String, self.viewsRoot);
    }
  } else if ([urlString hasPrefix:@"appdata://"] && self.allowAppData) {
    relativePath = normalizeAppDataRelativePath(urlString);
    data = readAppDataFile(urlString.UTF8String);
  } else {
    NSLog(@"Unknown URL format: %@", urlString);
  }

  if (relativePath && data.length > 0) {
    NSString *mimeType = [NSString stringWithUTF8String:
        electrobun::mimeTypeForPath(relativePath.UTF8String)];
    NSDictionary *headers = @{
      @"Content-Type" : mimeType,
      @"Access-Control-Allow-Origin" : @"*",
      @"X-Content-Type-Options" : @"nosniff",
    };
    NSHTTPURLResponse *response =
        [[NSHTTPURLResponse alloc] initWithURL:url
                                    statusCode:200
                                   HTTPVersion:@"HTTP/1.1"
                                  headerFields:headers];
    [urlSchemeTask didReceiveResponse:response];
    [urlSchemeTask didReceiveData:data];
    [urlSchemeTask didFinish];
  } else {
    // Missing and rejected paths are normal URL failures. In particular,
    // traversal tests intentionally reach this branch.
    NSError *error = [NSError
        errorWithDomain:@"MyURLSchemeHandler"
                   code:404
               userInfo:@{NSLocalizedDescriptionKey : @"Resource not found"}];
    [urlSchemeTask didFailWithError:error];
  }
}
- (void)webView:(WKWebView *)webView
    stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
}
@end

@implementation MyNavigationDelegate
- (BOOL)isLiveFocusSource {
  return self.zigEventHandler && self.isLiveLifecycleSource;
}
- (BOOL)isLiveLifecycleSource {
  WKWebViewImpl *owner = self.focusOwner;
  return owner && !owner.isRemoved &&
         owner.webView.navigationDelegate == self &&
         (!globalAbstractViews || globalAbstractViews[@(self.webviewId)] == owner) &&
         !g_eventLoopStopping.load();
}
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:
                        (void (^)(WKNavigationActionPolicy))decisionHandler {
  self.focusOwner.policyEligible = NO;
  if (![self guardAllowsAction:navigationAction]) {
    [self blockedNavigation:navigationAction];
    decisionHandler(WKNavigationActionPolicyCancel);
    return;
  }
  NSURL *newURL = navigationAction.request.URL;

  // Check if cmd key is held - if so, fire event and block navigation
  BOOL isCmdClick =
      (navigationAction.modifierFlags & NSEventModifierFlagCommand) != 0;

  if (isCmdClick &&
      navigationAction.navigationType == WKNavigationTypeLinkActivated) {
    NSString *eventData = [NSString
        stringWithFormat:
            @"{\"url\":\"%@\",\"isCmdClick\":true,\"modifierFlags\":%lu}",
            newURL.absoluteString,
            (unsigned long)navigationAction.modifierFlags];
    if (self.zigEventHandler)
      self.zigEventHandler(self.webviewId, strdup("new-window-open"),
                           strdup([eventData UTF8String]));
    decisionHandler(WKNavigationActionPolicyCancel);
    return;
  }

  // Check navigation rules synchronously from native-stored rules
  // The rules protect the owning document. An embedded frame has its own
  // browser sandbox and must not be mistaken for replacing that document.
  if (!electrobun::shouldApplyMainFrameNavigationRules(navigationAction)) {
    decisionHandler(navigationAction.shouldPerformDownload
                        ? WKNavigationActionPolicyDownload
                        : WKNavigationActionPolicyAllow);
    return;
  }
  AbstractView *abstractView =
      [globalAbstractViews objectForKey:@(self.webviewId)];
  BOOL shouldAllow =
      abstractView
          ? [abstractView shouldAllowNavigationToURL:newURL.absoluteString]
          : YES;

  // Fire will-navigate event with allowed status
  NSString *eventData = [NSString
      stringWithFormat:@"{\"url\":\"%@\",\"allowed\":%@}",
                       newURL.absoluteString, shouldAllow ? @"true" : @"false"];
  if (self.zigEventHandler)
    self.zigEventHandler(self.webviewId, strdup("will-navigate"),
                         strdup([eventData UTF8String]));

  // Check if this navigation action should trigger a download
  if (navigationAction.shouldPerformDownload) {
    decisionHandler(WKNavigationActionPolicyDownload);
  } else {
    if (!shouldAllow) [self blockedNavigation:navigationAction];
    decisionHandler(shouldAllow ? WKNavigationActionPolicyAllow
                                : WKNavigationActionPolicyCancel);
  }
}

- (void)webView:(WKWebView *)webView
    didFinishNavigation:(WKNavigation *)navigation {
  [super webView:webView didFinishNavigation:navigation];
  self.hasFinishedNavigation = YES;
  if (self.spellCheckConfigured) {
    electrobun::setContinuousSpellChecking(webView, self.spellCheckEnabled);
  }

  NSString *urlString = webView.URL.absoluteString ?: @"";
  if (urlString.length > 0 && self.zigEventHandler) {
    self.zigEventHandler(self.webviewId, strdup("did-navigate"),
                         strdup(urlString.UTF8String));
  }
}
- (void)webView:(WKWebView *)webView
    didCommitNavigation:(WKNavigation *)navigation {
  [super webView:webView didCommitNavigation:navigation];
  NSString *urlString = webView.URL.absoluteString ?: @"";
  if (urlString.length > 0 && self.zigEventHandler) {
    self.zigEventHandler(self.webviewId, strdup("did-commit-navigation"),
                         strdup(urlString.UTF8String));
  }
}

// Called when navigationAction policy returns .download
- (void)webView:(WKWebView *)webView
     navigationAction:(WKNavigationAction *)navigationAction
    didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
  if (!self.focusOwner.canDownload) return [download cancel:nil];
  NSLog(@"DEBUG WKWebView Download: Navigation action became download");
  download.delegate = self.focusOwner.downloads ?: (id<WKDownloadDelegate>)self;
}

// Called when navigationResponse policy returns .download
- (void)webView:(WKWebView *)webView
    navigationResponse:(WKNavigationResponse *)navigationResponse
     didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
  if (!self.focusOwner.canDownload) return [download cancel:nil];
  NSLog(@"DEBUG WKWebView Download: Navigation response became download");
  download.delegate = self.focusOwner.downloads ?: (id<WKDownloadDelegate>)self;
}

// WKDownloadDelegate methods
- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)suggestedFilename
                 completionHandler:
                     (void (^)(NSURL *_Nullable destination))completionHandler
    API_AVAILABLE(macos(11.3)) {
  WKWebViewImpl *owner = self.focusOwner;
  if (!owner.canDownload) return completionHandler(nil);
  // The host may have opted in between navigation and the response.
  if (owner.downloads) {
    [owner.downloads download:download decideDestinationUsingResponse:response
            suggestedFilename:suggestedFilename completionHandler:completionHandler];
    return;
  }
  NSLog(@"DEBUG WKWebView Download: Deciding destination for %@",
        suggestedFilename);

  // Get the Downloads folder
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory,
                                                       NSUserDomainMask, YES);
  NSString *downloadsDirectory = [paths firstObject];

  if (downloadsDirectory) {
    NSString *destinationPath =
        [downloadsDirectory stringByAppendingPathComponent:suggestedFilename];

    // Handle duplicate filenames by appending a number
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *basePath = [destinationPath stringByDeletingPathExtension];
    NSString *extension = [destinationPath pathExtension];
    int counter = 1;

    while ([fileManager fileExistsAtPath:destinationPath]) {
      if (extension.length > 0) {
        destinationPath = [NSString
            stringWithFormat:@"%@ (%d).%@", basePath, counter, extension];
      } else {
        destinationPath =
            [NSString stringWithFormat:@"%@ (%d)", basePath, counter];
      }
      counter++;
    }

    NSURL *destinationURL = [NSURL fileURLWithPath:destinationPath];
    NSLog(@"DEBUG WKWebView Download: Saving to %@", destinationPath);

    // Store the path for this download so we can reference it in completion
    // handlers
    if (!self.downloadPaths) {
      self.downloadPaths = [NSMutableDictionary dictionary];
    }
    [self.downloadPaths
        setObject:destinationPath
           forKey:[NSValue valueWithNonretainedObject:download]];

    // Observe download progress via KVO
    if (!self.observedDownloads) {
      self.observedDownloads = [NSMutableSet set];
    }
    [self.observedDownloads addObject:download];
    [download.progress addObserver:self
                        forKeyPath:@"fractionCompleted"
                           options:NSKeyValueObservingOptionNew
                           context:NULL];

    // Send download-started event
    if (self.zigEventHandler) {
      // Use NSJSONSerialization for proper escaping
      NSDictionary *eventDict =
          @{@"filename" : suggestedFilename, @"path" : destinationPath};
      NSData *jsonData = [NSJSONSerialization dataWithJSONObject:eventDict
                                                         options:0
                                                           error:nil];
      NSString *eventData =
          [[NSString alloc] initWithData:jsonData
                                encoding:NSUTF8StringEncoding];
      self.zigEventHandler(self.webviewId, strdup("download-started"),
                           strdup([eventData UTF8String]));
    }

    completionHandler(owner.canDownload ? destinationURL : nil);
  } else {
    NSLog(@"ERROR WKWebView Download: Could not find Downloads directory");
    completionHandler(nil);
  }
}

- (void)retireLegacyDownloads {
  for (WKDownload *download in self.observedDownloads) {
    download.delegate = nil;
    [download.progress removeObserver:self forKeyPath:@"fractionCompleted"];
    [download cancel:nil];
  }
  [self.observedDownloads removeAllObjects];
  [self.downloadPaths removeAllObjects];
}

- (void)downloadDidFinish:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
  NSLog(@"DEBUG WKWebView Download: Download finished successfully");

  // Remove KVO observer
  if ([self.observedDownloads containsObject:download]) {
    [download.progress removeObserver:self forKeyPath:@"fractionCompleted"];
    [self.observedDownloads removeObject:download];
  }

  // Send download-completed event
  if (self.zigEventHandler) {
    NSString *path = [self.downloadPaths
        objectForKey:[NSValue valueWithNonretainedObject:download]];
    NSString *filename = [path lastPathComponent] ?: @"";
    // Use NSJSONSerialization for proper escaping
    NSDictionary *eventDict = @{@"filename" : filename, @"path" : path ?: @""};
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:eventDict
                                                       options:0
                                                         error:nil];
    NSString *eventData = [[NSString alloc] initWithData:jsonData
                                                encoding:NSUTF8StringEncoding];
    self.zigEventHandler(self.webviewId, strdup("download-completed"),
                         strdup([eventData UTF8String]));

    // Clean up
    [self.downloadPaths
        removeObjectForKey:[NSValue valueWithNonretainedObject:download]];
  }
}

- (void)download:(WKDownload *)download
    didFailWithError:(NSError *)error
          resumeData:(NSData *)resumeData API_AVAILABLE(macos(11.3)) {
  NSLog(@"ERROR WKWebView Download: Download failed with error: %@",
        error.localizedDescription);

  // Remove KVO observer
  if ([self.observedDownloads containsObject:download]) {
    [download.progress removeObserver:self forKeyPath:@"fractionCompleted"];
    [self.observedDownloads removeObject:download];
  }

  // Send download-failed event
  if (self.zigEventHandler) {
    NSString *path = [self.downloadPaths
        objectForKey:[NSValue valueWithNonretainedObject:download]];
    NSString *filename = [path lastPathComponent] ?: @"";
    // Use NSJSONSerialization for proper escaping
    NSDictionary *eventDict = @{
      @"filename" : filename,
      @"path" : path ?: @"",
      @"error" : error.localizedDescription
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:eventDict
                                                       options:0
                                                         error:nil];
    NSString *eventData = [[NSString alloc] initWithData:jsonData
                                                encoding:NSUTF8StringEncoding];
    self.zigEventHandler(self.webviewId, strdup("download-failed"),
                         strdup([eventData UTF8String]));

    // Clean up
    [self.downloadPaths
        removeObjectForKey:[NSValue valueWithNonretainedObject:download]];
  }
}

// KVO observer for download progress
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
  if ([keyPath isEqualToString:@"fractionCompleted"]) {
    NSProgress *progress = (NSProgress *)object;
    int percent = (int)(progress.fractionCompleted * 100);

    // Send download-progress event
    if (self.zigEventHandler) {
      NSString *eventData =
          [NSString stringWithFormat:@"{\"progress\":%d}", percent];
      self.zigEventHandler(self.webviewId, strdup("download-progress"),
                           strdup([eventData UTF8String]));
    }
  }
}
@end

@implementation MyWebViewUIDelegate
- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {

  if (self.guarded) return nil;
  // Check if this is a cmd+click or a traditional popup window request
  BOOL isCmdClick =
      (navigationAction.modifierFlags & NSEventModifierFlagCommand) != 0;
  BOOL isNewWindow = !navigationAction.targetFrame.isMainFrame || isCmdClick;

  if (isNewWindow) {
    NSString *eventData = [NSString
        stringWithFormat:
            @"{\"url\":\"%@\",\"isCmdClick\":%@,\"modifierFlags\":%lu}",
            navigationAction.request.URL.absoluteString,
            isCmdClick ? @"true" : @"false",
            (unsigned long)navigationAction.modifierFlags];

    if (self.zigEventHandler) {
      // Use strdup to create a persistent copy of the string for the FFI
      // callback
      char *eventDataCopy = strdup([eventData UTF8String]);
      self.zigEventHandler(self.webviewId, strdup("new-window-open"),
                           eventDataCopy);
    } else {
      NSLog(@"[NEW_WINDOW] ERROR: zigEventHandler is NULL!");
    }
  }
  return nil;
}

// Handle file input elements (<input type="file">)
- (void)webView:(WKWebView *)webView
    runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
              initiatedByFrame:(WKFrameInfo *)frame
             completionHandler:
                 (void (^)(NSArray<NSURL *> *_Nullable URLs))completionHandler {

  if (self.guarded) {
    completionHandler(nil);
    return;
  }
  NSOpenPanel *openPanel = [NSOpenPanel openPanel];

  // Configure the panel based on parameters
  [openPanel setAllowsMultipleSelection:parameters.allowsMultipleSelection];
  [openPanel setCanChooseDirectories:parameters.allowsDirectories];
  [openPanel setCanChooseFiles:YES];

  // Note: WKOpenPanelParameters doesn't expose acceptedMIMETypes in older
  // versions The file filtering will be handled by the web page's input element
  // accept attribute For now, we'll keep the dialog open to all file types and
  // let the web page handle filtering

  // Run the panel synchronously to avoid block capture issues
  NSInteger response = [openPanel runModal];
  if (response == NSModalResponseOK) {
    completionHandler(openPanel.URLs);
  } else {
    completionHandler(nil);
  }
}

- (void)webView:(WKWebView *)webView
    requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)origin
                          initiatedByFrame:(WKFrameInfo *)frame
                                      type:(WKMediaCaptureType)type
                           decisionHandler:
                               (void (^)(WKPermissionDecision decision))
                                   decisionHandler {

  if (self.restricted) {
    decisionHandler(WKPermissionDecisionDeny);
    return;
  }
  NSString *originString =
      [NSString stringWithFormat:@"%@://%@", origin.protocol, origin.host];
  std::string originStd = [originString UTF8String];

  NSLog(@"WKWebView: Media capture permission requested for %@ (type: %ld)",
        originString, (long)type);

  // views:// is the app's own bundled-asset shell — always trusted, never
  // prompt.
  if ([origin.protocol isEqualToString:@"views"]) {
    decisionHandler(WKPermissionDecisionGrant);
    return;
  }

  // Check cache first
  PermissionStatus cachedStatus =
      getPermissionFromCache(originStd, PermissionType::USER_MEDIA);

  if (cachedStatus == PermissionStatus::ALLOWED) {
    NSLog(@"WKWebView: Using cached permission: User previously allowed media "
          @"access for %@",
          originString);
    decisionHandler(WKPermissionDecisionGrant);
    return;
  } else if (cachedStatus == PermissionStatus::DENIED) {
    NSLog(@"WKWebView: Using cached permission: User previously blocked media "
          @"access for %@",
          originString);
    decisionHandler(WKPermissionDecisionDeny);
    return;
  }

  // No cached permission, show dialog
  NSLog(@"WKWebView: No cached permission found for %@, showing dialog",
        originString);

  NSString *message;
  NSString *title;

  switch (type) {
  case WKMediaCaptureTypeCamera:
    message =
        @"This page wants to access your camera.\n\nDo you want to allow this?";
    title = @"Camera Access";
    break;
  case WKMediaCaptureTypeMicrophone:
    message = @"This page wants to access your microphone.\n\nDo you want to "
              @"allow this?";
    title = @"Microphone Access";
    break;
  case WKMediaCaptureTypeCameraAndMicrophone:
    message = @"This page wants to access your camera and microphone.\n\nDo "
              @"you want to allow this?";
    title = @"Camera & Microphone Access";
    break;
  default:
    message = @"This page wants to access your media devices.\n\nDo you want "
              @"to allow this?";
    title = @"Media Access";
    break;
  }

  // Show macOS native alert
  NSAlert *alert = [[NSAlert alloc] init];
  [alert setMessageText:title];
  [alert setInformativeText:message];
  [alert addButtonWithTitle:@"Allow"];
  [alert addButtonWithTitle:@"Block"];
  [alert setAlertStyle:NSAlertStyleInformational];

  NSModalResponse response = [alert runModal];

  // Handle response and cache the decision
  if (response == NSAlertFirstButtonReturn) { // Allow
    decisionHandler(WKPermissionDecisionGrant);
    cachePermission(originStd, PermissionType::USER_MEDIA,
                    PermissionStatus::ALLOWED);
    NSLog(@"WKWebView: User allowed media access for %@ (cached)",
          originString);
  } else { // Block
    decisionHandler(WKPermissionDecisionDeny);
    cachePermission(originStd, PermissionType::USER_MEDIA,
                    PermissionStatus::DENIED);
    NSLog(@"WKWebView: User blocked media access for %@ (cached)",
          originString);
  }
}

- (void)webView:(WKWebView *)webView
    requestGeolocationPermissionForOrigin:(WKSecurityOrigin *)origin
                         initiatedByFrame:(WKFrameInfo *)frame
                          decisionHandler:
                              (void (^)(WKPermissionDecision decision))
                                  decisionHandler {

  if (self.restricted) {
    decisionHandler(WKPermissionDecisionDeny);
    return;
  }
  NSString *originString =
      [NSString stringWithFormat:@"%@://%@", origin.protocol, origin.host];
  std::string originStd = [originString UTF8String];

  NSLog(@"WKWebView: Geolocation permission requested for %@", originString);

  // views:// is the app's own bundled-asset shell — always trusted, never
  // prompt.
  if ([origin.protocol isEqualToString:@"views"]) {
    decisionHandler(WKPermissionDecisionGrant);
    return;
  }

  // Check cache first
  PermissionStatus cachedStatus =
      getPermissionFromCache(originStd, PermissionType::GEOLOCATION);

  if (cachedStatus == PermissionStatus::ALLOWED) {
    NSLog(@"WKWebView: Using cached permission: User previously allowed "
          @"location access for %@",
          originString);
    decisionHandler(WKPermissionDecisionGrant);
    return;
  } else if (cachedStatus == PermissionStatus::DENIED) {
    NSLog(@"WKWebView: Using cached permission: User previously blocked "
          @"location access for %@",
          originString);
    decisionHandler(WKPermissionDecisionDeny);
    return;
  }

  // No cached permission, show dialog
  NSLog(@"WKWebView: No cached permission found for %@, showing dialog",
        originString);

  NSString *message =
      @"This page wants to access your location.\n\nDo you want to allow this?";
  NSString *title = @"Location Access";

  // Show macOS native alert
  NSAlert *alert = [[NSAlert alloc] init];
  [alert setMessageText:title];
  [alert setInformativeText:message];
  [alert addButtonWithTitle:@"Allow"];
  [alert addButtonWithTitle:@"Block"];
  [alert setAlertStyle:NSAlertStyleInformational];

  NSModalResponse response = [alert runModal];

  // Handle response and cache the decision
  if (response == NSAlertFirstButtonReturn) { // Allow
    decisionHandler(WKPermissionDecisionGrant);
    cachePermission(originStd, PermissionType::GEOLOCATION,
                    PermissionStatus::ALLOWED);
    NSLog(@"WKWebView: User allowed location access for %@ (cached)",
          originString);
  } else { // Block
    decisionHandler(WKPermissionDecisionDeny);
    cachePermission(originStd, PermissionType::GEOLOCATION,
                    PermissionStatus::DENIED);
    NSLog(@"WKWebView: User blocked location access for %@ (cached)",
          originString);
  }
}
@end

@implementation MyScriptMessageHandlerWithReply
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:
                     (void (^)(id _Nullable, NSString *_Nullable))replyHandler {
  if (!electrobun::isMainFrameScriptMessage(message)) {
    replyHandler(nil, @"Native messages are only available to the main frame");
    return;
  }
  if (!self.zigCallback || ![message.body isKindOfClass:[NSString class]]) {
    replyHandler(nil, @"Invalid native message");
    return;
  }
  NSString *body = message.body;
  const char *response = self.zigCallback(self.webviewId, body.UTF8String);
  NSString *responseNSString =
      response ? [NSString stringWithUTF8String:response] : @"";
  replyHandler(responseNSString, nil);
}
@end

@implementation MyScriptMessageHandler
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
  // Native handlers are visible to child frames even without an injected
  // preload. Check WebKit's frame identity before accepting any bridge call.
  if (!electrobun::isMainFrameScriptMessage(message) ||
      !self.zigCallback || ![message.body isKindOfClass:[NSString class]])
    return;
  const char *body = [(NSString *)message.body UTF8String];
  if (body)
    self.zigCallback(self.webviewId, body);
}
@end

@implementation ConsoleScriptMessageHandler
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
  if ([message.body isKindOfClass:[NSString class]]) {
    printWebviewConsoleMessage(self.webviewId,
                               [(NSString *)message.body UTF8String]);
  }
}
@end

// ----------------------- WKWebViewImpl -----------------------

static NSArray<NSString *> *ebGuardRules(const char *json) {
  if (!json || strnlen(json, 16385) > 16384) return nil;
  NSData *data = [NSData dataWithBytes:json length:strlen(json)];
  NSArray *rules = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
  if (![rules isKindOfClass:NSArray.class] || rules.count > 128) return nil;
  for (NSString *rule in rules) {
    if (![rule isKindOfClass:NSString.class] || !rule.UTF8String ||
        strlen(rule.UTF8String) != [rule lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return nil;
  }
  return rules;
}

@implementation WKWebViewImpl

- (BOOL)canDownload {
  return !self.downloadsClosed && !self.isRemoved && !self.strictPolicy &&
         !self.navigationGuard && !g_eventLoopStopping.load() &&
         globalAbstractViews[@(self.webviewId)] == self;
}

- (void)closeDownloads {
  if (self.downloadsClosed) return;
  self.downloadsClosed = YES;
  [self.downloads close];
  MyNavigationDelegate *navigation = (MyNavigationDelegate *)self.webView.navigationDelegate;
  [navigation retireLegacyDownloads];
}

- (void)setNavigationRulesFromJSON:(const char *)json {
  if (!self.navigationGuard) return [super setNavigationRulesFromJSON:json];
  NSArray *rules = ebGuardRules(json);
  if (rules) self.navigationRules = rules;
}

- (void)attachPolicy {
  if (!self.webView || (!self.strictPolicy && !self.navigationGuard)) return;
  MyNavigationDelegate *navigation = (MyNavigationDelegate *)self.webView.navigationDelegate;
  MyWebViewUIDelegate *ui = (MyWebViewUIDelegate *)self.webView.UIDelegate;
  ui.restricted = YES;
  if (self.navigationGuard) {
    ui.guarded = YES;
    navigation.navigationGuard = self.navigationGuard;
    return;
  }
  navigation.policy = self.strictPolicy;
  [self.strictPolicy attach:self.webView];
  // WebKit caches optional callbacks at delegate assignment. The lifecycle
  // observer may be installed after an empty sandbox view was created.
  self.webView.navigationDelegate = nil;
  self.webView.navigationDelegate = navigation;
}
- (void)setHidden:(BOOL)hidden {
  [super setHidden:hidden];
  syncWKWebFocus(self.webView.window);
}

- (BOOL)shouldSuppressMirrorMode {
  return !electrobunShouldEnableMirrorMode(self.webView, YES);
}

- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                              url:(const char *)url
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize
              partitionIdentifier:(const char *)partitionIdentifier
               navigationCallback:(DecideNavigationCallback)navigationCallback
              webviewEventHandler:(WebviewEventHandler)webviewEventHandler
               eventBridgeHandler:(HandlePostMessage)eventBridgeHandler
                 bunBridgeHandler:(HandlePostMessage)bunBridgeHandler
            internalBridgeHandler:(HandlePostMessage)internalBridgeHandler
          electrobunPreloadScript:(const char *)electrobunPreloadScript
              customPreloadScript:(const char *)customPreloadScript
                        viewsRoot:(const char *)viewsRoot
                      transparent:(bool)transparent
                          sandbox:(bool)sandbox
               allowViewsProtocol:(bool)allowViewsProtocol
             allowAppDataProtocol:(bool)allowAppDataProtocol {
  self = [super init];
  if (self) {
    self.webviewId = webviewId;
    self.isSandboxed = sandbox;
    self.policyEligible = sandbox && (!url || !*url);
    NSString *viewsRootString = (viewsRoot && strlen(viewsRoot) > 0)
                                    ? [NSString stringWithUTF8String:viewsRoot]
                                    : nil;

    auto inputs = electrobun::WebviewCreationStrings::capture(
        url, partitionIdentifier, electrobunPreloadScript, customPreloadScript);
    // TODO: rewrite this so we can return a reference to the AbstractRenderer
    // and then call init from zig after the handle is added to the webviewMap
    // then we don't need this async stuff
    dispatch_async(dispatch_get_main_queue(), ^{
      // Creation may still be queued when the owner is retired or replaced.
      if (self.isRemoved || (globalAbstractViews && globalAbstractViews[@(webviewId)] != self))
        return;
      // configuration
      WKWebViewConfiguration *configuration =
          [[WKWebViewConfiguration alloc] init];

      configuration.websiteDataStore =
          createDataStoreForPartition(inputs->partition.c_str());

      [configuration.preferences setValue:@YES
                                   forKey:@"developerExtrasEnabled"];
      [configuration.preferences setValue:@YES
                                   forKey:@"elementFullscreenEnabled"];
      [configuration.preferences
          setValue:@YES
            forKey:@"allowsPictureInPictureMediaPlayback"];

      // Add scheme handler
      MyURLSchemeHandler *assetSchemeHandler =
          [[MyURLSchemeHandler alloc] init];
      // TODO: Consider storing views handler globally and not on each
      // AbstractView
      assetSchemeHandler.webviewId = webviewId;
      assetSchemeHandler.viewsRoot = viewsRootString;
      assetSchemeHandler.allowViews = allowViewsProtocol;
      assetSchemeHandler.allowAppData = allowAppDataProtocol;
      [configuration setURLSchemeHandler:assetSchemeHandler
                            forURLScheme:@"views"];
      [configuration setURLSchemeHandler:assetSchemeHandler
                            forURLScheme:@"appdata"];

      // create WKWebView
      self.webView = [[ElectrobunWebView alloc] initWithFrame:frame
                                        configuration:configuration];

      // Only set transparent background for main window webviews
      // (autoResize/fullscreen) Child webviews (OOPIFs) need a visible
      // background to render properly
      if (autoResize) {
        [self.webView setValue:@NO forKey:@"drawsBackground"];
        self.webView.layer.backgroundColor = [[NSColor clearColor] CGColor];
        self.webView.layer.opaque = NO;
      }

      self.webView.autoresizingMask = NSViewNotSizable;

      [self.webView addObserver:self
                     forKeyPath:@"fullscreenState"
                        options:NSKeyValueObservingOptionNew |
                                NSKeyValueObservingOptionOld
                        context:nil];

      if (autoResize) {
        self.fullSize = YES;
      } else {
        self.fullSize = NO;
      }

      // retainObjCObject(self.webView);

      // delegates
      MyNavigationDelegate *navigationDelegate =
          [[MyNavigationDelegate alloc] init];
      navigationDelegate.zigCallback = navigationCallback;
      navigationDelegate.zigEventHandler = webviewEventHandler;
      navigationDelegate.focusOwner = self;
      navigationDelegate.webviewId = webviewId;
      navigationDelegate.spellCheckConfigured =
          self.pendingSpellCheckConfigured;
      navigationDelegate.spellCheckEnabled = self.pendingSpellCheckEnabled;
      self.webView.navigationDelegate = navigationDelegate;
      objc_setAssociatedObject(self.webView, "NavigationDelegate",
                               navigationDelegate,
                               OBJC_ASSOCIATION_RETAIN_NONATOMIC);

      MyWebViewUIDelegate *uiDelegate = [[MyWebViewUIDelegate alloc] init];
      uiDelegate.zigEventHandler = webviewEventHandler;
      uiDelegate.webviewId = webviewId;
      self.webView.UIDelegate = uiDelegate;
      objc_setAssociatedObject(self.webView, "UIDelegate", uiDelegate,
                               OBJC_ASSOCIATION_RETAIN_NONATOMIC);

      // postmessage handlers

      if (shouldForwardWebviewConsole(g_electrobunChannel)) {
        ConsoleScriptMessageHandler *consoleHandler =
            [[ConsoleScriptMessageHandler alloc] init];
        consoleHandler.webviewId = webviewId;
        [self.webView.configuration.userContentController
            addScriptMessageHandler:consoleHandler
                               name:@"electrobunConsole"];
        objc_setAssociatedObject(self.webView, "consoleHandler", consoleHandler,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        NSString *consoleScriptSource =
            [NSString stringWithUTF8String:webviewConsoleForwardingScript()];
        WKUserScript *consoleScript = [[WKUserScript alloc]
              initWithSource:consoleScriptSource
               injectionTime:WKUserScriptInjectionTimeAtDocumentStart
            forMainFrameOnly:false];
        [self.webView.configuration.userContentController
            addUserScript:consoleScript];
      }

      // eventBridge - event-only bridge (always set up for all webviews,
      // including sandboxed)
      MyScriptMessageHandler *eventHandler =
          [[MyScriptMessageHandler alloc] init];
      eventHandler.zigCallback = eventBridgeHandler;
      eventHandler.webviewId = webviewId;
      [self.webView.configuration.userContentController
          addScriptMessageHandler:eventHandler
                             name:[NSString
                                      stringWithUTF8String:"eventBridge"]];
      objc_setAssociatedObject(self.webView, "eventBridgeHandler", eventHandler,
                               OBJC_ASSOCIATION_RETAIN_NONATOMIC);

      // hostBridge/bunBridge aliases and internalBridge - RPC bridges (only for
      // non-sandboxed webviews)
      if (!sandbox) {
        // hostBridge/bunBridge - user RPC bridge
        MyScriptMessageHandler *bunHandler =
            [[MyScriptMessageHandler alloc] init];
        bunHandler.zigCallback = bunBridgeHandler;
        bunHandler.webviewId = webviewId;
        [self.webView.configuration.userContentController
            addScriptMessageHandler:bunHandler
                               name:[NSString
                                        stringWithUTF8String:"hostBridge"]];
        [self.webView.configuration.userContentController
            addScriptMessageHandler:bunHandler
                               name:[NSString
                                        stringWithUTF8String:"bunBridge"]];
        objc_setAssociatedObject(self.webView, "bunBridgeHandler", bunHandler,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        // internalBridge - internal RPC bridge (for webview tags, drag regions,
        // etc.)
        MyScriptMessageHandler *webviewTagHandler =
            [[MyScriptMessageHandler alloc] init];
        webviewTagHandler.zigCallback = internalBridgeHandler;
        webviewTagHandler.webviewId = webviewId;
        [self.webView.configuration.userContentController
            addScriptMessageHandler:webviewTagHandler
                               name:[NSString
                                        stringWithUTF8String:"internalBridge"]];
        objc_setAssociatedObject(self.webView, "webviewTagHandler",
                                 webviewTagHandler,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      }

      // add subview
      [window.contentView addSubview:self.webView
                          positioned:NSWindowAbove
                          relativeTo:nil];
      // For fullSize webviews, use the content view's bounds (excludes title
      // bar) instead of the passed frame which may include the window chrome
      // dimensions.
      NSRect webviewFrame = autoResize ? window.contentView.bounds : frame;
      if (!autoResize) {
        CGFloat adjustedY = window.contentView.bounds.size.height -
                            frame.origin.y - frame.size.height;
        webviewFrame = NSMakeRect(frame.origin.x, adjustedY, frame.size.width,
                                  frame.size.height);
      }
      self.webView.frame = webviewFrame;

      // Ensure the webview is properly layer-backed and visible
      self.webView.wantsLayer = YES;
      self.webView.hidden = self.pendingHidden;

      // For child webviews (non-autoResize), ensure they appear on top
      if (!autoResize) {
        // Bring child webview to front of the view hierarchy
        [self.webView removeFromSuperview];
        [window.contentView addSubview:self.webView
                            positioned:NSWindowAbove
                            relativeTo:nil];
        self.webView.layer.zPosition = 1000;
      }

      ContainerView *containerView = (ContainerView *)window.contentView;
      [containerView addAbstractView:self];
      // self.webView.abstractView = self;

      // Note: in WkWebkit the webview is an NSView
      self.nsView = self.webView;
      if (self.pendingKeyboardFocus && !self.webView.hidden) {
        [self.webView.window makeFirstResponder:self.webView];
      }
      self.pendingKeyboardFocus = NO;
      // The resize drain can run before asynchronous WebKit creation.
      [self applyPendingResizeIfNeeded];

      // Apply deferred initial transparent/passthrough state now that nsView is
      // set
      if (self.pendingStartTransparent) {
        [self setTransparent:YES];
      }
      if (self.pendingStartPassthrough) {
        [self setPassthrough:YES];
      }

      [self addPreloadScriptToWebView:inputs->preload.c_str()];

      // Note: For custom preload scripts we support either inline js or a
      // views:// style url to a js file in the bundled views folder.
      const char *customScript = inputs->custom.c_str();
      if (strncmp(customScript, "views://", 8) == 0) {
        NSData *scriptData =
            readViewsFileWithRoot(customScript, viewsRootString);
        if (scriptData) {
          NSString *scriptString =
              [[NSString alloc] initWithData:scriptData
                                    encoding:NSUTF8StringEncoding];
          const char *scriptCString = [scriptString UTF8String];
          [self updateCustomPreloadScript:scriptCString];
        }
      } else {
        [self updateCustomPreloadScript:customScript];
      }

      [self attachPolicy];
      // Only load URL if it's provided and no HTML content exists
      if (!inputs->url.empty()) {
        // Initialization already owns the main queue. Start this navigation
        // before any loadURL/loadHTML calls queued immediately after creation.
        [self loadURLOnMainThread:[NSString stringWithUTF8String:inputs->url.c_str()]];
      }

      // associate
      objc_setAssociatedObject(self.webView, "WKWebViewImpl", self,
                               OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
  }

  // Add to global tracking map
  if (globalAbstractViews) {
    trackBrowserView(self);
  }

  return self;
}

- (BOOL)setSpellCheck:(BOOL)enabled {
  self.pendingSpellCheckConfigured = YES;
  self.pendingSpellCheckEnabled = enabled;

  SEL selector = electrobun::continuousSpellCheckingSelector();
  if (![WKWebView instancesRespondToSelector:selector]) {
    return NO;
  }

  if (!self.webView) {
    return YES;
  }

  MyNavigationDelegate *navigationDelegate =
      (MyNavigationDelegate *)objc_getAssociatedObject(self.webView,
                                                       "NavigationDelegate");
  navigationDelegate.spellCheckConfigured = YES;
  navigationDelegate.spellCheckEnabled = enabled;
  if (navigationDelegate.hasFinishedNavigation) {
    return electrobun::setContinuousSpellChecking(self.webView, enabled);
  }
  return YES;
}

- (void)loadURL:(const char *)urlString {
  // Copy the string since we're dispatching async
  NSString *urlNSString =
      (urlString ? [NSString stringWithUTF8String:urlString] : @"");

  // Keep public navigation calls in order, including calls from the main
  // thread interleaved with loadHTML.
  dispatch_async(dispatch_get_main_queue(), ^{
    [self loadURLOnMainThread:urlNSString];
  });
}

- (void)loadURLOnMainThread:(NSString *)urlString {
  self.policyEligible = NO;
  if (self.navigationGuard) {
    MyNavigationDelegate *navigation = (MyNavigationDelegate *)self.webView.navigationDelegate;
    if (![navigation allowGuardedHostURL:urlString]) return;
  }
  if (!self.webView) {
    NSLog(@"ERROR: WKWebView loadURL called but webview is nil for webview "
          @"ID: %u",
          self.webviewId);
    return;
  }

  NSURL *url = [NSURL URLWithString:urlString];
  if (!url) {
    NSLog(@"ERROR: WKWebView loadURL invalid URL for webview ID: %u",
          self.webviewId);
    return;
  }
  if (url.isFileURL) {
    NSURL *readAccessURL = [url URLByDeletingLastPathComponent];
    if (!readAccessURL) {
      readAccessURL = url;
    }
    [self.webView loadFileURL:url allowingReadAccessToURL:readAccessURL];
  } else {
    NSURLRequest *request = [NSURLRequest requestWithURL:url];
    [self.webView loadRequest:request];
  }
}

- (void)loadHTML:(const char *)htmlString {
  // The caller's FFI buffer may be freed as soon as this method returns.
  NSString *htmlNSString =
      (htmlString ? [NSString stringWithUTF8String:htmlString] : @"");
  // Ensure the HTML loading happens on the main queue after webview is
  // initialized
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!self.webView) {
      NSLog(@"ERROR: WKWebView loadHTML called but webview is nil for webview "
            @"ID: %u",
            self.webviewId);
      return;
    }

    if (self.navigationGuard) return;
    NSLog(@"DEBUG WKWebView: Loading HTML content for webview %u: %.50s...",
          self.webviewId, htmlNSString.UTF8String);
    self.policyEligible = NO;
    [self.webView loadHTMLString:htmlNSString baseURL:nil];
    NSLog(@"DEBUG WKWebView: loadHTMLString completed for webview ID: %u",
          self.webviewId);
  });
}

- (void)goBack {
  [self.webView goBack];
}
- (void)goForward {
  [self.webView goForward];
}
- (void)reload {
  [self.webView reload];
}

- (void)remove {
  if (self.isRemoved) return;
  self.isRemoved = YES;
  webviewHTML.retire(self.webviewId, (__bridge const void *)self);
  [self closeDownloads];
  [self.strictPolicy detach];
  [self cancelPendingResize];
  g_pendingResizeQueue.remove(self);
  // Direct removal may precede deferred creation or follow ID reuse.
  if (globalAbstractViews[@(self.webviewId)] == self) {
    [globalAbstractViews removeObjectForKey:@(self.webviewId)];
  }
  if (!self.webView) {
    return;
  }

  WKWebView *webViewToClean = self.webView;
  if ([webViewToClean.navigationDelegate isKindOfClass:EBOutputNavigation.class])
    [(EBOutputNavigation *)webViewToClean.navigationDelegate invalidateOutput];

  // Dispatch all cleanup to main queue since WKWebView operations require it
  dispatch_async(dispatch_get_main_queue(), ^{
    [webViewToClean stopLoading];

    // Remove KVO observer
    @try {
      [webViewToClean removeObserver:self forKeyPath:@"fullscreenState"];
    } @catch (NSException *exception) {
      // Observer may not be registered yet if remove is called during init
    }

    // Remove script message handlers — WKUserContentController strongly retains
    // these handlers, preventing WKWebView deallocation
    WKUserContentController *ucc =
        webViewToClean.configuration.userContentController;
    @try {
      [ucc removeScriptMessageHandlerForName:@"eventBridge"];
    } @catch (NSException *e) {
    } @
    try {
      [ucc removeScriptMessageHandlerForName:@"hostBridge"];
    } @catch (NSException *e) {
    } @
    try {
      [ucc removeScriptMessageHandlerForName:@"bunBridge"];
    } @catch (NSException *e) {
    } @
    try {
      [ucc removeScriptMessageHandlerForName:@"internalBridge"];
    } @catch (NSException *e) {
    }
    // Remove all user scripts as well
    [ucc removeAllUserScripts];

    // Nil delegates
    webViewToClean.navigationDelegate = nil;
    webViewToClean.UIDelegate = nil;

    // Remove from ContainerView tracking
    if (webViewToClean.superview &&
        [webViewToClean.superview isKindOfClass:[ContainerView class]]) {
      ContainerView *containerView = (ContainerView *)webViewToClean.superview;
      [containerView removeAbstractView:self];
    }

    // Remove from view hierarchy immediately
    [webViewToClean removeFromSuperview];

    // Load about:blank to force WebKit to release the WebContent process
    [webViewToClean
        loadRequest:[NSURLRequest
                        requestWithURL:[NSURL URLWithString:@"about:blank"]]];
  });

  // Release our strong reference immediately so the main queue block
  // holds the last reference and deallocation happens after cleanup
  self.webView = nil;
  self.nsView = nil;
}

- (BOOL)canGoBack {
  return [self.webView canGoBack];
}
- (BOOL)canGoForward {
  return [self.webView canGoForward];
}

- (void)evaluateJavaScriptWithNoCompletion:(const char *)jsString {
  // Copy the string before dispatch_async since the JS-side buffer may be GC'd
  NSString *code = (jsString ? [NSString stringWithUTF8String:jsString] : @"");
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!self.webView)
      return;
    WKContentWorld *isolatedWorld = [WKContentWorld pageWorld];
    [self.webView evaluateJavaScript:code
                             inFrame:nil
                      inContentWorld:isolatedWorld
                   completionHandler:nil];
  });
}

- (void)callAsyncJavascript:(const char *)messageId
                   jsString:(const char *)jsString
                  webviewId:(uint32_t)webviewId
              hostWebviewId:(uint32_t)hostWebviewId
          completionHandler:
              (callAsyncJavascriptCompletionHandler)completionHandler {
  NSString *javaScript = [NSString stringWithUTF8String:jsString ?: ""];
  NSDictionary *arguments = @{};
  [self.webView
      callAsyncJavaScript:javaScript
                arguments:arguments
                  inFrame:nil
           inContentWorld:WKContentWorld.pageWorld
        completionHandler:^(id result, NSError *error) {
          NSError *jsonError;
          NSData *jsonData;
          if (error) {
            jsonData = [NSJSONSerialization
                dataWithJSONObject:@{@"error" : error.localizedDescription}
                           options:0
                             error:&jsonError];
          } else {
            if (result == nil) {
              jsonData = [NSJSONSerialization
                  dataWithJSONObject:@{@"result" : [NSNull null]}
                             options:0
                               error:&jsonError];
            } else if ([NSJSONSerialization isValidJSONObject:result]) {
              jsonData = [NSJSONSerialization dataWithJSONObject:result
                                                         options:0
                                                           error:&jsonError];
            } else {
              jsonData = [NSJSONSerialization
                  dataWithJSONObject:@{@"result" : [result description]}
                             options:0
                               error:&jsonError];
            }
            if (jsonError) {
              jsonData = [NSJSONSerialization dataWithJSONObject:@{
                @"error" : jsonError.localizedDescription
              }
                                                         options:0
                                                           error:&jsonError];
            }
          }
          NSString *jsonString =
              [[NSString alloc] initWithData:jsonData
                                    encoding:NSUTF8StringEncoding];
          completionHandler(messageId, webviewId, hostWebviewId,
                            jsonString.UTF8String);
        }];
}

- (void)addPreloadScriptToWebView:(const char *)jsString {
  NSString *code = (jsString ? [NSString stringWithUTF8String:jsString] : @"");
  WKUserScript *script = [[WKUserScript alloc]
        initWithSource:code
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:true];
  [self.webView.configuration.userContentController addUserScript:script];
}

- (void)updateCustomPreloadScript:(const char *)jsString {
  WKUserContentController *contentController =
      self.webView.configuration.userContentController;
  NSString *identifierComment = [NSString
      stringWithFormat:
          @"// %@\n",
          [NSString stringWithUTF8String:"electrobun_custom_preload_script"]];
  NSString *newScriptSource = [identifierComment
      stringByAppendingString:[NSString stringWithUTF8String:jsString ?: ""]];
  NSMutableArray *newScripts = [NSMutableArray array];
  for (WKUserScript *userScript in contentController.userScripts) {
    if (![userScript.source containsString:identifierComment]) {
      [newScripts addObject:userScript];
    }
  }
  [contentController removeAllUserScripts];
  for (WKUserScript *userScript in newScripts) {
    [contentController addUserScript:userScript];
  }
  WKUserScript *newUserScript = [[WKUserScript alloc]
        initWithSource:newScriptSource
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:true];
  [contentController addUserScript:newUserScript];
}

// KVO observer method to track fullscreen and other webview state changes
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {

  if (object == self.webView) {
    if ([keyPath isEqualToString:@"fullscreenState"]) {
      id newValue = change[NSKeyValueChangeNewKey];
      NSInteger stateValue = 0;
      if (newValue) {
        stateValue = [newValue integerValue];
      }

      // FULLSCREEN FIX: Handle fullscreen transitions with mask store/restore
      if (stateValue == 1) { // Entering Fullscreen
        self.isInFullscreen = YES;

        // Store the current mask before clearing it
        self.storedLayerMask = self.webView.layer.mask;
        self.webView.layer.mask = nil;
      } else if (stateValue == 0 ||
                 stateValue == 3) { // Not in fullscreen or exiting
        if (self.isInFullscreen) {
          self.isInFullscreen = NO;

          // Restore the stored mask when exiting fullscreen
          self.webView.layer.mask = self.storedLayerMask;
          self.storedLayerMask = nil; // Clear the stored reference
        }
      }
    }
  } else {
    // Call super for non-webview objects
    [super observeValueForKeyPath:keyPath
                         ofObject:object
                           change:change
                          context:context];
  }
}

// Cleanup KVO observers when the webview is deallocated
- (void)dealloc {
  @try {
    [self.webView removeObserver:self forKeyPath:@"fullscreenState"];
  } @catch (NSException *exception) {
    // Observer already removed in -remove
  }
}

- (void)findInPage:(const char *)searchText
           forward:(BOOL)forward
         matchCase:(BOOL)matchCase {
  if (!searchText || strlen(searchText) == 0) {
    [self stopFindInPage];
    return;
  }

  NSString *text = [NSString stringWithUTF8String:searchText];
  NSString *escapedText = [text stringByReplacingOccurrencesOfString:@"\\"
                                                          withString:@"\\\\"];
  escapedText = [escapedText stringByReplacingOccurrencesOfString:@"'"
                                                       withString:@"\\'"];
  escapedText = [escapedText stringByReplacingOccurrencesOfString:@"\n"
                                                       withString:@"\\n"];
  escapedText = [escapedText stringByReplacingOccurrencesOfString:@"\r"
                                                       withString:@"\\r"];

  // Use window.find() - parameters: string, caseSensitive, backwards,
  // wrapAround
  NSString *js = [NSString
      stringWithFormat:@"window.find('%@', %@, %@, true, false, false, false)",
                       escapedText, matchCase ? @"true" : @"false",
                       forward ? @"false" : @"true"];

  dispatch_async(dispatch_get_main_queue(), ^{
    [self.webView evaluateJavaScript:js completionHandler:nil];
  });
}

- (void)stopFindInPage {
  dispatch_async(dispatch_get_main_queue(), ^{
    // Clear selection to remove find highlighting
    [self.webView evaluateJavaScript:@"window.getSelection().removeAllRanges();"
                   completionHandler:nil];
  });
}

- (void)openDevTools {
  dispatch_async(dispatch_get_main_queue(), ^{
    // WebKit owns the inspected view's frame while its inspector is
    // docked. Restore the real view before WebKit computes that layout.
    [self toggleMirrorMode:NO];
    // WKWebView doesn't have public DevTools API, but we can use private API if
    // available
    if ([self.webView respondsToSelector:@selector(_inspector)]) {
      id inspector = [self.webView performSelector:@selector(_inspector)];
      if ([inspector respondsToSelector:@selector(show)]) {
        [inspector performSelector:@selector(show)];
      }
    }
  });
}

- (void)closeDevTools {
  dispatch_async(dispatch_get_main_queue(), ^{
    if ([self.webView respondsToSelector:@selector(_inspector)]) {
      id inspector = [self.webView performSelector:@selector(_inspector)];
      if ([inspector respondsToSelector:@selector(close)]) {
        [inspector performSelector:@selector(close)];
      }
    }
  });
}

- (void)toggleDevTools {
  dispatch_async(dispatch_get_main_queue(), ^{
    if ([self.webView respondsToSelector:@selector(_inspector)]) {
      id inspector = [self.webView performSelector:@selector(_inspector)];
      if ([inspector respondsToSelector:@selector(isVisible)]) {
        BOOL isVisible =
            [[inspector performSelector:@selector(isVisible)] boolValue];
        if (isVisible) {
          [self closeDevTools];
        } else {
          [self openDevTools];
        }
      } else {
        // Fallback: just try to open
        [self openDevTools];
      }
    }
  });
}

@end

// ----------------------- WGPUViewImpl -----------------------

// Native pointer events for WGPU views. Event types:
// 0 move, 1 down, 2 up, 3 wheel, 4 enter, 5 exit.
// x/y are view-local points with a top-left origin. For down/up, buttonOrDx
// carries the button number (0 left, 1 right, 2 middle); for wheel,
// buttonOrDx/dy carry precise scroll deltas.
typedef void (*WGPUPointerHandler)(uint32_t viewId, uint32_t eventType,
                                   double x, double y, double buttonOrDx,
                                   double dy, uint32_t modifiers);
static WGPUPointerHandler g_wgpuPointerHandler = nullptr;

extern "C" void setWGPUPointerHandler(WGPUPointerHandler handler) {
  g_wgpuPointerHandler = handler;
}

// Key events with the characters the keyboard layout produced (NSEvent
// characters), so text input does not need a hardcoded keymap. The cstring
// is only valid during the callback.
typedef void (*WGPUKeyHandler)(uint32_t viewId, uint32_t keyCode,
                               uint32_t modifiers, uint32_t isDown,
                               uint32_t isRepeat, const char *characters);
static WGPUKeyHandler g_wgpuKeyHandler = nullptr;

extern "C" void setWGPUKeyHandler(WGPUKeyHandler handler) {
  g_wgpuKeyHandler = handler;
}

// ----------------------- Text measurement & rasterization -----------------
// CoreText-backed text for the UI runtime: measure a single-line string and
// rasterize it (white glyphs on transparent, alpha = coverage) at a given
// scale so the GPU can tint it with the text color.

static CTFontRef uiCreateFont(const char *fontName, double size) {
  if (fontName && fontName[0] != '\0') {
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, fontName,
                                                 kCFStringEncodingUTF8);
    if (name) {
      CTFontRef font = CTFontCreateWithName(name, size, NULL);
      CFRelease(name);
      if (font)
        return font;
    }
  }
  return CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
}

static CTLineRef uiCreateLine(const char *text, CTFontRef font) {
  CFStringRef string = CFStringCreateWithCString(
      kCFAllocatorDefault, text ? text : "", kCFStringEncodingUTF8);
  if (!string)
    return NULL;
  CGColorRef white = CGColorCreateGenericRGB(1, 1, 1, 1);
  const void *keys[] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
  const void *values[] = {font, white};
  CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, values,
                                             2, &kCFTypeDictionaryKeyCallBacks,
                                             &kCFTypeDictionaryValueCallBacks);
  CFAttributedStringRef attributed =
      CFAttributedStringCreate(kCFAllocatorDefault, string, attrs);
  CTLineRef line = CTLineCreateWithAttributedString(attributed);
  CFRelease(attributed);
  CFRelease(attrs);
  CGColorRelease(white);
  CFRelease(string);
  return line;
}

extern "C" void uiMeasureText(const char *text, const char *fontName,
                              double size, double *outWidth, double *outHeight,
                              double *outAscent) {
  CTFontRef font = uiCreateFont(fontName, size);
  CTLineRef line = uiCreateLine(text, font);
  CGFloat ascent = 0, descent = 0, leading = 0;
  double width = 0;
  if (line) {
    width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    CFRelease(line);
  } else {
    ascent = CTFontGetAscent(font);
    descent = CTFontGetDescent(font);
  }
  if (outWidth)
    *outWidth = width;
  if (outHeight)
    *outHeight = (double)(ascent + descent);
  if (outAscent)
    *outAscent = (double)ascent;
  CFRelease(font);
}

// Rasterize at `scale` device pixels per point. Returns a malloc'd RGBA
// buffer (premultiplied white-on-transparent); caller frees with
// uiFreeTextBitmap.
extern "C" uint8_t *uiRasterizeText(const char *text, const char *fontName,
                                    double size, double scale,
                                    int32_t *outWidth, int32_t *outHeight) {
  CTFontRef font = uiCreateFont(fontName, size);
  CTLineRef line = uiCreateLine(text, font);
  if (!line) {
    CFRelease(font);
    if (outWidth)
      *outWidth = 0;
    if (outHeight)
      *outHeight = 0;
    return NULL;
  }
  CGFloat ascent = 0, descent = 0, leading = 0;
  double width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
  int32_t w = (int32_t)ceil(width * scale);
  int32_t h = (int32_t)ceil((ascent + descent) * scale);
  if (w <= 0)
    w = 1;
  if (h <= 0)
    h = 1;
  uint8_t *pixels = (uint8_t *)calloc((size_t)w * (size_t)h * 4, 1);
  CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx =
      CGBitmapContextCreate(pixels, w, h, 8, (size_t)w * 4, colorSpace,
                            kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(colorSpace);
  if (ctx) {
    CGContextScaleCTM(ctx, scale, scale);
    CGContextSetTextPosition(ctx, 0, descent);
    CTLineDraw(line, ctx);
    CGContextRelease(ctx);
  }
  CFRelease(line);
  CFRelease(font);
  if (outWidth)
    *outWidth = w;
  if (outHeight)
    *outHeight = h;
  return pixels;
}

extern "C" void uiFreeTextBitmap(uint8_t *pixels) { free(pixels); }

// Per-view hooks used by the native UI core (ElectrobunCore ebui_*). When a
// view has UI handlers they take precedence over the global WGPU handlers, the
// view becomes an NSTextInputClient (text input + IME), and frames are driven
// by a display link on request.
typedef void (*UIViewPointerCallback)(void *ctx, uint32_t eventType, double x,
                                      double y, double buttonOrDx, double dy,
                                      uint32_t modifiers);
// Returns 1 when the key was handled (it is then not sent to the input
// method system unless a composition is active).
typedef uint32_t (*UIViewKeyCallback)(void *ctx, uint32_t keyCode,
                                      uint32_t modifiers, uint32_t isDown,
                                      uint32_t isRepeat, const char *characters,
                                      const char *charactersIgnoringModifiers);
// kind: 0 insert (committed text), 1 set marked text (selection = selLoc),
// 2 unmark
typedef void (*UIViewTextCallback)(void *ctx, uint32_t kind, const char *text,
                                   uint32_t selLoc);
typedef void (*UIViewFrameCallback)(void *ctx, double timestamp);
// Accessibility: the UI core builds the tree on request and performs actions
// (0 press, 1 focus, 2 increment, 3 decrement, 4 set value).
typedef void (*UIViewA11yRequestCallback)(void *ctx);
typedef void (*UIViewA11yActionCallback)(void *ctx, uint32_t nodeId,
                                         uint32_t action, const char *value);

@interface EBAXElement : NSAccessibilityElement
@property(nonatomic, assign) uint32_t nodeId;
@property(nonatomic, assign) uint32_t roleCode;
@property(nonatomic, assign) uint16_t stateBits;
@property(nonatomic, assign) NSRect localFrame;
@property(nonatomic, weak) NSView *hostView;
@property(nonatomic, assign) void *ctx;
@property(nonatomic, assign) UIViewA11yActionCallback action;
@property(nonatomic, strong) NSMutableArray *kids;
@property(nonatomic, assign) BOOL fromTree;
@end

// Optional extension for engines that understand AppKit UTF-16 ranges.
// The query returns (selection location, length, marked location, length).
typedef void (*UIViewImeEdit)(void *, uint32_t, const char *, uintptr_t,
                              uintptr_t, uintptr_t, uintptr_t);
typedef bool (*UIViewImeRanges)(void *, uintptr_t *);

@interface WGPUInputView : EBTextDragView <NSTextInputClient>
@property(nonatomic, assign) uint32_t wgpuViewId;
@property(nonatomic, assign) void *uiCtx;
@property(nonatomic, assign) UIViewPointerCallback uiPointer;
@property(nonatomic, assign) UIViewKeyCallback uiKey;
@property(nonatomic, assign) UIViewTextCallback uiText;
@property(nonatomic, assign) UIViewFrameCallback uiFrame;
@property(nonatomic, strong) id uiDisplayLink;
@property(nonatomic, strong) NSTimer *uiFrameTimer;
@property(nonatomic, assign) BOOL uiFrameDeferred;
@property(nonatomic, assign) NSRect uiImeRect;
@property(nonatomic, assign) BOOL uiComposing;
@property(nonatomic, assign) UIViewImeEdit uiImeEdit;
@property(nonatomic, assign) UIViewImeRanges uiImeRanges;
@property(nonatomic, assign) NSRange uiMarkedSelection;
@property(nonatomic, assign) NSUInteger uiMarkedLength;
- (void)uiFinishComposition;
@property(nonatomic, assign) BOOL uiFrameRequested;
@property(nonatomic, assign) UIViewA11yRequestCallback uiA11yRequest;
@property(nonatomic, assign) UIViewA11yActionCallback uiA11yAction;
@property(nonatomic, strong) NSMutableArray *uiA11yRoots;
@property(nonatomic, strong) NSMutableDictionary *uiA11yElements;
@property(nonatomic, assign) BOOL uiA11yBuilt;
- (void)uiRequestFrame;
- (BOOL)uiRequestFrameAfter:(uint32_t)milliseconds;
- (void)uiResetFrames;
- (void)uiRetireFrames;
@end

@implementation EBAXElement
- (NSRect)accessibilityFrame {
  NSView *v = self.hostView;
  if (!v || !v.window)
    return NSZeroRect;
  NSRect r = self.localFrame;
  if (!v.isFlipped)
    r.origin.y = v.bounds.size.height - r.origin.y - r.size.height;
  return NSAccessibilityFrameInView(v, r);
}
- (NSArray *)accessibilityChildren {
  return self.kids;
}
- (BOOL)isAccessibilityFocused {
  return (self.stateBits & 1) != 0;
}
- (void)setAccessibilityFocused:(BOOL)focused {
  if (focused && self.action)
    self.action(self.ctx, self.nodeId, 1, "");
}
- (BOOL)isAccessibilityEnabled {
  return (self.stateBits & 2) == 0;
}
- (BOOL)accessibilityPerformPress {
  if (self.action)
    self.action(self.ctx, self.nodeId, 0, "");
  return YES;
}
- (BOOL)accessibilityPerformIncrement {
  if (self.action)
    self.action(self.ctx, self.nodeId, 2, "");
  return YES;
}
- (BOOL)accessibilityPerformDecrement {
  if (self.action)
    self.action(self.ctx, self.nodeId, 3, "");
  return YES;
}
- (void)setAccessibilityValue:(id)value {
  [super setAccessibilityValue:value];
  if (!self.fromTree && self.action && [value isKindOfClass:[NSString class]])
    self.action(self.ctx, self.nodeId, 4, [(NSString *)value UTF8String]);
}
@end

@implementation WGPUInputView
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
  (void)event;
  return YES;
}
// An Edit menu action is delivered instead of keyDown:. Send one command
// through the same accelerator path, with no second text/IME insertion.
// A raw WGPU view must leave these actions for its next responder.
- (BOOL)respondsToSelector:(SEL)action {
  if (action == @selector(cut:) || action == @selector(copy:) ||
      action == @selector(paste:) || action == @selector(pasteAsPlainText:) ||
      action == @selector(selectAll:) || action == @selector(undo:) ||
      action == @selector(redo:)) {
    return self.uiKey != nullptr && self.window.firstResponder == self;
  }
  return [super respondsToSelector:action];
}

- (void)uiEditKey:(const char *)key code:(uint32_t)code shift:(BOOL)shift {
  if (!self.uiKey || self.window.firstResponder != self) return;
  const uint32_t mods = 8 | (shift ? 1 : 0);
  self.uiKey(self.uiCtx, code, mods, 1, 0, key, key);
  if (self.uiKey) self.uiKey(self.uiCtx, code, mods, 0, 0, key, key);
}
- (void)cut:(id)sender { [self uiEditKey:"x" code:7 shift:NO]; }
- (void)copy:(id)sender { [self uiEditKey:"c" code:8 shift:NO]; }
- (void)paste:(id)sender { [self uiEditKey:"v" code:9 shift:NO]; }
- (void)pasteAsPlainText:(id)sender { [self uiEditKey:"v" code:9 shift:YES]; }
- (void)selectAll:(id)sender { [self uiEditKey:"a" code:0 shift:NO]; }
- (void)undo:(id)sender { [self uiEditKey:"z" code:6 shift:NO]; }
- (void)redo:(id)sender { [self uiEditKey:"z" code:6 shift:YES]; }

- (void)flagsChanged:(NSEvent *)event {
  const NSUInteger flags = [event modifierFlags];
  uint32_t isDown = 0;
  switch ([event keyCode]) {
  case 0x38: // left shift
  case 0x3C: // right shift
    isDown = (flags & NSEventModifierFlagShift) ? 1 : 0;
    break;
  case 0x3B: // left control
  case 0x3E: // right control
    isDown = (flags & NSEventModifierFlagControl) ? 1 : 0;
    break;
  case 0x3A: // left option
  case 0x3D: // right option
    isDown = (flags & NSEventModifierFlagOption) ? 1 : 0;
    break;
  case 0x37: // left command
  case 0x36: // right command
    isDown = (flags & NSEventModifierFlagCommand) ? 1 : 0;
    break;
  default:
    return;
  }
  if (self.uiKey && ([event keyCode] == 0x3A || [event keyCode] == 0x3D)) {
    self.uiKey(self.uiCtx, (uint32_t)[event keyCode],
               [self modifierMaskFromEvent:event], isDown, 0, "Alt", "Alt");
    return;
  }
  WindowDelegate *delegate = (WindowDelegate *)self.window.delegate;
  if (!delegate || !delegate.keyHandler) return;
  delegate.keyHandler(delegate.windowId, (uint32_t)[event keyCode],
                      [self modifierMaskFromEvent:event], isDown, 0);
}
- (BOOL)acceptsFirstResponder {
  return YES;
}
- (BOOL)becomeFirstResponder {
  return YES;
}
- (BOOL)resignFirstResponder {
  [self uiFinishComposition];
  return [super resignFirstResponder];
}
- (void)keyDown:(NSEvent *)event {
  if (self.uiKey) {
    // Candidate navigation and acceptance belong to the input context.
    // Routing Return/Backspace first can edit twice or send a PTY key.
    if (self.uiText && self.uiComposing) {
      [self interpretKeyEvents:@[ event ]];
      return;
    }
    const char *chars = [[event characters] UTF8String];
    const char *raw = [[event charactersIgnoringModifiers] UTF8String];
    uint32_t handled =
        self.uiKey(self.uiCtx, (uint32_t)[event keyCode],
                   [self modifierMaskFromEvent:event], 1,
                   [event isARepeat] ? 1 : 0, chars ? chars : "", raw ? raw : "");
    if (self.uiText && !handled) {
      [self interpretKeyEvents:@[ event ]];
    }
    return;
  }
  if (g_wgpuKeyHandler) {
    const char *chars = [[event characters] UTF8String];
    g_wgpuKeyHandler(self.wgpuViewId, (uint32_t)[event keyCode],
                     [self modifierMaskFromEvent:event], 1,
                     [event isARepeat] ? 1 : 0, chars ? chars : "");
  }
  WindowDelegate *delegate = (WindowDelegate *)self.window.delegate;
  if (delegate && delegate.keyHandler) {
    delegate.keyHandler(delegate.windowId, (uint32_t)[event keyCode],
                        [self modifierMaskFromEvent:event], 1,
                        [event isARepeat] ? 1 : 0);
  }
}
- (void)keyUp:(NSEvent *)event {
  if (self.uiKey) {
    const char *raw = [[event charactersIgnoringModifiers] UTF8String];
    self.uiKey(self.uiCtx, (uint32_t)[event keyCode],
               [self modifierMaskFromEvent:event], 0, 0, "", raw ? raw : "");
    return;
  }
  if (g_wgpuKeyHandler) {
    g_wgpuKeyHandler(self.wgpuViewId, (uint32_t)[event keyCode],
                     [self modifierMaskFromEvent:event], 0, 0, "");
  }
  WindowDelegate *delegate = (WindowDelegate *)self.window.delegate;
  if (delegate && delegate.keyHandler) {
    delegate.keyHandler(delegate.windowId, (uint32_t)[event keyCode],
                        [self modifierMaskFromEvent:event], 0, 0);
  }
}

// ---- Pointer events ----

- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  for (NSTrackingArea *area in [self.trackingAreas copy]) {
    [self removeTrackingArea:area];
  }
  NSTrackingArea *area = [[NSTrackingArea alloc]
      initWithRect:NSZeroRect
           options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                    NSTrackingActiveAlways | NSTrackingInVisibleRect)
             owner:self
          userInfo:nil];
  [self addTrackingArea:area];
}

- (void)emitPointer:(uint32_t)type
              event:(NSEvent *)event
                 dx:(double)dx
                 dy:(double)dy {
  if (self.uiPointer) {
    // A nested system webview can be first responder until the next click
    // in GPU UI chrome. Keep software focus and AppKit edit routing aligned.
    if (type == 1 && self.uiComposing) [self uiFinishComposition];
    if (type == 1 && self.uiKey && self.window.firstResponder != self)
      [self.window makeFirstResponder:self];
    NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
    double localY = self.isFlipped ? p.y : self.bounds.size.height - p.y;
    self.uiPointer(self.uiCtx, type, p.x, localY, dx, dy,
                   [self modifierMaskFromEvent:event]);
    return;
  }
  if (!g_wgpuPointerHandler)
    return;
  NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
  double localY = self.isFlipped ? p.y : self.bounds.size.height - p.y;
  g_wgpuPointerHandler(self.wgpuViewId, type, p.x, localY, dx, dy,
                       [self modifierMaskFromEvent:event]);
}

- (void)mouseMoved:(NSEvent *)event {
  [self emitPointer:0 event:event dx:0 dy:0];
}
- (void)mouseDragged:(NSEvent *)event {
  self.ebDragEvent = event;
  @try {
    [self emitPointer:0 event:event dx:0 dy:0];
  } @finally {
    self.ebDragEvent = nil;
  }
}
- (void)rightMouseDragged:(NSEvent *)event {
  [self emitPointer:0 event:event dx:0 dy:0];
}
- (void)otherMouseDragged:(NSEvent *)event {
  [self emitPointer:0 event:event dx:0 dy:0];
}
- (void)mouseDown:(NSEvent *)event {
  self.ebFileMouseDown = event;
  [self emitPointer:1 event:event dx:0 dy:0];
}
- (void)rightMouseDown:(NSEvent *)event {
  [self emitPointer:1 event:event dx:1 dy:0];
}
- (void)otherMouseDown:(NSEvent *)event {
  [self emitPointer:1 event:event dx:2 dy:0];
}
- (void)mouseUp:(NSEvent *)event {
  self.ebFileMouseDown = nil;
  [self emitPointer:2 event:event dx:0 dy:0];
}
- (void)rightMouseUp:(NSEvent *)event {
  [self emitPointer:2 event:event dx:1 dy:0];
}
- (void)otherMouseUp:(NSEvent *)event {
  [self emitPointer:2 event:event dx:2 dy:0];
}
- (void)mouseEntered:(NSEvent *)event {
  [self emitPointer:4 event:event dx:0 dy:0];
}
- (void)mouseExited:(NSEvent *)event {
  [self emitPointer:5 event:event dx:0 dy:0];
}

- (void)scrollWheel:(NSEvent *)event {
  double dx = [event scrollingDeltaX];
  double dy = [event scrollingDeltaY];
  if (![event hasPreciseScrollingDeltas]) {
    dx *= 10.0;
    dy *= 10.0;
  }
  [self emitPointer:3 event:event dx:dx dy:dy];
}

// ---- UI core: accessibility ----

- (NSArray *)accessibilityChildren {
  if (!self.uiA11yRequest)
    return [super accessibilityChildren];
  if (!self.uiA11yBuilt) {
    // an assistive technology is asking: build the tree now
    self.uiA11yBuilt = YES;
    self.uiA11yRequest(self.uiCtx);
  }
  return self.uiA11yRoots ?: @[];
}
- (BOOL)isAccessibilityElement {
  return self.uiA11yRequest ? NO : [super isAccessibilityElement];
}
- (NSAccessibilityRole)accessibilityRole {
  return self.uiA11yRequest ? NSAccessibilityGroupRole : [super accessibilityRole];
}

// ---- UI core: frames ----

- (void)uiCancelFrameTimer {
  if (!_uiFrameTimer && !_uiFrameDeferred) return;
  [self.uiFrameTimer invalidate];
  self.uiFrameTimer = nil;
  self.uiFrameDeferred = NO;
}

- (void)uiResetFrames {
  [self uiCancelFrameTimer];
  [(CADisplayLink *)self.uiDisplayLink invalidate];
  self.uiDisplayLink = nil;
  self.uiFrameRequested = NO;
}

// Closure may race a queued frame request from the app thread.
- (void)uiRetireFrames {
  self.uiFrame = nullptr;
  [self uiResetFrames];
}

// At most one one-shot belongs to a view. An immediate request takes
// precedence over a blink deadline. Neither timer holds the attachment.
- (BOOL)uiArmFrameTimer:(NSTimeInterval)delay {
  [self uiCancelFrameTimer];
  __weak WGPUInputView *weakView = self;
  NSTimer *timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *fired) {
    WGPUInputView *view = weakView;
    if (view.uiFrameTimer != fired) return;
    view.uiFrameTimer = nil;
    if (view.uiFrameRequested) {
      // The ordinary 8 ms fallback when no display link is available.
      [view uiOnDisplayLink:nil];
    } else {
      // A delayed request still goes through the normal frame pacer.
      [view uiRequestFrame];
    }
  }];
  if (!timer) return NO;
  self.uiFrameTimer = timer;
  [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
  return YES;
}

- (BOOL)uiRequestFrameAfter:(uint32_t)milliseconds {
  if (!self.uiFrame) return NO;
  if (self.uiFrameRequested) return YES;
  if (!self.window || self.isHiddenOrHasHiddenAncestor) {
    [self uiCancelFrameTimer];
    self.uiFrameDeferred = YES;
    return YES;
  }
  return [self uiArmFrameTimer:milliseconds / 1000.0];
}

- (void)uiRequestFrame {
  if (!self.uiFrame || self.uiFrameRequested)
    return;
  [self uiCancelFrameTimer];
  self.uiFrameRequested = YES;
  if (!self.uiDisplayLink && [self respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
    CADisplayLink *link = [self displayLinkWithTarget:self selector:@selector(uiOnDisplayLink:)];
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    self.uiDisplayLink = link;
  }
  if (self.uiDisplayLink) {
    // If drawing takes longer than a refresh interval, immediately rearming
    // from the display callback can starve the main queue indefinitely.
    // Give pending window commands, timers and webview events a turn.
    __weak WGPUInputView *weakView = self;
    __weak CADisplayLink *weakLink = self.uiDisplayLink;
    dispatch_async(dispatch_get_main_queue(), ^{
      WGPUInputView *view = weakView;
      CADisplayLink *link = weakLink;
      if (view.uiFrameRequested && view.uiDisplayLink == link)
        link.paused = NO;
    });
  } else if (![self uiArmFrameTimer:0.008]) {
    self.uiFrameRequested = NO;
  }
}

- (void)uiOnDisplayLink:(id)link {
  if (link != self.uiDisplayLink) return;
  ((CADisplayLink *)link).paused = YES;
  if (!self.uiFrameRequested) return;
  self.uiFrameRequested = NO;
  if (self.uiFrame)
    self.uiFrame(self.uiCtx, CACurrentMediaTime());
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  if (self.uiFrame) {
    // render synchronously so live resize never shows stale content
    if (!self.uiFrameRequested) [self uiCancelFrameTimer];
    self.uiFrame(self.uiCtx, CACurrentMediaTime());
  }
}

- (void)viewDidHide {
  [super viewDidHide];
  if (self.uiFrameTimer && !self.uiFrameRequested) {
    [self uiCancelFrameTimer];
    self.uiFrameDeferred = YES;
  }
}

- (void)viewDidUnhide {
  [super viewDidUnhide];
  if (self.uiFrameDeferred && self.window) [self uiRequestFrame];
}

- (void)viewWillMoveToWindow:(NSWindow *)window {
  if (self.window && self.window != window) {
    const BOOL resume = self.uiFrameRequested || self.uiFrameTimer || self.uiFrameDeferred;
    [self uiResetFrames];
    self.uiFrameDeferred = resume;
  }
  [super viewWillMoveToWindow:window];
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (self.window && self.uiFrameDeferred && !self.isHiddenOrHasHiddenAncestor)
    [self uiRequestFrame];
}

- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  [self uiRequestFrame];
}

// ---- UI core: NSTextInputClient ----

- (NSString *)uiStringOf:(id)string {
  if ([string isKindOfClass:[NSAttributedString class]])
    return [(NSAttributedString *)string string];
  return (NSString *)string;
}

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
  if (!self.uiText) return;
  const BOOL marked = self.uiComposing;
  self.uiComposing = NO;
  const char *t = [[self uiStringOf:string] UTF8String];
  if (self.uiImeEdit)
    self.uiImeEdit(self.uiCtx, 0, t ?: "", 0, 0,
                   replacementRange.location, replacementRange.length);
  else
    self.uiText(self.uiCtx, 0, t ?: "", marked ? 1 : 0);
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange {
  if (!self.uiText) return;
  NSString *s = [self uiStringOf:string];
  self.uiComposing = s.length > 0;
  self.uiMarkedLength = s.length;
  NSUInteger start = MIN(selectedRange.location, s.length);
  if (start && start < s.length && CFStringIsSurrogateLowCharacter([s characterAtIndex:start]))
    --start;
  self.uiMarkedSelection = NSMakeRange(start, MIN(selectedRange.length, s.length-start));
  const char *t = s.UTF8String;
  if (self.uiImeEdit)
    self.uiImeEdit(self.uiCtx, 1, t ?: "", selectedRange.location, selectedRange.length,
                   replacementRange.location, replacementRange.length);
  else {
    NSString *prefix = [s substringToIndex:start];
    self.uiText(self.uiCtx, 1, t ?: "", (uint32_t)[prefix lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
  }
}

- (void)unmarkText {
  if (!self.uiText || !self.uiComposing) return;
  self.uiComposing = NO;
  self.uiText(self.uiCtx, 2, "", 0);
}

- (void)uiFinishComposition {
  if (!self.uiComposing) return;
  [self unmarkText];
  [self.inputContext discardMarkedText];
}

- (BOOL)hasMarkedText {
  return self.uiComposing;
}

- (NSRange)markedRange {
  if (!self.uiComposing) return NSMakeRange(NSNotFound, 0);
  uintptr_t ranges[4];
  if (self.uiImeRanges && self.uiImeRanges(self.uiCtx, ranges))
    return NSMakeRange(ranges[2], ranges[3]);
  return NSMakeRange(0, self.uiMarkedLength);
}

- (NSRange)selectedRange {
  uintptr_t ranges[4];
  if (self.uiImeRanges && self.uiImeRanges(self.uiCtx, ranges))
    return NSMakeRange(ranges[0], ranges[1]);
  return self.uiComposing ? self.uiMarkedSelection : NSMakeRange(0, 0);
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                actualRange:(NSRangePointer)actualRange {
  return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
  return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range
                         actualRange:(NSRangePointer)actualRange {
  NSRect r = self.uiImeRect;
  if (!self.isFlipped)
    r.origin.y = self.bounds.size.height - r.origin.y - r.size.height;
  NSRect inWindow = [self convertRect:r toView:nil];
  return self.window ? [self.window convertRectToScreen:inWindow] : inWindow;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
  return 0;
}

- (void)doCommandBySelector:(SEL)selector {
  if (selector == @selector(cancelOperation:) && self.uiComposing) {
    [self setMarkedText:@"" selectedRange:NSMakeRange(0, 0)
       replacementRange:NSMakeRange(NSNotFound, 0)];
    [self.inputContext discardMarkedText];
  }
  // Ordinary named keys have already been delivered through the key callback.
}
@end

@implementation WGPUViewImpl

- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize {
  self = [super init];
  if (self) {
    self.webviewId = webviewId;
    if (!globalWGPUViews) globalWGPUViews = [NSMutableDictionary new];
    globalWGPUViews[@(webviewId)] = self;

    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.isRemoved || globalWGPUViews[@(webviewId)] != self) return;
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      WGPUInputView *view = [[WGPUInputView alloc] initWithFrame:frame];
      view.wgpuViewId = webviewId;
      view.wantsLayer = YES;
      view.layer.backgroundColor = [[NSColor clearColor] CGColor];

      CAMetalLayer *metalLayer = [CAMetalLayer layer];
      metalLayer.device = device;
      metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
      metalLayer.framebufferOnly = NO;
      metalLayer.opaque = NO;
      metalLayer.backgroundColor = [[NSColor clearColor] CGColor];
      metalLayer.presentsWithTransaction = YES;
      metalLayer.allowsNextDrawableTimeout = NO;
      CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      metalLayer.colorspace = cs;
      CGColorSpaceRelease(cs);
      CGFloat scale = window.backingScaleFactor;
      metalLayer.contentsScale = scale;
      metalLayer.drawableSize =
          CGSizeMake(frame.size.width * scale, frame.size.height * scale);
      view.layer = metalLayer;

      if (wgpuDebugEnabled()) {
        NSLog(
            @"WGPUViewImpl init: frame=%.1fx%.1f scale=%.2f drawable=%.1fx%.1f",
            frame.size.width, frame.size.height, scale,
            metalLayer.drawableSize.width, metalLayer.drawableSize.height);
      }

      view.autoresizingMask = NSViewNotSizable;

      if (autoResize) {
        self.fullSize = YES;
      } else {
        self.fullSize = NO;
      }

      [window.contentView addSubview:view
                          positioned:NSWindowAbove
                          relativeTo:nil];
      CGFloat adjustedY = window.contentView.bounds.size.height -
                          frame.origin.y - frame.size.height;
      view.frame = NSMakeRect(frame.origin.x, adjustedY, frame.size.width,
                              frame.size.height);
      [window makeFirstResponder:view];

      if (self.pendingStartTransparent) {
        window.opaque = NO;
        window.backgroundColor = [NSColor clearColor];
      }

      ContainerView *containerView = (ContainerView *)window.contentView;
      [containerView addAbstractView:self];

      self.nsView = view;
      view.ebReceiver = self.pendingFileReceiver;
      self.pendingFileReceiver = nil;

      if (self.pendingStartTransparent) {
        [self setTransparent:YES];
      }
      if (self.pendingStartPassthrough) {
        [self setPassthrough:YES];
      }
    });
  }

  return self;
}

- (void)loadURL:(const char *)urlString {
}
- (void)loadHTML:(const char *)htmlString {
}
- (void)goBack {
}
- (void)goForward {
}
- (void)reload {
}
- (void)evaluateJavaScriptWithNoCompletion:(const char *)jsString {
}
- (void)callAsyncJavascript:(const char *)messageId
                   jsString:(const char *)jsString
                  webviewId:(uint32_t)webviewId
              hostWebviewId:(uint32_t)hostWebviewId
          completionHandler:
              (callAsyncJavascriptCompletionHandler)completionHandler {
}
- (void)addPreloadScriptToWebView:(const char *)jsString {
}
- (void)updateCustomPreloadScript:(const char *)jsString {
}

- (void)findInPage:(const char *)searchText
           forward:(BOOL)forward
         matchCase:(BOOL)matchCase {
}
- (void)stopFindInPage {
}
- (void)openDevTools {
}
- (void)closeDevTools {
}
- (void)toggleDevTools {
}

- (void)setTransparent:(BOOL)transparent {
  if (!self.nsView)
    return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.nsView setWantsLayer:YES];
    self.nsView.layer.opacity = transparent ? 0 : 1;
    self.nsView.layer.backgroundColor = [[NSColor clearColor] CGColor];
    self.nsView.layer.opaque = !transparent ? YES : NO;
    if ([self.nsView.layer isKindOfClass:[CAMetalLayer class]]) {
      CAMetalLayer *metalLayer = (CAMetalLayer *)self.nsView.layer;
      metalLayer.opaque = !transparent ? YES : NO;
      metalLayer.backgroundColor = [[NSColor clearColor] CGColor];
    }
  });
}

- (void)remove {
  if (self.isRemoved) {
    return;
  }
  self.isRemoved = YES;

  [self cancelPendingResize];
  g_pendingResizeQueue.remove(self);

  self.pendingFileReceiver = nil;
  // Native window closure does not wait for a threadsafe JS close callback.
  // Retire the UI attachment while its view and Metal layer are still alive.
  [(WGPUInputView *)self.nsView uiRetireFrames];
  UIViewDestroyCallback destroy = self.uiDestroy;
  void *destroyCtx = self.uiDestroyCtx;
  self.uiDestroy = nullptr;
  self.uiDestroyCtx = nullptr;
  if (destroy)
    destroy(destroyCtx);

  NSView *viewToRemove = self.nsView;
  self.nsView = nil;
  if (viewToRemove.superview &&
      [viewToRemove.superview isKindOfClass:[ContainerView class]]) {
    ContainerView *containerView = (ContainerView *)viewToRemove.superview;
    [containerView removeAbstractView:self];
  }
  [viewToRemove removeFromSuperview];

  if (globalWGPUViews[@(self.webviewId)] == self) {
    [globalWGPUViews removeObjectForKey:@(self.webviewId)];
  }
}
@end

// ----------------------- WGPU Main-Thread Shims -----------------------

typedef void *(*PFN_wgpuInstanceCreateSurface)(void *instance,
                                               const void *descriptor);
typedef void (*PFN_wgpuSurfaceConfigure)(void *surface, const void *config);
typedef void (*PFN_wgpuSurfaceGetCurrentTexture)(void *surface,
                                                 void *surfaceTexture);
typedef int32_t (*PFN_wgpuSurfacePresent)(void *surface);
typedef WGPUFuture (*PFN_wgpuQueueOnSubmittedWorkDone)(
    WGPUQueue queue, WGPUQueueWorkDoneCallbackInfo callbackInfo);
typedef WGPUFuture (*PFN_wgpuBufferMapAsync)(
    WGPUBuffer buffer, WGPUMapMode mode, size_t offset, size_t size,
    WGPUBufferMapCallbackInfo callbackInfo);
typedef WGPUWaitStatus (*PFN_wgpuInstanceWaitAny)(WGPUInstance instance,
                                                  size_t futureCount,
                                                  WGPUFutureWaitInfo *futures,
                                                  uint64_t timeoutNS);
typedef void *(*PFN_wgpuBufferGetMappedRange)(WGPUBuffer buffer, size_t offset,
                                              size_t size);
typedef void *(*PFN_wgpuBufferGetConstMappedRange)(WGPUBuffer buffer,
                                                   size_t offset, size_t size);
typedef void (*PFN_wgpuBufferUnmap)(WGPUBuffer buffer);

static void *wgpuLibHandle = nullptr;
static PFN_wgpuInstanceCreateSurface p_wgpuInstanceCreateSurface = nullptr;
static PFN_wgpuSurfaceConfigure p_wgpuSurfaceConfigure = nullptr;
static PFN_wgpuSurfaceGetCurrentTexture p_wgpuSurfaceGetCurrentTexture =
    nullptr;
static PFN_wgpuSurfacePresent p_wgpuSurfacePresent = nullptr;
static PFN_wgpuQueueOnSubmittedWorkDone p_wgpuQueueOnSubmittedWorkDone =
    nullptr;
static PFN_wgpuBufferMapAsync p_wgpuBufferMapAsync = nullptr;
static PFN_wgpuInstanceWaitAny p_wgpuInstanceWaitAny = nullptr;
static PFN_wgpuBufferGetMappedRange p_wgpuBufferGetMappedRange = nullptr;
static PFN_wgpuBufferGetConstMappedRange p_wgpuBufferGetConstMappedRange =
    nullptr;
static PFN_wgpuBufferUnmap p_wgpuBufferUnmap = nullptr;

static void *loadWgpuLibrary() {
  if (wgpuLibHandle)
    return wgpuLibHandle;
  NSString *execDir =
      [[[NSBundle mainBundle] executableURL] URLByDeletingLastPathComponent]
          .path;
  NSString *bundlePath =
      [execDir stringByAppendingPathComponent:@"libwebgpu_dawn.dylib"];
  wgpuLibHandle = dlopen(bundlePath.UTF8String, RTLD_NOW | RTLD_LOCAL);
  if (!wgpuLibHandle) {
    wgpuLibHandle = dlopen("libwebgpu_dawn.dylib", RTLD_NOW | RTLD_LOCAL);
  }
  if (!wgpuLibHandle) {
    NSLog(@"WGPU: failed to load libwebgpu_dawn.dylib: %s", dlerror());
  }
  return wgpuLibHandle;
}

static bool ensureWgpuSymbols() {
  if (p_wgpuInstanceCreateSurface && p_wgpuSurfaceConfigure &&
      p_wgpuSurfaceGetCurrentTexture && p_wgpuSurfacePresent &&
      p_wgpuQueueOnSubmittedWorkDone && p_wgpuBufferMapAsync &&
      p_wgpuInstanceWaitAny && p_wgpuBufferGetMappedRange &&
      p_wgpuBufferUnmap) {
    return true;
  }
  void *handle = loadWgpuLibrary();
  if (!handle)
    return false;
  p_wgpuInstanceCreateSurface =
      (PFN_wgpuInstanceCreateSurface)dlsym(handle, "wgpuInstanceCreateSurface");
  p_wgpuSurfaceConfigure =
      (PFN_wgpuSurfaceConfigure)dlsym(handle, "wgpuSurfaceConfigure");
  p_wgpuSurfaceGetCurrentTexture = (PFN_wgpuSurfaceGetCurrentTexture)dlsym(
      handle, "wgpuSurfaceGetCurrentTexture");
  p_wgpuSurfacePresent =
      (PFN_wgpuSurfacePresent)dlsym(handle, "wgpuSurfacePresent");
  p_wgpuQueueOnSubmittedWorkDone = (PFN_wgpuQueueOnSubmittedWorkDone)dlsym(
      handle, "wgpuQueueOnSubmittedWorkDone");
  p_wgpuBufferMapAsync =
      (PFN_wgpuBufferMapAsync)dlsym(handle, "wgpuBufferMapAsync");
  p_wgpuInstanceWaitAny =
      (PFN_wgpuInstanceWaitAny)dlsym(handle, "wgpuInstanceWaitAny");
  p_wgpuBufferGetMappedRange =
      (PFN_wgpuBufferGetMappedRange)dlsym(handle, "wgpuBufferGetMappedRange");
  p_wgpuBufferGetConstMappedRange = (PFN_wgpuBufferGetConstMappedRange)dlsym(
      handle, "wgpuBufferGetConstMappedRange");
  p_wgpuBufferUnmap = (PFN_wgpuBufferUnmap)dlsym(handle, "wgpuBufferUnmap");
  if (!p_wgpuInstanceCreateSurface || !p_wgpuSurfaceConfigure ||
      !p_wgpuSurfaceGetCurrentTexture || !p_wgpuSurfacePresent ||
      !p_wgpuQueueOnSubmittedWorkDone || !p_wgpuBufferMapAsync ||
      !p_wgpuInstanceWaitAny || !p_wgpuBufferGetMappedRange ||
      !p_wgpuBufferUnmap) {
    NSLog(@"WGPU: missing symbols (create=%p configure=%p getTexture=%p "
          @"present=%p)",
          p_wgpuInstanceCreateSurface, p_wgpuSurfaceConfigure,
          p_wgpuSurfaceGetCurrentTexture, p_wgpuSurfacePresent);
    return false;
  }
  return true;
}

static void *runOnMainThreadSyncPtr(void * (^block)(void)) {
  if ([NSThread isMainThread]) {
    return block();
  }
  __block void *result = nullptr;
  dispatch_sync(dispatch_get_main_queue(), ^{
    result = block();
  });
  return result;
}

static void runOnMainThreadSyncVoid(void (^block)(void)) {
  if ([NSThread isMainThread]) {
    block();
    return;
  }
  dispatch_sync(dispatch_get_main_queue(), ^{
    block();
  });
}

extern "C" void runNativeEventLoopTick(int timeoutMs) {
  int clampedTimeoutMs = timeoutMs;
  if (clampedTimeoutMs < 0)
    clampedTimeoutMs = 0;
  if (clampedTimeoutMs > 50)
    clampedTimeoutMs = 50;

  runOnMainThreadSyncVoid(^{
    @autoreleasepool {
      NSDate *deadline = [NSDate
          dateWithTimeIntervalSinceNow:(double)clampedTimeoutMs / 1000.0];
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                               beforeDate:deadline];
    }
  });
}

static bool runOnMainThreadSyncBool(bool (^block)(void)) {
  if ([NSThread isMainThread]) {
    return block();
  }
  __block bool result = false;
  dispatch_sync(dispatch_get_main_queue(), ^{
    result = block();
  });
  return result;
}

static void runOnMainThreadAsyncVoid(void (^block)(void)) {
  if ([NSThread isMainThread]) {
    block();
    return;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    block();
  });
}

static bool waitForMainThreadAsyncCompletion(
    int64_t timeoutNanoseconds,
    void (^startOperation)(dispatch_semaphore_t completionSemaphore)) {
  dispatch_semaphore_t completionSemaphore = dispatch_semaphore_create(0);

  if ([NSThread isMainThread]) {
    startOperation(completionSemaphore);

    NSDate *deadline =
        [NSDate dateWithTimeIntervalSinceNow:(double)timeoutNanoseconds /
                                             (double)NSEC_PER_SEC];
    while (dispatch_semaphore_wait(completionSemaphore, DISPATCH_TIME_NOW) !=
           0) {
      if ([deadline timeIntervalSinceNow] <= 0) {
        return false;
      }
      @autoreleasepool {
        [[NSRunLoop currentRunLoop]
               runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
      }
    }
    return true;
  }

  dispatch_async(dispatch_get_main_queue(), ^{
    startOperation(completionSemaphore);
  });
  return dispatch_semaphore_wait(
             completionSemaphore,
             dispatch_time(DISPATCH_TIME_NOW, timeoutNanoseconds)) == 0;
}

extern "C" void *wgpuInstanceCreateSurfaceMainThread(void *instance,
                                                     void *descriptor) {
  if (!ensureWgpuSymbols())
    return nullptr;
  return runOnMainThreadSyncPtr(^{
    return p_wgpuInstanceCreateSurface(instance, descriptor);
  });
}

extern "C" void *wgpuCreateSurfaceForView(void *wgpuInstance,
                                          AbstractView *abstractView) {
  if (!wgpuInstance || !abstractView)
    return nullptr;
  if (!ensureWgpuSymbols())
    return nullptr;

  return (void *)runOnMainThreadSyncPtr(^{
    if (!abstractView.nsView)
      return (void *)nullptr;
    CALayer *layer = abstractView.nsView.layer;
    if (![layer isKindOfClass:[CAMetalLayer class]])
      return (void *)nullptr;

    WGPUSurfaceSourceMetalLayer metalSource = {};
    metalSource.chain.sType = WGPUSType_SurfaceSourceMetalLayer;
    metalSource.layer = (__bridge void *)layer;

    WGPUSurfaceDescriptor surfaceDesc = {};
    surfaceDesc.nextInChain =
        reinterpret_cast<WGPUChainedStruct *>(&metalSource);
    return (void *)p_wgpuInstanceCreateSurface(wgpuInstance, &surfaceDesc);
  });
}

extern "C" void wgpuSurfaceConfigureMainThread(void *surface, void *config) {
  if (!ensureWgpuSymbols())
    return;
  runOnMainThreadSyncVoid(^{
    p_wgpuSurfaceConfigure(surface, config);
  });
}

extern "C" void wgpuSurfaceGetCurrentTextureMainThread(void *surface,
                                                       void *surfaceTexture) {
  if (!ensureWgpuSymbols())
    return;
  runOnMainThreadSyncVoid(^{
    p_wgpuSurfaceGetCurrentTexture(surface, surfaceTexture);
  });
}

extern "C" int32_t wgpuSurfacePresentMainThread(void *surface) {
  if (!ensureWgpuSymbols())
    return 0;
  return (int32_t)(intptr_t)runOnMainThreadSyncPtr(^{
    return (void *)(intptr_t)p_wgpuSurfacePresent(surface);
  });
}

extern "C" uint64_t wgpuQueueOnSubmittedWorkDoneShim(void *queue,
                                                     void *callbackInfo) {
  if (!ensureWgpuSymbols())
    return 0;
  if (!callbackInfo)
    return 0;
  WGPUQueueWorkDoneCallbackInfo info =
      *(WGPUQueueWorkDoneCallbackInfo *)callbackInfo;
  WGPUFuture future = p_wgpuQueueOnSubmittedWorkDone((WGPUQueue)queue, info);
  return future.id;
}

extern "C" uint64_t wgpuBufferMapAsyncShim(void *buffer, uint64_t mode,
                                           uint64_t offset, uint64_t size,
                                           void *callbackInfo) {
  if (!ensureWgpuSymbols())
    return 0;
  if (!callbackInfo)
    return 0;
  WGPUBufferMapCallbackInfo info = *(WGPUBufferMapCallbackInfo *)callbackInfo;
  WGPUFuture future =
      p_wgpuBufferMapAsync((WGPUBuffer)buffer, (WGPUMapMode)mode,
                           (size_t)offset, (size_t)size, info);
  return future.id;
}

extern "C" int32_t wgpuInstanceWaitAnyShim(void *instance, uint64_t futureId,
                                           uint64_t timeoutNS) {
  if (!ensureWgpuSymbols())
    return 0;
  if (!instance || !futureId)
    return 0;
  WGPUFutureWaitInfo info;
  info.future.id = futureId;
  info.completed = WGPU_FALSE;
  WGPUWaitStatus status =
      p_wgpuInstanceWaitAny((WGPUInstance)instance, 1, &info, timeoutNS);
  if (status == WGPUWaitStatus_Success && info.completed)
    return 1;
  return 0;
}

extern "C" uint8_t *wgpuBufferReadSyncShim(void *instance, void *buffer,
                                           uint64_t offset, uint64_t size,
                                           uint64_t timeoutNS,
                                           uint64_t *outSize) {
  if (!ensureWgpuSymbols())
    return nullptr;
  if (!instance || !buffer || size == 0)
    return nullptr;

  WGPUBufferMapCallbackInfo mapInfo = {};
  mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
  mapInfo.callback = nullptr;
  mapInfo.userdata1 = nullptr;
  mapInfo.userdata2 = nullptr;

  WGPUFuture mapFuture =
      p_wgpuBufferMapAsync((WGPUBuffer)buffer, WGPUMapMode_Read, (size_t)offset,
                           (size_t)size, mapInfo);

  WGPUFutureWaitInfo waitInfo;
  waitInfo.future = mapFuture;
  waitInfo.completed = WGPU_FALSE;
  WGPUWaitStatus status =
      p_wgpuInstanceWaitAny((WGPUInstance)instance, 1, &waitInfo, timeoutNS);

  if (status != WGPUWaitStatus_Success || !waitInfo.completed) {
    return nullptr;
  }

  void *mapped = nullptr;
  if (p_wgpuBufferGetConstMappedRange) {
    mapped = p_wgpuBufferGetConstMappedRange((WGPUBuffer)buffer, (size_t)offset,
                                             (size_t)size);
  }
  if (!mapped) {
    mapped = p_wgpuBufferGetMappedRange((WGPUBuffer)buffer, (size_t)offset,
                                        (size_t)size);
  }
  if (!mapped)
    return nullptr;

  uint8_t *out = (uint8_t *)malloc((size_t)size);
  if (!out)
    return nullptr;
  memcpy(out, mapped, (size_t)size);
  p_wgpuBufferUnmap((WGPUBuffer)buffer);

  if (outSize)
    *outSize = size;
  return out;
}

extern "C" int32_t wgpuBufferReadSyncIntoShim(void *instance, void *buffer,
                                              uint64_t offset, uint64_t size,
                                              uint64_t timeoutNS, void *dst) {
  if (!ensureWgpuSymbols())
    return 0;
  if (!instance || !buffer || !dst || size == 0)
    return 0;
  __block int32_t result = 0;
  runOnMainThreadSyncVoid(^{
    WGPUBufferMapCallbackInfo mapInfo = {};
    mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    mapInfo.callback = nullptr;
    mapInfo.userdata1 = nullptr;
    mapInfo.userdata2 = nullptr;

    WGPUFuture mapFuture =
        p_wgpuBufferMapAsync((WGPUBuffer)buffer, WGPUMapMode_Read,
                             (size_t)offset, (size_t)size, mapInfo);

    WGPUFutureWaitInfo waitInfo;
    waitInfo.future = mapFuture;
    waitInfo.completed = WGPU_FALSE;
    WGPUWaitStatus status =
        p_wgpuInstanceWaitAny((WGPUInstance)instance, 1, &waitInfo, timeoutNS);

    if (status != WGPUWaitStatus_Success || !waitInfo.completed) {
      result = 0;
      return;
    }

    void *mapped = nullptr;
    if (p_wgpuBufferGetConstMappedRange) {
      mapped = p_wgpuBufferGetConstMappedRange((WGPUBuffer)buffer,
                                               (size_t)offset, (size_t)size);
    }
    if (!mapped) {
      mapped = p_wgpuBufferGetMappedRange((WGPUBuffer)buffer, (size_t)offset,
                                          (size_t)size);
    }
    if (!mapped) {
      result = 0;
      return;
    }
    memcpy(dst, mapped, (size_t)size);
    p_wgpuBufferUnmap((WGPUBuffer)buffer);
    result = 1;
  });
  return result;
}

struct WGPUReadbackJob {
  std::atomic<int> done;
  std::atomic<int> ok;
  std::atomic<int> status;
  uint8_t *dst;
  size_t size;
  WGPUBuffer buffer;
  size_t offset;
};

static void wgpuReadbackCallback(WGPUMapAsyncStatus status,
                                 WGPUStringView /*message*/, void *userdata1,
                                 void * /*userdata2*/
) {
  WGPUReadbackJob *job = (WGPUReadbackJob *)userdata1;
  if (!job)
    return;
  if (status != WGPUMapAsyncStatus_Success) {
    job->ok.store(0);
    job->status.store(2);
    job->done.store(1);
    return;
  }
  void *mapped = nullptr;
  if (p_wgpuBufferGetConstMappedRange) {
    mapped =
        p_wgpuBufferGetConstMappedRange(job->buffer, job->offset, job->size);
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

extern "C" void *wgpuBufferReadbackBeginShim(void *buffer, uint64_t offset,
                                             uint64_t size, void *dst) {
  if (!ensureWgpuSymbols())
    return nullptr;
  if (!buffer || !dst || size == 0)
    return nullptr;

  WGPUReadbackJob *job = (WGPUReadbackJob *)malloc(sizeof(WGPUReadbackJob));
  if (!job)
    return nullptr;
  job->done.store(0);
  job->ok.store(0);
  job->status.store(0);
  job->dst = (uint8_t *)dst;
  job->size = (size_t)size;
  job->buffer = (WGPUBuffer)buffer;
  job->offset = (size_t)offset;

  WGPUBufferMapCallbackInfo mapInfo = {};
  mapInfo.mode = WGPUCallbackMode_AllowSpontaneous;
  mapInfo.callback = wgpuReadbackCallback;
  mapInfo.userdata1 = job;
  mapInfo.userdata2 = nullptr;

  p_wgpuBufferMapAsync((WGPUBuffer)buffer, WGPUMapMode_Read, (size_t)offset,
                       (size_t)size, mapInfo);

  return job;
}

extern "C" int32_t wgpuBufferReadbackStatusShim(void *jobPtr) {
  if (!jobPtr)
    return 2;
  WGPUReadbackJob *job = (WGPUReadbackJob *)jobPtr;
  if (job->done.load() == 0)
    return 0;
  return job->status.load();
}

extern "C" void wgpuBufferReadbackFreeShim(void *jobPtr) {
  if (!jobPtr)
    return;
  WGPUReadbackJob *job = (WGPUReadbackJob *)jobPtr;
  free(job);
}

// ----------------------- WGPU Native Test (macOS) -----------------------

typedef WGPUInstance (*PFN_wgpuCreateInstance)(
    WGPUInstanceDescriptor const *descriptor);
typedef WGPUFuture (*PFN_wgpuInstanceRequestAdapter)(
    WGPUInstance instance, WGPURequestAdapterOptions const *options,
    WGPURequestAdapterCallbackInfo callbackInfo);
typedef WGPUFuture (*PFN_wgpuAdapterRequestDevice)(
    WGPUAdapter adapter, WGPUDeviceDescriptor const *descriptor,
    WGPURequestDeviceCallbackInfo callbackInfo);
typedef WGPUQueue (*PFN_wgpuDeviceGetQueue)(WGPUDevice device);
typedef void (*PFN_wgpuSurfaceGetCapabilities)(
    WGPUSurface surface, WGPUAdapter adapter,
    WGPUSurfaceCapabilities *capabilities);
typedef void (*PFN_wgpuSurfaceCapabilitiesFreeMembers)(
    WGPUSurfaceCapabilities capabilities);
typedef WGPUShaderModule (*PFN_wgpuDeviceCreateShaderModule)(
    WGPUDevice device, WGPUShaderModuleDescriptor const *descriptor);
typedef WGPURenderPipeline (*PFN_wgpuDeviceCreateRenderPipeline)(
    WGPUDevice device, WGPURenderPipelineDescriptor const *descriptor);
typedef void (*PFN_wgpuDeviceSetLabel)(WGPUDevice device, WGPUStringView label);
typedef WGPUBuffer (*PFN_wgpuDeviceCreateBuffer)(
    WGPUDevice device, WGPUBufferDescriptor const *descriptor);
typedef void (*PFN_wgpuQueueWriteBuffer)(WGPUQueue queue, WGPUBuffer buffer,
                                         uint64_t bufferOffset,
                                         void const *data, size_t size);
typedef WGPUCommandEncoder (*PFN_wgpuDeviceCreateCommandEncoder)(
    WGPUDevice device, WGPUCommandEncoderDescriptor const *descriptor);
typedef WGPURenderPassEncoder (*PFN_wgpuCommandEncoderBeginRenderPass)(
    WGPUCommandEncoder encoder, WGPURenderPassDescriptor const *descriptor);
typedef void (*PFN_wgpuRenderPassEncoderSetPipeline)(
    WGPURenderPassEncoder pass, WGPURenderPipeline pipeline);
typedef void (*PFN_wgpuRenderPassEncoderSetVertexBuffer)(
    WGPURenderPassEncoder pass, uint32_t slot, WGPUBuffer buffer,
    uint64_t offset, uint64_t size);
typedef void (*PFN_wgpuRenderPassEncoderDraw)(WGPURenderPassEncoder pass,
                                              uint32_t vertexCount,
                                              uint32_t instanceCount,
                                              uint32_t firstVertex,
                                              uint32_t firstInstance);
typedef void (*PFN_wgpuRenderPassEncoderEnd)(WGPURenderPassEncoder pass);
typedef WGPUCommandBuffer (*PFN_wgpuCommandEncoderFinish)(
    WGPUCommandEncoder encoder, WGPUCommandBufferDescriptor const *descriptor);
typedef void (*PFN_wgpuQueueSubmit)(WGPUQueue queue, size_t commandCount,
                                    WGPUCommandBuffer const *commands);
typedef WGPUTextureView (*PFN_wgpuTextureCreateView)(
    WGPUTexture texture, WGPUTextureViewDescriptor const *descriptor);
typedef void (*PFN_wgpuTextureViewRelease)(WGPUTextureView view);
typedef void (*PFN_wgpuTextureRelease)(WGPUTexture texture);
typedef void (*PFN_wgpuCommandBufferRelease)(WGPUCommandBuffer buffer);
typedef void (*PFN_wgpuCommandEncoderRelease)(WGPUCommandEncoder encoder);

static PFN_wgpuCreateInstance p_wgpuCreateInstance = nullptr;
static PFN_wgpuInstanceRequestAdapter p_wgpuInstanceRequestAdapter = nullptr;
static PFN_wgpuAdapterRequestDevice p_wgpuAdapterRequestDevice = nullptr;
static PFN_wgpuDeviceGetQueue p_wgpuDeviceGetQueue = nullptr;
static PFN_wgpuSurfaceGetCapabilities p_wgpuSurfaceGetCapabilities = nullptr;
static PFN_wgpuSurfaceCapabilitiesFreeMembers
    p_wgpuSurfaceCapabilitiesFreeMembers = nullptr;
static PFN_wgpuDeviceCreateShaderModule p_wgpuDeviceCreateShaderModule =
    nullptr;
static PFN_wgpuDeviceCreateRenderPipeline p_wgpuDeviceCreateRenderPipeline =
    nullptr;
static PFN_wgpuDeviceSetLabel p_wgpuDeviceSetLabel = nullptr;
static PFN_wgpuDeviceCreateBuffer p_wgpuDeviceCreateBuffer = nullptr;
static PFN_wgpuQueueWriteBuffer p_wgpuQueueWriteBuffer = nullptr;
static PFN_wgpuDeviceCreateCommandEncoder p_wgpuDeviceCreateCommandEncoder =
    nullptr;
static PFN_wgpuCommandEncoderBeginRenderPass
    p_wgpuCommandEncoderBeginRenderPass = nullptr;
static PFN_wgpuRenderPassEncoderSetPipeline p_wgpuRenderPassEncoderSetPipeline =
    nullptr;
static PFN_wgpuRenderPassEncoderSetVertexBuffer
    p_wgpuRenderPassEncoderSetVertexBuffer = nullptr;
static PFN_wgpuRenderPassEncoderDraw p_wgpuRenderPassEncoderDraw = nullptr;
static PFN_wgpuRenderPassEncoderEnd p_wgpuRenderPassEncoderEnd = nullptr;
static PFN_wgpuCommandEncoderFinish p_wgpuCommandEncoderFinish = nullptr;
static PFN_wgpuQueueSubmit p_wgpuQueueSubmit = nullptr;
static PFN_wgpuTextureCreateView p_wgpuTextureCreateView = nullptr;
static PFN_wgpuTextureViewRelease p_wgpuTextureViewRelease = nullptr;
static PFN_wgpuTextureRelease p_wgpuTextureRelease = nullptr;
static PFN_wgpuCommandBufferRelease p_wgpuCommandBufferRelease = nullptr;
static PFN_wgpuCommandEncoderRelease p_wgpuCommandEncoderRelease = nullptr;

static void uncapturedErrorCallback(WGPUDevice const *device,
                                    WGPUErrorType type, WGPUStringView message,
                                    void *userdata1, void *userdata2);

static bool ensureWgpuTestSymbols() {
  if (!ensureWgpuSymbols())
    return false;
  void *handle = loadWgpuLibrary();
  if (!handle)
    return false;
#define LOAD_SYM(name)                                                         \
  p_##name = (decltype(p_##name))dlsym(handle, #name);                         \
  if (!p_##name) {                                                             \
    NSLog(@"WGPU: missing symbol %s", #name);                                  \
    return false;                                                              \
  }
  LOAD_SYM(wgpuCreateInstance);
  LOAD_SYM(wgpuInstanceRequestAdapter);
  LOAD_SYM(wgpuAdapterRequestDevice);
  LOAD_SYM(wgpuDeviceGetQueue);
  LOAD_SYM(wgpuSurfaceGetCapabilities);
  LOAD_SYM(wgpuSurfaceCapabilitiesFreeMembers);
  LOAD_SYM(wgpuDeviceCreateShaderModule);
  LOAD_SYM(wgpuDeviceCreateRenderPipeline);
  LOAD_SYM(wgpuDeviceSetLabel);
  LOAD_SYM(wgpuDeviceCreateBuffer);
  LOAD_SYM(wgpuQueueWriteBuffer);
  LOAD_SYM(wgpuDeviceCreateCommandEncoder);
  LOAD_SYM(wgpuCommandEncoderBeginRenderPass);
  LOAD_SYM(wgpuRenderPassEncoderSetPipeline);
  LOAD_SYM(wgpuRenderPassEncoderSetVertexBuffer);
  LOAD_SYM(wgpuRenderPassEncoderDraw);
  LOAD_SYM(wgpuRenderPassEncoderEnd);
  LOAD_SYM(wgpuCommandEncoderFinish);
  LOAD_SYM(wgpuQueueSubmit);
  LOAD_SYM(wgpuTextureCreateView);
  LOAD_SYM(wgpuTextureViewRelease);
  LOAD_SYM(wgpuTextureRelease);
  LOAD_SYM(wgpuCommandBufferRelease);
  LOAD_SYM(wgpuCommandEncoderRelease);
#undef LOAD_SYM
  return true;
}

extern "C" void wgpuSurfaceCapabilitiesFreeMembersShim(void *capabilitiesPtr) {
  if (!capabilitiesPtr || !ensureWgpuTestSymbols())
    return;
  WGPUSurfaceCapabilities *capabilities =
      (WGPUSurfaceCapabilities *)capabilitiesPtr;
  p_wgpuSurfaceCapabilitiesFreeMembers(*capabilities);
  *capabilities = {};
}

extern "C" void wgpuCreateAdapterDeviceMainThread(void *instancePtr,
                                                  void *surfacePtr,
                                                  void *outAdapterDevice) {
  if (!ensureWgpuTestSymbols())
    return;
  runOnMainThreadSyncVoid(^{
    WGPUInstance instance = (WGPUInstance)instancePtr;
    WGPUSurface surface = (WGPUSurface)surfacePtr;

    __block WGPUAdapter adapter = nullptr;
    __block WGPUDevice device = nullptr;

    dispatch_semaphore_t adapterSem = dispatch_semaphore_create(0);
    dispatch_semaphore_t deviceSem = dispatch_semaphore_create(0);

    WGPURequestAdapterOptions opts = {};
    opts.compatibleSurface = surface;
    WGPURequestAdapterCallbackInfo adapterInfo = {};
    adapterInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    adapterInfo.callback = [](WGPURequestAdapterStatus status,
                              WGPUAdapter cbAdapter, WGPUStringView message,
                              void *userdata1, void *userdata2) {
      (void)message;
      (void)userdata2;
      struct {
        WGPUAdapter *adapter;
        dispatch_semaphore_t sem;
      } *ctx = (decltype(ctx))userdata1;
      if (status == WGPURequestAdapterStatus_Success) {
        *(ctx->adapter) = cbAdapter;
      }
      dispatch_semaphore_signal(ctx->sem);
    };
    struct {
      WGPUAdapter *adapter;
      dispatch_semaphore_t sem;
    } adapterCtx = {&adapter, adapterSem};
    adapterInfo.userdata1 = &adapterCtx;
    p_wgpuInstanceRequestAdapter(instance, &opts, adapterInfo);

    dispatch_semaphore_wait(adapterSem, DISPATCH_TIME_FOREVER);
    if (!adapter) {
      return;
    }

    WGPURequestDeviceCallbackInfo deviceInfo = {};
    deviceInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    deviceInfo.callback = [](WGPURequestDeviceStatus status,
                             WGPUDevice cbDevice, WGPUStringView message,
                             void *userdata1, void *userdata2) {
      (void)message;
      (void)userdata2;
      struct {
        WGPUDevice *device;
        dispatch_semaphore_t sem;
      } *ctx = (decltype(ctx))userdata1;
      if (status == WGPURequestDeviceStatus_Success) {
        *(ctx->device) = cbDevice;
      }
      dispatch_semaphore_signal(ctx->sem);
    };
    struct {
      WGPUDevice *device;
      dispatch_semaphore_t sem;
    } deviceCtx = {&device, deviceSem};
    deviceInfo.userdata1 = &deviceCtx;
    WGPUDeviceDescriptor deviceDesc = {};
    deviceDesc.uncapturedErrorCallbackInfo.callback = uncapturedErrorCallback;
    deviceDesc.uncapturedErrorCallbackInfo.userdata1 = &deviceCtx;
    p_wgpuAdapterRequestDevice(adapter, &deviceDesc, deviceInfo);

    dispatch_semaphore_wait(deviceSem, DISPATCH_TIME_FOREVER);

    if (outAdapterDevice) {
      uint64_t *out = (uint64_t *)outAdapterDevice;
      out[0] = (uint64_t)adapter;
      out[1] = (uint64_t)device;
    }
  });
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
  WGPUTextureFormat surfaceFormat = WGPUTextureFormat_BGRA8UnormSrgb;
  WGPUCompositeAlphaMode alphaMode = WGPUCompositeAlphaMode_Opaque;
  CAMetalLayer *layer = nil;
  NSView *nsView = nil;
  dispatch_source_t timer = nullptr;
  float angle = 0.0f;
  CGSize lastDrawable = {0, 0};
  bool useAlt = false;
  bool running = false;
};

static GPUTestState g_gpuTest;

static const float kCubeVertices[] = {
    // front
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    // back
    -0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    // left
    -0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    // right
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    // top
    -0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    0.5f,
    -0.5f,
    // bottom
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    0.5f,
    -0.5f,
    -0.5f,
    0.5f,
};

static constexpr size_t kCubeFloatCount = sizeof(kCubeVertices) / sizeof(float);
static constexpr size_t kCubeVertexCount = kCubeFloatCount / 3;
static constexpr size_t kGpuTestStrideFloats = 7;

static void buildRotatedVertices(float angle, float *out, size_t count) {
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
  if (value < 0.0f)
    return 0.0f;
  if (value > 1.0f)
    return 1.0f;
  return value;
}

static void getMouseState(GPUTestState *state, float *outX, float *outY,
                          float *outDown) {
  if (outX)
    *outX = 0.5f;
  if (outY)
    *outY = 0.5f;
  if (outDown)
    *outDown = 0.0f;
  if (!state || !state->nsView)
    return;

  NSWindow *window = state->nsView.window;
  if (!window)
    return;

  NSPoint windowPoint = [window mouseLocationOutsideOfEventStream];
  NSPoint localPoint = [state->nsView convertPoint:windowPoint fromView:nil];
  const CGFloat width = MAX(state->lastDrawable.width, 1.0);
  const CGFloat height = MAX(state->lastDrawable.height, 1.0);

  if (outX)
    *outX = clamp01f((float)(localPoint.x / width));
  if (outY)
    *outY = clamp01f((float)(localPoint.y / height));
  if (outDown)
    *outDown = ([NSEvent pressedMouseButtons] & 1) ? 1.0f : 0.0f;
}

static void buildInterleavedVertices(float angle, float mouseX, float mouseY,
                                     float mouseDown, float timeValue,
                                     float *out) {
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

static void configureSurface(GPUTestState *state) {
  if (!state->surface || !state->device || !state->layer)
    return;
  WGPUSurfaceCapabilities caps = {};
  p_wgpuSurfaceGetCapabilities(state->surface, state->adapter, &caps);
  if (caps.formatCount > 0 && caps.formats) {
    state->surfaceFormat = caps.formats[0];
  }
  if (caps.alphaModeCount > 0 && caps.alphaModes) {
    state->alphaMode = caps.alphaModes[0];
  }
  p_wgpuSurfaceCapabilitiesFreeMembers(caps);

  CGSize drawable = state->layer.drawableSize;
  state->lastDrawable = drawable;

  WGPUSurfaceConfiguration config = {};
  config.device = state->device;
  config.format = state->surfaceFormat;
  config.usage = WGPUTextureUsage_RenderAttachment;
  config.width = (uint32_t)drawable.width;
  config.height = (uint32_t)drawable.height;
  config.presentMode = WGPUPresentMode_Fifo;
  config.alphaMode = state->alphaMode;
  p_wgpuSurfaceConfigure(state->surface, &config);
}

static WGPURenderPipeline createTestPipeline(GPUTestState *state,
                                             const char *shaderSrc) {
  if (!state->device)
    return nullptr;
  WGPUShaderSourceWGSL wgsl = {};
  wgsl.chain.sType = WGPUSType_ShaderSourceWGSL;
  wgsl.code.data = shaderSrc;
  wgsl.code.length = WGPU_STRLEN;

  WGPUShaderModuleDescriptor shaderDesc = {};
  shaderDesc.nextInChain = reinterpret_cast<WGPUChainedStruct *>(&wgsl);

  WGPUShaderModule shader =
      p_wgpuDeviceCreateShaderModule(state->device, &shaderDesc);
  if (!shader) {
    NSLog(@"WGPU test: failed to create shader module");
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
  prim.unclippedDepth = false;

  WGPUMultisampleState ms = {};
  ms.count = 1;
  ms.mask = 0xFFFFFFFF;
  ms.alphaToCoverageEnabled = false;

  WGPURenderPipelineDescriptor rpDesc = {};
  rpDesc.vertex = vstate;
  rpDesc.primitive = prim;
  rpDesc.multisample = ms;
  rpDesc.fragment = &fstate;

  WGPURenderPipeline pipeline =
      p_wgpuDeviceCreateRenderPipeline(state->device, &rpDesc);
  if (!pipeline) {
    NSLog(@"WGPU test: failed to create render pipeline");
  }
  return pipeline;
}

static void setupPipeline(GPUTestState *state) {
  if (!state->device)
    return;
  const char *shaderSrcA = R"WGSL(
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

  const char *shaderSrcB = R"WGSL(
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

  state->pipelineA = createTestPipeline(state, shaderSrcA);
  state->pipelineB = createTestPipeline(state, shaderSrcB);

  WGPUBufferDescriptor bufDesc = {};
  bufDesc.usage = WGPUBufferUsage_Vertex | WGPUBufferUsage_CopyDst;
  bufDesc.size = kCubeVertexCount * kGpuTestStrideFloats * sizeof(float);
  bufDesc.mappedAtCreation = false;
  state->vertexBuffer = p_wgpuDeviceCreateBuffer(state->device, &bufDesc);

  float initialVerts[kCubeVertexCount * kGpuTestStrideFloats];
  buildInterleavedVertices(0.0f, 0.5f, 0.5f, 0.0f, 0.0f, initialVerts);
  p_wgpuQueueWriteBuffer(state->queue, state->vertexBuffer, 0, initialVerts,
                         sizeof(initialVerts));
}

static void renderFrame(GPUTestState *state) {
  if (!state->device || !state->surface || !state->queue)
    return;
  if (!state->layer)
    return;
  WGPURenderPipeline pipeline =
      state->useAlt && state->pipelineB ? state->pipelineB : state->pipelineA;
  if (!pipeline)
    return;

  CGSize drawable = state->layer.drawableSize;
  if (drawable.width <= 1 || drawable.height <= 1)
    return;
  if (drawable.width != state->lastDrawable.width ||
      drawable.height != state->lastDrawable.height) {
    configureSurface(state);
  }

  state->angle += 0.02f;
  float mouseX = 0.5f;
  float mouseY = 0.5f;
  float mouseDown = 0.0f;
  getMouseState(state, &mouseX, &mouseY, &mouseDown);
  float verts[kCubeVertexCount * kGpuTestStrideFloats];
  buildInterleavedVertices(state->angle, mouseX, mouseY, mouseDown,
                           state->angle * 1.5f, verts);
  p_wgpuQueueWriteBuffer(state->queue, state->vertexBuffer, 0, verts,
                         sizeof(verts));

  static bool loggedDrawable = false;
  if (!loggedDrawable && wgpuDebugEnabled()) {
    id<CAMetalDrawable> drawable = [state->layer nextDrawable];
    if (drawable) {
      NSLog(@"WGPU test: CAMetalLayer nextDrawable OK");
    } else {
      NSLog(@"WGPU test: CAMetalLayer nextDrawable is NULL");
    }
    loggedDrawable = true;
  }

  WGPUSurfaceTexture surfaceTexture = {};
  p_wgpuSurfaceGetCurrentTexture(state->surface, &surfaceTexture);
  if (surfaceTexture.status !=
          WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal &&
      surfaceTexture.status !=
          WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
    return;
  }
  if (!surfaceTexture.texture)
    return;

  WGPUTextureView view =
      p_wgpuTextureCreateView(surfaceTexture.texture, nullptr);

  WGPURenderPassColorAttachment colorAtt = {};
  colorAtt.view = view;
  colorAtt.depthSlice = WGPU_DEPTH_SLICE_UNDEFINED;
  colorAtt.loadOp = WGPULoadOp_Clear;
  colorAtt.storeOp = WGPUStoreOp_Store;
  colorAtt.clearValue = {0.05, 0.05, 0.1, 1.0};

  WGPURenderPassDescriptor passDesc = {};
  passDesc.colorAttachmentCount = 1;
  passDesc.colorAttachments = &colorAtt;

  WGPUCommandEncoder encoder =
      p_wgpuDeviceCreateCommandEncoder(state->device, nullptr);
  WGPURenderPassEncoder pass =
      p_wgpuCommandEncoderBeginRenderPass(encoder, &passDesc);
  p_wgpuRenderPassEncoderSetPipeline(pass, pipeline);
  p_wgpuRenderPassEncoderSetVertexBuffer(
      pass, 0, state->vertexBuffer, 0,
      kCubeVertexCount * kGpuTestStrideFloats * sizeof(float));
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

static void requestDeviceCallback(WGPURequestDeviceStatus status,
                                  WGPUDevice device, WGPUStringView message,
                                  void *userdata1, void *userdata2);

static void logStringView(const char *prefix, WGPUStringView view) {
  if (!view.data) {
    NSLog(@"%s (null)", prefix);
    return;
  }
  size_t len =
      view.length == WGPU_STRLEN ? strlen(view.data) : (size_t)view.length;
  std::string msg(view.data, view.data + len);
  NSLog(@"%s %s", prefix, msg.c_str());
}

static void uncapturedErrorCallback(WGPUDevice const *device,
                                    WGPUErrorType type, WGPUStringView message,
                                    void *userdata1, void *userdata2) {
  (void)device;
  (void)userdata1;
  (void)userdata2;
  char buf[64];
  snprintf(buf, sizeof(buf), "WGPU uncaptured error type=%d:", (int)type);
  logStringView(buf, message);
}

static void requestAdapterCallback(WGPURequestAdapterStatus status,
                                   WGPUAdapter adapter, WGPUStringView message,
                                   void *userdata1, void *userdata2) {
  if (status != WGPURequestAdapterStatus_Success) {
    logStringView("WGPU test: adapter error:", message);
  }
  (void)userdata2;
  GPUTestState *state = (GPUTestState *)userdata1;
  if (!state || status != WGPURequestAdapterStatus_Success || !adapter) {
    NSLog(@"WGPU test: adapter request failed (%d)", status);
    return;
  }
  state->adapter = adapter;
  WGPURequestDeviceCallbackInfo cbInfo = {};
  cbInfo.mode = WGPUCallbackMode_AllowSpontaneous;
  cbInfo.callback = requestDeviceCallback;
  cbInfo.userdata1 = state;
  WGPUDeviceDescriptor deviceDesc = {};
  deviceDesc.uncapturedErrorCallbackInfo.callback = uncapturedErrorCallback;
  deviceDesc.uncapturedErrorCallbackInfo.userdata1 = state;
  p_wgpuAdapterRequestDevice(adapter, &deviceDesc, cbInfo);
}

static void requestDeviceCallback(WGPURequestDeviceStatus status,
                                  WGPUDevice device, WGPUStringView message,
                                  void *userdata1, void *userdata2) {
  if (status != WGPURequestDeviceStatus_Success) {
    logStringView("WGPU test: device error:", message);
  }
  (void)userdata2;
  GPUTestState *state = (GPUTestState *)userdata1;
  if (!state || status != WGPURequestDeviceStatus_Success || !device) {
    NSLog(@"WGPU test: device request failed (%d)", status);
    return;
  }
  state->device = device;
  if (p_wgpuDeviceSetLabel) {
    WGPUStringView label = {"Electrobun WGPU Device", WGPU_STRLEN};
    p_wgpuDeviceSetLabel(device, label);
  }
  state->queue = p_wgpuDeviceGetQueue(device);
  configureSurface(state);
  setupPipeline(state);

  if (state->timer) {
    dispatch_source_cancel(state->timer);
    state->timer = nullptr;
  }
  state->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_main_queue());
  dispatch_source_set_timer(state->timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                            (uint64_t)(16 * NSEC_PER_MSEC),
                            (uint64_t)(1 * NSEC_PER_MSEC));
  dispatch_source_set_event_handler(state->timer, ^{
    renderFrame(state);
  });
  dispatch_resume(state->timer);
}

extern "C" void wgpuRunGPUTest(AbstractView *abstractView) {
  if (!abstractView)
    return;
  if (!ensureWgpuTestSymbols())
    return;
  dispatch_async(dispatch_get_main_queue(), ^{
    NSView *nsView = [abstractView nsView];
    if (!nsView || ![nsView.layer isKindOfClass:[CAMetalLayer class]]) {
      NSLog(@"WGPU test: no CAMetalLayer found");
      return;
    }
    CAMetalLayer *layer = (CAMetalLayer *)nsView.layer;
    g_gpuTest.layer = layer;
    g_gpuTest.nsView = nsView;
    g_gpuTest.useAlt = false;
    if (!g_gpuTest.instance) {
      g_gpuTest.instance = p_wgpuCreateInstance(nullptr);
    }
    if (!g_gpuTest.instance) {
      NSLog(@"WGPU test: failed to create instance");
      return;
    }
    WGPUSurfaceSourceMetalLayer metalSource = {};
    metalSource.chain.sType = WGPUSType_SurfaceSourceMetalLayer;
    metalSource.layer = (__bridge void *)layer;
    WGPUSurfaceDescriptor surfaceDesc = {};
    surfaceDesc.nextInChain =
        reinterpret_cast<WGPUChainedStruct *>(&metalSource);
    g_gpuTest.surface = (WGPUSurface)p_wgpuInstanceCreateSurface(
        g_gpuTest.instance, &surfaceDesc);
    if (!g_gpuTest.surface) {
      NSLog(@"WGPU test: failed to create surface");
      return;
    }
    WGPURequestAdapterOptions opts = {};
    opts.compatibleSurface = g_gpuTest.surface;
    WGPURequestAdapterCallbackInfo cbInfo = {};
    cbInfo.mode = WGPUCallbackMode_AllowSpontaneous;
    cbInfo.callback = requestAdapterCallback;
    cbInfo.userdata1 = &g_gpuTest;
    p_wgpuInstanceRequestAdapter(g_gpuTest.instance, &opts, cbInfo);
  });
}

extern "C" void wgpuToggleGPUTestShader(AbstractView *abstractView) {
  if (!abstractView)
    return;
  dispatch_async(dispatch_get_main_queue(), ^{
    NSView *nsView = [abstractView nsView];
    if (!nsView)
      return;
    if (g_gpuTest.nsView == nsView) {
      g_gpuTest.useAlt = !g_gpuTest.useAlt;
    }
  });
}

// ----------------------- CEF and NSApplication Setup (C++ and ObjC)
// -----------------------

@implementation ElectrobunNSApplication
- (BOOL)isHandlingSendEvent {
  return handlingSendEvent_;
}
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  handlingSendEvent_ = handlingSendEvent;
}
- (void)sendEvent:(NSEvent *)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
@end

@implementation StatusItemTarget
- (void)menuItemClicked:(id)sender {
  NSMenuItem *menuItem = (NSMenuItem *)sender;
  NSString *action = menuItem.representedObject;
  if (!action) {
    NSLog(@"No action found for menu item");
    return;
  }
  if (!self.zigHandler) {
    NSLog(@"No zig handler found for menu item");
    return;
  }
  dispatchMenuCallback(self.zigHandler, self.trayId, [action UTF8String]);
}
@end

// C++ classes for CEF:

class ElectrobunHandler : public CefClient,
                          public CefDisplayHandler,
                          public CefLifeSpanHandler,
                          public CefLoadHandler {
public:
  static ElectrobunHandler *GetInstance() { return g_instance; }
  ElectrobunHandler() {
    DCHECK(!g_instance);
    g_instance = this;
  }
  ~ElectrobunHandler() { g_instance = nullptr; }

  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    browser_list_.push_back(browser);
  }
  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    if (browser_list_.size() == 1) {
      is_closing_ = true;
    }
    return false;
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    for (auto bit = browser_list_.begin(); bit != browser_list_.end(); ++bit) {
      if ((*bit)->IsSame(browser)) {
        browser_list_.erase(bit);
        break;
      }
    }
    if (browser_list_.empty()) {
      CefQuitMessageLoop();
    }
  }

private:
  static ElectrobunHandler *g_instance;
  typedef std::list<CefRefPtr<CefBrowser>> BrowserList;
  BrowserList browser_list_;
  bool is_closing_ = false;

  IMPLEMENT_REFCOUNTING(ElectrobunHandler);
  DISALLOW_COPY_AND_ASSIGN(ElectrobunHandler);
};

ElectrobunHandler *ElectrobunHandler::g_instance = nullptr;

electrobun::ChromiumFlagConfig g_userChromiumFlags;

class ElectrobunApp : public CefApp,
                      public CefBrowserProcessHandler,
                      public CefRenderProcessHandler {
public:
  ElectrobunApp() {}
  void OnBeforeCommandLineProcessing(
      const CefString &process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    command_line->AppendSwitchWithValue("custom-scheme", "views,appdata");

    // macOS default flags — can be overridden via chromiumFlags in config
    static const std::vector<electrobun::DefaultFlag> defaults = {
        {"use-mock-keychain", ""},
        {"enable-features=PictureInPicture", ""},
        {"enable-fullscreen", ""},
        {"remote-allow-origins", "*"},
        {"allow-insecure-localhost", ""},
        // Occlusion is tracked in the browser process; without this a
        // freshly shown window can report hidden and throttle its timers.
        {"disable-backgrounding-occluded-windows", ""},
    };
    electrobun::applyDefaultFlags(defaults, g_userChromiumFlags.skip,
                                  command_line);

    // Apply user-defined chromium flags from build.json
    electrobun::applyChromiumFlags(g_userChromiumFlags, command_line);
  }
  void
  OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    registrar->AddCustomScheme(
        "views",
        CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_CORS_ENABLED |
            CEF_SCHEME_OPTION_SECURE |        // treat it like https
            CEF_SCHEME_OPTION_CSP_BYPASSING | // allow things like crypto.subtle
            CEF_SCHEME_OPTION_FETCH_ENABLED);
    registrar->AddCustomScheme("appdata", CEF_SCHEME_OPTION_STANDARD |
                                              CEF_SCHEME_OPTION_CORS_ENABLED |
                                              CEF_SCHEME_OPTION_SECURE |
                                              CEF_SCHEME_OPTION_FETCH_ENABLED);
  }

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }
  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
    return this;
  }
  virtual void
  OnBeforeChildProcessLaunch(CefRefPtr<CefCommandLine> command_line) override {
    std::vector<CefString> args;
    command_line->GetArguments(args);

    // Log the CEF process_helper path
    // NSLog(@"CEF helper process path: %s",
    // command_line->GetProgram().ToString().c_str());

    // Prevent CEF helper processes from appearing in dock
    command_line->AppendSwitch("disable-background-mode");
    command_line->AppendSwitch("disable-backgrounding-occluded-windows");
  }
  void OnContextInitialized() override {
    // Register the scheme handler factory after context is initialized
    CefRefPtr<CefCommandLine> command_line =
        CefCommandLine::GetGlobalCommandLine();
    // if (command_line.get() && command_line->HasSwitch("type")) {
    //     // Skip registration in non-browser processes
    //     return;
    // }

    // The actual factory registration will happen in
    // getOrCreateRequestContext() CefRegisterSchemeHandlerFactory("views", "",
    // nullptr);
  }
  CefRefPtr<CefClient> GetDefaultClient() override {
    return ElectrobunHandler::GetInstance();
  }

private:
  IMPLEMENT_REFCOUNTING(ElectrobunApp);
  DISALLOW_COPY_AND_ASSIGN(ElectrobunApp);
};

// PreloadScript struct is now defined in shared/preload_script.h

#include "../shared/cef_response_filter.h"

CefRefPtr<ElectrobunApp> g_app;

class ElectrobunClient : public CefClient,
                         public CefRenderHandler,
                         public CefLoadHandler,
                         public CefRequestHandler,
                         public CefContextMenuHandler,
                         public CefKeyboardHandler,
                         public CefResourceRequestHandler,
                         public CefPermissionHandler,
                         public CefDisplayHandler,
                         public CefLifeSpanHandler,
                         public CefDownloadHandler {
private:
  uint32_t webview_id_;
  HandlePostMessage event_bridge_handler_;
  HandlePostMessage bun_bridge_handler_;
  HandlePostMessage webview_tag_handler_;
  WebviewEventHandler webview_event_handler_;
  DecideNavigationCallback navigation_callback_;
  bool is_sandboxed_;
  // CEF resets origin zoom on navigation. Keep an explicit application request
  // separate from Chromium's current origin value and restore it after loads.
  double requested_page_zoom_ = 0;
  bool owner_detached_ = false;
  bool IsLiveLifecycleSource() const;
  electrobun::lifecycle::CefNavigation lifecycle_;

  // OSR (Off-Screen Rendering) support
  CEFOSRView *osr_view_ = nullptr;
  int view_width_ = 800;
  int view_height_ = 600;
  bool osr_enabled_ = false;

  PreloadScript electrobun_script_;
  PreloadScript custom_script_;
  static const int MENU_ID_DEV_TOOLS = 1;

  // Track download paths by download ID
  std::map<uint32_t, std::string> download_paths_;

  struct DevToolsHost {
    NSWindow *window = nil;
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<RemoteDevToolsClient> client;
    RemoteDevToolsWindowDelegate *delegate = nil;
    bool is_open = false;
  };

  std::map<int, DevToolsHost> devtools_hosts_;
  std::string last_title_;

  // Helper function to escape JavaScript code for embedding in a string
  std::string EscapeJavaScriptString(const std::string &input) {
    std::string result;
    result.reserve(input.size() *
                   2); // Reserve space to avoid multiple allocations

    for (char c : input) {
      switch (c) {
      case '\\':
        result += "\\\\";
        break;
      case '\'':
        result += "\\\'";
        break;
      case '\"':
        result += "\\\"";
        break;
      case '\n':
        result += "\\n";
        break;
      case '\r':
        result += "\\r";
        break;
      case '\t':
        result += "\\t";
        break;
      case '\b':
        result += "\\b";
        break;
      case '\f':
        result += "\\f";
        break;
      default:
        if (c < 32 || c > 126) {
          // Convert non-printable characters to Unicode escape sequences
          char buf[7];
          snprintf(buf, sizeof(buf), "\\u%04x", (unsigned char)c);
          result += buf;
        } else {
          result += c;
        }
      }
    }

    return result;
  }

  std::vector<std::shared_ptr<const char>> messageStrings_;

  void ShowDevToolsWindow(CefRefPtr<CefBrowser> browser,
                          const CefPoint &inspect_at) {
    if (!browser || !browser->GetHost()) {
      return;
    }

    CefWindowInfo windowInfo;
    CefBrowserSettings settings;
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefWindowHandle parent = browser->GetHost()->GetWindowHandle();
    if (parent) {
      NSView *parentView = (__bridge NSView *)parent;
      NSRect bounds = [parentView bounds];
      CefRect devtools_rect(0, 0, (int)bounds.size.width,
                            (int)bounds.size.height);
      windowInfo.SetAsChild(parent, devtools_rect);
    } else {
      CefRect devtools_rect(0, 0, 900, 700);
      windowInfo.SetAsChild(nullptr, devtools_rect);
    }

    browser->GetHost()->ShowDevTools(windowInfo, nullptr, settings, inspect_at);
  }

  void CreateRemoteDevToolsWindow(int target_id, const std::string &url) {
    DevToolsHost &host = devtools_hosts_[target_id];

    if (!host.window) {
      NSRect frame = NSMakeRect(120, 120, 1100, 800);
      NSWindowStyleMask style =
          NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
          NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
      host.window = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:style
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
      [host.window setTitle:@"DevTools"];

      host.delegate = [[RemoteDevToolsWindowDelegate alloc] init];
      host.delegate->callback = RemoteDevToolsClosed;
      host.delegate->ctx = this;
      host.delegate->target_id = target_id;
      [host.window setDelegate:host.delegate];
    }

    [host.window makeKeyAndOrderFront:nil];
    host.is_open = true;

    if (!host.client) {
      host.client =
          new RemoteDevToolsClient(RemoteDevToolsClosed, this, target_id);
    }

    if (host.browser) {
      host.browser->GetMainFrame()->LoadURL(CefString(url));
      return;
    }

    NSView *contentView = [host.window contentView];
    NSRect bounds = [contentView bounds];
    CefRect devtools_rect(0, 0, (int)bounds.size.width,
                          (int)bounds.size.height);

    CefWindowInfo windowInfo;
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    windowInfo.SetAsChild((__bridge void *)contentView, devtools_rect);

    CefBrowserSettings settings;
    host.browser = CefBrowserHost::CreateBrowserSync(
        windowInfo, host.client, CefString(url), settings, nullptr, nullptr);
    host.is_open = true;
  }

  void OpenRemoteDevToolsFrontend(CefRefPtr<CefBrowser> browser) {
    if (g_remoteDebugPort == 0) {
      NSLog(@"[CEF] Remote DevTools unavailable because remote debugging is "
            @"disabled");
      return;
    }

    int target_id = static_cast<int>(webview_id_);
    std::string targetUrl;
    if (browser && browser->GetMainFrame()) {
      targetUrl = browser->GetMainFrame()->GetURL().ToString();
    }

    NSString *targetUrlNs =
        targetUrl.empty() ? nil
                          : [NSString stringWithUTF8String:targetUrl.c_str()];

    NSString *baseUrl =
        [NSString stringWithFormat:@"http://127.0.0.1:%d", g_remoteDebugPort];
    NSURL *url =
        [NSURL URLWithString:[baseUrl stringByAppendingString:@"/json"]];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
          dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
          if (error || !data) {
            NSLog(@"[CEF] Remote DevTools: failed to fetch JSON: %@", error);
            return;
          }

          NSError *jsonError = nil;
          id json = [NSJSONSerialization JSONObjectWithData:data
                                                    options:0
                                                      error:&jsonError];
          if (jsonError || ![json isKindOfClass:[NSArray class]]) {
            NSLog(@"[CEF] Remote DevTools: invalid JSON");
            return;
          }

          NSArray *items = (NSArray *)json;
          if ([items count] == 0) {
            NSLog(@"[CEF] Remote DevTools: no targets");
            return;
          }

          NSDictionary *selected = nil;
          NSString *targetTitleNs = nil;
          if (!last_title_.empty()) {
            targetTitleNs = [NSString stringWithUTF8String:last_title_.c_str()];
          }

          if (targetUrlNs || targetTitleNs) {
            for (NSDictionary *item in items) {
              NSString *itemUrl = item[@"url"];
              NSString *itemTitle = item[@"title"];

              bool urlMatch = false;
              bool titleMatch = false;
              if (targetUrlNs && [itemUrl isKindOfClass:[NSString class]] &&
                  [itemUrl isEqualToString:targetUrlNs]) {
                urlMatch = true;
              }
              if (targetTitleNs && [itemTitle isKindOfClass:[NSString class]] &&
                  [itemTitle isEqualToString:targetTitleNs]) {
                titleMatch = true;
              }

              if ((targetUrlNs && targetTitleNs && urlMatch && titleMatch) ||
                  (targetUrlNs && urlMatch) || (targetTitleNs && titleMatch)) {
                selected = item;
                break;
              }
            }
          }
          if (!selected) {
            selected = [items objectAtIndex:0];
          }

          NSString *wsUrl = selected[@"webSocketDebuggerUrl"];
          if (![wsUrl isKindOfClass:[NSString class]]) {
            NSLog(@"[CEF] Remote DevTools: missing webSocketDebuggerUrl");
            return;
          }

          // Build a local DevTools frontend URL to avoid cross-origin
          // rejection. Example:
          // http://127.0.0.1:9222/devtools/inspector.html?ws=127.0.0.1:9222/devtools/page/<id>
          NSString *wsParam =
              [wsUrl stringByReplacingOccurrencesOfString:@"ws://"
                                               withString:@""];
          NSString *finalUrl = [NSString
              stringWithFormat:
                  @"%@/devtools/inspector.html?ws=%@&dockSide=undocked",
                  baseUrl, wsParam];

          dispatch_async(dispatch_get_main_queue(), ^{
            this->CreateRemoteDevToolsWindow(target_id, [finalUrl UTF8String]);
          });
        }];

    [task resume];
  }

public:
  bool IsRemoteDevToolsOpen(int target_id) const {
    auto it = devtools_hosts_.find(target_id);
    return it != devtools_hosts_.end() && it->second.is_open;
  }

  void OpenRemoteDevTools(CefRefPtr<CefBrowser> browser) {
    OpenRemoteDevToolsFrontend(browser);
  }

  void CloseRemoteDevTools() {
    OnRemoteDevToolsClosed(static_cast<int>(webview_id_));
  }

  void ToggleRemoteDevTools(CefRefPtr<CefBrowser> browser) {
    int target_id = static_cast<int>(webview_id_);
    if (IsRemoteDevToolsOpen(target_id)) {
      OnRemoteDevToolsClosed(target_id);
    } else {
      OpenRemoteDevToolsFrontend(browser);
    }
  }

  void OnRemoteDevToolsClosed(int target_id) {
    auto it = devtools_hosts_.find(target_id);
    if (it == devtools_hosts_.end()) {
      return;
    }
    it->second.is_open = false;
    if (it->second.window) {
      [it->second.window orderOut:nil];
    }
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser,
                     const CefString &title) override {
    if (browser && browser->GetMainFrame()) {
      last_title_ = title.ToString();
    }
  }

  CefWebviewOutput output;
  electrobun::CefWebviewResources resources;
  bool bootstrapPending = true;
  bool requestedBeforeBootstrap = false;

  ElectrobunClient(uint32_t webviewId, HandlePostMessage eventBridgeHandler,
                   HandlePostMessage bunBridgeHandler,
                   HandlePostMessage internalBridgeHandler,
                   WebviewEventHandler webviewEventHandler,
                   DecideNavigationCallback navigationCallback, bool sandbox)
      : webview_id_(webviewId), event_bridge_handler_(eventBridgeHandler),
        bun_bridge_handler_(bunBridgeHandler),
        webview_tag_handler_(internalBridgeHandler),
        webview_event_handler_(webviewEventHandler),
        navigation_callback_(navigationCallback), is_sandboxed_(sandbox) {}

  void AddPreloadScript(const std::string &script, bool mainFrameOnly = false) {
    electrobun_script_ = {script, false};
  }

  void UpdateCustomPreloadScript(const std::string &script) {
    custom_script_ = {script, true};
  }

  void SetPageZoom(CefRefPtr<CefBrowser> browser, double zoom) {
    requested_page_zoom_ = zoom;
    ApplyRequestedPageZoom(browser);
  }

  void ApplyRequestedPageZoom(CefRefPtr<CefBrowser> browser) {
    if (browser && requested_page_zoom_ > 0) {
      browser->GetHost()->SetZoomLevel(std::log(requested_page_zoom_) /
                                       std::log(1.2));
    }
  }

  // OSR configuration methods
  void SetOSRView(CEFOSRView *view) {
    osr_view_ = view;
    osr_enabled_ = (view != nullptr);
  }

  void SetViewSize(int width, int height) {
    view_width_ = width;
    view_height_ = height;
  }

  bool IsOSREnabled() const { return osr_enabled_; }

  void PrepareForBrowserClose() {
    owner_detached_ = true;
    output.retire();
    resources.revoke();
    SetOSRView(nil);
  }

  virtual CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  virtual CefRefPtr<CefRenderHandler> GetRenderHandler() override {
    return this;
  }

  virtual CefRefPtr<CefRequestHandler> GetRequestHandler() override {
    return this;
  }

  virtual CefRefPtr<CefPermissionHandler> GetPermissionHandler() override {
    return this;
  }

  virtual CefRefPtr<CefDisplayHandler> GetDisplayHandler() override {
    return this;
  }

  virtual CefRefPtr<CefDownloadHandler> GetDownloadHandler() override {
    return this;
  }

  // Commented out for now to prevent crashes - file dialogs will use default
  // CEF behavior virtual CefRefPtr<CefDialogHandler> GetDialogHandler()
  // override {
  //     return this;
  // }

  // Required CefRenderHandler methods
  virtual void GetViewRect(CefRefPtr<CefBrowser> browser,
                           CefRect &rect) override {
    rect.x = 0;
    rect.y = 0;
    // Always use stored dimensions (thread-safe)
    // These are set when the view is created and updated on resize
    rect.width = view_width_ > 0 ? view_width_ : 800;
    rect.height = view_height_ > 0 ? view_height_ : 600;
  }

  virtual void OnPaint(CefRefPtr<CefBrowser> browser, PaintElementType type,
                       const RectList &dirtyRects, const void *buffer,
                       int width, int height) override {
    NSLog(@"DEBUG CEF OnPaint: osr_enabled=%d, osr_view=%p, buffer=%p, "
          @"width=%d, height=%d",
          osr_enabled_, osr_view_, buffer, width, height);
    if (osr_enabled_ && osr_view_ && buffer && width > 0 && height > 0) {
      NSLog(@"DEBUG CEF OnPaint: Calling updateBuffer");
      [osr_view_ updateBuffer:buffer width:width height:height];
      NSLog(@"DEBUG CEF OnPaint: updateBuffer completed");
    }
  }

  // CefDownloadHandler methods
  bool
  OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefDownloadItem> download_item,
                   const CefString &suggested_name,
                   CefRefPtr<CefBeforeDownloadCallback> callback) override {
    NSLog(@"DEBUG CEF Download: OnBeforeDownload for %s",
          suggested_name.ToString().c_str());

    // Get the Downloads folder
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory,
                                                         NSUserDomainMask, YES);
    NSString *downloadsDirectory = [paths firstObject];

    if (downloadsDirectory) {
      NSString *suggestedFilename =
          [NSString stringWithUTF8String:suggested_name.ToString().c_str()];
      NSString *destinationPath =
          [downloadsDirectory stringByAppendingPathComponent:suggestedFilename];

      // Handle duplicate filenames by appending a number
      NSFileManager *fileManager = [NSFileManager defaultManager];
      NSString *basePath = [destinationPath stringByDeletingPathExtension];
      NSString *extension = [destinationPath pathExtension];
      int counter = 1;

      while ([fileManager fileExistsAtPath:destinationPath]) {
        if (extension.length > 0) {
          destinationPath = [NSString
              stringWithFormat:@"%@ (%d).%@", basePath, counter, extension];
        } else {
          destinationPath =
              [NSString stringWithFormat:@"%@ (%d)", basePath, counter];
        }
        counter++;
      }

      NSLog(@"DEBUG CEF Download: Saving to %@", destinationPath);

      // Store the path for this download
      uint32_t downloadId = download_item->GetId();
      download_paths_[downloadId] = [destinationPath UTF8String];

      // Send download-started event
      if (webview_event_handler_) {
        std::string escapedFilename =
            EscapeJavaScriptString(suggested_name.ToString());
        std::string escapedPath =
            EscapeJavaScriptString(std::string([destinationPath UTF8String]));
        std::string eventData = "{\"filename\":\"" + escapedFilename +
                                "\",\"path\":\"" + escapedPath + "\"}";
        // Use strdup to create persistent copies for the FFI callback
        webview_event_handler_(webview_id_, strdup("download-started"),
                               strdup(eventData.c_str()));
      }

      // Continue the download to the specified path without showing a dialog
      callback->Continue([destinationPath UTF8String], false);
    } else {
      NSLog(@"ERROR CEF Download: Could not find Downloads directory, using "
            @"suggested name");
      callback->Continue("", false); // Use default behavior
    }

    return true; // We handled it
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    uint32_t downloadId = download_item->GetId();

    if (download_item->IsComplete()) {
      std::string fullPath = download_item->GetFullPath().ToString();
      NSLog(@"DEBUG CEF Download: Download complete - %s", fullPath.c_str());

      // Send download-completed event
      if (webview_event_handler_) {
        // Extract just the filename from the full path
        std::string filename = fullPath;
        size_t lastSlash = fullPath.find_last_of('/');
        if (lastSlash != std::string::npos) {
          filename = fullPath.substr(lastSlash + 1);
        }
        std::string escapedFilename = EscapeJavaScriptString(filename);
        std::string escapedPath = EscapeJavaScriptString(fullPath);
        std::string eventData = "{\"filename\":\"" + escapedFilename +
                                "\",\"path\":\"" + escapedPath + "\"}";
        NSLog(@"DEBUG CEF Download: Sending event data - %s",
              eventData.c_str());
        // Use strdup to create persistent copies for the FFI callback
        webview_event_handler_(webview_id_, strdup("download-completed"),
                               strdup(eventData.c_str()));
      }

      // Clean up
      download_paths_.erase(downloadId);
    } else if (download_item->IsCanceled()) {
      NSLog(@"DEBUG CEF Download: Download canceled");

      // Send download-failed event
      if (webview_event_handler_) {
        // Try to get path from stored paths or from download item
        std::string path = download_paths_[downloadId];
        if (path.empty()) {
          path = download_item->GetFullPath().ToString();
        }
        std::string escapedPath = EscapeJavaScriptString(path);
        std::string eventData = "{\"filename\":\"\",\"path\":\"" + escapedPath +
                                "\",\"error\":\"Download canceled\"}";
        // Use strdup to create persistent copies for the FFI callback
        webview_event_handler_(webview_id_, strdup("download-failed"),
                               strdup(eventData.c_str()));
      }

      // Clean up
      download_paths_.erase(downloadId);
    } else if (download_item->IsInProgress()) {
      int percent = download_item->GetPercentComplete();
      if (percent >= 0) {
        // Send download-progress event
        if (webview_event_handler_) {
          std::string eventData =
              "{\"progress\":" + std::to_string(percent) + "}";
          webview_event_handler_(webview_id_, strdup("download-progress"),
                                 strdup(eventData.c_str()));
        }
      }
    }
  }

  // Static timestamp for debouncing cmd+click across all webviews
  static NSTimeInterval lastCmdClickTime;

  // Handle all navigation requests
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool user_gesture,
                      bool is_redirect) override {
    std::string url = request->GetURL().ToString();

    if (frame->IsMain() && !browser->IsPopup()) {
      requestedBeforeBootstrap = bootstrapPending && !url.empty() && url != "about:blank";
      resources.begin(browser, url);
      output.beginNavigation(browser);
    }
    // Check if cmd key is held - if so, fire new-window-open event and block
    // navigation Use NSEvent to get current modifier flags since CEF doesn't
    // provide them in OnBeforeBrowse Note: We don't check user_gesture because
    // SPA frameworks may trigger navigations programmatically after a click,
    // causing user_gesture to be false
    NSEventModifierFlags modifierFlags = [NSEvent modifierFlags];
    bool isCmdClick =
        false; //(modifierFlags & NSEventModifierFlagCommand) != 0;

    // Skip Cmd+click handling for initial page loads (navigating away from
    // about:blank) This prevents keyboard shortcuts like Cmd+T from triggering
    // double tab creation
    std::string currentUrl = frame->GetURL().ToString();
    bool isInitialLoad = (currentUrl == "about:blank" || currentUrl.empty());

    if (isCmdClick && !is_redirect && !isInitialLoad) {
      // Debounce: ignore cmd+click navigations within 500ms of the last one
      // This prevents cascading new tabs when cmd is held during page load
      NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
      if (now - lastCmdClickTime < 0.5) {
        // Allow navigation normally, don't fire event
      } else {
        lastCmdClickTime = now;

        // Escape special characters in URL for JSON
        std::string escapedUrl;
        for (char c : url) {
          switch (c) {
          case '"':
            escapedUrl += "\\\"";
            break;
          case '\\':
            escapedUrl += "\\\\";
            break;
          case '\n':
            escapedUrl += "\\n";
            break;
          case '\r':
            escapedUrl += "\\r";
            break;
          case '\t':
            escapedUrl += "\\t";
            break;
          default:
            escapedUrl += c;
            break;
          }
        }
        std::string eventData = "{\"url\":\"" + escapedUrl +
                                "\",\"isCmdClick\":true,\"modifierFlags\":" +
                                std::to_string((unsigned long)modifierFlags) +
                                "}";
        if (webview_event_handler_) {
          // Use strdup to create a persistent copy for the FFI callback
          webview_event_handler_(webview_id_, strdup("new-window-open"),
                                 strdup(eventData.c_str()));
        }
        return true; // Cancel the navigation
      }
    }

    // Check navigation rules synchronously from native-stored rules
    AbstractView *abstractView =
        [globalAbstractViews objectForKey:@(webview_id_)];
    bool shouldAllow =
        abstractView
            ? [abstractView shouldAllowNavigationToURL:
                                [NSString stringWithUTF8String:url.c_str()]]
            : true;

    // Escape special characters in URL for JSON event
    std::string escapedUrl;
    for (char c : url) {
      switch (c) {
      case '"':
        escapedUrl += "\\\"";
        break;
      case '\\':
        escapedUrl += "\\\\";
        break;
      case '\n':
        escapedUrl += "\\n";
        break;
      case '\r':
        escapedUrl += "\\r";
        break;
      case '\t':
        escapedUrl += "\\t";
        break;
      default:
        escapedUrl += c;
        break;
      }
    }

    // Fire will-navigate event with allowed status
    if (webview_event_handler_) {
      std::string eventData = "{\"url\":\"" + escapedUrl + "\",\"allowed\":" +
                              (shouldAllow ? "true" : "false") + "}";
      webview_event_handler_(webview_id_, strdup("will-navigate"),
                             strdup(eventData.c_str()));
    }
    if (frame->IsMain() && IsLiveLifecycleSource())
      lifecycle_.before(webview_id_, url, shouldAllow, is_redirect);
    return !shouldAllow; // Return true to cancel the navigation
  }

  virtual CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request, bool is_navigation, bool is_download,
      const CefString &request_initiator,
      bool &disable_default_handling) override {
    if (auto stream = resources.intercept(browser, frame, request, is_navigation,
                                          is_download, request_initiator, disable_default_handling))
      return stream;
    // Return this object as the resource request handler
    return this;
  }

  // Response filter to modify HTML content
  CefRefPtr<CefResponseFilter> GetResourceResponseFilter(
      CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request, CefRefPtr<CefResponse> response) override {

    // Only filter main frame HTML responses
    if (frame->IsMain() &&
        response->GetMimeType().ToString().find("html") != std::string::npos) {
      NSLog(@"Creating response filter for HTML content");
      return new ElectrobunResponseFilter(electrobun_script_, custom_script_);
    }

    return nullptr;
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool, bool) override {
    if (!loading) output.settled(browser);
  }

  virtual void OnLoadStart(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           TransitionType transition_type) override {
    if (!frame->IsMain()) return;
    ApplyRequestedPageZoom(browser);
    std::string url = frame->GetURL().ToString();
    // CreateBrowserSync's implicit about:blank can commit after the first
    // requested URL starts. Do not mistake it for a server redirect.
    const bool bootstrap = !browser->IsPopup() && std::exchange(bootstrapPending, false)
                           && requestedBeforeBootstrap && (url.empty() || url == "about:blank");
    if (!bootstrap && IsLiveLifecycleSource()) {
      output.commit(browser, frame);
      lifecycle_.commit(webview_id_, url);
      resources.commit(browser, frame);
    }
    if (webview_event_handler_) {
      char *eventCopy = strdup("did-commit-navigation");
      char *urlCopy = strdup(url.c_str());
      webview_event_handler_(webview_id_, eventCopy, urlCopy);

      // The FFI callback may marshal to another thread before reading the
      // strings.
      dispatch_after(
          dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
          dispatch_get_main_queue(), ^{
            free((void *)eventCopy);
            free((void *)urlCopy);
          });
    }
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    if (!frame->IsMain()) return;
    ApplyRequestedPageZoom(browser);
    std::string url = frame->GetURL().ToString();
    output.loaded(browser, frame, httpStatusCode);
    if (IsLiveLifecycleSource()) lifecycle_.finish(webview_id_, url, httpStatusCode);
    if (webview_event_handler_) {
      char *urlCopy = strdup(url.c_str());
      webview_event_handler_(webview_id_, "did-navigate", urlCopy);

      // Free the memory after giving the callback time to execute
      dispatch_after(
          dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
          dispatch_get_main_queue(), ^{
            free((void *)urlCopy);
          });
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                   ErrorCode error, const CefString &text, const CefString &url) override {
    if (frame->IsMain()) output.failed(browser);
    if (frame->IsMain() && !browser->IsPopup()) resources.revoke();
    if (frame->IsMain() && IsLiveLifecycleSource())
      lifecycle_.fail(webview_id_, url.ToString(), error, error == ERR_ABORTED);
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus status,
                                 int error, const CefString &text) override {
    output.invalidate(browser);
    if (!browser->IsPopup()) resources.revoke();
    if (!IsLiveLifecycleSource()) return;
    const char *reason = status == TS_PROCESS_OOM ? "out-of-memory" :
                         status == TS_PROCESS_WAS_KILLED ? "killed" : "crashed";
    lifecycle_.rendererGone(webview_id_, error ? error : (int32_t)status, reason);
  }

  virtual bool
  OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefProcessId source_process,
                           CefRefPtr<CefProcessMessage> message) override {

    std::string messageName = message->GetName().ToString();
    std::string messageContent =
        message->GetArgumentList()->GetString(0).ToString();

    bool result = false;

    // eventBridge - event-only bridge (always process for all webviews,
    // including sandboxed)
    if (messageName == "EventBridgeMessage" && event_bridge_handler_) {
      event_bridge_handler_(webview_id_, messageContent.c_str());
      result = true;
    }
    // bunBridge and internalBridge - RPC bridges (only for non-sandboxed
    // webviews)
    else if (!is_sandboxed_) {
      if (messageName == "BunBridgeMessage") {
        bun_bridge_handler_(webview_id_, messageContent.c_str());
        result = true;
      } else if (messageName == "internalMessage") {
        webview_tag_handler_(webview_id_, messageContent.c_str());
        result = true;
      }
    }

    return result;
  }

  // Context Menu
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
    return this;
  }

  // Implement context menu callback
  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
    // Add "Inspect Element" to context menu
    if (model->GetCount() > 0) {
      model->AddSeparator();
    }
    model->AddItem(MENU_ID_DEV_TOOLS, "Inspect Element");
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id, EventFlags event_flags) override {
    if (command_id == MENU_ID_DEV_TOOLS) {
      OpenRemoteDevToolsFrontend(browser);

      CefPoint inspect_at(params->GetXCoord(), params->GetYCoord());
      CefRefPtr<ElectrobunClient> self(this);
      CefRefPtr<CefBrowser> browser_ref(browser);
      dispatch_async(dispatch_get_main_queue(), ^{
                         // Disabled for now due to crash in CEF 144 on macOS.
                         // self->ShowDevToolsWindow(browser_ref, inspect_at);
                     });
      return true;
    }
    return false;
  }

  // Keyboard Shortcut
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  // Life Span Handler
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    output.attach(browser);
    resources.attach(browser);
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    // Windowless browsers have no CEF-owned native child to destroy.
    if (browser->GetHost()->IsWindowRenderingDisabled()) return false;
    // Browser-initiated closes still use the existing window-close path, which
    // retires the live owner through core. Only an already detached owner may
    // release its child without leaving tracked native pointers dangling.
    if (!owner_detached_) return false;

    // CEF's default macOS close sends performClose: to the containing NSWindow.
    // These browsers are embedded children, so destroy only their NSView.
    // Its dealloc notifies CEF's WindowDestroyed and completes OnBeforeClose.
    // Retain both objects and defer until DoClose has unwound.
    NSView *child = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    dispatch_async(dispatch_get_main_queue(), ^{
      if (browser->IsValid() &&
          browser->GetHost()->GetWindowHandle() == (__bridge void *)child) {
        [child removeFromSuperview];
      }
    });
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    output.close(browser);
    revokeBrowserAssets(browser->GetIdentifier());
    if (!browser->IsPopup()) resources.revoke();
    NSLog(@"[CEF] OnBeforeClose: browser %d, webview %u",
          browser->GetIdentifier(), webview_id_);
  }

  bool OnBeforePopup(
      CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id,
      const CefString &target_url, const CefString &target_frame_name,
      CefLifeSpanHandler::WindowOpenDisposition target_disposition,
      bool user_gesture, const CefPopupFeatures &popupFeatures,
      CefWindowInfo &windowInfo, CefRefPtr<CefClient> &client,
      CefBrowserSettings &settings, CefRefPtr<CefDictionaryValue> &extra_info,
      bool *no_javascript_access) override {
    CEF_REQUIRE_UI_THREAD();

    // Check if this is a new window request (cmd+click, target="_blank",
    // window.open, etc.)
    bool isCmdClick = target_disposition == CEF_WOD_NEW_FOREGROUND_TAB ||
                      target_disposition == CEF_WOD_NEW_BACKGROUND_TAB ||
                      target_disposition == CEF_WOD_NEW_WINDOW;

    // Create event data with more context
    std::string eventData =
        "{\"url\":\"" + target_url.ToString() +
        "\",\"isCmdClick\":" + (isCmdClick ? "true" : "false") +
        ",\"targetDisposition\":" + std::to_string(target_disposition) +
        ",\"userGesture\":" + (user_gesture ? "true" : "false") + "}";

    // Send the new window event
    if (webview_event_handler_) {
      // Use strdup to create a persistent copy of the string for the FFI
      // callback
      char *eventDataCopy = strdup(eventData.c_str());
      webview_event_handler_(webview_id_, strdup("new-window-open"),
                             eventDataCopy);
    } else {
      NSLog(@"[CEF_NEW_WINDOW] ERROR: webview_event_handler_ is NULL!");
    }

    // Prevent the popup from actually opening by returning true
    return true;
  }

  bool OnKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent &event,
                  CefEventHandle os_event) override {

    bool hasCommand = (event.modifiers & EVENTFLAG_COMMAND_DOWN) != 0;
    bool hasOption = (event.modifiers & EVENTFLAG_ALT_DOWN) != 0;

    if (event.type == KEYEVENT_RAWKEYDOWN) {
      // Note: option changes the character for i, so we use the native_key_code
      // for the i key instead. cmd+option+i
      if (event.native_key_code == 34 &&
          (event.modifiers & EVENTFLAG_COMMAND_DOWN) &&
          (event.modifiers & EVENTFLAG_ALT_DOWN)) {
        CefPoint inspect_at(0, 0);
        CefRefPtr<ElectrobunClient> self(this);
        CefRefPtr<CefBrowser> browser_ref(browser);
        dispatch_async(dispatch_get_main_queue(), ^{
          self->ShowDevToolsWindow(browser_ref, inspect_at);
        });
        return true;
      }

      // Handle ESC key to exit fullscreen (try both key codes)
      if (event.windows_key_code == 27 || event.native_key_code == 53) {
        browser->GetHost()->ExitFullscreen(false);
        return true;
      }
    }
    return false;
  }

  // Permission Handler methods for CEF
  virtual bool OnRequestMediaAccessPermission(
      CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      const CefString &requesting_origin, uint32_t requested_permissions,
      CefRefPtr<CefMediaAccessCallback> callback) override {
    if (electrobun::rejectNonDeviceMedia(requested_permissions, callback)) return true;

    std::string origin = requesting_origin.ToString();
    NSLog(@"CEF: Media access permission requested for %s (permissions: %u)",
          origin.c_str(), requested_permissions);

    // views:// is the app's own bundled-asset shell — always trusted, never
    // prompt.
    if (origin.find("views://") == 0) {
      callback->Continue(requested_permissions);
      return true;
    }

    // Check cache first
    PermissionStatus cachedStatus =
        getPermissionFromCache(origin, PermissionType::USER_MEDIA);

    if (cachedStatus == PermissionStatus::ALLOWED) {
      NSLog(@"CEF: Using cached permission: User previously allowed media "
            @"access for %s",
            origin.c_str());
      callback->Continue(
          requested_permissions); // Allow all requested permissions
      return true;
    } else if (cachedStatus == PermissionStatus::DENIED) {
      NSLog(@"CEF: Using cached permission: User previously blocked media "
            @"access for %s",
            origin.c_str());
      callback->Cancel();
      return true;
    }

    // No cached permission, show dialog
    NSLog(@"CEF: No cached permission found for %s, showing dialog",
          origin.c_str());

    // Show macOS native alert
    NSString *message = @"This page wants to access your camera and/or "
                        @"microphone.\n\nDo you want to allow this?";
    NSString *title = @"Camera & Microphone Access";

    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:title];
    [alert setInformativeText:message];
    [alert addButtonWithTitle:@"Allow"];
    [alert addButtonWithTitle:@"Block"];
    [alert setAlertStyle:NSAlertStyleInformational];

    NSModalResponse response = [alert runModal];

    // Handle response and cache the decision
    if (response == NSAlertFirstButtonReturn) { // Allow
      callback->Continue(
          requested_permissions); // Allow all requested permissions
      cachePermission(origin, PermissionType::USER_MEDIA,
                      PermissionStatus::ALLOWED);
      NSLog(@"CEF: User allowed media access for %s (cached)", origin.c_str());
    } else { // Block
      callback->Cancel();
      cachePermission(origin, PermissionType::USER_MEDIA,
                      PermissionStatus::DENIED);
      NSLog(@"CEF: User blocked media access for %s (cached)", origin.c_str());
    }

    return true; // We handled the permission request
  }

  virtual bool OnShowPermissionPrompt(
      CefRefPtr<CefBrowser> browser, uint64_t prompt_id,
      const CefString &requesting_origin, uint32_t requested_permissions,
      CefRefPtr<CefPermissionPromptCallback> callback) override {
    if (electrobun::rejectCapturedSurfaceControl(requested_permissions, callback)) return true;

    std::string origin = requesting_origin.ToString();
    NSLog(@"CEF: Permission prompt requested for %s (permissions: %u)",
          origin.c_str(), requested_permissions);

    // views:// is the app's own bundled-asset shell — always trusted, never
    // prompt. This also covers Chromium's new Loopback/Local Network Access
    // gate triggered by the per-webview RPC websocket to ws://localhost:<port>.
    if (origin.find("views://") == 0) {
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
      return true;
    }

    // Handle different permission types
    PermissionType permType = PermissionType::OTHER;
    NSString *message = nil;
    NSString *title = nil;

    // Check for specific permission types
    if (requested_permissions & CEF_PERMISSION_TYPE_CAMERA_STREAM ||
        requested_permissions & CEF_PERMISSION_TYPE_MIC_STREAM) {
      permType = PermissionType::USER_MEDIA;
      message = @"This page wants to access your camera and/or "
                @"microphone.\n\nDo you want to allow this?";
      title = @"Camera & Microphone Access";
    } else if (requested_permissions & CEF_PERMISSION_TYPE_GEOLOCATION) {
      permType = PermissionType::GEOLOCATION;
      message = @"This page wants to access your location.\n\nDo you want to "
                @"allow this?";
      title = @"Location Access";
    } else if (requested_permissions & CEF_PERMISSION_TYPE_NOTIFICATIONS) {
      permType = PermissionType::NOTIFICATIONS;
      message = @"This page wants to show notifications.\n\nDo you want to "
                @"allow this?";
      title = @"Notification Permission";
    } else {
      // Unrecognized permission type — name what's being requested instead of
      // a generic "additional permissions" dialog so the user can decide.
      std::string names =
          electrobun::describeCefPermissions(requested_permissions);
      message =
          [NSString stringWithFormat:@"This page is requesting permission for: "
                                     @"%s.\n\nDo you want to allow this?",
                                     names.c_str()];
      title = @"Permission Request";
    }

    // Check cache first
    PermissionStatus cachedStatus = getPermissionFromCache(origin, permType);

    if (cachedStatus == PermissionStatus::ALLOWED) {
      NSLog(@"CEF: Using cached permission: User previously allowed %@ for %s",
            title, origin.c_str());
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
      return true;
    } else if (cachedStatus == PermissionStatus::DENIED) {
      NSLog(@"CEF: Using cached permission: User previously blocked %@ for %s",
            title, origin.c_str());
      callback->Continue(CEF_PERMISSION_RESULT_DENY);
      return true;
    }

    // No cached permission, show dialog
    NSLog(@"CEF: No cached permission found for %s, showing dialog",
          origin.c_str());

    // Show macOS native alert
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:title];
    [alert setInformativeText:message];
    [alert addButtonWithTitle:@"Allow"];
    [alert addButtonWithTitle:@"Block"];
    [alert setAlertStyle:NSAlertStyleInformational];

    NSModalResponse response = [alert runModal];

    // Handle response and cache the decision
    if (response == NSAlertFirstButtonReturn) { // Allow
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
      cachePermission(origin, permType, PermissionStatus::ALLOWED);
      NSLog(@"CEF: User allowed %@ for %s (cached)", title, origin.c_str());
    } else { // Block
      callback->Continue(CEF_PERMISSION_RESULT_DENY);
      cachePermission(origin, permType, PermissionStatus::DENIED);
      NSLog(@"CEF: User blocked %@ for %s (cached)", title, origin.c_str());
    }

    return true; // We handled the permission request
  }

  virtual void
  OnDismissPermissionPrompt(CefRefPtr<CefBrowser> browser, uint64_t prompt_id,
                            cef_permission_request_result_t result) override {

    NSLog(@"CEF: Permission prompt %llu dismissed with result %d", prompt_id,
          result);
    // Optional: Handle prompt dismissal if needed
  }

  // CefDialogHandler methods - commented out for now to prevent crashes
  // TODO: Fix CEF reference counting issues in Objective-C blocks
  /*
  virtual bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                          FileDialogMode mode,
                          const CefString& title,
                          const CefString& default_file_path,
                          const std::vector<CefString>& accept_filters,
                          CefRefPtr<CefFileDialogCallback> callback) override {
      // Implementation commented out - needs proper reference handling
      return false; // Let CEF handle with default behavior
  }
  */

  // Store original state for fullscreen
  NSRect storedFrame_;
  NSView *storedSuperview_;
  NSWindow *fullscreenWindow_;
  NSWindow *originalWindow_;
  CALayer *storedLayerMask_;
  id globalKeyMonitor_;

  // CefDisplayHandler methods
  virtual void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser,
                                      bool fullscreen) override {
    CEF_REQUIRE_UI_THREAD();

    NSLog(@"[CEF_FULLSCREEN] OnFullscreenModeChange called - fullscreen: %s "
          @"for webview %u",
          fullscreen ? "YES" : "NO", webview_id_);

    if (!browser || !browser->GetHost()) {
      return;
    }

    CefWindowHandle handle = browser->GetHost()->GetWindowHandle();
    if (!handle) {
      return;
    }

    NSView *cefView = (__bridge NSView *)handle;

    if (fullscreen) {
      NSLog(@"[CEF_FULLSCREEN] Entering fullscreen for webview %u",
            webview_id_);

      // Store original state
      storedFrame_ = cefView.frame;
      storedSuperview_ = cefView.superview;
      originalWindow_ = cefView.window;

      // Store and clear the layer mask (this was causing cropping in WKWebView
      // too)
      storedLayerMask_ = cefView.layer.mask;
      cefView.layer.mask = nil;
      NSLog(@"[CEF_FULLSCREEN] Stored and cleared layer mask for webview %u",
            webview_id_);

      // Create a new fullscreen window
      NSScreen *screen = [NSScreen mainScreen];
      NSRect screenFrame = screen.frame;

      fullscreenWindow_ =
          [[NSWindow alloc] initWithContentRect:screenFrame
                                      styleMask:NSWindowStyleMaskBorderless
                                        backing:NSBackingStoreBuffered
                                          defer:NO];

      fullscreenWindow_.level = NSScreenSaverWindowLevel;
      fullscreenWindow_.backgroundColor = [NSColor blackColor];
      fullscreenWindow_.opaque = YES;
      fullscreenWindow_.hasShadow = NO;

      // Remove CEF view from original location and add to fullscreen window
      [cefView removeFromSuperview];
      [fullscreenWindow_.contentView addSubview:cefView];

      // Make CEF view fill the fullscreen window
      cefView.frame = fullscreenWindow_.contentView.bounds;
      cefView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

      // Show the fullscreen window
      [fullscreenWindow_ makeKeyAndOrderFront:nil];
      [fullscreenWindow_
          setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary];
      [fullscreenWindow_ toggleFullScreen:nil];

      // Add local key monitor for ESC key (works even when our app has focus)
      globalKeyMonitor_ = [NSEvent
          addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                       handler:^NSEvent *(NSEvent *event) {
                                         if (event.keyCode ==
                                             53) { // ESC key code on macOS
                                           NSLog(@"[CEF_FULLSCREEN] Local ESC "
                                                 @"key detected - exiting "
                                                 @"fullscreen for webview %u",
                                                 webview_id_);
                                           dispatch_async(
                                               dispatch_get_main_queue(), ^{
                                                 browser->GetHost()
                                                     ->ExitFullscreen(false);
                                               });
                                           return nil; // Consume the event
                                         }
                                         return event; // Let other events
                                                       // through
                                       }];

      // Notify CEF of the size change
      browser->GetHost()->WasResized();

      NSLog(@"[CEF_FULLSCREEN] Created fullscreen window, CEF view size: "
            @"%.0fx%.0f",
            cefView.frame.size.width, cefView.frame.size.height);

    } else {
      NSLog(@"[CEF_FULLSCREEN] Exiting fullscreen for webview %u", webview_id_);

      // Exit fullscreen on the fullscreen window
      if (fullscreenWindow_) {
        // Remove global key monitor
        if (globalKeyMonitor_) {
          [NSEvent removeMonitor:globalKeyMonitor_];
          globalKeyMonitor_ = nil;
        }

        // First exit fullscreen mode on temp window, then delay reparenting
        NSWindow *tempWindow = fullscreenWindow_;
        fullscreenWindow_ = nil; // Clear reference immediately

        if ((tempWindow.styleMask & NSWindowStyleMaskFullScreen) ==
            NSWindowStyleMaskFullScreen) {
          [tempWindow toggleFullScreen:nil];

          // Capture references before dispatch block
          NSView *capturedCefView = cefView;
          NSView *capturedSuperview = storedSuperview_;
          NSRect capturedFrame = storedFrame_;
          CALayer *capturedMask = storedLayerMask_;
          NSWindow *capturedOriginalWindow = originalWindow_;

          // Clear instance variables to prevent double cleanup
          storedSuperview_ = nil;
          originalWindow_ = nil;
          storedLayerMask_ = nil;

          // Wait for fullscreen exit animation before reparenting CEF view
          dispatch_after(
              dispatch_time(DISPATCH_TIME_NOW, 0.5 * NSEC_PER_SEC),
              dispatch_get_main_queue(), ^{
                // NSLog(@"[CEF_FULLSCREEN] Fullscreen exit complete - now
                // reparenting CEF view");

                // Make temp window transparent first to reduce flicker
                [tempWindow setAlphaValue:0.0];

                // NSLog(@"[CEF_FULLSCREEN] Hidden temp fullscreen window");

                // Now do the reparenting after temp window is hidden
                if (capturedCefView && capturedSuperview) {
                  // Make original window key before reparenting to ensure
                  // smooth transition
                  if (capturedOriginalWindow) {
                    [capturedOriginalWindow makeKeyAndOrderFront:nil];
                    // NSLog(@"[CEF_FULLSCREEN] Restored original window as
                    // key");
                  }

                  // NSLog(@"[CEF_FULLSCREEN] Removing CEF view from fullscreen
                  // window");
                  [capturedCefView removeFromSuperview];

                  // NSLog(@"[CEF_FULLSCREEN] Restoring CEF view to original
                  // parent");
                  [capturedSuperview addSubview:capturedCefView];
                  capturedCefView.frame = capturedFrame;
                  capturedCefView.autoresizingMask = NSViewNotSizable;

                  // Restore the layer mask
                  if (capturedMask) {
                    capturedCefView.layer.mask = capturedMask;
                    NSLog(
                        @"[CEF_FULLSCREEN] Restored layer mask for webview %u",
                        webview_id_);
                  }

                  // Notify CEF of the size change after everything is in place
                  browser->GetHost()->WasResized();
                } else {
                  NSLog(@"[CEF_FULLSCREEN] ERROR: capturedCefView or "
                        @"capturedSuperview is nil!");
                }
              });
        } else {
          NSLog(@"[CEF_FULLSCREEN] Window not in fullscreen mode, reparenting "
                @"immediately");
          // Reparent immediately if not fullscreen
          if (cefView && storedSuperview_) {
            NSLog(@"[CEF_FULLSCREEN] Removing CEF view from fullscreen window");
            [cefView removeFromSuperview];

            NSLog(@"[CEF_FULLSCREEN] Restoring CEF view to original parent");
            [storedSuperview_ addSubview:cefView];
            cefView.frame = storedFrame_;
            cefView.autoresizingMask = NSViewNotSizable;

            // Restore the layer mask
            if (storedLayerMask_) {
              cefView.layer.mask = storedLayerMask_;
              storedLayerMask_ = nil;
              NSLog(@"[CEF_FULLSCREEN] Restored layer mask for webview %u",
                    webview_id_);
            }

            browser->GetHost()->WasResized();
          }

          if (originalWindow_) {
            [originalWindow_ makeKeyAndOrderFront:nil];
            NSLog(@"[CEF_FULLSCREEN] Restored original window as key");
          }

          [tempWindow orderOut:nil];
        }
      }

      // Note: storedSuperview_, originalWindow_, and storedLayerMask_ are
      // cleared either in the dispatch block above or in the immediate
      // reparenting case
    }
  }

  IMPLEMENT_REFCOUNTING(ElectrobunClient);
  DISALLOW_COPY_AND_ASSIGN(ElectrobunClient);
};

// Initialize static debounce timestamp for cmd+click handling
NSTimeInterval ElectrobunClient::lastCmdClickTime = 0;

void RemoteDevToolsClosed(void *ctx, int target_id) {
  if (!ctx) {
    return;
  }
  static_cast<ElectrobunClient *>(ctx)->OnRemoteDevToolsClosed(target_id);
}

@interface CEFWebViewImpl : AbstractView
@property(nonatomic) BOOL resourceEligible;
// @property (nonatomic, strong) WKWebView *webView;

@property(nonatomic, assign) CefRefPtr<CefBrowser> browser;
@property(nonatomic, assign) CefRefPtr<ElectrobunClient> client;
@property(nonatomic, strong) CEFOSRView *osrView; // For transparent/OSR mode
@property(nonatomic, assign) BOOL isOSRMode;
@property(nonatomic, copy) NSString *pendingURLString;
@property(nonatomic, copy) NSString *pendingHTMLString;
@property(nonatomic, copy) NSString *lastFindSearchText;
@property(nonatomic, assign) BOOL lastFindMatchCase;
@property(nonatomic, assign) BOOL hasActiveFindSession;
@property(nonatomic, assign) double requestedPageZoom;

- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                              url:(const char *)url
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize
              partitionIdentifier:(const char *)partitionIdentifier
               navigationCallback:(DecideNavigationCallback)navigationCallback
              webviewEventHandler:(WebviewEventHandler)webviewEventHandler
               eventBridgeHandler:(HandlePostMessage)eventBridgeHandler
                 bunBridgeHandler:(HandlePostMessage)bunBridgeHandler
            internalBridgeHandler:(HandlePostMessage)internalBridgeHandler
          electrobunPreloadScript:(const char *)electrobunPreloadScript
              customPreloadScript:(const char *)customPreloadScript
                        viewsRoot:(const char *)viewsRoot
                      transparent:(bool)transparent
                          sandbox:(bool)sandbox
               allowViewsProtocol:(bool)allowViewsProtocol
             allowAppDataProtocol:(bool)allowAppDataProtocol;

@end

static void trackBrowserView(AbstractView *view) {
  NSNumber *key = @(view.webviewId);
  AbstractView *previous = globalAbstractViews[key];
  if (previous) revokeViewAssets(view.webviewId);
  webviewHTML.attach(view.webviewId, (__bridge const void *)view);
  globalAbstractViews[key] = view;
  // Worker decode can still be pending when the host reuses an ID, even
  // across renderers. Publish the new owner before invoking cancellation.
  if (previous != view && [previous isKindOfClass:CEFWebViewImpl.class]) {
    auto client = ((CEFWebViewImpl *)previous).client;
    if (client) client->output.retire();
  }
}

bool ElectrobunClient::IsLiveLifecycleSource() const {
  if (owner_detached_ || g_eventLoopStopping.load()) return false;
  AbstractView *owner = globalAbstractViews[@(webview_id_)];
  return [owner isKindOfClass:CEFWebViewImpl.class] && !owner.isRemoved &&
         ((CEFWebViewImpl *)owner).client.get() == this;
}

static void closeAllWebviewOutputs() {
  CefWebviewOutput::stop();
  electrobun::closeWebviewOutputs();
}

bool initializeCEF() {
  static bool initialized = false;
  if (initialized)
    return true;

  [ElectrobunNSApplication sharedApplication];
  if (![NSApp isKindOfClass:[ElectrobunNSApplication class]]) {
    return false;
  }

  NSProcessInfo *processInfo = [NSProcessInfo processInfo];
  NSArray *arguments = [processInfo arguments];
  int argc = (int)[arguments count];
  char **argv = (char **)malloc(sizeof(char *) * argc);
  for (int i = 0; i < argc; i++) {
    argv[i] = strdup([[arguments objectAtIndex:i] UTF8String]);
  }

  CefMainArgs main_args(argc, argv);
  g_app = new ElectrobunApp();

  // Read user-defined chromium flags from build.json
  NSString *buildJsonPath = [[NSBundle mainBundle] pathForResource:@"build"
                                                            ofType:@"json"];
  std::string buildJsonContent;
  if (buildJsonPath) {
    buildJsonContent = electrobun::readFileToString([buildJsonPath UTF8String]);
    g_userChromiumFlags = electrobun::parseChromiumFlags(buildJsonContent);
  }

  CefSettings settings;
  settings.no_sandbox = true;
  settings.multi_threaded_message_loop =
      false; // Use single threaded message loop on macOS
  settings.windowless_rendering_enabled =
      true; // Required for OSR/transparent windows
  const auto remoteDebugging = electrobun::resolveRemoteDebugging(
      buildJsonContent, g_userChromiumFlags,
      getenv(electrobun::kRemoteDebuggingPortEnvironment));
  const int selectedPort =
      electrobun::selectRemoteDebuggingPort(remoteDebugging, IsPortAvailable);
  g_remoteDebugPort = selectedPort;
  if (selectedPort != 0) {
    settings.remote_debugging_port = selectedPort;
    NSLog(@"[CEF] Remote debugging enabled on 127.0.0.1:%d (%s)", selectedPort,
          electrobun::remoteDebuggingSourceName(remoteDebugging.source));
  } else if (remoteDebugging.enabled()) {
    NSLog(@"[CEF] Remote debugging disabled: no free port in %d-%d",
          electrobun::kDefaultRemoteDebuggingPort,
          electrobun::kLastAutomaticRemoteDebuggingPort);
  } else if (remoteDebugging.source ==
                 electrobun::RemoteDebuggingSource::invalid_configuration ||
             remoteDebugging.source ==
                 electrobun::RemoteDebuggingSource::invalid_environment) {
    NSLog(@"[CEF] Remote debugging disabled: %s",
          electrobun::remoteDebuggingSourceName(remoteDebugging.source));
  }
  // settings.log_severity = LOGSEVERITY_VERBOSE;

  // Set explicit paths to avoid bundle lookup issues in newer CEF builds.
  NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
  if (bundlePath) {
    CefString(&settings.main_bundle_path) = [bundlePath UTF8String];
  }

  NSString *frameworkPath =
      [[NSBundle mainBundle] pathForResource:@"Chromium Embedded Framework"
                                      ofType:@"framework"
                                 inDirectory:@"Contents/Frameworks"];
  if (frameworkPath) {
    CefString(&settings.framework_dir_path) = [frameworkPath UTF8String];
  }

  // Match the helper name to the actual host executable. Native modes launch
  // a different host binary than Cottontail.
  NSString *executablePath =
      [[[NSProcessInfo processInfo] arguments] firstObject];
  NSString *executableName =
      [[executablePath lastPathComponent] stringByDeletingPathExtension];
  NSString *helperPath = nil;
  if (bundlePath && executableName.length > 0) {
    NSString *helperRelativePath = [NSString
        stringWithFormat:
            @"Contents/Frameworks/%@ Helper.app/Contents/MacOS/%@ Helper",
            executableName, executableName];
    helperPath = [bundlePath stringByAppendingPathComponent:helperRelativePath];
  }
  if (helperPath &&
      [[NSFileManager defaultManager] isExecutableFileAtPath:helperPath]) {
    CefString(&settings.browser_subprocess_path) = [helperPath UTF8String];
    NSLog(@"[CEF] Using helper at: %@", helperPath);
  } else {
    NSLog(@"[CEF] Helper not found for executable '%@' at %@", executableName,
          helperPath);
  }

  // Add cache path to prevent warnings and potential issues
  // Use app-specific cache directory to allow multiple Electrobun apps to run
  // simultaneously
  NSString *appSupportPath = [NSSearchPathForDirectoriesInDomains(
      NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];

  // Build path with identifier/channel structure (consistent with CLI and
  // updater)
  std::string cachePathStr =
      buildAppDataPath([appSupportPath UTF8String], g_electrobunIdentifier,
                       g_electrobunChannel, "CEF");
  NSString *cachePath = [NSString stringWithUTF8String:cachePathStr.c_str()];
  NSLog(@"[CEF] Using path: %s", cachePathStr.c_str());

  // One-shot wipe if Electrobun's cache format version has been bumped
  // since the user's last launch. See cache_migration.h.
  electrobun::migrateCacheFolderIfNeeded(cachePathStr);

  CefString(&settings.root_cache_path) = [cachePath UTF8String];

  // Set log file path for debugging
  NSString *logPath = [cachePath stringByAppendingPathComponent:@"debug.log"];
  CefString(&settings.log_file) = [logPath UTF8String];

  // Enable network service
  // settings.packaged_services = cef_services_t::CEF_SERVICE_ALL;

  // Set language
  CefString(&settings.accept_language_list) = "en-US,en";

  // Register custom scheme
  // CefRegisterSchemeHandlerFactory("views", "", new
  // ElectrobunSchemeHandlerFactory(assetFileLoader, 0));

  // Make CEF aware of the custom scheme
  // CefCommandLine::GetGlobalCommandLine()->AppendSwitch("register-scheme-handler");
  // CefCommandLine::GetGlobalCommandLine()->AppendSwitchWithValue("custom-scheme",
  // "views");

  // Enable file access and modern web APIs
  // Note: Some command line switches can cause CEF crashes, commenting out for
  // now CefRefPtr<CefCommandLine> commandLine =
  // CefCommandLine::GetGlobalCommandLine();
  // commandLine->AppendSwitch("allow-file-access-from-files");
  // commandLine->AppendSwitch("allow-universal-access-from-files");
  // commandLine->AppendSwitch("disable-web-security");

  // Enable required packaged services
  // settings.packaged_services = cef_services_t::CEF_SERVICE_ALL;
  bool result = CefInitialize(main_args, settings, g_app.get(), nullptr);

  for (int i = 0; i < argc; i++)
    free(argv[i]);
  free(argv);

  if (!result) {
    return false;
  }

  initialized = true;
  return true;
}

class ElectrobunSchemeHandler : public CefResourceHandler {
public:
  explicit ElectrobunSchemeHandler(MacCEFGrant grant) : grant_(std::move(grant)) {}

  bool Open(CefRefPtr<CefRequest> request, bool &handle_request,
            CefRefPtr<CefCallback> callback) override {
    // CEF calls Open on a worker. The immutable grant is captured on the UI
    // thread; no AppKit objects, JS callbacks or dispatch to main are needed.
    handle_request = true;
    hasResponse_ = false;
    auto& file = body_.startFile();
    if (!allowed()) return false;
    @autoreleasepool {
      const auto url = request->GetURL().ToString();
      const bool appData = url.starts_with("appdata://");
      if (appData && !grant_->appData) return false;
      if (!appData && (!grant_->views || !url.starts_with("views://"))) return false;
      NSString *urlString = [NSString stringWithUTF8String:url.c_str()];
      NSString *path = appData ? normalizeAppDataRelativePath(urlString)
                               : normalizeViewsRelativePath(urlString);
      if (!path) return false;
      if (!appData && [path isEqualToString:@"internal/index.html"]) {
        body_.startHTML(webviewHTML.snapshot(grant_->view));
        mimeType_ = "text/html";
      } else {
        // Only WebKit uses custom viewsRoot on macOS. CEF serves the
        // packaged root, with loose files as the fallback for ASAR misses.
        if (appData || !cefViewsArchive.read(grant_->resources, path,
              [&](const uint8_t *bytes, size_t size) {
                file.assign(reinterpret_cast<const char *>(bytes), size);
              })) {
          NSData *data = appData ? readAppDataPath(path, grant_->identifier, grant_->channel)
                                 : readLooseView(grant_->resources, path);
          if (!data) return false;
          if (data.length) file.assign((const char *)data.bytes, data.length);
        }
        mimeType_ = electrobun::mimeTypeForPath(path.UTF8String);
      }
    }
    hasResponse_ = allowed();
    return hasResponse_;
  }

  void GetResponseHeaders(CefRefPtr<CefResponse> response,
                          int64_t &response_length,
                          CefString &redirectUrl) override {
    if (!hasResponse_ || !allowed()) {
      response->SetStatus(404);
      response_length = 0;
      return;
    }

    response->SetMimeType(mimeType_);
    response->SetStatus(200);
    response_length = body_.size();

    CefResponse::HeaderMap headers;
    headers.insert(std::make_pair("Access-Control-Allow-Origin", "*"));
    response->SetHeaderMap(headers);
  }

  bool Read(void *data_out, int bytes_to_read, int &bytes_read,
            CefRefPtr<CefResourceReadCallback> callback) override {
    if (!hasResponse_ || !allowed()) {
      bytes_read = 0;
      return false;
    }
    return body_.read(data_out, bytes_to_read, bytes_read);
  }

  void Cancel() override { cancelled_.store(true); }

private:
  bool allowed() const { return !cancelled_.load() && grant_ && grant_->live.load(); }

  const MacCEFGrant grant_;
  std::atomic<bool> cancelled_{false};
  std::string mimeType_;
  electrobun::WebviewResponseBody body_;
  bool hasResponse_ = false;

  IMPLEMENT_REFCOUNTING(ElectrobunSchemeHandler);
  DISALLOW_COPY_AND_ASSIGN(ElectrobunSchemeHandler);
};

class ElectrobunSchemeHandlerFactory : public CefSchemeHandlerFactory {
public:
  ElectrobunSchemeHandlerFactory() = default;

  CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser> browser,
                                       CefRefPtr<CefFrame> frame,
                                       const CefString &scheme_name,
                                       CefRefPtr<CefRequest> request) override {
    // An empty handler means default handling. Explicitly deny requests
    // without a registered browser instead of granting access as view 0.
    auto grant = browser ? assetsForBrowser(browser->GetIdentifier()) : nullptr;
    return new ElectrobunSchemeHandler(std::move(grant));
  }

  IMPLEMENT_REFCOUNTING(ElectrobunSchemeHandlerFactory);
  DISALLOW_COPY_AND_ASSIGN(ElectrobunSchemeHandlerFactory);
};

// Utility function for WKWebsiteDataStore creation:

// Platform implementation for partition_context.h — builds the on-disk
// cache_path for a persistent partition under the macOS Application Support
// directory, ensuring the directory exists.
namespace electrobun {
std::string buildAndEnsurePartitionCachePath(const std::string &partitionName) {
  NSString *appSupportPath = [NSSearchPathForDirectoriesInDomains(
      NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
  if (!appSupportPath)
    return "";

  std::string cachePathStr =
      buildCEFPartitionPath([appSupportPath UTF8String], g_electrobunIdentifier,
                            g_electrobunChannel, "CEF", partitionName);

  NSString *cachePath = [NSString stringWithUTF8String:cachePathStr.c_str()];
  NSFileManager *fileManager = [NSFileManager defaultManager];
  if (![fileManager fileExistsAtPath:cachePath]) {
    [fileManager createDirectoryAtPath:cachePath
           withIntermediateDirectories:YES
                            attributes:nil
                                 error:nil];
  }
  return cachePathStr;
}
} // namespace electrobun

CefRefPtr<CefRequestContext>
CreateRequestContextForPartition(const char *partitionIdentifier,
                                 uint32_t webviewId) {
  static CefRefPtr<ElectrobunSchemeHandlerFactory> schemeFactory =
      new ElectrobunSchemeHandlerFactory();
  return electrobun::getOrCreateRequestContextForPartition(
      partitionIdentifier, webviewId, schemeFactory);
}

// ----------------------- CEFWebViewImpl -----------------------

// A named disk-backed context loads its Chromium profile asynchronously.
// Creating a browser synchronously before cookie storage is ready returns null.
// CEF delivers this callback on the UI thread after storage initialization; a
// separate UI-loop turn also keeps browser creation outside CEF's completion
// stack. The copied block owns the pending view until it runs, without leaving
// an NSWindow notification observer retaining the view for the window's life.
class MacCEFContextReady : public CefCompletionCallback {
public:
  explicit MacCEFContextReady(void (^completion)(void))
      : completion_([completion copy]) {}

  void OnComplete() override {
    if (completion_) {
      dispatch_async(dispatch_get_main_queue(), completion_);
      completion_ = nil;
    }
  }

private:
  void (^completion_)(void);
  IMPLEMENT_REFCOUNTING(MacCEFContextReady);
};

// Defer until creation/removal callbacks unwind. DoClose owns the final
// native detach; retain the child through the forced close request.
static void closeDetachedBrowser(CefRefPtr<CefBrowser> browser, NSView *child) {
  if (!browser) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    (void)child;
    if (browser->IsValid()) browser->GetHost()->CloseBrowser(true);
  });
}

@implementation CEFWebViewImpl {
}

- (instancetype)initWithWebviewId:(uint32_t)webviewId
                           window:(NSWindow *)window
                              url:(const char *)url
                            frame:(NSRect)frame
                       autoResize:(bool)autoResize
              partitionIdentifier:(const char *)partitionIdentifier
               navigationCallback:(DecideNavigationCallback)navigationCallback
              webviewEventHandler:(WebviewEventHandler)webviewEventHandler
               eventBridgeHandler:(HandlePostMessage)eventBridgeHandler
                 bunBridgeHandler:(HandlePostMessage)bunBridgeHandler
            internalBridgeHandler:(HandlePostMessage)internalBridgeHandler
          electrobunPreloadScript:(const char *)electrobunPreloadScript
              customPreloadScript:(const char *)customPreloadScript
                        viewsRoot:(const char *)viewsRoot
                      transparent:(bool)transparent
                          sandbox:(bool)sandbox
               allowViewsProtocol:(bool)allowViewsProtocol
             allowAppDataProtocol:(bool)allowAppDataProtocol {
  self = [super init];
  if (self) {
    self.webviewId = webviewId;
    self.isSandboxed = sandbox;
    auto assets = std::make_shared<MacCEFAssets>(webviewId, allowViewsProtocol,
                                                allowAppDataProtocol, (__bridge const void *)self);
    BOOL windowWasVisible = [window isVisible];

    if (autoResize) {
      self.fullSize = YES;
    } else {
      self.fullSize = NO;
    }

    CefRefPtr<CefRequestContext> requestContext =
        CreateRequestContextForPartition(partitionIdentifier, webviewId);

    auto inputs = electrobun::WebviewCreationStrings::capture(
        url, partitionIdentifier, electrobunPreloadScript, customPreloadScript);
    // The host may install its resource callbacks immediately, before the
    // asynchronous profile is ready. Bind only to this view's own client.
    self.client = new ElectrobunClient(webviewId, eventBridgeHandler, bunBridgeHandler,
                                       internalBridgeHandler, webviewEventHandler,
                                       navigationCallback, sandbox);
    self.resourceEligible = sandbox && allowViewsProtocol && !allowAppDataProtocol &&
        (!url || !*url) && (!customPreloadScript || !*customPreloadScript) && requestContext;

    void (^createCEFBrowser)(void) = ^{
      // remove() may run while CEF initializes the profile. Never attach a
      // browser to an already removed view or its closed parent window.
      if (self.isRemoved || globalAbstractViews[@(webviewId)] != self) return;
      if (windowWasVisible) {
        [window makeKeyAndOrderFront:nil];
      }
      CefBrowserSettings browserSettings;

      // Set transparent background if requested
      if (transparent) {
        // CEF uses ARGB format: 0x00000000 = fully transparent
        browserSettings.background_color = 0;
      }

      CefWindowInfo window_info;
      window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

      NSView *contentView = window.contentView;

      CGFloat adjustedY =
          contentView.bounds.size.height - frame.origin.y - frame.size.height;
      CefRect cefBounds((int)frame.origin.x, (int)adjustedY,
                        (int)frame.size.width, (int)frame.size.height);

      // Use OSR (windowless) mode for transparent windows
      if (transparent) {
        self.isOSRMode = YES;
        // Create OSR view
        NSRect osrFrame = NSMakeRect(frame.origin.x, adjustedY,
                                     frame.size.width, frame.size.height);
        self.osrView = [[CEFOSRView alloc] initWithFrame:osrFrame];
        [contentView addSubview:self.osrView];
        self.nsView = self.osrView;

        // Use windowless (off-screen) rendering for transparency
        // Pass the window handle for context menu positioning, etc.
        window_info.SetAsWindowless((__bridge void *)window);
      } else {
        self.isOSRMode = NO;
        window_info.SetAsChild((__bridge void *)contentView, cefBounds);
      }

      // Global scheme handler is already registered in
      // getOrCreateRequestContext()

      // Configure OSR if enabled
      if (transparent && self.osrView) {
        self.client->SetOSRView(self.osrView);
        self.client->SetViewSize((int)frame.size.width, (int)frame.size.height);
      }

      // store the script values
      [self addPreloadScriptToWebView:inputs->preload.c_str()];

      // Note: For custom preload scripts we support either inline js or a
      // views:// style url to a js file in the bundled views folder.
      const char *customScript = inputs->custom.c_str();
      if (strncmp(customScript, "views://", 8) == 0) {
        // Profile initialization is asynchronous. Resolve the preload against
        // the same packaged tree as the browser's subsequent scheme requests.
        NSData *scriptData = readPackagedView(customScript, assets->resources);
        if (scriptData) {
          NSString *scriptString =
              [[NSString alloc] initWithData:scriptData
                                    encoding:NSUTF8StringEncoding];
          const char *scriptCString = [scriptString UTF8String];
          [self updateCustomPreloadScript:scriptCString];
        }
      } else {
        [self updateCustomPreloadScript:customScript];
      }

      // Note: We must create a browser with about:blank first so that
      // self.browser can be set Otherwise we get a race condition where OOPIF
      // events hit bun then get passed to the parent webview which is still in
      // the middle of a CreateBrowserSync and fails to call
      // self.browser->GetMainFrame()->ExecuteJavascript.
      NSLog(@"DEBUG CEF: Creating browser, OSR mode: %@, view size: %dx%d, "
            @"sandbox: %@",
            self.isOSRMode ? @"YES" : @"NO", (int)frame.size.width,
            (int)frame.size.height, sandbox ? @"YES" : @"NO");

      // Pass sandbox flag to renderer process via extra_info
      CefRefPtr<CefDictionaryValue> extra_info = CefDictionaryValue::Create();
      extra_info->SetBool("sandbox", sandbox);

      // CreateBrowserSync can reenter removal via OnAfterCreated. Keep both
      // references local until we know this view still owns the result.
      CefRefPtr<ElectrobunClient> client = self.client;
      if (!client || self.isRemoved || globalAbstractViews[@(webviewId)] != self) return;
      auto browser = CefBrowserHost::CreateBrowserSync(
          window_info, client, CefString("about:blank"), browserSettings,
          extra_info, requestContext);
      if (self.isRemoved || globalAbstractViews[@(webviewId)] != self) {
        client->PrepareForBrowserClose();
        NSView *child = nil;
        if (self.isOSRMode) {
          [self.osrView removeFromSuperview];
          self.osrView = nil;
          self.nsView = nil;
        } else if (browser && browser->IsValid()) {
          child = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
          [child setHidden:YES];
        }
        closeDetachedBrowser(browser, child);
        return;
      }

      self.browser = browser;
      if (browser) {
        if (self.requestedPageZoom > 0) {
          client->SetPageZoom(browser, self.requestedPageZoom);
          if (self.isRemoved || globalAbstractViews[@(webviewId)] != self) return;
        }
        publishBrowserAssets(browser->GetIdentifier(), assets);

        if (self.isOSRMode) {
          // In OSR mode, pass browser reference to the OSR view for event
          // handling Allocate a CefRefPtr on heap that lives with this webview
          // instance
          CefRefPtr<CefBrowser> *browserPtr =
              new CefRefPtr<CefBrowser>(self.browser);
          [self.osrView setCefBrowser:browserPtr];
          NSLog(@"DEBUG CEF OSR: Browser created in OSR mode for transparent "
                @"window");
        } else {
          // In windowed mode, get the native view handle
          CefWindowHandle handle = self.browser->GetHost()->GetWindowHandle();
          self.nsView = (__bridge NSView *)handle;
          self.nsView.autoresizingMask = NSViewNotSizable;
        }
      }

      ContainerView *containerView = (ContainerView *)window.contentView;
      [containerView addAbstractView:self];

      // Apply deferred initial transparent/passthrough state now that nsView is
      // set
      if (self.pendingStartTransparent) {
        [self setTransparent:YES];
      }
      if (self.pendingStartPassthrough) {
        [self setPassthrough:YES];
      }

      if (self.browser) {
        if (self.pendingHTMLString.length > 0) {
          NSString *htmlString = self.pendingHTMLString;
          self.pendingHTMLString = nil;
          [self loadHTML:[htmlString UTF8String]];
        } else if (self.pendingURLString.length > 0) {
          NSString *pendingUrl = self.pendingURLString;
          self.pendingURLString = nil;
          [self loadURL:[pendingUrl UTF8String]];
        } else if (!inputs->url.empty()) {
          self.browser->GetMainFrame()->LoadURL(CefString(inputs->url.c_str()));
        }
      } else if (!self.browser) {
        NSLog(@"ERROR CEF: CreateBrowserSync returned null for webview %u "
              @"(partition: %s) — initial URL not loaded",
              webviewId,
              inputs->partition.c_str());
      }
    };

    if (requestContext) {
      requestContext->GetCookieManager(new MacCEFContextReady(createCEFBrowser));
    } else {
      // Passing a null context to CEF would silently merge this partition into
      // the global profile. Keep the view uninitialized instead.
      NSLog(@"ERROR CEF: Failed to create request context for webview %u", webviewId);
    }
  }

  // Add to global tracking map
  if (globalAbstractViews) {
    trackBrowserView(self);
  } else {
    NSLog(@"CEFWebViewImpl: ERROR - globalAbstractViews is nil when trying to "
          @"add webview %u",
          self.webviewId);
  }

  return self;
}

- (void)resizeWithFrame:(NSRect)frame parsedMasks:(NSArray *)parsedMasks {
  [super resizeWithFrame:frame parsedMasks:parsedMasks];

  // CEFOSRView::setFrameSize handles windowless rendering separately.
  if (!self.isOSRMode && self.browser) {
    CefRefPtr<CefBrowserHost> host = self.browser->GetHost();
    if (host) {
      host->WasResized();
    }
  }
}

- (void)loadURL:(const char *)urlString {
  NSString *url = [NSString stringWithUTF8String:urlString ?: ""];
  // Creation, pending navigation and policy updates share the UI queue. Own
  // the caller's temporary string before crossing from the runtime thread.
  runOnMainThreadAsyncVoid(^{
    if (self.isRemoved) return;
    self.resourceEligible = NO;
    if (!self.browser) {
      self.pendingHTMLString = nil;
      self.pendingURLString = url;
      return;
    }
    self.browser->GetMainFrame()->LoadURL(CefString([url UTF8String]));
  });
}

- (void)loadHTML:(const char *)htmlString {
  NSString *html = [NSString stringWithUTF8String:htmlString ?: ""];
  runOnMainThreadAsyncVoid(^{
    if (self.isRemoved) return;
    self.resourceEligible = NO;
    if (!self.browser) {
      self.pendingURLString = nil;
      self.pendingHTMLString = html;
      return;
    }
    if (globalAbstractViews[@(self.webviewId)] != self) return;
    setWebviewHTMLContent(self.webviewId, [html UTF8String]);
    self.browser->GetMainFrame()->LoadURL(CefString("views://internal/index.html"));
  });
}

- (void)goBack {
  if (self.browser)
    self.browser->GoBack();
}

- (void)goForward {
  if (self.browser)
    self.browser->GoForward();
}

- (void)reload {
  if (self.browser)
    self.browser->Reload();
}

- (void)remove {
  if (self.isRemoved) return;
  self.isRemoved = YES;
  if (self.client) self.client->output.retire();
  revokeViewAssets(self.webviewId, (__bridge const void *)self);
  webviewHTML.retire(self.webviewId, (__bridge const void *)self);
  [self cancelPendingResize];
  // Deferred CEF creation may not have attached a child to ContainerView yet.
  // Always cancel here rather than relying on removal from that container.
  g_pendingResizeQueue.remove(self);

  NSView *child = self.nsView;
  if ([child.superview isKindOfClass:[ContainerView class]]) {
    [(ContainerView *)child.superview removeAbstractView:self];
  }
  [child setHidden:YES];
  self.nsView = nil;

  // Stop OSR callbacks before releasing its view/browser reference cycle.
  if (self.client) self.client->PrepareForBrowserClose();
  if (self.isOSRMode) {
    [child removeFromSuperview];
    self.osrView = nil;
  }

  CefRefPtr<CefBrowser> browser = self.browser;
  self.browser = nullptr;
  self.client = nullptr;
  closeDetachedBrowser(browser, child);
}

- (BOOL)canGoBack {
  if (!self.browser)
    return NO;
  return self.browser->CanGoBack() ? YES : NO;
}

- (BOOL)canGoForward {
  if (!self.browser)
    return NO;
  return self.browser->CanGoForward() ? YES : NO;
}

- (void)evaluateJavaScriptWithNoCompletion:(const char *)jsString {
  if (!jsString)
    return;

  // Browser creation runs on the main thread. An RPC message can arrive
  // before creation finishes, so check readiness on that same thread.
  // Copy the caller's temporary buffer before crossing the thread boundary.
  std::string script(jsString);
  dispatch_async(dispatch_get_main_queue(), ^{
    CefRefPtr<CefBrowser> browser = self.browser;
    if (!browser)
      return;
    CefRefPtr<CefFrame> mainFrame = browser->GetMainFrame();
    if (!mainFrame)
      return;
    mainFrame->ExecuteJavaScript(CefString(script), mainFrame->GetURL(), 0);
  });
}

- (void)callAsyncJavascript:(const char *)messageId
                   jsString:(const char *)jsString
                  webviewId:(uint32_t)webviewId
              hostWebviewId:(uint32_t)hostWebviewId
          completionHandler:
              (callAsyncJavascriptCompletionHandler)completionHandler {

  NSLog(@"TODO: Implement callAsyncJavascript for CEF when refactoring the "
        @"entire RPC system");
  completionHandler(messageId, webviewId, hostWebviewId, "\"\"");
}

- (void)addPreloadScriptToWebView:(const char *)jsString {
  if (!jsString)
    return;

  std::string script(jsString);
  self.client->AddPreloadScript(script);
}

- (void)updateCustomPreloadScript:(const char *)jsString {
  if (!jsString)
    return;

  if (*jsString) self.resourceEligible = NO;
  std::string script(jsString);
  self.client->UpdateCustomPreloadScript(script);
}

- (void)findInPage:(const char *)searchText
           forward:(BOOL)forward
         matchCase:(BOOL)matchCase {
  if (!self.browser)
    return;

  CefRefPtr<CefBrowserHost> host = self.browser->GetHost();
  if (!host)
    return;

  if (!searchText || strlen(searchText) == 0) {
    host->StopFinding(true);
    self.lastFindSearchText = nil;
    self.lastFindMatchCase = NO;
    self.hasActiveFindSession = NO;
    return;
  }

  NSString *searchTextString = [NSString stringWithUTF8String:searchText];
  BOOL sameSearch =
      self.hasActiveFindSession && self.lastFindSearchText != nil &&
      [self.lastFindSearchText isEqualToString:searchTextString] &&
      self.lastFindMatchCase == matchCase;

  if (!sameSearch) {
    host->StopFinding(true);
  }

  bool findNext = sameSearch ? true : false;
  bool forwardDirection = forward ? true : false;
  bool caseSensitive = matchCase ? true : false;

  host->Find(CefString(searchText), forwardDirection, caseSensitive, findNext);
  self.lastFindSearchText = searchTextString;
  self.lastFindMatchCase = matchCase;
  self.hasActiveFindSession = YES;
}

- (void)stopFindInPage {
  if (!self.browser)
    return;

  CefRefPtr<CefBrowserHost> host = self.browser->GetHost();
  if (host) {
    host->StopFinding(true);
  }
  self.lastFindSearchText = nil;
  self.lastFindMatchCase = NO;
  self.hasActiveFindSession = NO;
}

- (void)openDevTools {
  // Use existing remote debugger approach for CEF
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.browser) {
      self.client->OpenRemoteDevTools(self.browser);
    }
  });
}

- (void)closeDevTools {
  // Close remote debugger window
  dispatch_async(dispatch_get_main_queue(), ^{
    self.client->CloseRemoteDevTools();
  });
}

- (void)toggleDevTools {
  // Toggle remote debugger window
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.browser) {
      self.client->ToggleRemoteDevTools(self.browser);
    }
  });
}

@end

static void closeWebviewDownloads(NSWindow *owner) {
  for (AbstractView *view in globalAbstractViews.allValues) {
    if (![view isKindOfClass:WKWebViewImpl.class]) continue;
    WKWebViewImpl *wk = (WKWebViewImpl *)view;
    if (!owner || wk.webView.window == owner) [wk closeDownloads];
  }
}

static void closeGPUInteractions(NSWindow *owner) {
  for (NSWindow *window in owner ? @[owner] : NSApp.windows) {
    for (NSView *view in [window.contentView.subviews copy])
      if ([view isKindOfClass:WGPUInputView.class]) {
        [(WGPUInputView *)view uiRetireFrames];
        [(WGPUInputView *)view ebCloseFileDrags];
      }
  }
}

// ----------------------- AppDelegate & WindowDelegate -----------------------

@implementation AppDelegate
- (NSMenu *)applicationDockMenu:(NSApplication *)sender {
  return electrobunDockMenu(sender);
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  g_eventLoopStopping.store(true);
  closeWebviewDownloads(nil);
  closeGPUInteractions(nil);
  electrobun::closeSavePanels(nil);
  g_displayChanges.set(nullptr);
  g_appearanceChanges.set(nullptr);
  closeAllWebviewOutputs();
  g_powerChanges.set(nullptr);
  electrobunResetDock(NSApp);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:
    (NSApplication *)sender {
  // If we're already in shutdown sequence (stopEventLoop was called), allow
  // termination
  if (g_eventLoopStopping.load()) {
    return NSTerminateNow;
  }

  // If a quit handler is registered, ask bun to run its quit sequence
  if (g_quitRequestedHandler) {
    g_quitRequestedHandler();
    return NSTerminateCancel;
  }

  // No handler registered, allow immediate termination (fallback)
  return NSTerminateNow;
}

// Handle URLs opened via custom URL schemes (deep linking)
- (void)application:(NSApplication *)application
           openURLs:(NSArray<NSURL *> *)urls {
  g_urlOpens.enqueue(urls);
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application
                    hasVisibleWindows:(BOOL)hasVisibleWindows {
  (void)hasVisibleWindows;

  [application activateIgnoringOtherApps:YES];

  if (g_appReopenHandler) {
    g_appReopenHandler();
  }

  return YES;
}
@end

@implementation WindowDelegate
- (void)requestFullscreen:(BOOL)fullscreen forWindow:(NSWindow *)window {
  traceFullscreenState("request", self, window, (int)fullscreen);
  if (self.fullscreenTransitioning) {
    self.hasPendingFullscreenTarget = YES;
    self.pendingFullscreenTarget = fullscreen;
    traceFullscreenState("queued", self, window, (int)fullscreen);
    return;
  }
  BOOL current = (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
  if (current != fullscreen) {
    traceFullscreenState("toggle-before", self, window, (int)fullscreen);
    [window toggleFullScreen:nil];
    traceFullscreenState("toggle-return", self, window, (int)fullscreen);
  } else {
    traceFullscreenState("already-at-target", self, window, (int)fullscreen);
  }
}
- (void)finishFullscreenTransitionForWindow:(NSWindow *)window {
  traceFullscreenState("finish-scheduled", self, window);
  // AppKit is still unwinding the transition when it invokes the delegate.
  // A reversal from inside that callback can still be rejected; let the
  // notification return before draining the latest requested target.
  dispatch_async(dispatch_get_main_queue(), ^{
    traceFullscreenState("finish-draining", self, window);
    self.fullscreenTransitioning = NO;
    if (self.hasPendingFullscreenTarget) {
      BOOL target = self.pendingFullscreenTarget;
      self.hasPendingFullscreenTarget = NO;
      [self requestFullscreen:target forWindow:window];
    }
  });
}
- (void)windowWillEnterFullScreen:(NSNotification *)notification {
  self.fullscreenTransitioning = YES;
  traceFullscreenState("will-enter", self, notification.object);
}
- (void)windowDidEnterFullScreen:(NSNotification *)notification {
  traceFullscreenState("did-enter", self, notification.object);
  [self finishFullscreenTransitionForWindow:notification.object];
}
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
  traceFullscreenState("failed-enter", self, window);
  self.fullscreenTransitioning = NO;
  self.hasPendingFullscreenTarget = NO;
}
- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
  traceFullscreenState("failed-exit", self, window);
  self.fullscreenTransitioning = NO;
  self.hasPendingFullscreenTarget = NO;
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
  if (self.shouldCloseHandler) {
    self.shouldCloseHandler(self.windowId);
    return NO;
  }
  return YES;
}
- (void)windowWillClose:(NSNotification *)notification {
  traceFullscreenState("will-close", self, notification.object);
  self.hasPendingFullscreenTarget = NO;
  NSWindow *window = [notification object];
  if ([window isKindOfClass:ElectrobunWindow.class]) {
    ElectrobunWindow *host = (ElectrobunWindow *)window;
    host.webFocusClosing = YES;
    host.reportedWebFocus = nil;
    closeWebviewDownloads(window);
    closeGPUInteractions(window);
    electrobun::closeSavePanels(window);
    electrobun::windowClosing(window);
  }
  if (self.closeHandler) {
    self.closeHandler(self.windowId);
  }
}
- (void)refitContentViewsForWindow:(NSWindow *)window {
  ContainerView *containerView = (ContainerView *)window.contentView;
  if (![containerView isKindOfClass:[ContainerView class]])
    return;
  electrobunRefitWindowViews(window, containerView.abstractViews);
}
- (void)windowDidChangeScreen:(NSNotification *)notification {
  [self refitContentViewsForWindow:notification.object];
}
- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
  [self refitContentViewsForWindow:notification.object];
}
- (void)windowDidResize:(NSNotification *)notification {
  NSWindow *window = [notification object];
  NSRect windowFrame = [window frame];
  [self refitContentViewsForWindow:window];

  if (self.resizeHandler) {
    NSScreen *primaryScreen = [NSScreen screens][0];
    NSRect screenFrame = [primaryScreen frame];
    windowFrame.origin.y = screenFrame.size.height - windowFrame.origin.y -
                           windowFrame.size.height;
    NSRect contentRect = [window contentRectForFrameRect:windowFrame];
    self.resizeHandler(self.windowId, windowFrame.origin.x,
                       windowFrame.origin.y, contentRect.size.width,
                       contentRect.size.height);
  }

  if (self.hasCustomButtonPosition) {
    applyWindowButtonPosition(window, self.buttonPositionX,
                              self.buttonPositionY);
  } else {
    applyTrafficLightOffsetFromDefault(window);
  }
}
- (void)windowWillExitFullScreen:(NSNotification *)notification {
  self.fullscreenTransitioning = YES;
  traceFullscreenState("will-exit", self, notification.object);
  if (self.hasCustomButtonPosition) {
    NSWindow *window = [notification object];
    [[window standardWindowButton:NSWindowCloseButton] setHidden:YES];
    [[window standardWindowButton:NSWindowMiniaturizeButton] setHidden:YES];
    [[window standardWindowButton:NSWindowZoomButton] setHidden:YES];
  }
}
- (void)windowDidExitFullScreen:(NSNotification *)notification {
  NSWindow *window = [notification object];
  traceFullscreenState("did-exit", self, window);
  if (self.hasCustomButtonPosition) {
    applyWindowButtonPosition(window, self.buttonPositionX,
                              self.buttonPositionY);
    [[window standardWindowButton:NSWindowCloseButton] setHidden:NO];
    [[window standardWindowButton:NSWindowMiniaturizeButton] setHidden:NO];
    [[window standardWindowButton:NSWindowZoomButton] setHidden:NO];
  } else {
    applyTrafficLightOffsetFromDefault(window);
  }
  [self finishFullscreenTransitionForWindow:window];
}
- (void)windowDidMove:(NSNotification *)notification {
  if (self.moveHandler) {
    NSWindow *window = [notification object];
    NSRect windowFrame = [window frame];
    NSScreen *primaryScreen = [NSScreen screens][0];
    NSRect screenFrame = [primaryScreen frame];
    windowFrame.origin.y = screenFrame.size.height - windowFrame.origin.y -
                           windowFrame.size.height;
    self.moveHandler(self.windowId, windowFrame.origin.x, windowFrame.origin.y);
  }
}
- (void)windowDidBecomeKey:(NSNotification *)notification {
  if (self.focusHandler) {
    self.focusHandler(self.windowId);
  }

  // Prefer WGPU input view as first responder so key events reach GPU windows.
  NSWindow *window = [notification object];
  ContainerView *containerView = [window contentView];
  for (AbstractView *abstractView in containerView.abstractViews) {
    if (abstractView.nsView &&
        [abstractView.nsView isKindOfClass:[WGPUInputView class]]) {
      [window makeFirstResponder:abstractView.nsView];
      break;
    }
  }
  syncWKWebFocus(window);
}
- (void)windowDidResignKey:(NSNotification *)notification {
  syncWKWebFocus(notification.object);
  if (self.blurHandler) {
    self.blurHandler(self.windowId);
  }
}
@end

/*
 * =============================================================================
 * 6. EXTERN "C" BRIDGING FUNCTIONS
 * =============================================================================
 */

// Note: This is executed from the main runtime thread.
// Note: `name` parameter is accepted for API consistency with Windows but not
// used on macOS Forward declaration - stopEventLoop is defined after
// startEventLoop
extern "C" void stopEventLoop();
static void shutdownNotifications();

extern "C" void startEventLoop(const char *identifier, const char *name,
                               const char *channel) {
  (void)name; // Unused on macOS - kept for API consistency with Windows/Linux

  // Store identifier and channel globally for use in CEF initialization
  if (identifier && identifier[0]) {
    g_electrobunIdentifier = std::string(identifier);
  }
  if (channel && channel[0]) {
    g_electrobunChannel = std::string(channel);
  }

  useCEF = isCEFAvailable();

  // Initialize browser tracking. WGPU tracking starts with its first view.
  if (!globalAbstractViews) {
    globalAbstractViews = [[NSMutableDictionary alloc] init];
  }

  webviewHTMLReady.store(true);

  // Set up dispatch sources for SIGINT and SIGTERM so they work regardless of
  // which event loop is running (CefRunMessageLoop or [NSApp run]).
  // bun's process.on("SIGINT") depends on bun's event loop to forward signals
  // to the Worker, which doesn't work when the main thread is in [NSApp run].
  // Dispatch sources deliver signal events on the main queue, which both
  // [NSApp run] and CefRunMessageLoop process.
  signal(SIGINT, SIG_IGN);
  signal(SIGTERM, SIG_IGN);

  static int sigint_count = 0;

  dispatch_source_t sigintSource = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(sigintSource, ^{
    sigint_count++;
    if (sigint_count == 1) {
      if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
        g_quitRequestedHandler();
      } else {
        stopEventLoop();
      }
    } else {
      // Second Ctrl+C: force kill entire process group
      kill(0, SIGKILL);
    }
  });
  dispatch_resume(sigintSource);

  dispatch_source_t sigtermSource = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(sigtermSource, ^{
    if (g_quitRequestedHandler && !g_eventLoopStopping.load()) {
      g_quitRequestedHandler();
    } else {
      stopEventLoop();
    }
  });
  dispatch_resume(sigtermSource);

  if (useCEF) {
    @autoreleasepool {
      if (!initializeCEF()) {
        return;
      }
      NSApplication *app = [NSApplication sharedApplication];
      AppDelegate *delegate = [[AppDelegate alloc] init];
      [app setDelegate:delegate];
      retainObjCObject(delegate);
      [NSApp finishLaunching];
      CefRunMessageLoop();
      g_displayChanges.set(nullptr);
      g_appearanceChanges.set(nullptr);
      closeAllWebviewOutputs();
      g_powerChanges.set(nullptr);
      CefShutdown();
      electrobun::clearMacOSPartitionDataStoreRegistry();
      g_shutdownComplete.store(true);
    }
  } else {
    NSApplication *app = [NSApplication sharedApplication];
    AppDelegate *delegate = [[AppDelegate alloc] init];
    [app setDelegate:delegate];
    retainObjCObject(delegate);
    [app run];
    g_displayChanges.set(nullptr);
    g_appearanceChanges.set(nullptr);
    closeAllWebviewOutputs();
    g_powerChanges.set(nullptr);
    electrobun::clearMacOSPartitionDataStoreRegistry();
    g_shutdownComplete.store(true);
  }
}

extern "C" void stopEventLoop() {
  if (g_eventLoopStopping.exchange(true)) {
    NSLog(@"[stopEventLoop] Already stopping, ignoring duplicate call");
    return;
  }

  // Intentionally no log here - output after shell prompt return is confusing
  // in dev mode

  if (useCEF) {
    // CefQuitMessageLoop must be called on the main thread on macOS because
    // CEF's message loop is integrated with the Cocoa run loop.
    // dispatch_async to the main queue is processed by CefRunMessageLoop().
    dispatch_async(dispatch_get_main_queue(), ^{
      g_displayChanges.set(nullptr);
      g_appearanceChanges.set(nullptr);
      closeAllWebviewOutputs();
      closeWebviewDownloads(nil);
      g_powerChanges.set(nullptr);
      closeGPUInteractions(nil);
      electrobun::closeSavePanels(nil);
      shutdownNotifications();
      electrobunResetDock(NSApp);
      CefQuitMessageLoop();
    });
  } else {
    // [NSApp stop:nil] is thread-safe per Apple docs
    // Post a dummy event to ensure the run loop wakes up and processes the stop
    dispatch_async(dispatch_get_main_queue(), ^{
      g_displayChanges.set(nullptr);
      g_appearanceChanges.set(nullptr);
      closeAllWebviewOutputs();
      closeWebviewDownloads(nil);
      g_powerChanges.set(nullptr);
      closeGPUInteractions(nil);
      electrobun::closeSavePanels(nil);
      shutdownNotifications();
      electrobunResetDock(NSApp);
      [[NSApplication sharedApplication] stop:nil];
      NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                          location:NSMakePoint(0, 0)
                                     modifierFlags:0
                                         timestamp:0
                                      windowNumber:0
                                           context:nil
                                           subtype:0
                                             data1:0
                                             data2:0];
      [[NSApplication sharedApplication] postEvent:event atStart:YES];
    });
  }
}

extern "C" void killApp() {
  // Deprecated - delegates to stopEventLoop for backward compatibility
  stopEventLoop();
}

extern "C" void waitForShutdownComplete(int timeoutMs) {
  int waited = 0;
  while (!g_shutdownComplete.load() && waited < timeoutMs) {
    usleep(10000); // 10ms
    waited += 10;
  }
  if (!g_shutdownComplete.load()) {
    NSLog(@"[waitForShutdownComplete] Timed out after %dms", timeoutMs);
  }
}

extern "C" void forceExit(int code) {
  // Last-resort exit that skips atexit handlers.
  // Used when waitForShutdownComplete times out and calling exit() would
  // deadlock on atexit handlers trying to join still-running CEF threads.
  _exit(code);
}

extern "C" void setQuitRequestedHandler(QuitRequestedHandler handler) {
  g_quitRequestedHandler = handler;
}

extern "C" void shutdownApplication() {
  // Deprecated - CefShutdown now runs inline in startEventLoop after event loop
  // returns
  stopEventLoop();
}

extern "C" void setNextWebviewFlags(bool startTransparent,
                                    bool startPassthrough) {
  electrobun::nextWebviewInit.startTransparent = startTransparent;
  electrobun::nextWebviewInit.startPassthrough = startPassthrough;
}

extern "C" void setNextWebviewAllowedProtocols(bool allowViews,
                                               bool allowAppData) {
  electrobun::nextWebviewInit.views = allowViews;
  electrobun::nextWebviewInit.appData = allowAppData;
}

extern "C" AbstractView *initWebview(
    uint32_t webviewId, NSWindow *window, const char *renderer, const char *url,
    double x, double y, double width, double height, bool autoResize,
    const char *partitionIdentifier,
    DecideNavigationCallback navigationCallback,
    WebviewEventHandler webviewEventHandler,
    HandlePostMessage eventBridgeHandler, HandlePostMessage bunBridgeHandler,
    HandlePostMessage internalBridgeHandler,
    const char *electrobunPreloadScript, const char *customPreloadScript,
    const char *viewsRoot, bool transparent, bool sandbox) {

  const auto options = electrobun::takeWebviewInit();
  const bool startTransparent = options.startTransparent;
  const bool startPassthrough = options.startPassthrough;
  const bool allowViewsProtocol = options.views;
  const bool allowAppDataProtocol = options.appData;

  // Validate frame values - use defaults if NaN or invalid
  if (isnan(x) || isinf(x)) {
    NSLog(@"WARNING initWebview: x is NaN/Inf for webview %u, using 0",
          webviewId);
    x = 0;
  }
  if (isnan(y) || isinf(y)) {
    NSLog(@"WARNING initWebview: y is NaN/Inf for webview %u, using 0",
          webviewId);
    y = 0;
  }
  if (isnan(width) || isinf(width) || width <= 0) {
    NSLog(@"WARNING initWebview: width is NaN/Inf/invalid for webview %u, "
          @"using 100",
          webviewId);
    width = 100;
  }
  if (isnan(height) || isinf(height) || height <= 0) {
    NSLog(@"WARNING initWebview: height is NaN/Inf/invalid for webview %u, "
          @"using 100",
          webviewId);
    height = 100;
  }

  NSRect frame = NSMakeRect(x, y, width, height);

  __block AbstractView *impl = nil;

  impl = (__bridge AbstractView *)runOnMainThreadSyncPtr(^{
    Class ImplClass = (strcmp(renderer, "cef") == 0 && useCEF)
                          ? [CEFWebViewImpl class]
                          : [WKWebViewImpl class];

    if (!electrobun::macOSBeginNetworkPartition(partitionIdentifier, ImplClass == CEFWebViewImpl.class))
      return (void *)nullptr;
    AbstractView *created =
        [[ImplClass alloc] initWithWebviewId:webviewId
                                      window:window
                                         url:url
                                       frame:frame
                                  autoResize:autoResize
                         partitionIdentifier:partitionIdentifier
                          navigationCallback:navigationCallback
                         webviewEventHandler:webviewEventHandler
                          eventBridgeHandler:eventBridgeHandler
                            bunBridgeHandler:bunBridgeHandler
                       internalBridgeHandler:internalBridgeHandler
                     electrobunPreloadScript:electrobunPreloadScript
                         customPreloadScript:customPreloadScript
                                   viewsRoot:viewsRoot
                                 transparent:transparent
                                     sandbox:sandbox
                          allowViewsProtocol:allowViewsProtocol
                        allowAppDataProtocol:allowAppDataProtocol];

    // Store initial state flags — applied later in each impl's deferred
    // creation block (nsView is nil at this point because view creation is
    // async)
    created.pendingStartTransparent = startTransparent;
    created.pendingStartPassthrough = startPassthrough;

    return (__bridge void *)created;
  });

  return impl;
}

extern "C" AbstractView *initWGPUView(uint32_t webviewId, NSWindow *window,
                                      double x, double y, double width,
                                      double height, bool autoResize,
                                      bool startTransparent,
                                      bool startPassthrough) {

  // Validate frame values - use defaults if NaN or invalid
  if (isnan(x) || isinf(x))
    x = 0;
  if (isnan(y) || isinf(y))
    y = 0;
  if (isnan(width) || isinf(width) || width <= 0)
    width = 100;
  if (isnan(height) || isinf(height) || height <= 0)
    height = 100;

  NSRect frame = NSMakeRect(x, y, width, height);

  __block AbstractView *impl = nil;

  impl = (__bridge AbstractView *)runOnMainThreadSyncPtr(^{
    AbstractView *created = [[WGPUViewImpl alloc] initWithWebviewId:webviewId
                                                             window:window
                                                              frame:frame
                                                         autoResize:autoResize];
    created.pendingStartTransparent = startTransparent;
    created.pendingStartPassthrough = startPassthrough;
    return (__bridge void *)created;
  });

  return impl;
}

extern "C" MyScriptMessageHandlerWithReply *
addScriptMessageHandlerWithReply(WKWebView *webView, uint32_t webviewId,
                                 const char *name,
                                 HandlePostMessageWithReply callback) {

  MyScriptMessageHandlerWithReply *handler =
      [[MyScriptMessageHandlerWithReply alloc] init];
  handler.zigCallback = callback;
  handler.webviewId = webviewId;
  [webView.configuration.userContentController
      addScriptMessageHandlerWithReply:handler
                          contentWorld:WKContentWorld.pageWorld
                                  name:[NSString
                                           stringWithUTF8String:name ?: ""]];
  NSString *key =
      [NSString stringWithFormat:@"PostMessageHandlerWithReply{%s}", name];
  objc_setAssociatedObject(webView, key.UTF8String, handler,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return handler;
}

extern "C" void loadURLInWebView(AbstractView *abstractView,
                                 const char *urlString) {
  if (!abstractView) {
    NSLog(@"loadURLInWebView: abstractView is null");
    return;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"loadURLInWebView: webview %u not in tracking, skipping",
          abstractView.webviewId);
    return;
  }

  NSLog(@"DEBUG loadURLInWebView: webview %u loading URL: %s",
        abstractView.webviewId, urlString);
  [abstractView loadURL:urlString];
}

extern "C" void loadHTMLInWebView(AbstractView *abstractView,
                                  const char *htmlString) {
  if (!abstractView) {
    NSLog(@"loadHTMLInWebView: abstractView is null");
    return;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"loadHTMLInWebView: webview %u not in tracking, skipping",
          abstractView.webviewId);
    return;
  }

  NSLog(@"DEBUG loadHTMLInWebView: webview %u loading HTML content",
        abstractView.webviewId);
  [abstractView loadHTML:htmlString];
}

extern "C" void webviewFocus(AbstractView *abstractView) {
  if (!abstractView) return;
  runOnMainThreadAsyncVoid(^{
    if (globalAbstractViews[@(abstractView.webviewId)] != abstractView ||
        abstractView.pendingHidden) return;
    NSView *page = abstractView.nsView;
    if (!page) {
      abstractView.pendingKeyboardFocus = YES;
    } else if (!page.isHiddenOrHasHiddenAncestor) {
      [page.window makeFirstResponder:page];
    }
  });
}

extern "C" void webviewGoBack(AbstractView *abstractView) {
  if (!abstractView) {
    NSLog(@"webviewGoBack: abstractView is null");
    return;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"webviewGoBack: webview %u not in tracking, skipping",
          abstractView.webviewId);
    return;
  }

  runOnMainThreadAsyncVoid(^{
    [abstractView goBack];
  });
}

extern "C" void wgpuViewSetFrame(AbstractView *abstractView, double x, double y,
                                 double width, double height) {
  if (!abstractView) {
    NSLog(@"wgpuViewSetFrame: abstractView is null");
    return;
  }
  NSRect frame = NSMakeRect(x, y, width, height);
  if (![abstractView storePendingResize:frame parsedMasks:nil]) return;
  g_pendingResizeQueue.enqueue(abstractView);
  schedulePendingResizeDrain();
}

extern "C" void wgpuViewSetTransparent(AbstractView *abstractView,
                                       BOOL transparent) {
  if (!abstractView)
    return;
  runOnMainThreadAsyncVoid(^{
    [abstractView setTransparent:transparent];
  });
}

extern "C" void wgpuViewSetAlphaBlending(AbstractView *abstractView,
                                         BOOL enabled) {
  if (!abstractView)
    return;
  runOnMainThreadAsyncVoid(^{
    [abstractView setAlphaBlending:enabled];
  });
}

extern "C" void wgpuViewSetPassthrough(AbstractView *abstractView,
                                       BOOL enablePassthrough) {
  if (!abstractView)
    return;
  runOnMainThreadAsyncVoid(^{
    [abstractView setPassthrough:enablePassthrough];
  });
}

extern "C" void wgpuViewSetHidden(AbstractView *abstractView, BOOL hidden) {
  if (!abstractView)
    return;
  runOnMainThreadAsyncVoid(^{
    [abstractView setHidden:hidden];
  });
}

extern "C" void wgpuViewRemove(AbstractView *abstractView) {
  if (!abstractView)
    return;
  runOnMainThreadAsyncVoid(^{
    [abstractView remove];
  });
}

static WGPUInputView *uiInputViewOf(AbstractView *abstractView) {
  if (!abstractView || ![abstractView.nsView isKindOfClass:[WGPUInputView class]])
    return nil;
  return (WGPUInputView *)abstractView.nsView;
}

// Synthetic UI input must enter the main thread before acquiring the UI
// core lock (clipboard and window dragging use AppKit). Dispatching here
// while an app thread holds that lock can deadlock against a display-link or
// input callback already waiting for it.
// The call is synchronous: the caller's context and borrowed buffers stay live
// until the input operation has completed.
extern "C" void uiRunOnMainThread(void (*callback)(void *), void *ctx) {
  if (!callback)
    return;
  runOnMainThreadSyncVoid(^{
    callback(ctx);
  });
}

// Route a WGPU view's input and frames to the native UI core. The UI host
// installs/removes these handlers outside its lock.
// Lifecycle operations run as one transaction on the native event thread.
extern "C" void wgpuViewSetUIDestroyHandler(AbstractView *abstractView, void *ctx,
                                            UIViewDestroyCallback destroy) {
  if (![abstractView isKindOfClass:[WGPUViewImpl class]])
    return;
  WGPUViewImpl *view = (WGPUViewImpl *)abstractView;
  view.uiDestroyCtx = ctx;
  view.uiDestroy = destroy;
}

extern "C" void wgpuViewSetUIHandlers(AbstractView *abstractView, void *ctx,
                                      UIViewPointerCallback pointer,
                                      UIViewKeyCallback key,
                                      UIViewTextCallback text,
                                      UIViewFrameCallback frame) {
  runOnMainThreadSyncVoid(^{
    WGPUInputView *view = uiInputViewOf(abstractView);
    if (!view)
      return;
    const bool replaceFrames = !frame || view.uiCtx != ctx || view.uiFrame != frame;
    if (replaceFrames)
      [view uiResetFrames];
    if (view.uiCtx != ctx || !pointer) {
      view.uiImeEdit = nullptr;
      view.uiImeRanges = nullptr;
      view.uiComposing = NO;
      view.ebFileContext = nullptr;
      view.ebFileDrop = nullptr;
      [view ebCancelDrag:view.ebTextDrag.token];
      [view ebUpdateDragTypes];
      view.ebDragEvent = nil;
    }
    view.uiCtx = ctx;
    view.uiPointer = pointer;
    view.uiKey = key;
    view.uiText = text;
    view.uiFrame = frame;
    if (replaceFrames)
      abstractView.uiFrameGeneration += 1;
  });
}

extern "C" void wgpuViewSetUIFileDropHandler(AbstractView *abstractView, void *ctx,
                                              EBFileDropCallback callback) {
  runOnMainThreadSyncVoid(^{
    WGPUInputView *view = uiInputViewOf(abstractView);
    if (!view || view.uiCtx != ctx || !view.uiPointer) return;
    view.ebFileContext = ctx;
    view.ebFileDrop = callback;
    [view ebUpdateDragTypes];
  });
}

// Resolve the borrowed pointer through the UI-thread registry before
// messaging it. A WebView sharing this window is never a file destination.
static uint32_t identifyWindow(NSWindow *window);
static WGPUViewImpl *liveFileView(void *ptr, uint32_t viewId) {
  WGPUViewImpl *tracked = globalWGPUViews[@(viewId)];
  if (!ptr || (__bridge void *)tracked != ptr || tracked.isRemoved) return nil;
  return tracked;
}

extern "C" uint32_t electrobunNativeSetFileDrop(void *ptr, uint32_t viewId,
    uint64_t generation, EBDeliverFile deliver) {
  if (g_eventLoopStopping.load()) return deliver ? 9 : 0;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    WGPUViewImpl *impl = liveFileView(ptr, viewId);
    if (!impl) return;
    WGPUInputView *view = uiInputViewOf(impl);
    if (deliver && (g_eventLoopStopping.load() ||
        (view && !identifyWindow(view.window)))) { status = 9; return; }
    EBFileReceiver *receiver = nil;
    if (deliver) {
      receiver = [EBFileReceiver new];
      receiver.viewId = viewId;
      receiver.generation = generation;
      receiver.deliver = deliver;
    }
    // The WGPU view attaches asynchronously after its handle is returned.
    if (view) view.ebReceiver = receiver;
    else impl.pendingFileReceiver = receiver;
    status = 0;
  });
  return status;
}

extern "C" uint32_t electrobunNativeDragFiles(void *ptr, uint32_t viewId,
    const char *const *paths, uint32_t count, uint32_t actions, uint64_t token,
    EBFileDragDone done) {
  if (!done || !actions || (actions & ~3u)) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    WGPUInputView *view = uiInputViewOf(liveFileView(ptr, viewId));
    if (!view) return;
    ElectrobunWindow *window = (ElectrobunWindow *)view.window;
    if (g_eventLoopStopping.load() || !identifyWindow(window)) { status = 9; return; }
    if (view.ebFileDrag.done || view.ebTextDrag) { status = 8; return; }
    NSEvent *event = view.ebFileMouseDown;
    if (!event || event != window.electrobunMouseDown || window.electrobunMouseReleased ||
        ![window electrobunHasPressedMouseButton] || view.isHiddenOrHasHiddenAncestor) {
      status = 2;
      return;
    }
    NSPoint point = [view convertPoint:event.locationInWindow fromView:nil];
    EBFileDrag *source = [EBFileDrag new];
    @try {
      NSArray *items = ebFileDragItems(paths, count, point);
      if (!items) { status = 5; return; }
      source.actions = actions;
      source.token = token;
      source.done = done;
      view.ebFileMouseDown = nil;
      view.ebFileDrag = source;
      if ([view beginDraggingSessionWithItems:items event:event source:source] || !source.done) {
        status = 0;
        return;
      }
    } @catch (NSException *exception) {
      // If AppKit had already completed reentrantly, Core owns the result.
      if (view.ebFileDrag == source && !source.done) { status = 0; return; }
      NSLog(@"File drag failed: %@", exception.name);
    }
    source.done = nullptr;
    if (view.ebFileDrag == source) view.ebFileDrag = nil;
    status = 4;
  });
  return status;
}

// Request one frame callback at the next display refresh (any thread).
extern "C" void wgpuViewRequestFrame(AbstractView *abstractView) {
  if (NSThread.isMainThread) {
    [uiInputViewOf(abstractView) uiRequestFrame];
    return;
  }
  // An old app-thread request must not consume a new attachment's timer,
  // even if the next attachment reuses the previous context address.
  const uint64_t generation = abstractView.uiFrameGeneration;
  __weak AbstractView *weakOwner = abstractView;
  dispatch_async(dispatch_get_main_queue(), ^{
    AbstractView *owner = weakOwner;
    if (owner && owner.uiFrameGeneration == generation)
      [uiInputViewOf(owner) uiRequestFrame];
  });
}

// Called synchronously at the end of a native UI frame, with the UI lock
// held. Never dispatch to another thread or keep the borrowed AbstractView.
extern "C" bool wgpuViewRequestFrameAfter(AbstractView *abstractView, uint32_t delayMs) {
  if (!NSThread.isMainThread || !delayMs || delayMs > 500 || abstractView.isRemoved)
    return false;
  return [uiInputViewOf(abstractView) uiRequestFrameAfter:delayMs];
}

// Install only on the attachment that registered the original callbacks.
// wgpuViewSetUIHandlers clears these on detach, including older clients.
extern "C" void wgpuViewSetUIImeHandlers(AbstractView *abstractView, void *ctx,
                                          UIViewImeEdit edit, UIViewImeRanges ranges) {
  runOnMainThreadSyncVoid(^{
    WGPUInputView *view = uiInputViewOf(abstractView);
    if (!view || view.uiCtx != ctx || !view.uiText) return;
    view.uiImeEdit = edit;
    view.uiImeRanges = ranges;
  });
}

// Caret rectangle (view coordinates, top-left origin) for IME candidates.
extern "C" void wgpuViewSetImeRect(AbstractView *abstractView, double x,
                                   double y, double w, double h) {
  runOnMainThreadAsyncVoid(^{
    WGPUInputView *view = uiInputViewOf(abstractView);
    if (view)
      view.uiImeRect = NSMakeRect(x, y, w, h);
  });
}

// View size in points and backing scale. Call on the main thread.
extern "C" void wgpuViewGetMetrics(AbstractView *abstractView, double *width,
                                   double *height, double *scale) {
  WGPUInputView *view = uiInputViewOf(abstractView);
  if (!view) {
    *width = 0;
    *height = 0;
    *scale = 1;
    return;
  }
  *width = view.bounds.size.width;
  *height = view.bounds.size.height;
  *scale = view.window ? view.window.backingScaleFactor : 2.0;
  CAMetalLayer *layer = (CAMetalLayer *)view.layer;
  if ([layer isKindOfClass:[CAMetalLayer class]]) {
    layer.contentsScale = *scale;
  }
}

// Optional UI Core entry point. Only called from mouseDragged:, except
// invalidation, which may arrive under the UI lock from any thread.
extern "C" bool wgpuViewTextDrag(AbstractView *abstractView, const uint8_t *bytes,
                                 size_t size, bool allowMove, uintptr_t token,
                                 EBTextDragCallback send) {
  if (!bytes) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [uiInputViewOf(abstractView) ebCancelDrag:token];
    });
    return true;
  }
  if (![NSThread isMainThread] || !size || size > 65536) return false;
  WGPUInputView *view = uiInputViewOf(abstractView);
  if (!view.uiPointer) return false;
  NSString *text = [[NSString alloc] initWithBytes:bytes length:size
                                          encoding:NSUTF8StringEncoding];
  return [view ebBeginDrag:text allowMove:allowMove token:token callback:send];
}

// Begin a window drag from the current mouse-down event (main thread).
// Modal: returns once the button is released. Reports whether the window
// actually moved so the UI engine can still deliver a click for a press in a
// drag region that wasn't dragged.
extern "C" bool wgpuViewBeginWindowDrag(AbstractView *abstractView) {
  WGPUInputView *view = uiInputViewOf(abstractView);
  NSEvent *event = [NSApp currentEvent];
  if (!view || !view.window || !event) return false;
  NSPoint before = view.window.frame.origin;
  [view.window performWindowDragWithEvent:event];
  NSPoint after = view.window.frame.origin;
  return before.x != after.x || before.y != after.y;
}

static NSAccessibilityRole ebaxRole(uint32_t code, NSAccessibilitySubrole *subrole) {
  *subrole = nil;
  switch (code) {
  case 1: return NSAccessibilityButtonRole;
  case 2: return NSAccessibilityLinkRole;
  case 3: return NSAccessibilityCheckBoxRole;
  case 4: return NSAccessibilityRadioButtonRole;
  case 5: return NSAccessibilityTextFieldRole;
  case 6: return NSAccessibilityTextAreaRole;
  case 7: return NSAccessibilityStaticTextRole;
  case 8: return NSAccessibilityStaticTextRole; // heading (subrole below)
  case 9: return NSAccessibilityImageRole;
  case 10: return NSAccessibilityListRole;
  case 11: return NSAccessibilityGroupRole;
  case 12: return NSAccessibilitySliderRole;
  case 13: return NSAccessibilityProgressIndicatorRole;
  case 14: return NSAccessibilityPopUpButtonRole;
  case 15: return NSAccessibilityRadioButtonRole; // tab
  case 16: return NSAccessibilityTabGroupRole;
  case 17: *subrole = NSAccessibilityDialogSubrole; return NSAccessibilityGroupRole;
  case 18: return NSAccessibilityMenuRole;
  case 19: return NSAccessibilityMenuItemRole;
  case 20: *subrole = NSAccessibilitySwitchSubrole; return NSAccessibilityCheckBoxRole;
  case 21: return NSAccessibilityTableRole;
  case 22: return NSAccessibilityRowRole;
  case 23: return NSAccessibilityCellRole;
  case 24: return NSAccessibilityToolbarRole;
  case 28: return NSAccessibilitySplitterRole;
  default: return NSAccessibilityGroupRole;
  }
}

extern "C" void wgpuViewSetAccessibilityHandlers(AbstractView *abstractView, void *ctx,
                                                 UIViewA11yRequestCallback request,
                                                 UIViewA11yActionCallback action) {
  runOnMainThreadSyncVoid(^{
    WGPUInputView *view = uiInputViewOf(abstractView);
    if (!view)
      return;
    view.uiCtx = ctx;
    view.uiA11yRequest = request;
    view.uiA11yAction = action;
    view.uiA11yBuilt = NO;
  });
}

// Replace the accessibility tree (format: ui-core a11y.serialize). Main thread.
extern "C" void wgpuViewSetAccessibilityTree(AbstractView *abstractView, const uint8_t *buf,
                                             size_t len) {
  WGPUInputView *view = uiInputViewOf(abstractView);
  if (!view || !buf || len < 4)
    return;
  if (!view.uiA11yElements)
    view.uiA11yElements = [NSMutableDictionary dictionary];
  size_t o = 0;
  auto u32 = [&](void) -> uint32_t {
    uint32_t v = 0;
    if (o + 4 <= len) memcpy(&v, buf + o, 4);
    o += 4;
    return v;
  };
  auto f32 = [&](void) -> float {
    float v = 0;
    if (o + 4 <= len) memcpy(&v, buf + o, 4);
    o += 4;
    return v;
  };
  auto str = [&](void) -> NSString * {
    uint32_t n = u32();
    if (o + n > len)
      return @"";
    NSString *s = [[NSString alloc] initWithBytes:buf + o length:n encoding:NSUTF8StringEncoding];
    o += n;
    return s ?: @"";
  };
  uint32_t count = u32();
  NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *roots = [NSMutableArray array];
  NSMutableDictionary *seen = [NSMutableDictionary dictionary];
  BOOL focusChanged = NO;
  for (uint32_t i = 0; i < count && o < len; i++) {
    uint32_t nodeId = u32();
    uint32_t parent = u32();
    uint8_t role = o < len ? buf[o] : 0;
    uint8_t level = o + 1 < len ? buf[o + 1] : 0;
    o += 2;
    uint16_t state = 0;
    if (o + 2 <= len) memcpy(&state, buf + o, 2);
    o += 2;
    float x = f32(), y = f32(), w = f32(), h = f32();
    float mn = f32(), mx = f32(), now = f32();
    NSString *name = str();
    NSString *value = str();
    NSString *desc = str();
    EBAXElement *el = view.uiA11yElements[@(nodeId)];
    if (!el) {
      el = [[EBAXElement alloc] init];
      el.nodeId = nodeId;
      view.uiA11yElements[@(nodeId)] = el;
    }
    seen[@(nodeId)] = el;
    BOOL wasFocused = (el.stateBits & 1) != 0;
    el.hostView = view;
    el.ctx = view.uiCtx;
    el.action = view.uiA11yAction;
    // AppKit exposes a toggle button as a check box with a toggle subrole.
    BOOL toggle = role == 1 && (state & (1 << 10));
    if (!toggle && (el.stateBits & (1 << 10))) [el setAccessibilityValue:nil];
    el.roleCode = role;
    el.stateBits = state;
    el.localFrame = NSMakeRect(x, y, w, h);
    el.kids = [NSMutableArray array];
    el.fromTree = YES;
    NSAccessibilitySubrole sub = nil;
    [el setAccessibilityRole:ebaxRole(role, &sub)];
    if (toggle) {
      [el setAccessibilityRole:NSAccessibilityCheckBoxRole];
      sub = NSAccessibilityToggleSubrole;
    }
    [el setAccessibilitySubrole:sub];
    [el setAccessibilityLabel:name];
    if (role == 8) [el setAccessibilityValue:name];
    if (toggle || role == 3 || role == 4 || role == 20) {
      [el setAccessibilityValue:@((state & 8) ? 2 : ((state & 4) ? 1 : 0))];
    } else if (role == 12 || role == 13) {
      [el setAccessibilityMinValue:@(mn)];
      [el setAccessibilityMaxValue:@(mx)];
      [el setAccessibilityValue:@(now)];
    } else if (value.length > 0 || role == 5 || role == 6) {
      [el setAccessibilityValue:value];
    }
    if (desc.length) [el setAccessibilityHelp:desc];
    el.fromTree = NO;
    (void)level;
    if ((state & 1) && !wasFocused) focusChanged = YES;
    [ordered addObject:el];
    if (parent < i && parent < ordered.count) {
      EBAXElement *p = ordered[parent];
      [p.kids addObject:el];
      [el setAccessibilityParent:p];
    } else {
      [roots addObject:el];
      [el setAccessibilityParent:view];
    }
  }
  // drop elements whose nodes went away
  for (NSNumber *key in [view.uiA11yElements allKeys]) {
    if (!seen[key]) [view.uiA11yElements removeObjectForKey:key];
  }
  view.uiA11yRoots = roots;
  NSAccessibilityPostNotification(view, NSAccessibilityLayoutChangedNotification);
  if (focusChanged) {
    for (EBAXElement *el in ordered) {
      if (el.stateBits & 1) {
        NSAccessibilityPostNotification(el, NSAccessibilityFocusedUIElementChangedNotification);
        break;
      }
    }
  }
}

// Set the mouse cursor by CSS cursor name.
extern "C" void uiSetCursor(const char *name) {
  NSString *n = [NSString stringWithUTF8String:name ? name : "default"];
  runOnMainThreadAsyncVoid(^{
    NSCursor *c = [NSCursor arrowCursor];
    if ([n isEqualToString:@"pointer"])
      c = [NSCursor pointingHandCursor];
    else if ([n isEqualToString:@"text"] || [n isEqualToString:@"vertical-text"])
      c = [NSCursor IBeamCursor];
    else if ([n isEqualToString:@"crosshair"] || [n isEqualToString:@"cell"])
      c = [NSCursor crosshairCursor];
    else if ([n isEqualToString:@"grab"] || [n isEqualToString:@"move"])
      c = [NSCursor openHandCursor];
    else if ([n isEqualToString:@"grabbing"])
      c = [NSCursor closedHandCursor];
    else if ([n isEqualToString:@"not-allowed"] || [n isEqualToString:@"no-drop"])
      c = [NSCursor operationNotAllowedCursor];
    else if ([n hasSuffix:@"ew-resize"] || [n isEqualToString:@"col-resize"] ||
             [n isEqualToString:@"e-resize"] || [n isEqualToString:@"w-resize"])
      c = [NSCursor resizeLeftRightCursor];
    else if ([n hasSuffix:@"ns-resize"] || [n isEqualToString:@"row-resize"] ||
             [n isEqualToString:@"n-resize"] || [n isEqualToString:@"s-resize"])
      c = [NSCursor resizeUpDownCursor];
    [c set];
  });
}

extern "C" void *wgpuViewGetNativeHandle(AbstractView *abstractView) {
  if (!abstractView)
    return nullptr;
  __block void *result = nullptr;
  runOnMainThreadSyncVoid(^{
    if (!abstractView.nsView)
      return;
    CALayer *layer = abstractView.nsView.layer;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
      result = (__bridge void *)layer;
    }
  });
  return result;
}

extern "C" void webviewGoForward(AbstractView *abstractView) {
  if (!abstractView) {
    NSLog(@"webviewGoForward: abstractView is null");
    return;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"webviewGoForward: webview %u not in tracking, skipping",
          abstractView.webviewId);
    return;
  }

  runOnMainThreadAsyncVoid(^{
    [abstractView goForward];
  });
}

extern "C" void webviewReload(AbstractView *abstractView) {
  if (!abstractView) {
    NSLog(@"webviewReload: abstractView is null");
    return;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"webviewReload: webview %u not in tracking, skipping",
          abstractView.webviewId);
    return;
  }

  runOnMainThreadAsyncVoid(^{
    [abstractView reload];
  });
}

extern "C" void webviewRemove(AbstractView *abstractView) {
  if (!abstractView) {
    return;
  }

  runOnMainThreadSyncVoid(^{
    // Serialize tracking and pending CEF creation with Cocoa/CEF's UI thread.
    NSNumber *webviewKey = @(abstractView.webviewId);
    AbstractView *trackedView = globalAbstractViews[webviewKey];

    if (!trackedView) {
      return;
    }

    // Remove before callbacks, without untracking a replacement owner.
    if (trackedView == abstractView) [globalAbstractViews removeObjectForKey:webviewKey];
    [abstractView remove];
  });
}

extern "C" BOOL webviewCanGoBack(AbstractView *abstractView) {
  if (!abstractView) {
    NSLog(@"webviewCanGoBack: abstractView is null");
    return NO;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"webviewCanGoBack: webview %u not in tracking, returning NO",
          abstractView.webviewId);
    return NO;
  }

  return [abstractView canGoBack];
}

extern "C" BOOL webviewCanGoForward(AbstractView *abstractView) {
  if (!abstractView) {
    NSLog(@"webviewCanGoForward: abstractView is null");
    return NO;
  }

  // Check if webview still exists in global tracking
  if (!globalAbstractViews[@(abstractView.webviewId)]) {
    NSLog(@"webviewCanGoForward: webview %u not in tracking, returning NO",
          abstractView.webviewId);
    return NO;
  }

  return [abstractView canGoForward];
}

extern "C" void evaluateJavaScriptWithNoCompletion(AbstractView *abstractView,
                                                   const char *script) {
  if (!abstractView) {
    return;
  }
  [abstractView evaluateJavaScriptWithNoCompletion:script];
}

extern "C" void testFFI(void *ptr) {
  NSLog(@"ObjC side - raw ptr: %p", ptr);

  // Dump memory contents
  uintptr_t *memory = (uintptr_t *)ptr;
  NSLog(@"Memory contents - first 4 words:");
  for (int i = 0; i < 4; i++) {
    NSLog(@"  Offset %d: %lx", i * 8, memory[i]);
  }

  // Try to get object type information
  Class cls = object_getClass((__bridge id)ptr);
  if (cls) {
    NSLog(@"Object appears to be of class: %@", cls);
  } else {
    NSLog(@"Not a valid Objective-C class pointer");
  }

  // Try to check vtable if it's a C++ object
  void **vtable = *(void ***)ptr;
  NSLog(@"Possible vtable pointer: %p", vtable);
}

extern "C" void
callAsyncJavaScript(const char *messageId, AbstractView *abstractView,
                    const char *jsString, uint32_t webviewId,
                    uint32_t hostWebviewId,
                    callAsyncJavascriptCompletionHandler completionHandler) {

  [abstractView callAsyncJavascript:messageId
                           jsString:jsString
                          webviewId:webviewId
                      hostWebviewId:hostWebviewId
                  completionHandler:completionHandler];
}

extern "C" void addPreloadScriptToWebView(AbstractView *abstractView,
                                          const char *scriptContent,
                                          BOOL forMainFrameOnly) {
  [abstractView addPreloadScriptToWebView:scriptContent];
}

// todo: remove identifier and add option forMainFrameOnly
extern "C" void updatePreloadScriptToWebView(AbstractView *abstractView,
                                             const char *scriptIdentifier,
                                             const char *scriptContent,
                                             BOOL forMainFrameOnly) {
  [abstractView updateCustomPreloadScript:scriptContent];
}

extern "C" void
invokeDecisionHandler(void (^decisionHandler)(WKNavigationActionPolicy),
                      WKNavigationActionPolicy policy) {
  if (decisionHandler) {
    decisionHandler(policy);
  }
}

extern "C" const char *
getUrlFromNavigationAction(WKNavigationAction *navigationAction) {
  NSURLRequest *request = navigationAction.request;
  NSURL *url = request.URL;
  return url.absoluteString.UTF8String;
}

extern "C" const char *getBodyFromScriptMessage(WKScriptMessage *message) {
  NSString *body = message.body;
  return body.UTF8String;
}

extern "C" void webviewSetTransparent(AbstractView *abstractView,
                                      BOOL transparent) {
  runOnMainThreadAsyncVoid(^{
    [abstractView setTransparent:transparent];
  });
}

extern "C" void webviewSetPassthrough(AbstractView *abstractView,
                                      BOOL enablePassthrough) {
  runOnMainThreadAsyncVoid(^{
    [abstractView setPassthrough:enablePassthrough];
  });
}

extern "C" void webviewSetHidden(AbstractView *abstractView, BOOL hidden) {
  runOnMainThreadAsyncVoid(^{
    [abstractView setHidden:hidden];
  });
}

extern "C" bool webviewSetSpellCheck(AbstractView *abstractView, bool enabled) {
  if (!abstractView) {
    return false;
  }
  return runOnMainThreadSyncBool(^bool {
    return [abstractView setSpellCheck:enabled ? YES : NO] == YES;
  });
}

// WKURLSchemeTask exposes a request, not a verified requesting frame or
// document. Only CEF can authorize a resource and pull its bytes on demand.
extern "C" uint32_t electrobunNativeInstallWebviewResources(uint32_t viewId, const char *origin,
    EBResourceOpen open, EBResourceRead read, EBResourceClose close) {
  if (!viewId || !origin || !open || !read || !close) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    AbstractView *tracked = globalAbstractViews[@(viewId)];
    if (!tracked || tracked.isRemoved) return;
    if (![tracked isKindOfClass:CEFWebViewImpl.class]) { status = 1; return; }
    CEFWebViewImpl *owner = (CEFWebViewImpl *)tracked;
    if (!owner.isSandboxed || !owner.resourceEligible || !owner.client) { status = 2; return; }
    status = owner.client->resources.install(viewId, origin, open, read, close);
    if (!status) owner.resourceEligible = NO;
  });
  return status;
}

extern "C" uint32_t installWebviewDownloads(uint32_t viewId, EBDownloadObserver observer) {
  if (!viewId || !observer) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    AbstractView *tracked = globalAbstractViews[@(viewId)];
    if (!tracked || tracked.isRemoved) return;
    if (![tracked isKindOfClass:WKWebViewImpl.class]) { status = 1; return; }
    WKWebViewImpl *owner = (WKWebViewImpl *)tracked;
    if (!owner.canDownload || owner.downloads) { status = 2; return; }
    EBDownloads *downloads = [EBDownloads new];
    downloads.viewId = viewId;
    downloads.observer = observer;
    __weak WKWebViewImpl *weakOwner = owner;
    downloads.live = ^BOOL{ return weakOwner.canDownload; };
    owner.downloads = downloads;
    status = 0;
  });
  return status;
}

extern "C" uint32_t controlWebviewDownload(uint32_t viewId, uint32_t downloadId,
                                           uint32_t action, const char *destination) {
  if (!viewId || !downloadId || action < 1 || action > 4 ||
      ((action == 1) != (destination != nullptr))) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    AbstractView *tracked = globalAbstractViews[@(viewId)];
    if (![tracked isKindOfClass:WKWebViewImpl.class] || tracked.isRemoved) return;
    EBDownloads *downloads = ((WKWebViewImpl *)tracked).downloads;
    if (!downloads) { status = 2; return; }
    NSString *path = destination ? [NSString stringWithUTF8String:destination] : nil;
    status = [downloads control:downloadId action:action path:path];
  });
  return status;
}

// The immutable guard is installed on a new, empty sandbox. Updates through
// setWebviewNavigationRules can change rule matches but cannot replace it.
extern "C" uint32_t installWebviewNavigationGuard(void *ptr, const char *rulesJSON,
                                                   DecideNavigationCallback guard) {
  if (!ptr || !guard || !rulesJSON) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    for (AbstractView *tracked in globalAbstractViews.allValues) {
      if ((__bridge void *)tracked != ptr || tracked.isRemoved) continue;
      if (![tracked isKindOfClass:WKWebViewImpl.class]) { status = 1; return; }
      WKWebViewImpl *owner = (WKWebViewImpl *)tracked;
      if (!owner.isSandboxed || !owner.policyEligible || owner.webView.URL ||
          owner.webView.loading) { status = 2; return; }
      NSArray *rules = ebGuardRules(rulesJSON);
      if (!rules) { status = 5; return; }
      owner.navigationRules = rules;
      __weak WKWebViewImpl *weakOwner = owner;
      owner.navigationGuard = ^BOOL(NSString *url) {
        WKWebViewImpl *live = weakOwner;
        return live && !live.isRemoved && !g_eventLoopStopping.load() &&
               globalAbstractViews[@(live.webviewId)] == live && url.length &&
               url.UTF8String && guard(live.webviewId, url.UTF8String) &&
               [live shouldAllowNavigationToURL:url];
      };
      owner.policyEligible = NO;
      [owner attachPolicy];
      status = 0;
      return;
    }
  });
  return status;
}

// Only WKWebView exposes document-scoped replies here. Permission delegates
// lack a durable document identity, so refuse installs requesting any grants
// and deny all device permissions on RPC-only views before legacy cache lookup.
extern "C" uint32_t installWebviewPolicy(uint32_t id, const char *origin, uint32_t flags,
    EBCurrentDocument current, EBGrant grant, EBRequest request) {
  if (flags != 1) return 1;
  if (!id || !origin || !*origin || !current || !request) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    AbstractView *tracked = globalAbstractViews[@(id)];
    if (!tracked || tracked.isRemoved) return;
    if (![tracked isKindOfClass:WKWebViewImpl.class]) { status = 1; return; }
    WKWebViewImpl *owner = (WKWebViewImpl *)tracked;
    if (!owner.isSandboxed || !owner.policyEligible || owner.strictPolicy ||
        owner.webView.URL || owner.webView.loading) { status = 2; return; }
    EBWebviewPolicy *policy = [EBWebviewPolicy new];
    policy.origin = [NSString stringWithUTF8String:origin];
    if (!policy.origin) { status = 5; return; }
    policy.viewId = id;
    policy.current = current;
    policy.request = request;
    __weak WKWebViewImpl *weakOwner = owner;
    policy.live = ^BOOL{
      WKWebViewImpl *live = weakOwner;
      return live && !live.isRemoved && globalAbstractViews[@(id)] == live &&
             !g_eventLoopStopping.load();
    };
    owner.strictPolicy = policy;
    owner.policyEligible = NO;
    [owner attachPolicy];
    status = 0;
  });
  return status;
}

extern "C" uint32_t replyWebviewRequest(uint32_t id, uint64_t epoch,
    uint64_t nativeRequestId, bool success, const char *resultJSON) {
  if (!resultJSON || strnlen(resultJSON, 32769) > 32768) return 5;
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 6;
  electrobun::runMacOSMainThread(^{
    AbstractView *tracked = globalAbstractViews[@(id)];
    if (![tracked isKindOfClass:WKWebViewImpl.class] || tracked.isRemoved) return;
    EBWebviewPolicy *policy = ((WKWebViewImpl *)tracked).strictPolicy;
    if (!policy) return;
    NSString *result = [NSString stringWithUTF8String:resultJSON];
    status = result ? [policy reply:nativeRequestId epoch:epoch success:success result:result] : 5;
  });
  return status;
}

extern "C" void setWebviewNavigationRules(AbstractView *abstractView,
                                          const char *rulesJson) {
  char *rulesJsonCopy = rulesJson ? strdup(rulesJson) : nullptr;
  // URL/HTML loads use the same UI queue, preserving policy-before-load order.
  runOnMainThreadAsyncVoid(^{
    [abstractView setNavigationRulesFromJSON:rulesJsonCopy];
    if (rulesJsonCopy) {
      free(rulesJsonCopy);
    }
  });
}

extern "C" void webviewFindInPage(AbstractView *abstractView,
                                  const char *searchText, bool forward,
                                  bool matchCase) {
  NSString *searchTextCopy =
      searchText ? [NSString stringWithUTF8String:searchText] : nil;
  runOnMainThreadAsyncVoid(^{
    [abstractView findInPage:searchTextCopy ? searchTextCopy.UTF8String : ""
                     forward:forward
                   matchCase:matchCase];
  });
}

extern "C" void webviewStopFind(AbstractView *abstractView) {
  runOnMainThreadAsyncVoid(^{
    [abstractView stopFindInPage];
  });
}

extern "C" void webviewOpenDevTools(AbstractView *abstractView) {
  runOnMainThreadAsyncVoid(^{
    [abstractView openDevTools];
  });
}

extern "C" void webviewCloseDevTools(AbstractView *abstractView) {
  runOnMainThreadAsyncVoid(^{
    [abstractView closeDevTools];
  });
}

extern "C" void webviewToggleDevTools(AbstractView *abstractView) {
  runOnMainThreadAsyncVoid(^{
    [abstractView toggleDevTools];
  });
}

extern "C" void webviewSetPageZoom(AbstractView *abstractView,
                                   double zoomLevel) {
  if (!abstractView || !std::isfinite(zoomLevel) || zoomLevel <= 0) return;
  runOnMainThreadAsyncVoid(^{
    if ([abstractView isKindOfClass:[WKWebViewImpl class]]) {
      WKWebViewImpl *wkImpl = (WKWebViewImpl *)abstractView;
      if (wkImpl.webView) {
        wkImpl.webView.pageZoom = zoomLevel;
        [wkImpl.webView setNeedsDisplay:YES];
        [wkImpl.webView setNeedsLayout:YES];
      }
    } else if ([abstractView isKindOfClass:[CEFWebViewImpl class]]) {
      CEFWebViewImpl *cefImpl = (CEFWebViewImpl *)abstractView;
      cefImpl.requestedPageZoom = zoomLevel;
      if (cefImpl.client) {
        cefImpl.client->SetPageZoom(cefImpl.browser, zoomLevel);
      }
    }
  });
}

extern "C" double webviewGetPageZoom(AbstractView *abstractView) {
  __block double zoomLevel = 1.0;
  // Wait behind pending initialization and zoom changes before checking the
  // native view. A worker-thread nil check can otherwise return the default.
  runOnMainThreadSyncVoid(^{
    if ([abstractView isKindOfClass:[WKWebViewImpl class]]) {
      WKWebViewImpl *wkImpl = (WKWebViewImpl *)abstractView;
      if (wkImpl.webView) {
        zoomLevel = wkImpl.webView.pageZoom;
      }
    } else if ([abstractView isKindOfClass:[CEFWebViewImpl class]]) {
      CEFWebViewImpl *cefImpl = (CEFWebViewImpl *)abstractView;
      if (cefImpl.browser) {
        zoomLevel = std::pow(1.2, cefImpl.browser->GetHost()->GetZoomLevel());
      } else if (cefImpl.requestedPageZoom > 0) {
        zoomLevel = cefImpl.requestedPageZoom;
      }
    }
  });
  return zoomLevel;
}

extern "C" NSRect createNSRectWrapper(double x, double y, double width,
                                      double height) {
  return NSMakeRect(x, y, width, height);
}

@implementation ElectrobunWindow {
  NSUInteger _responderChangeDepth;
}

// AppKit may select an internal WebKit view or redirect a responder request.
// Resolve the final owner after super has accepted or rejected the transfer.
- (BOOL)makeFirstResponder:(NSResponder *)responder {
  ++_responderChangeDepth;
  BOOL changed = [super makeFirstResponder:responder];
  --_responderChangeDepth;
  [self syncWebFocus];
  return changed;
}

- (MyNavigationDelegate *)currentWebFocus {
  if (self.webFocusClosing || !self.isKeyWindow) return nil;
  NSResponder *responder = self.firstResponder;
  if (![responder isKindOfClass:NSView.class]) return nil;
  NSView *view = (NSView *)responder;
  while (view && ![view isKindOfClass:ElectrobunWebView.class])
    view = view.superview;
  if (!view || view.window != self || view.isHiddenOrHasHiddenAncestor) return nil;
  id delegate = ((WKWebView *)view).navigationDelegate;
  if (![delegate isKindOfClass:MyNavigationDelegate.class]) return nil;
  MyNavigationDelegate *page = delegate;
  return page.focusOwner.webView == view && page.isLiveFocusSource ? page : nil;
}

- (void)syncWebFocus {
  if (_responderChangeDepth || self.webFocusClosing) return;
  MyNavigationDelegate *old = self.reportedWebFocus;
  MyNavigationDelegate *next = self.currentWebFocus;
  if (old == next) return;
  // Clear before calling out. A callback can close the window, remove the
  // target, or synchronously redirect focus to a third responder.
  self.reportedWebFocus = nil;
  if (old.isLiveFocusSource)
    old.zigEventHandler(old.webviewId, "webview-blur", "");
  if (next && !self.reportedWebFocus && next == self.currentWebFocus) {
    self.reportedWebFocus = next;
    next.zigEventHandler(next.webviewId, "webview-focus", "");
  }
}

- (BOOL)canBecomeKeyWindow {
  return YES;
}
- (BOOL)canBecomeMainWindow {
  return YES;
}
@end

NSWindow *createNSWindowWithFrameAndStyle(
    uint32_t windowId, createNSWindowWithFrameAndStyleParams config,
    WindowCloseHandler zigCloseHandler, WindowMoveHandler zigMoveHandler,
    WindowResizeHandler zigResizeHandler, WindowFocusHandler zigFocusHandler,
    WindowBlurHandler zigBlurHandler, WindowKeyHandler zigKeyHandler,
    WindowShouldCloseHandler zigShouldCloseHandler) {

  NSScreen *primaryScreen = [NSScreen screens][0];
  NSRect screenFrame = [primaryScreen frame];
  config.frame.origin.y = screenFrame.size.height - config.frame.origin.y;

  NSWindow *window =
      [[ElectrobunWindow alloc] initWithContentRect:config.frame
                                          styleMask:config.styleMask
                                            backing:NSBackingStoreBuffered
                                              defer:YES
                                             screen:primaryScreen];

  [window setFrameTopLeftPoint:config.frame.origin];
  // Allow hidden titlebar windows to participate in native fullscreen.
  [window setCollectionBehavior:[window collectionBehavior] |
                                NSWindowCollectionBehaviorFullScreenPrimary];
  if (strcmp(config.titleBarStyle, "hiddenInset") == 0) {
    window.titlebarAppearsTransparent = YES;
    window.titleVisibility = NSWindowTitleHidden;
  }
  objc_setAssociatedObject(
      window, kTrafficLightTitleBarStyleKey,
      [NSString stringWithUTF8String:config.titleBarStyle ?: "default"],
      OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(window, kTrafficLightOffsetXKey,
                           @(config.trafficLightOffsetX),
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(window, kTrafficLightOffsetYKey,
                           @(config.trafficLightOffsetY),
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  WindowDelegate *delegate = [[WindowDelegate alloc] init];
  delegate.closeHandler = zigCloseHandler;
  delegate.shouldCloseHandler = zigShouldCloseHandler;
  delegate.resizeHandler = zigResizeHandler;
  delegate.moveHandler = zigMoveHandler;
  delegate.focusHandler = zigFocusHandler;
  delegate.blurHandler = zigBlurHandler;
  delegate.keyHandler = zigKeyHandler;
  delegate.windowId = windowId;
  delegate.window = window;
  [window setDelegate:delegate];
  objc_setAssociatedObject(window, "WindowDelegate", delegate,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  traceFullscreenState("created", delegate, window);
  window.releasedWhenClosed = NO;

  ContainerView *contentView =
      [[ContainerView alloc] initWithFrame:[window frame]];
  contentView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [window setContentView:contentView];
  return window;

  // return (void*)window;
}

extern "C" void testFFI2(void (*completionHandler)()) {
  NSLog(@"C++  TEST FFI 2 0");
  completionHandler();
  NSLog(@"C++  TEST FFI 2 1");
}

extern "C" NSWindow *createWindowWithFrameAndStyleFromWorker(
    uint32_t windowId, double x, double y, double width, double height,
    uint32_t styleMask, const char *titleBarStyle, bool transparent,
    double trafficLightOffsetX, double trafficLightOffsetY,
    WindowCloseHandler zigCloseHandler, WindowMoveHandler zigMoveHandler,
    WindowResizeHandler zigResizeHandler, WindowFocusHandler zigFocusHandler,
    WindowBlurHandler zigBlurHandler, WindowKeyHandler zigKeyHandler,
    WindowShouldCloseHandler zigShouldCloseHandler) {

  // Validate frame values - use defaults if NaN or invalid
  if (isnan(x) || isinf(x))
    x = 100;
  if (isnan(y) || isinf(y))
    y = 100;
  if (isnan(width) || isinf(width) || width <= 0)
    width = 800;
  if (isnan(height) || isinf(height) || height <= 0)
    height = 600;

  NSRect frame = NSMakeRect(x, y, width, height);

  // Create the params struct
  createNSWindowWithFrameAndStyleParams config = {
      .frame = frame,
      .styleMask = styleMask,
      .titleBarStyle = titleBarStyle,
      .trafficLightOffsetX = trafficLightOffsetX,
      .trafficLightOffsetY = trafficLightOffsetY};

  // Use a dispatch semaphore to wait for the window creation to complete
  __block NSWindow *window = nil;
  runOnMainThreadSyncVoid(^{
    window = createNSWindowWithFrameAndStyle(
        windowId, config, zigCloseHandler, zigMoveHandler, zigResizeHandler,
        zigFocusHandler, zigBlurHandler, zigKeyHandler, zigShouldCloseHandler);

    // Handle transparent window background
    if (transparent) {
      window.backgroundColor = [NSColor clearColor];
      window.opaque = NO;
      window.hasShadow = NO;

      // Also configure the content view for transparency
      NSView *contentView = window.contentView;
      contentView.wantsLayer = YES;
      contentView.layer.backgroundColor = [[NSColor clearColor] CGColor];
      contentView.layer.opaque = NO;
    }

    // Handle hidden titleBarStyle - hide native window controls (traffic
    // lights)
    if (strcmp(titleBarStyle, "hidden") == 0) {
      [[window standardWindowButton:NSWindowCloseButton] setHidden:YES];
      [[window standardWindowButton:NSWindowMiniaturizeButton] setHidden:YES];
      [[window standardWindowButton:NSWindowZoomButton] setHidden:YES];
    }
  });

  return window;
}

extern "C" void showWindow(NSWindow *window, bool activate) {
  runOnMainThreadSyncVoid(^{
    if (activate) {
      [window orderFront:nil];
      [window makeKeyAndOrderFront:nil];
      [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
    } else {
      [window orderFrontRegardless];
    }
    electrobun::windowShown(window);

    runOnMainThreadAsyncVoid(^{
      WindowDelegate *delegate = (WindowDelegate *)[window delegate];
      if (delegate && delegate.hasCustomButtonPosition) {
        applyWindowButtonPosition(window, delegate.buttonPositionX,
                                  delegate.buttonPositionY);
      } else {
        applyTrafficLightOffset(window);
      }
    });
  });
}

extern "C" void activateWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    if (![window isVisible]) {
      return;
    }

    [window makeKeyAndOrderFront:nil];
    [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
  });
}

extern "C" void hideWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    electrobun::suspendOwnership(window);
    [window orderOut:nil];
  });
}

extern "C" bool isWindowVisible(NSWindow *window) {
  return runOnMainThreadSyncBool(^{
    return [window isVisible] ? true : false;
  });
}

extern "C" void setWindowTitle(NSWindow *window, const char *title) {
  NSString *titleString = [NSString stringWithUTF8String:title ?: ""];

  runOnMainThreadSyncVoid(^{
    [window setTitle:titleString];
  });
}

extern "C" void closeWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    [window close];
  });
}

extern "C" void requestWindowClose(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    [window performClose:nil];
  });
}

extern "C" void minimizeWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    [window miniaturize:nil];
  });
}

extern "C" void restoreWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    // AppKit can complete an unnecessary Dock restoration later and take
    // focus back from a different window. Restoring an open window is a no-op.
    if ([window isMiniaturized]) {
      [window deminiaturize:nil];
    }
  });
}

extern "C" bool isWindowMinimized(NSWindow *window) {
  return runOnMainThreadSyncBool(^{
    return [window isMiniaturized] ? true : false;
  });
}

extern "C" void maximizeWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    // Only zoom if not already zoomed
    if (![window isZoomed]) {
      [window zoom:nil];
    }
  });
}

extern "C" void unmaximizeWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    // Only unzoom if currently zoomed
    if ([window isZoomed]) {
      [window zoom:nil];
    }
  });
}

extern "C" bool isWindowMaximized(NSWindow *window) {
  return runOnMainThreadSyncBool(^{
    return [window isZoomed] ? true : false;
  });
}

extern "C" void setWindowFullScreen(NSWindow *window, bool fullScreen) {
  if (fullscreenDebugEnabled()) {
    NSLog(@"[electrobun fullscreen] t=%.6f event=api-request window=%p "
          @"cppBool=%d objcBOOL=%d sizeofBool=%zu sizeofBOOL=%zu main=%d",
          NSProcessInfo.processInfo.systemUptime, (__bridge void *)window,
          (int)fullScreen, (int)(BOOL)fullScreen, sizeof(bool), sizeof(BOOL),
          (int)NSThread.isMainThread);
  }
  runOnMainThreadSyncVoid(^{
    // The style mask changes before AppKit finishes the Space animation.
    // Queue a reversal until the delegate reports completion; toggling during
    // that animation can otherwise be ignored with "not in fullscreen state".
    WindowDelegate *delegate = (WindowDelegate *)window.delegate;
    [delegate requestFullscreen:fullScreen forWindow:window];
  });
}

extern "C" bool isWindowFullScreen(NSWindow *window) {
  return runOnMainThreadSyncBool(^{
    if (fullscreenDebugEnabled()) {
      WindowDelegate *delegate = (WindowDelegate *)window.delegate;
      NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
      if (now - delegate.lastFullscreenDiagnosticTime >= 0.5) {
        delegate.lastFullscreenDiagnosticTime = now;
        traceFullscreenState("get-state", delegate, window);
      }
    }
    return ([window styleMask] & NSWindowStyleMaskFullScreen) != 0;
  });
}

extern "C" void setWindowAlwaysOnTop(NSWindow *window, bool alwaysOnTop) {
  runOnMainThreadSyncVoid(^{
    if (alwaysOnTop) {
      [window setLevel:NSFloatingWindowLevel];
    } else {
      [window setLevel:NSNormalWindowLevel];
    }
  });
}

extern "C" bool isWindowAlwaysOnTop(NSWindow *window) {
  return runOnMainThreadSyncBool(^{
    return [window level] >= NSFloatingWindowLevel;
  });
}

extern "C" void setWindowPosition(NSWindow *window, double x, double y) {
  runOnMainThreadAsyncVoid(^{
    if (!window)
      return;
    // Window and Screen coordinates share the primary display's global
    // top-left origin, even when the window is on a different display.
    CGFloat screenHeight = [NSScreen screens].firstObject.frame.size.height;
    CGFloat windowHeight = window.frame.size.height;
    // Convert from top-left origin (what users expect) to bottom-left origin
    // (what macOS uses)
    CGFloat adjustedY = screenHeight - y - windowHeight;
    [window setFrameOrigin:NSMakePoint(x, adjustedY)];
  });
}

extern "C" void centerWindow(NSWindow *window) {
  runOnMainThreadSyncVoid(^{
    if (!window)
      return;

    const CGDirectDisplayID primaryDisplayId = CGMainDisplayID();
    NSScreen *primaryScreen = nil;
    for (NSScreen *screen in [NSScreen screens]) {
      NSNumber *screenNumber = [screen deviceDescription][@"NSScreenNumber"];
      if (screenNumber && screenNumber.unsignedIntValue == primaryDisplayId) {
        primaryScreen = screen;
        break;
      }
    }
    primaryScreen = primaryScreen ?: [NSScreen mainScreen];
    if (!primaryScreen)
      return;

    const NSRect workArea = primaryScreen.visibleFrame;
    NSRect frame = window.frame;
    frame.origin.x =
        NSMinX(workArea) + (NSWidth(workArea) - NSWidth(frame)) / 2.0;
    frame.origin.y =
        NSMinY(workArea) + (NSHeight(workArea) - NSHeight(frame)) / 2.0;
    [window setFrameOrigin:frame.origin];
  });
}

extern "C" void setWindowButtonPosition(NSWindow *window, double x, double y) {
  runOnMainThreadAsyncVoid(^{
    if (!window)
      return;

    WindowDelegate *delegate = (WindowDelegate *)[window delegate];
    if (delegate) {
      delegate.hasCustomButtonPosition = YES;
      delegate.buttonPositionX = x;
      delegate.buttonPositionY = y;
    }

    applyWindowButtonPosition(window, x, y);
  });
}

extern "C" void getWindowButtonPosition(NSWindow *window, double *x,
                                        double *y) {
  if (x)
    *x = 0;
  if (y)
    *y = 0;

  runOnMainThreadSyncVoid(^{
    if (!window)
      return;

    NSButton *closeButton = [window standardWindowButton:NSWindowCloseButton];
    NSView *titlebarView = closeButton.superview;
    if (!closeButton || !titlebarView)
      return;

    if (x)
      *x = NSMinX(closeButton.frame);
    if (y)
      *y = NSHeight(titlebarView.bounds) - NSMaxY(closeButton.frame);
  });
}

static uint32_t identifyWindow(NSWindow *window) {
  if (![window isKindOfClass:ElectrobunWindow.class] ||
      ((ElectrobunWindow *)window).webFocusClosing ||
      ![window.delegate isKindOfClass:WindowDelegate.class]) return 0;
  return ((WindowDelegate *)window.delegate).windowId;
}

static uint32_t withLiveWindow(void *ptr, uint32_t windowId, uint32_t (^operation)(NSWindow *)) {
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t result = 6;
  electrobun::runMacOSMainThread(^{
    NSWindow *window = electrobun::liveWindow(ptr, windowId, identifyWindow);
    if (window) result = operation(window);
  });
  return result;
}

extern "C" uint32_t electrobunNativeSetWindowContentLimits(void *ptr, uint32_t windowId,
    double minW, double minH, double maxW, double maxH) {
  return withLiveWindow(ptr, windowId, ^uint32_t(NSWindow *window) {
    return electrobun::setContentLimits(window, minW, minH, maxW, maxH);
  });
}

extern "C" uint32_t electrobunNativeSetWindowResizable(void *ptr, uint32_t windowId, bool enabled) {
  return withLiveWindow(ptr, windowId, ^uint32_t(NSWindow *window) {
    WindowDelegate *delegate = (WindowDelegate *)window.delegate;
    if (delegate.fullscreenTransitioning) return 8;
    uint32_t result = electrobun::setResizable(window, enabled);
    if (result == 0 && delegate.hasCustomButtonPosition)
      applyWindowButtonPosition(window, delegate.buttonPositionX, delegate.buttonPositionY);
    return result;
  });
}

extern "C" uint32_t electrobunNativeSetWindowParent(void *child, uint32_t childId,
    void *parent, uint32_t parentId, bool modal) {
  return withLiveWindow(child, childId, ^uint32_t(NSWindow *window) {
    NSWindow *owner = electrobun::liveWindow(parent, parentId, identifyWindow);
    if ((parent || parentId) && !owner) return 6;
    return electrobun::setOwner(window, owner, modal);
  });
}

extern "C" void setWindowSize(NSWindow *window, double width, double height) {
  runOnMainThreadAsyncVoid(^{
    if (!window)
      return;
    NSRect frame = window.frame;
    // Keep the top-left corner fixed when resizing
    CGFloat oldHeight = frame.size.height;
    frame.size.width = width;
    frame.size.height = height;
    // Adjust y to keep top-left corner fixed (macOS uses bottom-left origin)
    frame.origin.y += (oldHeight - height);
    [window setFrame:electrobun::constrainWindowFrame(window, frame) display:YES animate:NO];
  });
}

extern "C" void setWindowFrame(NSWindow *window, double x, double y,
                               double width, double height) {
  runOnMainThreadAsyncVoid(^{
    if (!window)
      return;
    // Use the same global coordinate basis as creation, movement callbacks,
    // and Screen.bounds; the current display can have a different height.
    CGFloat screenHeight = [NSScreen screens].firstObject.frame.size.height;
    CGFloat adjustedY = screenHeight - y - height;
    NSRect frame = NSMakeRect(x, adjustedY, width, height);
    [window setFrame:electrobun::constrainWindowFrame(window, frame) display:YES animate:NO];
  });
}

extern "C" void getWindowContentSize(NSWindow *window, double *outWidth,
                                     double *outHeight) {
  runOnMainThreadSyncVoid(^{
    NSSize size = window.contentView.bounds.size;
    *outWidth = size.width;
    *outHeight = size.height;
  });
}

extern "C" void getWindowFrame(NSWindow *window, double *outX, double *outY,
                               double *outWidth, double *outHeight) {
  __block NSRect frame = NSZeroRect;
  __block CGFloat screenHeight = 0;
  runOnMainThreadSyncVoid(^{
    if (!window)
      return;
    frame = window.frame;
    screenHeight = [NSScreen screens].firstObject.frame.size.height;
  });
  // Convert from bottom-left origin to top-left origin
  *outX = frame.origin.x;
  *outY = screenHeight - frame.origin.y - frame.size.height;
  *outWidth = frame.size.width;
  *outHeight = frame.size.height;
}

extern "C" void resizeWebview(AbstractView *abstractView, double x, double y,
                              double width, double height,
                              const char *masksJson) {
  // A Spark mask update uses (-1, -1) dimensions to retain the
  // webview's live content bounds, including AppKit-driven resizes.
  const bool maskOnly = width == -1 && height == -1 && masksJson && *masksJson;
  // Validate frame values - use defaults if NaN or invalid
  if (isnan(x) || isinf(x))
    x = 0;
  if (isnan(y) || isinf(y))
    y = 0;
  if (isnan(width) || isinf(width) || width <= 0)
    width = 100;
  if (isnan(height) || isinf(height) || height <= 0)
    height = 100;

  NSRect frame = NSMakeRect(x, y, width, height);

  // Pre-parse masks JSON off the main thread (NSJSONSerialization is
  // thread-safe)
  NSArray *parsedMasks = nil;
  if (masksJson && strlen(masksJson) > 0) {
    @autoreleasepool {
      NSString *jsonString = [NSString stringWithUTF8String:masksJson];
      NSData *jsonData = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
      if (jsonData) {
        NSError *error = nil;
        parsedMasks = [NSJSONSerialization JSONObjectWithData:jsonData
                                                      options:0
                                                        error:&error];
        if (error)
          parsedMasks = nil;
      }
    }
  }

  if (maskOnly) frame = NSZeroRect;
  if (![abstractView storePendingResize:frame parsedMasks:parsedMasks]) return;
  g_pendingResizeQueue.enqueue(abstractView);
  schedulePendingResizeDrain();
}

extern "C" void stopWindowMove() {
  // AppKit owns the drag lifecycle, including releases outside our window.
  // Keep this ABI for other platforms and older preload bundles.
}

extern "C" void startWindowMove(NSWindow *window) {
  runOnMainThreadAsyncVoid(^{
    if ([window isKindOfClass:[ElectrobunInputWindow class]])
      [(ElectrobunInputWindow *)window electrobunBeginWindowMove];
  });
}

extern "C" void startWindowMoveWithEvent(NSWindow *window,
                                           double mouseDownTimestamp,
                                           uint32_t clickCount) {
  runOnMainThreadAsyncVoid(^{
    if ([window isKindOfClass:[ElectrobunInputWindow class]])
      [(ElectrobunInputWindow *)window
          electrobunBeginWindowMoveWithTimestamp:mouseDownTimestamp
                                      clickCount:clickCount];
  });
}

extern "C" BOOL moveToTrash(char *pathString) {
  NSString *path = [NSString stringWithUTF8String:pathString ?: ""];
  NSURL *fileURL = [NSURL fileURLWithPath:path];
  NSError *error = nil;
  NSURL *resultingURL = nil;

  NSFileManager *fileManager = [NSFileManager defaultManager];
  BOOL success = [fileManager trashItemAtURL:fileURL
                            resultingItemURL:&resultingURL
                                       error:&error];
  if (success) {
    NSLog(@"Moved to Trash: %@", resultingURL);
  } else {
    NSLog(@"Error: %@", error);
  }
  return success;
}

extern "C" void showItemInFolder(char *path) {
  NSString *pathString = [NSString stringWithUTF8String:path ?: ""];
  NSURL *fileURL = [NSURL fileURLWithPath:pathString];
  [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ fileURL ]];
}

// Open a URL in the default browser or appropriate application
extern "C" BOOL openExternal(const char *urlString) {
  NSString *urlStr = [NSString stringWithUTF8String:urlString ?: ""];
  NSURL *url = [NSURL URLWithString:urlStr];

  if (!url) {
    NSLog(@"[openExternal] Invalid URL: %@", urlStr);
    return NO;
  }

  return [[NSWorkspace sharedWorkspace] openURL:url];
}

// Open a file or folder with the default application
extern "C" BOOL openPath(const char *pathString) {
  NSString *path = [NSString stringWithUTF8String:pathString ?: ""];
  NSURL *fileURL = [NSURL fileURLWithPath:path];

  BOOL success = [[NSWorkspace sharedWorkspace] openURL:fileURL];

  if (!success) {
    NSLog(@"[openPath] Failed to open path: %@", path);
  }

  return success;
}

// The controller is retained for the process lifetime because notification
// centers hold delegates weakly. All controller state belongs to AppKit's thread.
static ElectrobunNotificationController *notificationController = nil;

static void shutdownNotifications() {
  [notificationController shutdown];
}

static ElectrobunNotificationController *getNotificationController() {
  if (!notificationController) {
    id<ElectrobunNotificationCenter> center = nil;
    id<ElectrobunLegacyNotificationCenter> legacy = nil;
    if (NSBundle.mainBundle.bundleIdentifier.length > 0) {
      center = (id<ElectrobunNotificationCenter>)[UNUserNotificationCenter currentNotificationCenter];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      legacy = (id<ElectrobunLegacyNotificationCenter>)[NSUserNotificationCenter defaultUserNotificationCenter];
#pragma clang diagnostic pop
    }
    notificationController = [[ElectrobunNotificationController alloc] initWithCenter:center legacyCenter:legacy];
  }
  return notificationController;
}

extern "C" uint32_t electrobunNativeSecret(uint32_t op, const char *service,
    const char *account, uint8_t *data, uint32_t dataLen, uint32_t *used) {
  return electrobun::secrets::perform(op, service, account, data, dataLen, used);
}

static uint32_t accessLoginItem(electrobun::LoginOperation operation, uint32_t *state) {
  if (!state) return 5;
  *state = 3;
  if (g_eventLoopStopping.load()) return 9;
  @autoreleasepool {
    return electrobun::loginItem(electrobun::mainLoginService(), operation, state);
  }
}

extern "C" uint32_t electrobunNativeGetLoginItem(uint32_t *state) {
  return accessLoginItem(electrobun::LoginOperation::Query, state);
}

extern "C" uint32_t electrobunNativeSetLoginItem(bool enabled, uint32_t *state) {
  return accessLoginItem(enabled ? electrobun::LoginOperation::Enable
                                 : electrobun::LoginOperation::Disable, state);
}

typedef void (*NotificationEventHandler)(const char *);
extern "C" void setNotificationHandler(NotificationEventHandler handler) {
  runOnMainThreadSyncVoid(^{
    if (!handler) {
      // Do not initialize the system notification center while shutting down.
      notificationController.eventHandler = nil;
      return;
    }
    getNotificationController().eventHandler = ^(NSString *json) {
      // The native core copies this borrowed string before an async JS callback.
      handler(json.UTF8String);
    };
  });
}

extern "C" bool showNotificationWithOptions(const char *json) {
  if (!json || strlen(json) > 64 * 1024) return false;
  NSData *data = [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) return false;
  id options = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![options isKindOfClass:[NSDictionary class]]) return false;
  return runOnMainThreadSyncBool(^{
    if (g_eventLoopStopping.load()) return false;
    return (bool)[getNotificationController() submit:options];
  });
}

extern "C" void showNotification(const char *title, const char *body,
                                 const char *subtitle, BOOL silent) {
  NSDictionary *options = @{
    @"id": NSUUID.UUID.UUIDString,
    @"title": [NSString stringWithUTF8String:title ?: ""] ?: @"",
    @"body": [NSString stringWithUTF8String:body ?: ""] ?: @"",
    @"subtitle": [NSString stringWithUTF8String:subtitle ?: ""] ?: @"",
    @"silent": @(silent),
    @"showWhenFocused": @YES,
  };
  runOnMainThreadSyncVoid(^{
    if (!g_eventLoopStopping.load()) [getNotificationController() submit:options];
  });
}

// Trusted host output. Windowless and popup CEF browsers never participate.
static uint32_t accessOutputWebview(uint32_t viewId,
    uint32_t (^operation)(WKWebView *, CEFWebViewImpl *)) {
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 9;
  runOnMainThreadSyncVoid(^{
    @autoreleasepool {
      if (g_eventLoopStopping.load()) return;
      AbstractView *owner = globalAbstractViews[@(viewId)];
      if (!owner || owner.isRemoved) { status = 6; return; }
      if ([owner isKindOfClass:WKWebViewImpl.class]) {
        WKWebView *view = ((WKWebViewImpl *)owner).webView;
        status = view ? operation(view, nil) : 8;
        return;
      }
      if (![owner isKindOfClass:CEFWebViewImpl.class]) { status = 1; return; }
      CEFWebViewImpl *cef = (CEFWebViewImpl *)owner;
      auto client = cef.client;
      if (cef.isOSRMode || !client) { status = 1; return; }
      status = client->output.available(cef.browser);
      if (status) return;
      auto host = cef.browser->GetHost();
      NSView *child = cef.nsView;
      NSWindow *window = child.window;
      // Recheck the surface before offering output, issuing a document
      // ticket and starting the operation. A covering window is harmless.
      if (!host || !child || host->GetWindowHandle() != (__bridge void *)child ||
          !window.isVisible || window.isMiniaturized || cef.pendingHidden ||
          child.isHiddenOrHasHiddenAncestor || child.alphaValue <= 0 ||
          (child.layer && child.layer.opacity <= 0) || NSIsEmptyRect(child.visibleRect)) {
        status = 1;
        return;
      }
      status = operation(nil, cef);
    }
  });
  return status;
}

extern "C" uint32_t electrobunNativeWebviewOutputCapabilities(uint32_t viewId, uint32_t *flags) {
  if (!flags) return 5;
  *flags = 0;
  return accessOutputWebview(viewId, ^uint32_t(WKWebView *view, CEFWebViewImpl *) {
    *flags = view ? (1 | 2 | 4 | 8) : CefWebviewOutput::capabilities;
    return 0;
  });
}

static uint32_t startViewOutput(uint32_t viewId, uint64_t document, uint32_t kind,
    const EBPageSettings *settings, uint64_t token, EBWebviewOutputDone done) {
  return accessOutputWebview(viewId, ^uint32_t(WKWebView *view, CEFWebViewImpl *cef) {
    if (view) return electrobun::startWebviewOutput(view, kind, settings, token, done,
        []() { return NSPrintPanel.printPanel; }, document);
    if (!token || !done) return 5;
    if (kind != CefWebviewOutput::capabilities || settings) return 1;
    auto client = cef.client;
    auto browser = cef.browser;
    if (!client || !browser) return 6;
    NSView *child = cef.nsView;
    const NSSize pixels = [child convertRectToBacking:child.bounds].size;
    if (!(pixels.width > 0 && pixels.width <= 16384 &&
          pixels.height > 0 && pixels.height <= 16384)) return 4;
    return client->output.start(browser, kind, settings, token, done, document,
        static_cast<uint32_t>(ceil(pixels.width)), static_cast<uint32_t>(ceil(pixels.height)));
  });
}

extern "C" uint32_t electrobunNativeStartWebviewOutput(uint32_t viewId, uint32_t kind,
    const EBPageSettings *settings, uint64_t token, EBWebviewOutputDone done) {
  return startViewOutput(viewId, 0, kind, settings, token, done);
}

extern "C" uint32_t electrobunNativeGetWebviewOutputDocument(uint32_t viewId, uint64_t *document) {
  if (!document) return 5;
  *document = 0;
  return accessOutputWebview(viewId, ^uint32_t(WKWebView *view, CEFWebViewImpl *cef) {
    return view ? electrobun::getWebviewOutputDocument(view, document)
                : cef.client->output.document(cef.browser, document);
  });
}

extern "C" uint32_t electrobunNativeStartWebviewOutputForDocument(uint32_t viewId,
    uint64_t document, uint32_t kind, const EBPageSettings *settings, uint64_t token,
    EBWebviewOutputDone done) {
  if (!document) return 5;
  return startViewOutput(viewId, document, kind, settings, token, done);
}

extern "C" void electrobunNativeCancelWebviewOutput(uint64_t token) {
  CefWebviewOutput::cancel(token);
  runOnMainThreadAsyncVoid(^{ electrobun::cancelWebviewOutput(token); });
}

extern "C" uint32_t electrobunNativeSaveAs(void *window, uint32_t windowId,
    const char *folder, const char *filename, const char *extensions,
    uint64_t token, EBSaveDone done) {
  return electrobun::saveAs(window, windowId, folder, filename, extensions, token, done,
    g_eventLoopStopping, [](void *ptr, uint32_t id) {
      return electrobun::liveWindow(ptr, id, identifyWindow);
    }, []() -> NSSavePanel * { return [NSSavePanel savePanel]; });
}

extern "C" void electrobunNativeCancelSaveAs(uint64_t token) {
  electrobun::cancelSaveAs(token);
}

extern "C" const char *openFileDialog(const char *startingFolder,
                                      const char *allowedFileTypes,
                                      BOOL canChooseFiles,
                                      BOOL canChooseDirectories,
                                      BOOL allowsMultipleSelection) {
  return (const char *)runOnMainThreadSyncPtr(^{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    [panel setCanChooseFiles:canChooseFiles];
    [panel setCanChooseDirectories:canChooseDirectories];
    [panel setAllowsMultipleSelection:allowsMultipleSelection];

    NSString *startFolder =
        [NSString stringWithUTF8String:startingFolder ?: ""];
    [panel setDirectoryURL:[NSURL fileURLWithPath:startFolder]];

    if (allowedFileTypes && strcmp(allowedFileTypes, "*") != 0 &&
        strcmp(allowedFileTypes, "") != 0) {
      NSString *allowedTypesStr =
          [NSString stringWithUTF8String:allowedFileTypes];
      NSArray *fileTypesArray =
          [allowedTypesStr componentsSeparatedByString:@","];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      [panel setAllowedFileTypes:fileTypesArray];
#pragma clang diagnostic pop
    }

    NSModalResponse response = [panel runModal];
    if (response != NSModalResponseOK) {
      return (void *)strdup("[]");
    }

    NSArray<NSURL *> *selectedFileURLs = [panel URLs];
    std::vector<std::string> pathStrings;
    pathStrings.reserve(selectedFileURLs.count);
    for (NSURL *u in selectedFileURLs) {
      const char *path = u.path.UTF8String;
      if (path) {
        pathStrings.emplace_back(path);
      }
    }
    const std::string payload = serializeDialogPaths(pathStrings);
    return (void *)strdup(payload.c_str());
  });
}

// showMessageBox - Display a native message box dialog with custom buttons
// type: 0=none, 1=info, 2=warning, 3=error, 4=question
// buttons: comma-separated list of button labels (e.g., "OK,Cancel")
// Returns: index of the clicked button (0-based), or -1 if cancelled
extern "C" int showMessageBox(const char *type, const char *title,
                              const char *message, const char *detail,
                              const char *buttons, int defaultId,
                              int cancelId) {
  return (int)(intptr_t)runOnMainThreadSyncPtr(^{
    NSAlert *alert = [[NSAlert alloc] init];

    // Set the message and informative text
    if (title && strlen(title) > 0) {
      [alert setMessageText:[NSString stringWithUTF8String:title]];
    }
    if (message && strlen(message) > 0) {
      [alert setInformativeText:[NSString stringWithUTF8String:message]];
    }

    // Set the alert style based on type
    if (type) {
      NSString *typeStr = [NSString stringWithUTF8String:type];
      if ([typeStr isEqualToString:@"warning"]) {
        [alert setAlertStyle:NSAlertStyleWarning];
      } else if ([typeStr isEqualToString:@"error"] ||
                 [typeStr isEqualToString:@"critical"]) {
        [alert setAlertStyle:NSAlertStyleCritical];
      } else {
        // info, question, none all use informational style
        [alert setAlertStyle:NSAlertStyleInformational];
      }
    }

    // Add buttons from comma-separated list
    if (buttons && strlen(buttons) > 0) {
      NSString *buttonsStr = [NSString stringWithUTF8String:buttons];
      NSArray *buttonArray = [buttonsStr componentsSeparatedByString:@","];
      for (NSString *buttonTitle in buttonArray) {
        NSString *trimmedTitle = [buttonTitle
            stringByTrimmingCharactersInSet:[NSCharacterSet
                                                whitespaceCharacterSet]];
        if (trimmedTitle.length > 0) {
          [alert addButtonWithTitle:trimmedTitle];
        }
      }
    } else {
      // Default to OK button if none specified
      [alert addButtonWithTitle:@"OK"];
    }

    // Run the modal and get the response
    NSModalResponse response = [alert runModal];

    // Convert NSModalResponse to button index (0-based)
    // NSAlertFirstButtonReturn = 1000, NSAlertSecondButtonReturn = 1001, etc.
    return (void *)(intptr_t)(response - NSAlertFirstButtonReturn);
  });
}

// ============================================================================
// Clipboard API
// ============================================================================

static uint32_t accessClipboard(uint32_t (^operation)(NSPasteboard *)) {
  if (g_eventLoopStopping.load()) return 9;
  __block uint32_t status = 9;
  runOnMainThreadSyncVoid(^{
    @autoreleasepool {
      if (g_eventLoopStopping.load()) return;
      @try {
        status = operation(NSPasteboard.generalPasteboard);
      } @catch (NSException *) {
        status = 4;
      }
    }
  });
  return status;
}

extern "C" uint32_t electrobunNativeWriteClipboard(const char *text, const char *html,
                                                   const uint8_t *png, uint32_t pngLength,
                                                   const char *const *files, uint32_t fileCount) {
  return accessClipboard(^uint32_t(NSPasteboard *board) {
    return electrobun::macClipboard::write(board, text, html, png, pngLength, files, fileCount);
  });
}

extern "C" uint32_t electrobunNativeReadClipboard(uint32_t format, void *context,
                                                  electrobun::macClipboard::Emit emit) {
  return accessClipboard(^uint32_t(NSPasteboard *board) {
    return electrobun::macClipboard::read(board, format, context, emit);
  });
}

// clipboardReadText - Read text from the system clipboard
// Returns: UTF-8 string (caller must free) or NULL if no text available
extern "C" const char *clipboardReadText() {
  __block const char *result = NULL;

  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSString *text = [pasteboard stringForType:NSPasteboardTypeString];
    if (text) {
      result = strdup([text UTF8String]);
    }
  });

  return result;
}

// clipboardWriteText - Write text to the system clipboard
extern "C" void clipboardWriteText(const char *text) {
  if (!text)
    return;

  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:[NSString stringWithUTF8String:text]
                  forType:NSPasteboardTypeString];
  });
}

// clipboardReadImage - Read image from clipboard as PNG data
// Returns: PNG data (caller must free) and sets outSize, or NULL if no image
extern "C" const uint8_t *clipboardReadImage(size_t *outSize) {
  __block const uint8_t *result = NULL;
  __block size_t size = 0;

  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];

    // Try to read image data (supports PNG, TIFF, etc.)
    NSArray *imageTypes = @[ NSPasteboardTypePNG, NSPasteboardTypeTIFF ];
    NSString *bestType = [pasteboard availableTypeFromArray:imageTypes];

    if (bestType) {
      NSData *imageData = [pasteboard dataForType:bestType];
      if (imageData) {
        // Convert to PNG if not already
        if ([bestType isEqualToString:NSPasteboardTypePNG]) {
          size = [imageData length];
          uint8_t *buffer = (uint8_t *)malloc(size);
          memcpy(buffer, [imageData bytes], size);
          result = buffer;
        } else {
          // Convert TIFF or other formats to PNG
          NSImage *image = [[NSImage alloc] initWithData:imageData];
          if (image) {
            NSBitmapImageRep *bitmapRep = [[NSBitmapImageRep alloc]
                initWithData:[image TIFFRepresentation]];
            NSData *pngData =
                [bitmapRep representationUsingType:NSBitmapImageFileTypePNG
                                        properties:@{}];
            if (pngData) {
              size = [pngData length];
              uint8_t *buffer = (uint8_t *)malloc(size);
              memcpy(buffer, [pngData bytes], size);
              result = buffer;
            }
          }
        }
      }
    }
  });

  if (outSize)
    *outSize = size;
  return result;
}

extern "C" void clipboardFreeImage(const void* data) {
    free(const_cast<void*>(data));
}

// clipboardWriteImage - Write PNG image data to clipboard
extern "C" void clipboardWriteImage(const uint8_t *pngData, size_t size) {
  if (!pngData || size == 0)
    return;

  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];

    NSData *data = [NSData dataWithBytes:pngData length:size];
    [pasteboard setData:data forType:NSPasteboardTypePNG];
  });
}

// clipboardClear - Clear the clipboard
extern "C" void clipboardClear() {
  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
  });
}

// clipboardAvailableFormats - Get available formats in clipboard
// Returns: comma-separated list of formats (caller must free)
extern "C" const char *clipboardAvailableFormats() {
  __block const char *result = NULL;

  runOnMainThreadSyncVoid(^{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSMutableArray *formats = [NSMutableArray array];

    // Check for text
    if ([pasteboard stringForType:NSPasteboardTypeString]) {
      [formats addObject:@"text"];
    }

    // Check for image
    NSArray *imageTypes = @[ NSPasteboardTypePNG, NSPasteboardTypeTIFF ];
    if ([pasteboard availableTypeFromArray:imageTypes]) {
      [formats addObject:@"image"];
    }

    // Check for files
    if ([pasteboard availableTypeFromArray:@[ NSPasteboardTypeFileURL ]]) {
      [formats addObject:@"files"];
    }

    // Check for HTML
    if ([pasteboard availableTypeFromArray:@[ NSPasteboardTypeHTML ]]) {
      [formats addObject:@"html"];
    }

    NSString *joined = [formats componentsJoinedByString:@","];
    result = strdup([joined UTF8String]);
  });

  return result;
}

// ============================================================================
// URL Scheme / Deep Linking API
// ============================================================================

// setURLOpenHandler - Set the callback for handling URLs opened via custom URL
// schemes. Flushes any URLs that arrived before the handler was registered
// (cold-launch).
extern "C" void setURLOpenHandler(URLOpenHandler handler) {
  g_urlOpens.setHandler(handler);
}

extern "C" void setAppReopenHandler(AppReopenHandler handler) {
  g_appReopenHandler = handler;
}

// Dock setters are synchronous so their SDK action scopes are only replaced
// after AppKit has accepted the new menu. No caller-owned UTF-8 buffer escapes.
extern "C" bool setDockMenu(const char *jsonString, ZigStatusItemHandler handler) {
  if (!jsonString) return false;
  return runOnMainThreadSyncBool(^{
    NSData *data = [[NSString stringWithUTF8String:jsonString] dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return false;
    NSError *error = nil;
    id config = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (error || ![config isKindOfClass:[NSArray class]]) return false;
    StatusItemTarget *target = [[StatusItemTarget alloc] init];
    target.zigHandler = handler;
    target.trayId = 0;
    NSMenu *menu = [config count] ? createMenuFromConfig(config, target) : nil;
    electrobunSetDockMenu([NSApplication sharedApplication], menu, target);
    return true;
  });
}

extern "C" bool setDockBadge(const char *label) {
  if (!label) return false;
  return runOnMainThreadSyncBool(^{
    NSString *value = [NSString stringWithUTF8String:label];
    if (!value) return false;
    electrobunSetDockBadge([NSApplication sharedApplication], value);
    return true;
  });
}

extern "C" bool setDockProgress(double progress) {
  return runOnMainThreadSyncBool(^{
    return electrobunSetDockProgress([NSApplication sharedApplication], progress);
  });
}

extern "C" void setDockIconVisible(bool visible) {
  runOnMainThreadAsyncVoid(^{
    NSApplication *app = [NSApplication sharedApplication];
    if (visible) {
      [app setActivationPolicy:NSApplicationActivationPolicyRegular];
      [app activateIgnoringOtherApps:YES];
    } else {
      [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
  });
}

extern "C" bool isDockIconVisible() {
  __block bool isVisible = true;

  runOnMainThreadSyncVoid(^{
    NSApplication *app = [NSApplication sharedApplication];
    isVisible = [app activationPolicy] == NSApplicationActivationPolicyRegular;
  });

  return isVisible;
}

extern "C" uint32_t electrobunNativeImageDecode(const uint8_t *encoded, uint32_t length,
    uint32_t maxEdge, void *context, electrobun::macImage::Emit emit) {
  return electrobun::macImage::decode(encoded, length, maxEdge, context, emit);
}

extern "C" uint32_t electrobunNativeImageEncode(const uint8_t *rgba, uint32_t width,
    uint32_t height, uint32_t format, uint32_t quality, void *context, electrobun::macImage::Emit emit) {
  return electrobun::macImage::encode(rgba, width, height, format, quality, context, emit);
}

extern "C" uint32_t electrobunNativeSetTrayImage(void *tray, const uint8_t *rgba, uint32_t width,
    uint32_t height, uint32_t scale, uint32_t isTemplate) {
  if (g_eventLoopStopping.load()) return 6;
  return electrobun::macImage::setTray(tray, rgba, width, height, scale, isTemplate);
}

extern "C" NSStatusItem *createTray(uint32_t trayId, const char *title,
                                    const char *pathToImage, bool isTemplate,
                                    uint32_t width, uint32_t height,
                                    ZigStatusItemHandler zigTrayItemHandler) {

  __block NSStatusItem *trayPtr;

  runOnMainThreadSyncVoid(^{
    NSString *pathToImageString =
        [NSString stringWithUTF8String:pathToImage ?: ""];
    NSString *titleString = [NSString stringWithUTF8String:title ?: ""];
    NSStatusItem *statusItem = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSVariableStatusItemLength];
    if (pathToImageString.length > 0) {
      // AppKit calculates the variable status item width when the image
      // is assigned. Give it the point size before it sees the source PNG.
      NSImage *image = [[NSImage alloc] initWithContentsOfFile:pathToImageString];
      [image setTemplate:isTemplate];
      image.size = NSMakeSize(width, height);
      statusItem.button.image = image;
    }

    if (titleString.length > 0) {
      statusItem.button.title = titleString;
    }

    EBTrayTarget *target = [EBTrayTarget new];
    target.item = statusItem;
    target.legacy = zigTrayItemHandler;
    target.trayId = trayId;
    target.roles = getMenuRoleToSelectorMap();
    objc_setAssociatedObject(statusItem, &trayTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [target configure];

    electrobun::macImage::traySizes()[(__bridge void *)statusItem] = NSMakeSize(width, height);
    retainObjCObject(statusItem);

    trayPtr = statusItem;
  });

  return trayPtr;
}

extern "C" void setTrayTitle(NSStatusItem *statusItem, const char *title) {
  if (statusItem) {
    NSString *titleString = [NSString stringWithUTF8String:title ?: ""];
    runOnMainThreadAsyncVoid(^{
      statusItem.button.title = titleString;
    });
  }
}

extern "C" void setTrayImage(NSStatusItem *statusItem, const char *image) {
  if (statusItem) {
    NSString *imgPath = [NSString stringWithUTF8String:image ?: ""];
    runOnMainThreadAsyncVoid(^{
      NSImage *replacement = [[NSImage alloc] initWithContentsOfFile:imgPath];
      NSImage *previous = statusItem.button.image;
      if (previous && replacement) {
        replacement.size = previous.size;
        [replacement setTemplate:previous.isTemplate];
      }
      if (replacement) statusItem.button.image = replacement;
    });
  }
}

extern "C" void setTrayMenuFromJSON(NSStatusItem *statusItem,
                                    const char *jsonString) {
  if (!statusItem || !jsonString) return;
  NSData *data = [NSData dataWithBytes:jsonString length:strlen(jsonString)];
  runOnMainThreadAsyncVoid(^{
    [macTrayTarget(statusItem) replace:data live:NO];
  });
}

extern "C" void setTrayMenu(NSStatusItem *statusItem, const char *menuConfig) {
  if (statusItem) {
    setTrayMenuFromJSON(statusItem, menuConfig);
  }
}

extern "C" void removeTray(NSStatusItem *statusItem) {
  if (statusItem) {
    runOnMainThreadAsyncVoid(^{
      EBTrayTarget *target = macTrayTarget(statusItem);
      target.item = nil;
      if (target.tracking) [target.menu cancelTracking];
      objc_setAssociatedObject(statusItem, &trayTargetKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      electrobun::macImage::traySizes().erase((__bridge void *)statusItem);
      [[NSStatusBar systemStatusBar] removeStatusItem:statusItem];
      releaseObjCObject(statusItem);
    });
  }
}

extern "C" const char *getTrayBounds(NSStatusItem *statusItem) {
  if (!statusItem) {
    return strdup("{\"x\":0,\"y\":0,\"width\":0,\"height\":0}");
  }

  __block NSString *json = nil;

  runOnMainThreadSyncVoid(^{
    NSStatusBarButton *button = statusItem.button;
    if (!button || !button.window) {
      json = @"{\"x\":0,\"y\":0,\"width\":0,\"height\":0}";
      return;
    }

    NSRect frameInWindow = button.frame;
    NSRect frameOnScreen = [button.window convertRectToScreen:frameInWindow];
    json =
        [NSString stringWithFormat:
                      @"{\"x\":%.0f,\"y\":%.0f,\"width\":%.0f,\"height\":%.0f}",
                      frameOnScreen.origin.x, frameOnScreen.origin.y,
                      frameOnScreen.size.width, frameOnScreen.size.height];
  });

  return strdup([json UTF8String]);
}

extern "C" void setApplicationMenu(const char *jsonString,
                                   ZigStatusItemHandler zigTrayItemHandler) {
  // Copy the string before dispatch_async since the JS-side buffer may be GC'd
  char *jsonCopy = strdup(jsonString);
  runOnMainThreadAsyncVoid(^{
    NSData *jsonData = [NSData dataWithBytes:jsonCopy length:strlen(jsonCopy)];
    NSError *error;
    NSArray *menuArray = [NSJSONSerialization JSONObjectWithData:jsonData
                                                         options:0
                                                           error:&error];
    free(jsonCopy);
    if (error) {
      NSLog(@"Failed to parse JSON: %@", error);
      return;
    }
    StatusItemTarget *target = [[StatusItemTarget alloc] init];
    target.zigHandler = zigTrayItemHandler;
    target.trayId = 0;
    NSMenu *menu = createMenuFromConfig(menuArray, target);
    objc_setAssociatedObject(NSApp, "AppMenuTarget", target,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSApp setMainMenu:menu];
  });
}

extern "C" void showContextMenu(const char *jsonString,
                                ZigStatusItemHandler contextMenuHandler) {
  // Copy the string before dispatch_async since the JS-side buffer may be GC'd
  char *jsonCopy = strdup(jsonString);
  runOnMainThreadAsyncVoid(^{
    NSData *jsonData = [NSData dataWithBytes:jsonCopy length:strlen(jsonCopy)];
    NSError *error;
    NSArray *menuArray = [NSJSONSerialization JSONObjectWithData:jsonData
                                                         options:0
                                                           error:&error];
    free(jsonCopy);
    if (error) {
      NSLog(@"Failed to parse JSON: %@", error);
      return;
    }
    StatusItemTarget *target = [[StatusItemTarget alloc] init];
    target.zigHandler = contextMenuHandler;
    target.trayId = 0;
    NSMenu *menu = createMenuFromConfig(menuArray, target);
    objc_setAssociatedObject(menu, "ContextMenuTarget", target,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSPoint mouseLocation = [NSEvent mouseLocation];
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp
                                        location:mouseLocation
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                     eventNumber:0
                                      clickCount:1
                                        pressure:1];
    [menu popUpMenuPositioningItem:nil atLocation:mouseLocation inView:nil];
    objc_setAssociatedObject(NSApp, "ContextMenu", target,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  });
}

extern "C" void getWebviewSnapshot(uint32_t hostId, uint32_t webviewId,
                                   WKWebView *webView,
                                   zigSnapshotCallback callback) {
  WKSnapshotConfiguration *snapshotConfig =
      [[WKSnapshotConfiguration alloc] init];
  [webView
      takeSnapshotWithConfiguration:snapshotConfig
                  completionHandler:^(NSImage *snapshotImage, NSError *error) {
                    if (error) {
                      NSLog(@"Error capturing snapshot: %@", error);
                      return;
                    }
                    NSBitmapImageRep *imgRep = [[NSBitmapImageRep alloc]
                        initWithData:[snapshotImage TIFFRepresentation]];
                    NSData *pngData =
                        [imgRep representationUsingType:NSBitmapImageFileTypePNG
                                             properties:@{}];
                    NSString *base64String =
                        [pngData base64EncodedStringWithOptions:0];
                    NSString *dataUrl =
                        [NSString stringWithFormat:@"data:image/png;base64,%@",
                                                   base64String];
                    if (callback) {
                      callback(hostId, webviewId, [dataUrl UTF8String]);
                    }
                  }];
}

extern "C" void setJSUtils(GetMimeType getMimeType,
                           GetHTMLForWebviewSync getHTMLForWebviewSync) {
  // NO-OP: jsUtils callbacks are deprecated, now using map-based approach
  // The function is kept for compatibility but does nothing

  // create a dispatch queue on the current thread (worker thread) that
  // can later be called from main
  dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_DEFAULT, 0);
  jsWorkerQueue = dispatch_queue_create("com.electrobun.jsworker", attr);
}

extern "C" void setWebviewHTMLContent(uint32_t webviewId,
                                      const char *htmlContent) {
  if (!webviewHTMLReady.load()) return;
  // Match Foundation's handling of a leading BOM and malformed UTF-8.
  NSString *html = htmlContent ? [[NSString alloc] initWithUTF8String:htmlContent] : nil;
  webviewHTML.set(webviewId, html.UTF8String);
}

extern "C" const char *getWebviewHTMLContent(uint32_t webviewId) {
  return webviewHTMLReady.load() ? webviewHTML.copyForFFI(webviewId) : nullptr;
}

/*
 * =============================================================================
 * GLOBAL KEYBOARD SHORTCUTS
 * =============================================================================
 */

using GlobalShortcutCallback = electrobun::MacGlobalShortcuts::Callback;
static electrobun::MacGlobalShortcuts g_globalShortcuts;

extern "C" void setGlobalShortcutCallback(GlobalShortcutCallback callback) {
  g_globalShortcuts.setCallback(callback);
}

extern "C" BOOL registerGlobalShortcut(const char *accelerator) {
  return g_globalShortcuts.registerAccelerator(accelerator);
}

extern "C" BOOL unregisterGlobalShortcut(const char *accelerator) {
  return g_globalShortcuts.unregisterAccelerator(accelerator);
}

extern "C" void unregisterAllGlobalShortcuts(void) {
  g_globalShortcuts.clear();
}

extern "C" BOOL isGlobalShortcutRegistered(const char *accelerator) {
  return g_globalShortcuts.isRegistered(accelerator);
}

/*
 * =============================================================================
 * SCREEN API
 * =============================================================================
 */

extern "C" const char *getAllDisplays(void) {
  return electrobun::copyMacOSDisplaysJSON(false);
}

extern "C" const char *getPrimaryDisplay(void) {
  return electrobun::copyMacOSDisplaysJSON(true);
}

extern "C" void freeDisplayJSON(const char *json) {
  electrobun::freeMacOSDisplayJSON(json);
}

extern "C" uint32_t getPowerState(uint32_t *available, uint32_t *flags, uint32_t *percent) {
  return g_powerChanges.get(available, flags, percent);
}

extern "C" uint32_t setPowerEventHandler(electrobun::MacPowerChanges::Handler handler) {
  return g_powerChanges.set(handler);
}

extern "C" uint32_t acquireSleepInhibitor(uint32_t kind, const char *reason, uint64_t *token) {
  if (g_eventLoopStopping.load()) return 9;
  return g_sleepAssertions.acquire(kind, reason, token);
}

extern "C" uint32_t releaseSleepInhibitor(uint64_t token) {
  return g_sleepAssertions.drop(token);
}

extern "C" uint32_t getSystemAppearance(uint32_t *available, uint32_t *flags, uint32_t *accentRGBA) {
  return g_appearanceChanges.get(available, flags, accentRGBA);
}

extern "C" uint32_t setSystemAppearanceChangeHandler(electrobun::MacAppearanceChanges::Handler handler) {
  return g_appearanceChanges.set(handler);
}

extern "C" uint32_t setDisplayChangeHandler(electrobun::MacDisplayChanges::Wake handler) {
  if (g_eventLoopStopping.load()) return handler ? 9 : 0;
  __block uint32_t result = 0;
  electrobun::runMacOSMainThread(^{
    if (g_eventLoopStopping.load()) {
      if (handler) result = 9;
      return;
    }
    g_displayChanges.set(handler);
  });
  return result;
}

extern "C" const char *getCursorScreenPoint(void) {
  static thread_local std::string resultStorage;
  resultStorage = [electrobun::macOSCursorPointJSON() UTF8String];
  return resultStorage.c_str();
}

// Capture a logical-point screen region as tightly packed, top-to-bottom RGBA.
//
// Screen's public coordinates use the same top-left global coordinate space as
// CoreGraphics' window-server APIs (getCursorScreenPoint performs the Cocoa
// bottom-left -> CoreGraphics top-left conversion above). Nominal resolution is
// intentional: unlike a best-resolution capture, it produces one pixel for
// each requested logical screen point even on Retina displays and across a
// mixed-scale multi-display desktop.
extern "C" bool captureScreenRegion(double x, double y, uint32_t width,
                                    uint32_t height, uint8_t *out_rgba,
                                    uint64_t out_len) {
  if (!out_rgba || width == 0 || height == 0 || !std::isfinite(x) ||
      !std::isfinite(y)) {
    return false;
  }

  const uint64_t width64 = (uint64_t)width;
  const uint64_t height64 = (uint64_t)height;
  const uint64_t maxLength = std::numeric_limits<uint64_t>::max();
  if (height64 > maxLength / width64 || width64 * height64 > maxLength / 4) {
    return false;
  }

  const uint64_t expectedLength = width64 * height64 * 4;
  if (out_len != expectedLength) {
    return false;
  }

  const double maxX = x + (double)width;
  const double maxY = y + (double)height;
  if (!std::isfinite(maxX) || !std::isfinite(maxY)) {
    return false;
  }

  // Do not return a misleading wallpaper-only/blank capture when TCC has
  // denied Screen Recording access.
  if (!CGPreflightScreenCaptureAccess()) {
    return false;
  }

  @autoreleasepool {
    const CGRect screenBounds =
        CGRectMake((CGFloat)x, (CGFloat)y, (CGFloat)width, (CGFloat)height);
    const CGWindowImageOption imageOptions =
        (CGWindowImageOption)(kCGWindowImageNominalResolution |
                              kCGWindowImageShouldBeOpaque);
    CGImageRef image =
        CGWindowListCreateImage(screenBounds, kCGWindowListOptionOnScreenOnly,
                                kCGNullWindowID, imageOptions);
    if (!image) {
      return false;
    }

    // Nominal-resolution capture is the contract that makes the result one
    // sample per logical coordinate. Refuse an unexpected result instead of
    // silently stretching or cropping it into the caller's buffer.
    if (CGImageGetWidth(image) != (size_t)width ||
        CGImageGetHeight(image) != (size_t)height) {
      CGImageRelease(image);
      return false;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!colorSpace) {
      CGImageRelease(image);
      return false;
    }

    const size_t bytesPerRow = (size_t)width * 4;
    const CGBitmapInfo bitmapInfo =
        (CGBitmapInfo)(kCGBitmapByteOrder32Big |
                       kCGImageAlphaPremultipliedLast);
    CGContextRef context =
        CGBitmapContextCreate(out_rgba, (size_t)width, (size_t)height, 8,
                              bytesPerRow, colorSpace, bitmapInfo);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
      CGImageRelease(image);
      return false;
    }

    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);

    // Bitmap-context row zero is the lower edge in Quartz coordinates,
    // while this ABI promises row zero is the top edge of the screen.
    CGContextTranslateCTM(context, 0, (CGFloat)height);
    CGContextScaleCTM(context, 1, -1);
    CGContextDrawImage(
        context, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);

    CGContextRelease(context);
    CGImageRelease(image);

    // The capture requests an opaque image, and the public ABI requires an
    // opaque result. Make alpha deterministic without touching RGB.
    for (uint64_t offset = 3; offset < expectedLength; offset += 4) {
      out_rgba[offset] = 0xff;
    }
    return true;
  }
}

extern "C" uint64_t getMouseButtons(void) {
  __block uint64_t buttons = 0;
  electrobun::runMacOSMainThread(^{ buttons = (uint64_t)[NSEvent pressedMouseButtons]; });
  return buttons;
}

/*
 * =============================================================================
 * COOKIE MANAGEMENT API
 * =============================================================================
 */

// Helper to convert NSHTTPCookie to NSDictionary for JSON serialization
static NSDictionary *cookieToDictionary(NSHTTPCookie *cookie) {
  NSMutableDictionary *dict = [NSMutableDictionary dictionary];
  dict[@"name"] = cookie.name ?: @"";
  dict[@"value"] = cookie.value ?: @"";
  dict[@"domain"] = cookie.domain ?: @"";
  dict[@"path"] = cookie.path ?: @"/";
  dict[@"secure"] = @(cookie.secure);
  dict[@"httpOnly"] = @(cookie.HTTPOnly);
  if (cookie.expiresDate) {
    dict[@"expirationDate"] = @([cookie.expiresDate timeIntervalSince1970]);
  }
  dict[@"sameSite"] = electrobunCookieSameSite(cookie);
  return dict;
}

extern "C" uint32_t installSessionNetwork(const char *partition, const char *proxy,
    const ElectrobunNetworkRule *, uint32_t count, uint32_t, ElectrobunNetworkHit) {
  if (g_eventLoopStopping.load()) return 9;
  return electrobun::macOSInstallSessionNetwork(partition, proxy, count);
}

// Get cookies for a partition (WKWebView)
// filterJson: {"url": "https://example.com"} or {"domain": ".example.com"} or
// {} for all Returns JSON array of cookies
extern "C" const char *sessionGetCookies(const char *partitionIdentifier,
                                         const char *filterJson) {
  // Copy strings for use in block
  NSString *partitionStr =
      partitionIdentifier ? [NSString stringWithUTF8String:partitionIdentifier]
                          : @"";
  NSString *filterStr =
      filterJson ? [NSString stringWithUTF8String:filterJson] : @"{}";

  // A late callback must never free or modify the buffer handed to the
  // caller. Keep completion state owned by the block until it signals.
  __block NSString *result = nil;
  const bool completed = waitForMainThreadAsyncCompletion(
      5 * NSEC_PER_SEC, ^(dispatch_semaphore_t completionSemaphore) {
        @autoreleasepool {
          NSData *filterData =
              [filterStr dataUsingEncoding:NSUTF8StringEncoding];
          NSError *parseError = nil;
          NSDictionary *filter =
              [NSJSONSerialization JSONObjectWithData:filterData
                                              options:0
                                                error:&parseError];
          if (parseError) {
            filter = @{};
          }

          NSString *filterUrl = filter[@"url"];
          NSString *filterDomain = filter[@"domain"];

          WKWebsiteDataStore *dataStore =
              createDataStoreForPartition([partitionStr UTF8String]);
          WKHTTPCookieStore *cookieStore = dataStore.httpCookieStore;

          [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            NSMutableArray *matchingCookies = [NSMutableArray array];

            for (NSHTTPCookie *cookie in cookies) {
              BOOL matches = YES;

              if (filterUrl) {
                NSURL *url = [NSURL URLWithString:filterUrl];
                NSString *host = url.host;
                NSString *cookieDomain = cookie.domain;
                if ([cookieDomain hasPrefix:@"."]) {
                  matches = [host hasSuffix:cookieDomain] ||
                            [host isEqualToString:[cookieDomain
                                                      substringFromIndex:1]];
                } else {
                  matches = [host isEqualToString:cookieDomain];
                }
                if (matches && cookie.path && url.path) {
                  matches = [url.path hasPrefix:cookie.path];
                }
              } else if (filterDomain) {
                NSString *cookieDomain = cookie.domain;
                if ([filterDomain hasPrefix:@"."]) {
                  matches = [cookieDomain isEqualToString:filterDomain] ||
                            [cookieDomain hasSuffix:filterDomain];
                } else {
                  matches = [cookieDomain isEqualToString:filterDomain] ||
                            [cookieDomain
                                isEqualToString:[@"." stringByAppendingString:
                                                          filterDomain]];
                }
              }

              if (matches) {
                [matchingCookies addObject:cookieToDictionary(cookie)];
              }
            }

            NSError *error = nil;
            NSData *jsonData =
                [NSJSONSerialization dataWithJSONObject:matchingCookies
                                                options:0
                                                  error:&error];
            if (!error) {
              result =
                  [[NSString alloc] initWithData:jsonData
                                        encoding:NSUTF8StringEncoding];
            }

            dispatch_semaphore_signal(completionSemaphore);
          }];
        }
      });
  return completed && result ? strdup(result.UTF8String) : nullptr;
}

// Set a cookie for a partition (WKWebView)
// cookieJson:
// {"url":"https://example.com","name":"token","value":"abc","domain":".example.com","path":"/","secure":true,"httpOnly":true,"expirationDate":1234567890,"sameSite":"Lax"}
extern "C" bool sessionSetCookie(const char *partitionIdentifier,
                                 const char *cookieJson) {
  // Copy strings for use in block
  NSString *partitionStr =
      partitionIdentifier ? [NSString stringWithUTF8String:partitionIdentifier]
                          : @"";
  NSString *jsonStr =
      cookieJson ? [NSString stringWithUTF8String:cookieJson] : @"{}";

  // Parse cookie JSON first (can be done off main thread)
  NSData *jsonData = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
  NSError *parseError = nil;
  NSDictionary *cookieDict =
      [NSJSONSerialization JSONObjectWithData:jsonData
                                      options:0
                                        error:&parseError];
  NSHTTPCookie *cookie = parseError ? nil : electrobunCookieFromDictionary(cookieDict);
  if (!cookie) {
    NSLog(@"[Cookie] Invalid cookie properties");
    return false;
  }

  __block bool success = false;
  waitForMainThreadAsyncCompletion(
      5 * NSEC_PER_SEC, ^(dispatch_semaphore_t completionSemaphore) {
        @autoreleasepool {
          WKWebsiteDataStore *dataStore =
              createDataStoreForPartition([partitionStr UTF8String]);
          WKHTTPCookieStore *cookieStore = dataStore.httpCookieStore;

          [cookieStore setCookie:cookie
               completionHandler:^{
                 success = true;
                 dispatch_semaphore_signal(completionSemaphore);
               }];
        }
      });
  return success;
}

// Remove a specific cookie for a partition (WKWebView)
extern "C" bool sessionRemoveCookie(const char *partitionIdentifier,
                                    const char *urlStr,
                                    const char *cookieName) {
  if (!urlStr || !cookieName) {
    return false;
  }

  NSString *partitionStr =
      partitionIdentifier ? [NSString stringWithUTF8String:partitionIdentifier]
                          : @"";
  NSString *url = [NSString stringWithUTF8String:urlStr];
  NSString *name = [NSString stringWithUTF8String:cookieName];
  NSURL *nsUrl = [NSURL URLWithString:url];
  if (!nsUrl) {
    return false;
  }

  __block bool found = false;
  waitForMainThreadAsyncCompletion(
      5 * NSEC_PER_SEC, ^(dispatch_semaphore_t completionSemaphore) {
        @autoreleasepool {
          WKWebsiteDataStore *dataStore =
              createDataStoreForPartition([partitionStr UTF8String]);
          WKHTTPCookieStore *cookieStore = dataStore.httpCookieStore;

          [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            for (NSHTTPCookie *cookie in cookies) {
              if ([cookie.name isEqualToString:name]) {
                NSString *host = nsUrl.host;
                NSString *cookieDomain = cookie.domain;
                BOOL domainMatches = NO;
                if ([cookieDomain hasPrefix:@"."]) {
                  domainMatches =
                      [host hasSuffix:cookieDomain] ||
                      [host
                          isEqualToString:[cookieDomain substringFromIndex:1]];
                } else {
                  domainMatches = [host isEqualToString:cookieDomain];
                }

                if (domainMatches) {
                  [cookieStore deleteCookie:cookie
                          completionHandler:^{
                            found = true;
                            dispatch_semaphore_signal(completionSemaphore);
                          }];
                  return;
                }
              }
            }
            dispatch_semaphore_signal(completionSemaphore);
          }];
        }
      });

  return found;
}

// Remove all cookies for a partition (WKWebView)
extern "C" void sessionClearCookies(const char *partitionIdentifier) {
  NSString *partitionStr =
      partitionIdentifier ? [NSString stringWithUTF8String:partitionIdentifier]
                          : @"";

  waitForMainThreadAsyncCompletion(
      5 * NSEC_PER_SEC, ^(dispatch_semaphore_t completionSemaphore) {
        @autoreleasepool {
          WKWebsiteDataStore *dataStore =
              createDataStoreForPartition([partitionStr UTF8String]);

          NSSet *dataTypes = [NSSet setWithObject:WKWebsiteDataTypeCookies];
          NSDate *dateFrom = [NSDate dateWithTimeIntervalSince1970:0];

          [dataStore removeDataOfTypes:dataTypes
                         modifiedSince:dateFrom
                     completionHandler:^{
                       dispatch_semaphore_signal(completionSemaphore);
                     }];
        }
      });
}

// Clear all storage data for a partition (WKWebView)
// storageTypesJson: ["cookies", "localStorage", "sessionStorage", "indexedDB",
// "cache"] or null for all
extern "C" void sessionClearStorageData(const char *partitionIdentifier,
                                        const char *storageTypesJson) {
  NSString *partitionStr =
      partitionIdentifier ? [NSString stringWithUTF8String:partitionIdentifier]
                          : @"";
  NSString *typesStr =
      storageTypesJson ? [NSString stringWithUTF8String:storageTypesJson] : @"";

  waitForMainThreadAsyncCompletion(
      10 * NSEC_PER_SEC, ^(dispatch_semaphore_t completionSemaphore) {
        @autoreleasepool {
          WKWebsiteDataStore *dataStore =
              createDataStoreForPartition([partitionStr UTF8String]);

          NSMutableSet *dataTypes = [NSMutableSet set];

          if (typesStr.length > 0) {
            NSData *jsonData =
                [typesStr dataUsingEncoding:NSUTF8StringEncoding];
            NSArray *types = [NSJSONSerialization JSONObjectWithData:jsonData
                                                             options:0
                                                               error:nil];

            for (NSString *type in types) {
              if ([type isEqualToString:@"all"]) {
                [dataTypes unionSet:[WKWebsiteDataStore allWebsiteDataTypes]];
              } else if ([type isEqualToString:@"cookies"]) {
                [dataTypes addObject:WKWebsiteDataTypeCookies];
              } else if ([type isEqualToString:@"localStorage"]) {
                [dataTypes addObject:WKWebsiteDataTypeLocalStorage];
              } else if ([type isEqualToString:@"sessionStorage"]) {
                [dataTypes addObject:WKWebsiteDataTypeSessionStorage];
              } else if ([type isEqualToString:@"indexedDB"]) {
                [dataTypes addObject:WKWebsiteDataTypeIndexedDBDatabases];
              } else if ([type isEqualToString:@"cache"]) {
                [dataTypes addObject:WKWebsiteDataTypeDiskCache];
                [dataTypes addObject:WKWebsiteDataTypeMemoryCache];
              } else if ([type isEqualToString:@"serviceWorkers"]) {
                [dataTypes
                    addObject:WKWebsiteDataTypeServiceWorkerRegistrations];
              }
            }
          } else {
            dataTypes = [NSMutableSet
                setWithSet:[WKWebsiteDataStore allWebsiteDataTypes]];
          }

          if (dataTypes.count == 0) {
            dispatch_semaphore_signal(completionSemaphore);
            return;
          }

          NSDate *dateFrom = [NSDate dateWithTimeIntervalSince1970:0];

          [dataStore removeDataOfTypes:dataTypes
                         modifiedSince:dateFrom
                     completionHandler:^{
                       dispatch_semaphore_signal(completionSemaphore);
                     }];
        }
      });
}

// Window icon - Linux only, no-op for macOS (macOS uses app bundle icon)
extern "C" void setWindowIcon(void *window, const char *iconPath) {
  // Not supported on macOS - macOS windows use the app bundle icon
}

extern "C" void setWindowVisibleOnAllWorkspaces(NSWindow *window,
                                                bool visible) {
  runOnMainThreadSyncVoid(^{
    NSWindowCollectionBehavior behavior = [window collectionBehavior];
    if (visible) {
      behavior |= NSWindowCollectionBehaviorCanJoinAllSpaces;
    } else {
      behavior &= ~NSWindowCollectionBehaviorCanJoinAllSpaces;
    }
    [window setCollectionBehavior:behavior];
  });
}

extern "C" bool isWindowVisibleOnAllWorkspaces(NSWindow *window) {
  __block bool result = false;
  runOnMainThreadSyncVoid(^{
    result = ([window collectionBehavior] &
              NSWindowCollectionBehaviorCanJoinAllSpaces) != 0;
  });
  return result;
}
