// Link against the built libNativeWrapper.dylib. Use AppKit's real responder
// transfers, but never show the test window, activate the app or post input.
#import <AppKit/AppKit.h>
#import <QuartzCore/CADisplayLink.h>
#import <WebKit/WebKit.h>
#include "../shared/callbacks.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

@interface ElectrobunWindow : NSWindow
@end
@interface AbstractView : NSObject
@property(nonatomic, assign) NSView *nsView;
- (void)setHidden:(BOOL)hidden;
- (void)remove;
@end
@interface ContainerView : NSView
- (void)addAbstractView:(AbstractView *)view;
@end
@interface WGPUInputView : NSView
@property(nonatomic, readonly) CADisplayLink *uiDisplayLink;
- (void)uiOnDisplayLink:(id)link;
@property(nonatomic, readonly) NSTimer *uiFrameTimer;
@property(nonatomic, readonly) BOOL uiFrameRequested;
@property(nonatomic, readonly) BOOL uiFrameDeferred;
@end
@interface WGPUViewImpl : AbstractView
@end
// A hidden window cannot count on receiving actual display refreshes. Use
// the production fallback pacer for deterministic delivery on CI as well.
@interface OffscreenPacedView : WGPUInputView
@end
@implementation OffscreenPacedView
- (CADisplayLink *)displayLinkWithTarget:(id)target selector:(SEL)selector {
  return nil;
}
@end
@interface WindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic) uint32_t windowId;
@end
extern "C" AbstractView *initWebview(
    uint32_t, NSWindow *, const char *, const char *, double, double, double,
    double, bool, const char *, electrobun::DecideNavigationCallback,
    electrobun::WebviewEventHandler, electrobun::HandlePostMessage,
    electrobun::HandlePostMessage, electrobun::HandlePostMessage, const char *,
    const char *, const char *, bool, bool);
extern "C" void wgpuViewSetUIHandlers(
    AbstractView *, void *,
    void (*)(void *, uint32_t, double, double, double, double, uint32_t),
    uint32_t (*)(void *, uint32_t, uint32_t, uint32_t, uint32_t, const char *, const char *),
    void (*)(void *, uint32_t, const char *, uint32_t), void (*)(void *, double));
extern "C" bool wgpuViewRequestFrameAfter(AbstractView *, uint32_t);
extern "C" void wgpuViewRequestFrame(AbstractView *);

// Simulate key-window activation without bringing a real window in front
// of the user's work.
@interface FocusTestWindow : ElectrobunWindow
@property(nonatomic) BOOL keyForTest;
@end
@implementation FocusTestWindow
- (BOOL)isKeyWindow { return self.keyForTest; }
@end

// A WebKit descendant can temporarily veto transfers while editing.
@interface FocusTestChild : NSView
@property(nonatomic) BOOL locked;
@end
@implementation FocusTestChild
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)resignFirstResponder { return !self.locked && [super resignFirstResponder]; }
@end

static void require(bool ok, const char *message) {
  if (ok) return;
  fprintf(stderr, "Native focus or frame failure: %s\n", message);
  std::exit(1);
}

static std::vector<int> signals;
static __weak NSView *redirect;
static void event(uint32_t id, const char *name, const char *detail) {
  bool focus = !strcmp(name, "webview-focus");
  if (!focus && strcmp(name, "webview-blur")) return;
  require(detail && !*detail && NSThread.isMainThread, "native callback payload");
  signals.push_back(focus ? (int)id : -(int)id);
  if (!focus && redirect) {
    NSView *target = redirect;
    redirect = nil;
    [target.window makeFirstResponder:target];
  }
}

static void expect(std::initializer_list<int> expected) {
  if (signals != std::vector<int>(expected)) {
    for (int id : signals) fprintf(stderr, " %d", id);
    require(false, "unexpected focus callback sequence");
  }
  signals.clear();
}

static AbstractView *page(NSWindow *window, uint32_t id) {
  return initWebview(id, window, "native", "", (id-1)*200, 0, 200, 180,
      false, "ephemeral-focus-test", nullptr, event, nullptr, nullptr,
      nullptr, "", "", "", false, true);
}

static void drain() {
  __block bool done = false;
  dispatch_async(dispatch_get_main_queue(), ^{ done = true; });
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!done && end.timeIntervalSinceNow > 0)
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  require(done, "deferred WebKit operation timed out");
}

static void onFrame(void *context, double) {
  require(NSThread.isMainThread, "frame on the main thread");
  ++*static_cast<int *>(context);
}

static void awaitFrame(int &frames, int expected) {
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:3];
  while (frames < expected && end.timeIntervalSinceNow > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  require(frames == expected, "single paced redraw");
}

