#pragma once
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

// Capture only the owning view. Nested browser views have independent load
// cycles, and waiting on them can deadlock an app that creates them on show.
@interface ElectrobunFirstFrame : NSImageView
@property(nonatomic) BOOL ordered;
@end
@implementation ElectrobunFirstFrame
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

namespace electrobun {
static char firstFrameKey;

inline void cancelPaintedShow(NSWindow *window) {
  ElectrobunFirstFrame *cover = objc_getAssociatedObject(window, &firstFrameKey);
  [cover removeFromSuperview];
  objc_setAssociatedObject(window, &firstFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

inline bool showWhenPainted(WKWebView *view, void (^order)(NSWindow *)) {
  NSWindow *window = view.window;
  if (!window || window.visible || view.hiddenOrHasHiddenAncestor || NSIsEmptyRect(view.bounds)) return false;
  cancelPaintedShow(window);
  ElectrobunFirstFrame *cover = [[ElectrobunFirstFrame alloc] initWithFrame:view.frame];
  objc_setAssociatedObject(window, &firstFrameKey, cover, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  __weak NSWindow *owner = window;
  __weak WKWebView *source = view;
  void (^finish)(NSImage *) = ^(NSImage *image) {
    NSWindow *host = owner;
    WKWebView *page = source;
    if (!host || objc_getAssociatedObject(host, &firstFrameKey) != cover || cover.ordered) return;
    cover.ordered = YES;
    if (host.visible || page.window != host) {
      cancelPaintedShow(host);
      return;
    }
    if (image) {
      cover.frame = page.frame;
      cover.autoresizingMask = page.autoresizingMask;
      cover.imageScaling = NSImageScaleAxesIndependently;
      cover.image = image;
      [page.superview addSubview:cover positioned:NSWindowAbove relativeTo:page];
    }
    order(host);
    // Leave the snapshot over the first visible frames while the live WebKit
    // layers resume. Never intercept input or leave a failed renderer covered.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      NSWindow *current = owner;
      if (current && objc_getAssociatedObject(current, &firstFrameKey) == cover) cancelPaintedShow(current);
    });
  };
  WKSnapshotConfiguration *config = [WKSnapshotConfiguration new];
  config.afterScreenUpdates = YES;
  [view takeSnapshotWithConfiguration:config completionHandler:^(NSImage *image, NSError *error) {
    finish(error ? nil : image);
  }];
  // A page that never produces a snapshot must not trap a hidden window.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ finish(nil); });
  return true;
}
} // namespace electrobun
