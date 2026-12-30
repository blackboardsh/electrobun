#include "window_input.h"
#include <cstdio>
#include <functional>

static int failures = 0;
#define CHECK(condition, message) do { \
  if (!(condition)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (false)

@interface WindowInputProbe : ElectrobunInputWindow
@property(nonatomic, strong) NSEvent *dragEvent;
@property(nonatomic, assign) NSUInteger dragCount;
@property(nonatomic, assign) NSUInteger doubleClickCount;
@property(nonatomic, assign) NSUInteger zoomCount;
@property(nonatomic, assign) NSUInteger fillCount;
@property(nonatomic, assign) NSUInteger minimizeCount;
@property(nonatomic, assign) BOOL primaryPressed;
@end

@implementation WindowInputProbe
- (void)performWindowDragWithEvent:(NSEvent *)event {
  self.dragEvent = event;
  ++self.dragCount;
}
- (void)electrobunPerformTitlebarDoubleClick { ++self.doubleClickCount; }
- (void)performZoom:(id)sender { (void)sender; ++self.zoomCount; }
- (void)performMiniaturize:(id)sender { (void)sender; ++self.minimizeCount; }
- (void)_zoomFill:(id)sender { (void)sender; ++self.fillCount; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (BOOL)electrobunHasPressedMouseButton { return self.primaryPressed; }
@end

@interface FirstClickProbe : NSObject <WKScriptMessageHandler>
@property(nonatomic, assign) NSUInteger downCount;
@property(nonatomic, assign) BOOL ready;
@property(nonatomic, assign) BOOL readyForDrag;
@property(nonatomic, strong) WindowInputProbe *window;
@end
@implementation FirstClickProbe
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
  (void)controller;
  if ([message.body isEqual:@"ready"]) self.ready = YES;
  if ([message.body isEqual:@"down"]) ++self.downCount;
  if ([message.body isKindOfClass:[NSDictionary class]]) {
    double timestamp = [message.body[@"timestamp"] doubleValue];
    uint32_t count = [message.body[@"clickCount"] unsignedIntValue];
    std::printf("WebKit/native mouse clock delta: %.3f ms\n",
                timestamp - self.window.electrobunMouseDownTimestamp);
    [self.window electrobunBeginWindowMoveWithTimestamp:timestamp clickCount:count];
  }
}
@end

static bool waitUntil(const std::function<bool()> &ready, double timeout = 5) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
  while (!ready() && deadline.timeIntervalSinceNow > 0) {
    NSEvent *event;
    while ((event = [NSApp nextEventMatchingMask:NSEventMaskAny
      untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES]))
      [NSApp sendEvent:event];
    [NSApp updateWindows];
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
      beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  return ready();
}

static bool waitForStableFrame(NSWindow *window) {
  NSRect previous = window.frame;
  double changed = NSProcessInfo.processInfo.systemUptime;
  return waitUntil([&] {
    NSRect current = window.frame;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!NSEqualRects(previous, current)) {
      previous = current;
      changed = now;
    }
    // Fill can reach its final frame well before AppKit completes tiling.
    // Dispatching Return to Previous Size during live resize can be ignored.
    return !window.inLiveResize && now - changed >= 0.25;
  });
}

static bool samePixelFrame(NSRect left, NSRect right) {
  // WindowServer tiling can round a restored frame outward by one display
  // point, including the nonclient border; exact NSRect equality is too strict.
  return std::abs(left.origin.x - right.origin.x) <= 1.0 &&
    std::abs(left.origin.y - right.origin.y) <= 1.0 &&
    std::abs(left.size.width - right.size.width) <= 1.0 &&
    std::abs(left.size.height - right.size.height) <= 1.0;
}

static NSDictionary *frameDiagnostic(NSRect frame) {
  return @{ @"x": @(frame.origin.x), @"y": @(frame.origin.y),
    @"width": @(frame.size.width), @"height": @(frame.size.height) };
}

static NSDictionary *windowDiagnostic(NSWindow *window, NSString *phase, double started) {
  NSScreen *screen = window.screen;
  return @{ @"phase": phase,
    @"elapsedMs": @((NSProcessInfo.processInfo.systemUptime - started) * 1000),
    @"frame": frameDiagnostic(window.frame),
    @"screenPresent": @(screen != nil),
    @"screenNumber": screen.deviceDescription[@"NSScreenNumber"] ?: NSNull.null,
    @"displayFrame": frameDiagnostic(screen ? screen.frame : NSZeroRect),
    @"workArea": frameDiagnostic(screen ? screen.visibleFrame : NSZeroRect),
    @"displayScale": @(screen.backingScaleFactor),
    @"windowScale": @(window.backingScaleFactor),
    @"key": @(window.keyWindow), @"main": @(window.mainWindow),
    @"active": @(NSApp.active), @"visible": @(window.visible),
    @"zoomed": @(window.zoomed), @"miniaturized": @(window.miniaturized),
    @"inLiveResize": @(window.inLiveResize) };
}

