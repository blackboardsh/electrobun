// Loaded only into the isolated Spark Kitchen web chrome process. Exercise the
// real AppKit view hierarchy without moving the pointer or posting OS events.
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

@interface NSView (KitchenMaskInspection)
- (void)updateActiveWebviewForMousePosition:(NSPoint)point;
- (NSArray *)abstractViews;
@end

static WKWebView *targetAt(NSView *container, CGFloat x, CGFloat y) {
  NSPoint local = NSMakePoint(x, NSHeight(container.bounds) - y);
  [container updateActiveWebviewForMousePosition:local];
  NSView *hit = [container hitTest:[container convertPoint:local toView:container.superview]];
  while (hit && hit != container) {
    if ([hit isKindOfClass:WKWebView.class]) return (WKWebView *)hit;
    hit = hit.superview;
  }
  return nil;
}

static void inspect(NSWindow *window, NSString *title, unsigned phase) {
  NSView *container = window.contentView;
  if (![window.title isEqual:title] || ![container respondsToSelector:@selector(abstractViews)]) return;
  // The wrapper keeps the three views newest first, including hidden tabs.
  NSArray *views = [container abstractViews];
  if (views.count != 3) return;
  WKWebView *chrome = [views[2] valueForKey:@"nsView"];
  WKWebView *tab = [views[phase < 2 ? 1 : 0] valueForKey:@"nsView"];
  if (!chrome || !tab || chrome == tab || chrome.hidden || tab.hidden) return;
  NSResponder *responder = window.firstResponder;
  NSView *expected = phase % 2 == 0 ? chrome : tab;
  if (![responder isKindOfClass:NSView.class] ||
      ![(NSView *)responder isDescendantOf:expected]) {
    fprintf(stderr, "Spark keyboard focus mismatch: %s (%s)\n", title.UTF8String,
            NSStringFromClass(responder.class).UTF8String);
    return;
  }
  if (targetAt(container, 60, 100) != (phase % 2 == 0 ? chrome : tab) ||
      targetAt(container, 280, 100) != tab) {
    fprintf(stderr, "Spark hit test failed: %s\n", title.UTF8String);
    return;
  }
  fprintf(stderr, "Spark hit test passed: %s\n", title.UTF8String);
}

static void waitFor(unsigned phase) {
  if (phase >= 4) return;
  NSString *title = @[@"Web chrome: open A", @"Web chrome: closed A",
                      @"Web chrome: open B", @"Web chrome: closed B"][phase];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    for (NSWindow *window in NSApp.windows) {
      if (![window.title isEqual:title]) continue;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        inspect(window, title, phase);
        waitFor(phase + 1);
      });
      return;
    }
    waitFor(phase);
  });
}

__attribute__((constructor)) static void setup() {
  dispatch_async(dispatch_get_main_queue(), ^{ waitFor(0); });
}
