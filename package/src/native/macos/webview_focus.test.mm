// Link against the built libNativeWrapper.dylib. Use AppKit's real responder
// transfers, but never show the test window, activate the app or post input.
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include "../shared/callbacks.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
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
@end
@interface WindowDelegate : NSObject <NSWindowDelegate>
@end
extern "C" AbstractView *initWebview(
    uint32_t, NSWindow *, const char *, const char *, double, double, double,
    double, bool, const char *, electrobun::DecideNavigationCallback,
    electrobun::WebviewEventHandler, electrobun::HandlePostMessage,
    electrobun::HandlePostMessage, electrobun::HandlePostMessage, const char *,
    const char *, const char *, bool, bool);

// The only synthetic signal here is key-window activation. AppKit would
// otherwise require bringing a real window in front of the user's work.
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
  fprintf(stderr, "WK focus failure: %s\n", message);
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
    [delegate windowWillClose:[NSNotification notificationWithName:
        NSWindowWillCloseNotification object:window]];
    focus(gpu);
    [a remove];
    drain();
    expect({});
    require(!window.visible, "test window stayed hidden");
    [window close];
    puts("PASS native system WKWebView focus, split handoff, GPU input and teardown");
  }
}