// Buffer observations without doing I/O during native tiling transitions. This
// observes the existing one-Fill/one-restore sequence; it does not drive it.
class WindowGeometryDiagnostics {
  NSWindow *__strong window;
  NSMutableArray *__strong stages;
  NSMutableArray *__strong events;
  NSMutableArray *__strong observers;
  double started;
  NSUInteger eventCount = 0;
  static constexpr NSUInteger eventLimit = 64;

public:
  explicit WindowGeometryDiagnostics(NSWindow *observed)
    : window(observed), stages([NSMutableArray array]), events([NSMutableArray array]),
      observers([NSMutableArray array]), started(NSProcessInfo.processInfo.systemUptime) {
    for (NSString *name in @[NSWindowDidMoveNotification, NSWindowDidResizeNotification,
      NSWindowWillStartLiveResizeNotification, NSWindowDidEndLiveResizeNotification,
      NSWindowDidChangeScreenNotification, NSWindowDidChangeBackingPropertiesNotification,
      NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification]) {
      id observer = [NSNotificationCenter.defaultCenter addObserverForName:name object:window
        queue:nil usingBlock:^(NSNotification *notification) {
          ++eventCount;
          if (events.count < eventLimit)
            [events addObject:windowDiagnostic(window, notification.name, started)];
        }];
      [observers addObject:observer];
    }
  }

  ~WindowGeometryDiagnostics() {
    for (id observer in observers)
      [NSNotificationCenter.defaultCenter removeObserver:observer];
  }

  void record(NSString *phase) {
    [stages addObject:windowDiagnostic(window, phase, started)];
  }

  void report() {
    NSDictionary *report = @{ @"stages": stages, @"events": events,
      @"eventCount": @(eventCount), @"eventLimit": @(eventLimit),
      @"droppedEvents": @(eventCount - events.count) };
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:0 error:nil];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    std::fprintf(stderr, "OBSERVE: native Fill/restore %s\n", json.UTF8String ?: "diagnostic serialization failed");
  }
};

static NSEvent *mouse(NSWindow *window, NSEventType type, NSInteger clicks = 1,
                     NSPoint point = NSMakePoint(50, 50),
                     NSEventModifierFlags flags = 0, double age = 0) {
  return [NSEvent mouseEventWithType:type location:point modifierFlags:flags
    timestamp:NSProcessInfo.processInfo.systemUptime - age
    windowNumber:window.windowNumber context:nil eventNumber:7
    clickCount:clicks pressure:type == NSEventTypeLeftMouseUp ? 0 : 1];
}

static WindowInputProbe *makeProbe() {
  WindowInputProbe *window = [[WindowInputProbe alloc]
    initWithContentRect:NSMakeRect(100, 100, 400, 260)
    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable |
      NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskClosable
    backing:NSBackingStoreBuffered defer:NO];
  window.releasedWhenClosed = NO;
  window.primaryPressed = YES;
  return window;
}

