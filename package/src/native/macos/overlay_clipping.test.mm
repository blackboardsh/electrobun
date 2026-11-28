#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <cstdio>
#include "overlay_mask.h"

static int failures = 0;
#define CHECK(value, message) do { if (!(value)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } } while (false)

static void pump() {
  [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

static id evaluate(WKWebView *view, NSString *script) {
  __block bool done = false;
  __block id result = nil;
  [view evaluateJavaScript:script completionHandler:^(id value, NSError *error) {
    if (error) { std::fprintf(stderr, "JavaScript: %s\n", error.localizedDescription.UTF8String); ++failures; }
    result = value;
    done = true;
  }];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!done && deadline.timeIntervalSinceNow > 0) pump();
  CHECK(done, "WebKit JavaScript evaluation completes");
  return result;
}

static NSDictionary *waitForUpdate(WKWebView *view, NSInteger previousVersion) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
  NSDictionary *value = nil;
  while (deadline.timeIntervalSinceNow > 0) {
    value = evaluate(view, @"window.overlayFixture.read()");
    if ([value[@"version"] integerValue] > previousVersion) return value;
    pump();
  }
  CHECK(false, "layout/scroll observation updates native masks without a forced sync");
  return value;
}

static bool pixelVisible(NSDictionary *update, double x, double y, bool flipped) {
  NSDictionary *frame = update[@"frame"];
  CGRect bounds = CGRectMake(0, 0, [frame[@"width"] doubleValue], [frame[@"height"] doubleValue]);
  CAShapeLayer *mask = electrobun::createOverlayMask(bounds, flipped, update[@"masks"]);
  if (!mask) return true;
  CGPoint point = CGPointMake(x, flipped ? y : bounds.size.height - y);
  return CGPathContainsPoint(mask.path, nullptr, point, true);
}

static void checkVisible(NSDictionary *value, double x, double y, bool visible, const char *message) {
  // WKWebView has flipped layer geometry; CEF uses bottom-left layer geometry.
  CHECK(pixelVisible(value, x, y, true) == visible, message);
  CHECK(pixelVisible(value, x, y, false) == visible, message);
}

@interface OverlayNavigation : NSObject <WKNavigationDelegate>
@property BOOL loaded;
@end
@implementation OverlayNavigation
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation { self.loaded = YES; }
@end

int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc != 2) { std::fprintf(stderr, "Expected bundled overlay fixture path\n"); return 1; }
    [NSApplication sharedApplication];
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 480, 320) configuration:config];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:view.frame styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.contentView = view;
    [window orderFront:nil];
    OverlayNavigation *navigation = [OverlayNavigation new];
    view.navigationDelegate = navigation;
    NSString *html = @"<!doctype html><style>html,body{margin:0;width:100%;height:100%;overflow:hidden}#scroller{position:absolute;left:40px;top:40px;width:180px;height:120px;border:10px solid black;overflow:auto}#content{position:relative;width:600px;height:100px}#overlay{position:absolute;left:20px;top:20px;width:240px;height:80px}</style><div id=scroller><div id=content><div id=overlay></div></div></div>";
    [view loadHTMLString:html baseURL:nil];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!navigation.loaded && deadline.timeIntervalSinceNow > 0) pump();
    CHECK(navigation.loaded, "real WebKit clipping fixture loads");
    NSString *script = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:nil];
    CHECK(script != nil, "production overlay controller bundle exists");
    evaluate(view, script);
    NSDictionary *initial = evaluate(view, @"window.overlayFixture.read()");
    CHECK([initial[@"frame"][@"width"] doubleValue] == 240, "native document keeps its full 240-DIP viewport");
    checkVisible(initial, 150, 40, true, "initial child is visible inside the ancestor padding box");
    checkVisible(initial, 170, 40, false, "child cannot bleed beyond the ancestor right edge");

    evaluate(view, @"window.overlayFixture.scroll(90)");
    NSDictionary *scrolled = waitForUpdate(view, [initial[@"version"] integerValue]);
    CHECK([scrolled[@"frame"][@"x"] doubleValue] == -20, "real horizontal scrolling moves the full native frame");
    checkVisible(scrolled, 60, 40, false, "scrolled child is clipped at the left padding edge");
    checkVisible(scrolled, 80, 40, true, "visible content is preserved after scrolling");

    evaluate(view, @"window.overlayFixture.resizeAncestor(100)");
    NSDictionary *resized = waitForUpdate(view, [scrolled[@"version"] integerValue]);
    CHECK([resized[@"frame"] isEqual:scrolled[@"frame"]], "ancestor resizing changes masks without resizing or moving the child");
    checkVisible(resized, 160, 40, true, "ancestor resize preserves its interior");
    checkVisible(resized, 180, 40, false, "ancestor resize clips newly covered content");

    evaluate(view, @"window.overlayFixture.customMask()");
    NSDictionary *custom = evaluate(view, @"window.overlayFixture.read()");
    checkVisible(custom, 100, 20, false, "explicit masks still hide content inside the clip region");
    checkVisible(custom, 60, 20, false, "overlap between explicit and ancestor masks never unmasks clipped content");
    checkVisible(custom, 130, 20, true, "custom masks retain unrelated visible pixels");

    evaluate(view, @"window.overlayFixture.scroll(450)");
    NSDictionary *outside = waitForUpdate(view, [custom[@"version"] integerValue]);
    checkVisible(outside, 100, 50, false, "fully scrolled-out native child is completely masked");

    evaluate(view, @"window.overlayFixture.slotted()");
    NSDictionary *slotted = evaluate(view, @"window.overlayFixture.read()");
    CHECK([slotted[@"frame"][@"width"] doubleValue] == 140, "slotted child keeps its full layout size");
    checkVisible(slotted, 70, 50, true, "slotted child remains visible inside the shadow clipper");
    checkVisible(slotted, 90, 50, false, "assigned slot traverses the shadow clipper instead of jumping to the host");
    checkVisible(slotted, 70, 70, false, "shadow ancestor clips both axes");
    evaluate(view, @"window.overlayFixture.stop()");
    view.navigationDelegate = nil;
    [view stopLoading];
    [window close];
  }
  if (!failures) std::printf("PASS: real WebKit scrolling/ancestor resize and macOS native overlay masks\n");
  return failures ? 1 : 0;
}