static void checkFrameTimers(ContainerView *container) {
  WGPUInputView *view = [[OffscreenPacedView alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
  [container addSubview:view];
  WGPUViewImpl *owner = [WGPUViewImpl new];
  owner.nsView = view;
  int old = 0, next = 0;
  auto attach = [&](int *context) {
    wgpuViewSetUIHandlers(owner, context, nullptr, nullptr, nullptr, context ? onFrame : nullptr);
  };
  require(!wgpuViewRequestFrameAfter(owner, 1), "unattached frame request rejected");
  attach(&old);
  require(!wgpuViewRequestFrameAfter(owner, 0), "zero delay rejected");
  bool accepted = true;
  std::thread([&]{ accepted = wgpuViewRequestFrameAfter(owner, 1); }).join();
  require(!accepted && !view.uiFrameTimer, "off-thread timer rejected");
  require(wgpuViewRequestFrameAfter(owner, 500), "first deadline");
  NSTimer *prior = view.uiFrameTimer;
  require(prior.valid && !view.uiFrameRequested, "timer does not run the display link");
  require(wgpuViewRequestFrameAfter(owner, 1) && !prior.valid, "replacement cancels old delay");
  awaitFrame(old, 1);
  require(!view.uiFrameTimer && !view.uiFrameRequested, "one-shot returned to idle");

  require(wgpuViewRequestFrameAfter(owner, 500), "delay before immediate frame");
  prior = view.uiFrameTimer;
  wgpuViewRequestFrame(owner);
  NSTimer *pacer = view.uiFrameTimer;
  require(!prior.valid && pacer.valid && view.uiFrameRequested, "immediate frame preempts delay");
  require(wgpuViewRequestFrameAfter(owner, 500) && view.uiFrameTimer == pacer,
          "a delay cannot replace a pending immediate frame");
  awaitFrame(old, 2);
  require(wgpuViewRequestFrameAfter(owner, 500), "delay before live resize");
  prior = view.uiFrameTimer;
  [view setFrameSize:NSMakeSize(30, 30)];
  require(!prior.valid && old == 3, "live resize consumes a delayed request synchronously");

  require(wgpuViewRequestFrameAfter(owner, 500), "delay before hide");
  prior = view.uiFrameTimer;
  view.hidden = YES;
  require(!prior.valid && view.uiFrameDeferred, "suspend delayed frames when hidden");
  require(wgpuViewRequestFrameAfter(owner, 1) && !view.uiFrameTimer, "hidden timer stays dormant");
  view.hidden = NO;
  awaitFrame(old, 4);

  require(wgpuViewRequestFrameAfter(owner, 500), "delay before handler replacement");
  prior = view.uiFrameTimer;
  // Hold the main thread until the worker has enqueued its request, then
  // replace the attachment before the main queue gets to deliver it.
  auto queueWorkerFrame = [&] {
    std::thread([&] { wgpuViewRequestFrame(owner); }).join();
  };
  auto checkReplacementDeadline = [&] {
    require(wgpuViewRequestFrameAfter(owner, 500), "replacement deadline");
    NSTimer *deadline = view.uiFrameTimer;
    // Check delivery order independent of how long CI takes to drain.
    deadline.fireDate = NSDate.distantFuture;
    drain();
    require(deadline.valid && !view.uiFrameRequested && !next && old == 4,
            "retired worker cannot preempt the replacement deadline");
  };
  queueWorkerFrame();
  attach(&next);
  require(!prior.valid && !view.uiFrameTimer, "handler replacement clears deadline");
  [prior fire];
  require(!next && old == 4, "stale timer cannot enter replacement");
  checkReplacementDeadline();

  queueWorkerFrame();
  attach(nullptr);
  attach(&next); // Reuse the same context address with a new attachment.
  checkReplacementDeadline();

  prior = view.uiFrameTimer;
  queueWorkerFrame();
  drain();
  require(!prior.valid, "live worker preempts the deadline");
  awaitFrame(next, 1);

  require(wgpuViewRequestFrameAfter(owner, 500), "delay before reparent");
  prior = view.uiFrameTimer;
  [view removeFromSuperview];
  require(!prior.valid && !view.uiFrameTimer && !view.uiFrameRequested,
          "leaving a window suspends pending redraws");
  [container addSubview:view];
  awaitFrame(next, 2);

  wgpuViewRequestFrame(owner);
  prior = view.uiFrameTimer;
  attach(nullptr);
  require(!prior.valid && !view.uiFrameRequested, "detach cancels pending fallback");
  attach(&next);
  require(wgpuViewRequestFrameAfter(owner, 500), "delay before removal");
  prior = view.uiFrameTimer;
  [owner remove];
  require(!prior.valid && !wgpuViewRequestFrameAfter(owner, 1), "remove cancels frame timer");
  require(next == 2 && old == 4, "no retired callback");
}

extern "C" uint32_t electrobunNativeMoveView(bool, uint32_t, void *, uint32_t,
    void *, uint32_t, const void *, uint32_t (*)(const void *));
extern "C" AbstractView *initWGPUView(uint32_t, NSWindow *, double, double,
    double, double, bool, bool, bool);

static void checkPageState(WKWebView *page, NSString *expression) {
  __block BOOL complete = NO;
  [page evaluateJavaScript:expression completionHandler:^(id result, NSError *error) {
    if (error || ![result boolValue]) NSLog(@"Failed probe %@ %@", expression, error);
    require(!error && [result boolValue], "retained page state and current window ID");
    complete = YES;
  }];
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!complete && end.timeIntervalSinceNow > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  require(complete, "WebKit page-state probe timed out");
}

extern "C" bool webviewInstallIsolatedPreload(uint32_t, const char *);

@interface TransferLoad : NSObject <WKNavigationDelegate>
@property(nonatomic) int completed;
@end
@implementation TransferLoad
- (void)webView:(WKWebView *)page didFinishNavigation:(WKNavigation *)navigation {
  self.completed++;
}
@end

static void checkPreload(WKWebView *page, bool moved) {
  TransferLoad *probe = [TransferLoad new];
  page.navigationDelegate = probe;
  if (moved) [page reload];
  else [page loadHTMLString:@"<html><body>test</body></html>" baseURL:nil];
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!probe.completed && end.timeIntervalSinceNow > 0) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  require(probe.completed, "load transfer test page");
  checkPageState(page, [NSString stringWithFormat:
      @"window.__electrobunWindowId === %d && window.secret === undefined"
       " && document.documentElement.dataset.isolated === 'ok'", moved ? 9 : 8]);
}

static void checkMove(bool gpu) {
  auto makeWindow = [](WindowDelegate *delegate, uint32_t id) {
    FocusTestWindow *window = [[FocusTestWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 600, id * 40)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.contentView = [[ContainerView alloc] initWithFrame:window.frame];
    delegate.windowId = id;
    window.delegate = delegate;
    return window;
  };
  __attribute__((objc_precise_lifetime)) WindowDelegate *first = [WindowDelegate new];
  __attribute__((objc_precise_lifetime)) WindowDelegate *second = [WindowDelegate new];
  auto source = makeWindow(first, 8);
  auto destination = makeWindow(second, 9);
  AbstractView *view = gpu ? initWGPUView(1, source, 0, 0, 200, 180, false, false, false)
                           : initWebview(1, source, "native", "", 0, 0, 200, 180,
                               false, "ephemeral-focus-test", nullptr, event, nullptr, nullptr, nullptr,
                               "window.__electrobunPlatform = 'macos'; window.__electrobunWindowId = 8;",
                               "", "", false, true);
  if (!gpu) require(webviewInstallIsolatedPreload(1,
      "window.__electrobunPlatform = 'macos'; window.__electrobunWindowId = 8;"
      "window.secret = 42; document.documentElement.dataset.isolated = 'ok';"),
      "install an isolated script with the same prefix");
  drain();
  NSView *child = view.nsView;
  child.identifier = @"retained";
  if (!gpu) {
    checkPreload((WKWebView *)child, false);
    checkPageState((WKWebView *)child, @"window.retainedState = {answer: 42}; true");
  }
  require([source makeFirstResponder:child], "focus before move");
  auto transfer = [&](uint32_t status) {
    return electrobunNativeMoveView(gpu, 1, (__bridge void *)view, 8,
        (__bridge void *)destination, 9, &status,
        [](const void *ctx) { return *static_cast<const uint32_t *>(ctx); });
  };
  require(transfer(6) == 6 && child.window == source, "stale move does not detach");
  require(transfer(0) == 0, "move to second window");
  [source close];
  drain();
  require(view.nsView == child && [child.identifier isEqual:@"retained"] &&
          child.window == destination, "same native view after closing source");
  require(destination.firstResponder == child, "keyboard responder survives source close");
  if (!gpu) checkPageState((WKWebView *)child,
      @"window.retainedState.answer === 42 && window.__electrobunWindowId === 9");
  if (!gpu) checkPreload((WKWebView *)child, true);
  require(transfer(0) == 6, "stale source refused");
  [view remove];
  [destination close];
  drain();
}

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    require(NSApp.activationPolicy == NSApplicationActivationPolicyProhibited ||
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited],            "invisible test process");
    FocusTestWindow *window = [[FocusTestWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 600, 180)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered defer:YES];
    window.releasedWhenClosed = NO;
    ContainerView *container = [[ContainerView alloc] initWithFrame:window.frame];
    window.contentView = container;
    checkMove(false);
    checkMove(true);
    checkFrameTimers(container);
    WindowDelegate *delegate = [WindowDelegate new];
    WGPUInputView *gpu = [[WGPUInputView alloc] initWithFrame:NSMakeRect(400, 0, 200, 180)];
    [container addSubview:gpu];
    AbstractView *a = page(window, 1), *b = page(window, 2), *early = page(window, 3);
    [early remove];
    drain();
    require(!early.nsView, "removal before asynchronous creation");
    for (AbstractView *page in @[a,b]) {
      require([page.nsView isKindOfClass:WKWebView.class], "system WebKit creation");
      require(!((WKWebView *)page.nsView).configuration.websiteDataStore.persistent,
              "nonpersistent test partition");
    }
    auto focus = [&](NSView *target) {
      require([window makeFirstResponder:target], "responder transfer");
      NSResponder *actual = window.firstResponder;
      require([actual isKindOfClass:NSView.class] &&
              [(NSView *)actual isDescendantOf:target], "actual first responder");
    };
    auto key = [&](BOOL active) {
      window.keyForTest = active;
      if (active)
        [delegate windowDidBecomeKey:[NSNotification notificationWithName:
            NSWindowDidBecomeKeyNotification object:window]];
      else
        [delegate windowDidResignKey:[NSNotification notificationWithName:
            NSWindowDidResignKeyNotification object:window]];
    };
    focus(a.nsView);
    expect({});
    key(YES);
    expect({1});
    focus(a.nsView);
    FocusTestChild *inside = [[FocusTestChild alloc] initWithFrame:NSMakeRect(0,0,10,10)];
    [a.nsView addSubview:inside];
    focus(inside);
    inside.locked = YES;
    require(![window makeFirstResponder:b.nsView] && window.firstResponder == inside,
            "rejected transfer preserves the first responder");
    inside.locked = NO;
    focus(a.nsView);
    [inside removeFromSuperview];
    expect({});
    focus(b.nsView);
    expect({-1, 2});
    focus(gpu);
    expect({-2});
    focus(a.nsView);
    expect({1});
    key(NO);
    expect({-1});
    key(YES);
    expect({1});
    [a setHidden:YES];
    expect({-1});
    [a setHidden:NO];
    focus(a.nsView);
    expect({1});
    redirect = gpu;
    [window makeFirstResponder:b.nsView];
    require(window.firstResponder == gpu, "callback redirected focus");
    expect({-1});
    focus(b.nsView);
    expect({2});
    [b remove];
    focus(gpu);
    drain();
    expect({});
    // Preserve the wrapper's existing GPU keyboard preference on activation.
    AbstractView *surface = [AbstractView new];
    surface.nsView = gpu;
    [container addAbstractView:surface];
    focus(a.nsView);
    key(NO);
    key(YES);
    require(window.firstResponder == gpu, "GPU keyboard preference");
    expect({1, -1});
    focus(a.nsView);
    expect({1});
    // Drive refresh callbacks explicitly while the window is offscreen.
    // A late refresh from an invalidated link must leave its successor armed.
    int retired = 0, frames = 0;
    wgpuViewSetUIHandlers(surface, &retired, nullptr, nullptr, nullptr, onFrame);
    wgpuViewRequestFrame(surface);
    CADisplayLink *stale = gpu.uiDisplayLink;
    wgpuViewSetUIHandlers(surface, &frames, nullptr, nullptr, nullptr, onFrame);
    require(!gpu.uiDisplayLink && !gpu.uiFrameRequested, "old pacer retired");
    if (stale) {
      wgpuViewRequestFrame(surface);
      CADisplayLink *current = gpu.uiDisplayLink;
      require(current && current != stale, "fresh display link");
      [gpu uiOnDisplayLink:stale];
      require(gpu.uiFrameRequested && !frames && !retired, "stale refresh ignored");
      [gpu uiOnDisplayLink:current];
      [gpu uiOnDisplayLink:current];
      require(!gpu.uiFrameRequested && frames == 1 && current.paused,
              "single display refresh followed by pause");
      frames = 0;
    }
    require(wgpuViewRequestFrameAfter(surface, 500), "deadline before window close");
    NSTimer *closing = gpu.uiFrameTimer;
    require(closing.valid, "pending timer at close");
    [delegate windowWillClose:[NSNotification notificationWithName:
        NSWindowWillCloseNotification object:window]];
    require(!closing.valid && !gpu.uiFrameTimer && !frames, "window close cancels timer");
    wgpuViewRequestFrame(surface);
    require(!wgpuViewRequestFrameAfter(surface, 1) && !gpu.uiFrameRequested,
            "late request cannot revive a closing window");
    wgpuViewSetUIHandlers(surface, nullptr, nullptr, nullptr, nullptr, nullptr);
    focus(gpu);
    [a remove];
    drain();
    expect({});
    require(!window.visible, "test window stayed hidden");
    [window close];
    puts("PASS native system WKWebView focus, split handoff, GPU input, frame timers and teardown");
  }
}