static void checkDragAndDoubleClick() {
  WindowInputProbe *window = makeProbe();
  WindowInputProbe *other = makeProbe();
  NSEvent *down = mouse(window, NSEventTypeLeftMouseDown);
  [window electrobunRecordMouseEvent:down];
  [window electrobunBeginWindowMove];
  CHECK(window.dragCount == 1 && window.dragEvent == down,
    "DOM drag must hand the exact original mouse-down event to AppKit");
  [window electrobunBeginWindowMove];
  CHECK(window.dragCount == 1, "duplicate bridge requests must not restart a drag");

  [window electrobunRecordMouseEvent:mouse(other, NSEventTypeLeftMouseDown)];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeRightMouseDown)];
  [window electrobunBeginWindowMove];
  CHECK(window.dragCount == 1, "other windows and right clicks must not start a drag");

  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown)];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseUp)];
  [window electrobunBeginWindowMove];
  CHECK(window.dragCount == 1, "an already released single click must not start a late drag");
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown, 1,
    NSMakePoint(50, 50), NSEventModifierFlagControl)];
  [window electrobunBeginWindowMove];
  CHECK(window.dragCount == 1, "Control-click must retain the context-menu gesture");

  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown, 1,
    NSMakePoint(50, 50), 0, 0.2)];
  double oldTimestamp = window.electrobunMouseDownTimestamp;
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown)];
  [window electrobunBeginWindowMoveWithTimestamp:oldTimestamp clickCount:1];
  CHECK(window.dragCount == 1, "delayed request for an older down must not bind to a newer click");
  window.primaryPressed = NO;
  [window electrobunBeginWindowMoveWithTimestamp:window.electrobunMouseDownTimestamp clickCount:1];
  CHECK(window.dragCount == 1, "missed mouse-up must not start dragging after the physical button is up");
  window.primaryPressed = YES;

  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown, 2)];
  [window electrobunBeginWindowMove];
  CHECK(window.doubleClickCount == 0, "double-click titlebar action must wait for release");
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseUp, 2)];
  CHECK(window.doubleClickCount == 1, "double-click release must invoke the native titlebar action");
  [window electrobunBeginWindowMove];
  CHECK(window.doubleClickCount == 1, "double-click must be consumed exactly once");

  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown, 2)];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseUp, 2)];
  [window electrobunBeginWindowMove];
  CHECK(window.doubleClickCount == 2, "quick double-click must survive asynchronous bridge delivery");
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDown, 2,
    NSMakePoint(50, 50), 0, 10)];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseUp, 2)];
  [window electrobunBeginWindowMove];
  CHECK(window.doubleClickCount == 2, "stale double-click must not resize the window");

  down = mouse(window, NSEventTypeLeftMouseDown, 2);
  [window electrobunRecordMouseEvent:down];
  [window electrobunBeginWindowMove];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseDragged, 2,
    NSMakePoint(80, 80))];
  [window electrobunRecordMouseEvent:mouse(window, NSEventTypeLeftMouseUp, 2)];
  CHECK(window.dragCount == 2 && window.dragEvent == down && window.doubleClickCount == 2,
    "dragging the second press must drag natively instead of double-click resizing");

  electrobun::performTitlebarDoubleClick(window, @"Maximize");
  electrobun::performTitlebarDoubleClick(window, nil);
  electrobun::performTitlebarDoubleClick(window, @"Fill");
  electrobun::performTitlebarDoubleClick(window, @"Minimize");
  electrobun::performTitlebarDoubleClick(window, @"None");
  electrobun::performTitlebarDoubleClick(window, @"FutureAction");
  CHECK(window.zoomCount == 2 && window.fillCount == 1 && window.minimizeCount == 1,
    "titlebar preferences must select distinct native actions and honor no action");
  [window close];
  [other close];
}

static void checkFirstWebKitClick() {
  WindowInputProbe *background = makeProbe();
  WindowInputProbe *foreground = makeProbe();
  [foreground setFrameOrigin:NSMakePoint(600, 100)];
  FirstClickProbe *probe = [FirstClickProbe new];
  WKWebViewConfiguration *config = [WKWebViewConfiguration new];
  config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  [config.userContentController addScriptMessageHandler:probe name:@"report"];
  ElectrobunWebView *webview = [[ElectrobunWebView alloc]
    initWithFrame:background.contentView.bounds configuration:config];
  background.contentView = webview;
  [webview loadHTMLString:@"<!doctype html><body style='margin:0;height:100vh'>"
    "Click target<script>addEventListener('mousedown',()=>window.webkit.messageHandlers.report.postMessage('down'));"
    "window.webkit.messageHandlers.report.postMessage('ready')</script>" baseURL:nil];
  [background orderFront:nil];
  [foreground makeKeyAndOrderFront:nil];
  CHECK(waitUntil([&] { return probe.ready && foreground.keyWindow; }),
    "WebKit first-click fixture must load with the other window active");
  CHECK(!background.keyWindow, "webview window must start inactive");
  [NSApp sendEvent:mouse(background, NSEventTypeLeftMouseDown)];
  [NSApp sendEvent:mouse(background, NSEventTypeLeftMouseUp)];
  CHECK(waitUntil([&] { return probe.downCount == 1; }),
    "first inactive-window click must reach the real WebKit document");
  CHECK(background.keyWindow, "first click must also activate the window");
  probe.window = background;
  [webview evaluateJavaScript:@"addEventListener('mousedown', e => window.webkit.messageHandlers.report.postMessage({timestamp: performance.timeOrigin + e.timeStamp, clickCount:e.detail}))"
    completionHandler:^(id result, NSError *error) {
      (void)result;
      CHECK(!error, "drag bridge fixture must install");
      probe.readyForDrag = YES;
    }];
  CHECK(waitUntil([&] { return probe.readyForDrag; }), "drag bridge fixture must become ready");
  NSEvent *down = mouse(background, NSEventTypeLeftMouseDown);
  [NSApp sendEvent:down];
  CHECK(waitUntil([&] { return background.dragCount == 1; }),
    "real asynchronous WebKit drag message must match the captured native mouse event");
  CHECK(background.dragEvent == down, "WebKit drag must preserve original event identity");
  [NSApp sendEvent:mouse(background, NSEventTypeLeftMouseUp)];
  [config.userContentController removeAllScriptMessageHandlers];
  [webview stopLoading];
  [background close];
  [foreground close];
}

