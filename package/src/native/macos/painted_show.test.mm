#include "painted_show.h"
#include <cassert>
#include <cstdio>

static void awaitCondition(BOOL (^predicate)(void)) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!predicate() && deadline.timeIntervalSinceNow > 0) {
    [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    [NSApp updateWindows];
  }
  assert(predicate());
}

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    NSRect rect = NSMakeRect(100, 100, 320, 240);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:rect
      styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.backgroundColor = NSColor.redColor;
    WKWebView *page = [[WKWebView alloc] initWithFrame:window.contentView.bounds];
    [window.contentView addSubview:page];
    [page loadHTMLString:@"<body style='background:#00ff00'>ready" baseURL:nil];
    awaitCondition(^BOOL { return !page.loading && page.estimatedProgress == 1; });
    assert(!window.visible);
    // A nested view created later should not supply the primary page's pixels.
    WKWebView *nested = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
    [window.contentView addSubview:nested];
    __block int shows = 0;
    assert(electrobun::showWhenPainted(page, ^(NSWindow *) { ++shows; }));
    electrobun::cancelPaintedShow(window);
    assert(electrobun::showWhenPainted(page, ^(NSWindow *host) {
      [host orderFrontRegardless];
      [host display];
      ElectrobunFirstFrame *cover = objc_getAssociatedObject(host, &electrobun::firstFrameKey);
      assert(cover.image && cover.window == host && host.visible);
      NSBitmapImageRep *pixels = [cover bitmapImageRepForCachingDisplayInRect:cover.bounds];
      [cover cacheDisplayInRect:cover.bounds toBitmapImageRep:pixels];
      NSColor *center = [[pixels colorAtX:pixels.pixelsWide / 2 y:pixels.pixelsHigh / 2]
        colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
      fprintf(stderr, "First visible cover RGB: %.2f %.2f %.2f\n", center.redComponent, center.greenComponent, center.blueComponent);
      assert(center.greenComponent > 0.8 && center.redComponent < 0.2 && center.blueComponent < 0.2);
      ++shows;
    }));
    awaitCondition(^BOOL { return shows && !objc_getAssociatedObject(window, &electrobun::firstFrameKey); });
    assert(shows == 1 && !electrobun::showWhenPainted(page, ^(NSWindow *) {}));
    [window close];
  }
}
