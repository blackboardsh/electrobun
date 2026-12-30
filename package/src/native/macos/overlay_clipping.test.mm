#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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

static void reportSnapshot(const char *phase, NSInteger previousVersion, NSDictionary *value) {
  NSData *json = value ? [NSJSONSerialization dataWithJSONObject:value options:0 error:nil] : nil;
  NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"null";
  std::printf("OBSERVE: %s baseline=%ld snapshot=%s\n", phase, (long)previousVersion, text.UTF8String);
}

static NSDictionary *waitForUpdate(WKWebView *view, NSInteger previousVersion, const char *phase) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
  NSDictionary *value = nil;
  while (deadline.timeIntervalSinceNow > 0) {
    value = evaluate(view, @"window.overlayFixture.read()");
    if ([value[@"version"] integerValue] > previousVersion) {
      reportSnapshot(phase, previousVersion, value);
      return value;
    }
    pump();
  }
  reportSnapshot(phase, previousVersion, value);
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
    const char *forceRaceEnv = std::getenv("ELECTROBUN_OVERLAY_FORCE_STALE_NOTIFICATION");
    const char *legacyWaitEnv = std::getenv("ELECTROBUN_OVERLAY_LEGACY_WAIT");
    const bool forceRace = forceRaceEnv && std::strcmp(forceRaceEnv, "1") == 0;
    const bool legacyWait = legacyWaitEnv && std::strcmp(legacyWaitEnv, "1") == 0;
    if (legacyWait && !forceRace) {
      std::fprintf(stderr, "Legacy wait negative control requires the forced stale notification\n");
      return 1;
    }
    NSDictionary *pill = @{@"frame": @{@"width": @100, @"height": @80},
                            @"masks": @[@{@"x": @10, @"y": @10, @"width": @80, @"height": @40, @"radius": @20},
                                        @{@"x": @0, @"y": @20, @"width": @30, @"height": @10}]};
    checkVisible(pill, 11, 11, true, "pill corner remains interactive");
    checkVisible(pill, 50, 11, false, "pill center passes through");
    checkVisible(pill, 22, 25, false, "overlap with a rectangular clip stays masked");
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
    reportSnapshot("initial", 0, initial);
    CHECK([initial[@"frame"][@"width"] doubleValue] == 240, "native document keeps its full 240-DIP viewport");
    checkVisible(initial, 150, 40, true, "initial child is visible inside the ancestor padding box");
    checkVisible(initial, 170, 40, false, "child cannot bleed beyond the ancestor right edge");

    NSInteger scrollBaseline;
    NSDictionary *legacySnapshot = nil;
    if (forceRace) {
      evaluate(view, @"window.overlayFixture.prepareScroll(90)");
      legacySnapshot = waitForUpdate(view, [initial[@"version"] integerValue], "legacy stale snapshot");
      CHECK([legacySnapshot[@"frame"] isEqual:initial[@"frame"]],
            "held mutation exposes a newer notification with the unchanged frame");
      scrollBaseline = [evaluate(view, @"window.overlayFixture.commitMutation()") integerValue];
      CHECK(scrollBaseline >= [legacySnapshot[@"version"] integerValue],
            "mutation baseline includes every pre-mutation notification");
    } else {
      scrollBaseline = [evaluate(view, @"window.overlayFixture.scroll(90)") integerValue];
    }
    NSDictionary *scrolled = legacyWait ? legacySnapshot : waitForUpdate(view, scrollBaseline, "scroll");
    if (legacyWait) std::printf("NEGATIVE CONTROL: applying legacy pre-mutation snapshot to the original scroll assertions\n");
    CHECK([scrolled[@"frame"][@"x"] doubleValue] == -20, "real horizontal scrolling moves the full native frame");
    checkVisible(scrolled, 60, 40, false, "scrolled child is clipped at the left padding edge");
    checkVisible(scrolled, 80, 40, true, "visible content is preserved after scrolling");

    NSInteger resizeBaseline = [evaluate(view, @"window.overlayFixture.resizeAncestor(100)") integerValue];
    NSDictionary *resized = waitForUpdate(view, resizeBaseline, "ancestor resize");
    CHECK([resized[@"frame"] isEqual:scrolled[@"frame"]], "ancestor resizing changes masks without resizing or moving the child");
    checkVisible(resized, 160, 40, true, "ancestor resize preserves its interior");
    checkVisible(resized, 180, 40, false, "ancestor resize clips newly covered content");

    evaluate(view, @"window.overlayFixture.customMask()");
    NSDictionary *custom = evaluate(view, @"window.overlayFixture.read()");
    reportSnapshot("custom mask", [resized[@"version"] integerValue], custom);
    checkVisible(custom, 100, 20, false, "explicit masks still hide content inside the clip region");
    checkVisible(custom, 60, 20, false, "overlap between explicit and ancestor masks never unmasks clipped content");
    checkVisible(custom, 130, 20, true, "custom masks retain unrelated visible pixels");

    NSInteger outsideBaseline = [evaluate(view, @"window.overlayFixture.scroll(450)") integerValue];
    NSDictionary *outside = waitForUpdate(view, outsideBaseline, "fully scrolled out");
    checkVisible(outside, 100, 50, false, "fully scrolled-out native child is completely masked");

    evaluate(view, @"window.overlayFixture.slotted()");
    NSDictionary *slotted = evaluate(view, @"window.overlayFixture.read()");
    reportSnapshot("slotted", [outside[@"version"] integerValue], slotted);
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