static void checkNativeFillRestore() {
  NSWindow *window = [[ElectrobunInputWindow alloc]
    initWithContentRect:NSMakeRect(160, 160, 480, 320)
    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable |
      NSWindowStyleMaskMiniaturizable
    backing:NSBackingStoreBuffered defer:NO];
  window.releasedWhenClosed = NO;
  window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
  if ([window respondsToSelector:NSSelectorFromString(@"_zoomFill:")]) {
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    CHECK(waitUntil([&] { return window.keyWindow && NSApp.active; }), "Fill fixture must become key and active");
    CHECK(waitForStableFrame(window), "new window must finish registering its native geometry");
    NSRect before = window.frame;
    WindowGeometryDiagnostics diagnostic(window);
    diagnostic.record(@"before-fill");
    electrobun::performTitlebarDoubleClick(window, @"Fill");
    CHECK(waitUntil([&] { return window.frame.size.width > before.size.width + 50; }),
      "native Fill must enlarge the window independently of Zoom");
    CHECK(waitForStableFrame(window), "native Fill animation must settle");
    NSRect filled = window.frame;
    diagnostic.record(@"fill-settled");
    NSRect work = window.screen.visibleFrame;
    CHECK(NSContainsRect(NSInsetRect(work, -2, -2), filled),
      "native Fill must respect the display work area");
    // Fill is a tiling action, unlike toggling Zoom. The native Return to
    // Previous Size command must still restore the pre-Fill geometry.
    SEL restore = NSSelectorFromString(@"_zoomUntile:");
    CHECK([window respondsToSelector:restore], "native tiling restoration must be available");
    diagnostic.record(@"restore-dispatch");
    if ([window respondsToSelector:restore])
      reinterpret_cast<void (*)(id, SEL, id)>([window methodForSelector:restore])(
        window, restore, nil);
    CHECK(waitUntil([&] { return !window.inLiveResize && samePixelFrame(window.frame, before); }),
      "native Return to Previous Size must restore the original window frame");
    diagnostic.record(@"final");
    diagnostic.report();
  } else {
    std::printf("SKIP: native Fill action is unavailable on this macOS version\n");
  }
  [window close];
}

static void checkTransparentZoom() {
  ElectrobunInputWindow *window = [[ElectrobunInputWindow alloc]
    initWithContentRect:NSMakeRect(100, 160, 450, 300)
    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable |
              NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskClosable
    backing:NSBackingStoreBuffered defer:YES];
  window.releasedWhenClosed = NO;
  window.titlebarAppearsTransparent = YES;
  window.titleVisibility = NSWindowTitleHidden;
  window.backgroundColor = NSColor.clearColor;
  window.opaque = NO;
  window.hasShadow = NO;
  window.contentView.wantsLayer = YES;
  window.contentView.layer.opaque = NO;
  [window makeKeyAndOrderFront:nil];
  CHECK(waitForStableFrame(window), "transparent hiddenInset frame settled");
  for (int pass = 0; pass < 2; ++pass) {
    NSRect before = window.frame;
    if (pass) [window performZoom:nil];
    else [window zoom:nil];
    CHECK(waitForStableFrame(window) && window.isZoomed && !samePixelFrame(window.frame, before), "transparent zoom");
    if (pass) [window performZoom:nil];
    else [window zoom:nil];
    CHECK(waitForStableFrame(window) && !window.isZoomed && samePixelFrame(window.frame, before), "transparent restore");
    [window setFrame:NSMakeRect(140, 200, 500, 340) display:YES];
  }
  [window close];
}

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp finishLaunching];
    [NSApp activateIgnoringOtherApps:YES];
    checkDragAndDoubleClick();
    checkFirstWebKitClick();
    checkNativeFillRestore();
    checkTransparentZoom();
  }
  if (failures) return 1;
  std::puts("PASS: original drag events, titlebar preferences, Fill/restore, and first WebKit click");
  return 0;
}
