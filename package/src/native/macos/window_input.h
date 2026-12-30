#pragma once

#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <cmath>
#include "mirror_geometry.h"

// WKWebView otherwise activates a background window without delivering the
// first click. Custom titlebars and ordinary page controls both need that click.
@interface ElectrobunWebView : WKWebView
@end

@implementation ElectrobunWebView
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
  (void)event;
  return YES;
}
- (void)viewWillDraw {
  [super viewWillDraw];
  // AppKit can synchronize its backing layer to our parked view after layout.
  // Repair after that synchronization, before the visible frame is drawn.
  electrobunRepairMirrorPresentationForView(self);
}
@end

namespace electrobun {

inline void performTitlebarDoubleClick(NSWindow *window, NSString *action) {
  if (!window || window.attachedSheet)
    return;
  if ([action isEqualToString:@"Minimize"]) {
    if (window.styleMask & NSWindowStyleMaskMiniaturizable)
      [window performMiniaturize:nil];
  } else if (!action || [action isEqualToString:@"Maximize"] ||
             [action isEqualToString:@"Zoom"]) {
    if (window.styleMask & NSWindowStyleMaskResizable)
      [window performZoom:nil];
  } else if ([action isEqualToString:@"Fill"]) {
    // AppKit's native Fill/restore action is distinct from Zoom and has no
    // public equivalent. Like Chromium's custom titlebar, feature-detect it;
    // never silently substitute a different action on older macOS versions.
    SEL fill = NSSelectorFromString(@"_zoomFill:");
    if ((window.styleMask & NSWindowStyleMaskResizable) &&
        [window respondsToSelector:fill]) {
      using FillAction = void (*)(id, SEL, id);
      reinterpret_cast<FillAction>([window methodForSelector:fill])(window, fill,
                                                                  nil);
    }
  }
  // "None" and future unknown preferences intentionally do nothing.
}

} // namespace electrobun

// DOM hit testing reaches the native bridge asynchronously. Keep the original
// mouse-down event on its owning window so AppKit receives that event, not a
// synthetic event or whichever unrelated event happens to be current later.
@interface ElectrobunInputWindow : NSWindow
@property(nonatomic, strong) NSEvent *electrobunMouseDown;
@property(nonatomic, assign) double electrobunMouseDownTimestamp;
@property(nonatomic, assign) BOOL electrobunMouseReleased;
@property(nonatomic, assign) BOOL electrobunDoubleClickRequested;
@property(nonatomic, assign) BOOL electrobunMouseDragged;
- (void)electrobunRecordMouseEvent:(NSEvent *)event;
- (void)electrobunBeginWindowMove;
- (void)electrobunBeginWindowMoveWithTimestamp:(double)timestamp
                                  clickCount:(uint32_t)clickCount;
- (BOOL)electrobunHasPressedMouseButton;
- (void)electrobunPerformTitlebarDoubleClick;
@end

@implementation ElectrobunInputWindow {
  NSRect _beforeTransparentZoom;
  NSRect _transparentZoomTarget;
}

// AppKit can lose its saved frame on a clear, full-size content window.
// Keep the restore point only while the window remains at our zoom target.
- (BOOL)electrobunHasZoomTarget {
  return !self.opaque && !(self.styleMask & NSWindowStyleMaskFullScreen) &&
         !NSIsEmptyRect(_transparentZoomTarget) && NSEqualRects(self.frame, _transparentZoomTarget);
}

- (BOOL)isZoomed {
  return [self electrobunHasZoomTarget] || [super isZoomed];
}

- (void)zoom:(id)sender {
  if (self.opaque || !(self.styleMask & NSWindowStyleMaskResizable) ||
      (self.styleMask & NSWindowStyleMaskFullScreen) || !self.screen) {
    [super zoom:sender];
    return;
  }
  if ([self electrobunHasZoomTarget]) {
    _transparentZoomTarget = NSZeroRect;
    [self setFrame:_beforeTransparentZoom display:YES];
    return;
  }
  _transparentZoomTarget = NSZeroRect;
  NSRect before = self.frame;
  BOOL restoring = [super isZoomed];
  [super zoom:sender];
  if (!restoring && !NSEqualRects(before, self.frame)) {
    _beforeTransparentZoom = before;
    _transparentZoomTarget = self.frame;
  }
}

- (void)electrobunClearMouseDown {
  self.electrobunMouseDown = nil;
  self.electrobunMouseDownTimestamp = 0;
  self.electrobunMouseReleased = NO;
  self.electrobunDoubleClickRequested = NO;
  self.electrobunMouseDragged = NO;
}

- (void)electrobunPerformTitlebarDoubleClick {
  electrobun::performTitlebarDoubleClick(
      self, [[NSUserDefaults standardUserDefaults]
                stringForKey:@"AppleActionOnDoubleClick"]);
}

- (void)electrobunRecordMouseEvent:(NSEvent *)event {
  if (event.windowNumber != self.windowNumber)
    return;
  if (event.type == NSEventTypeLeftMouseDown) {
    [self electrobunClearMouseDown];
    // Control-click is the native context-menu gesture, never a window drag.
    if (!(event.modifierFlags & NSEventModifierFlagControl)) {
      self.electrobunMouseDown = event;
      // DOM event.timeStamp uses performance.timeOrigin; translate NSEvent's
      // system-uptime clock to the same epoch-millisecond domain at capture.
      self.electrobunMouseDownTimestamp =
          (NSDate.date.timeIntervalSince1970 - NSProcessInfo.processInfo.systemUptime +
           event.timestamp) * 1000.0;
    }
  } else if (event.type == NSEventTypeLeftMouseDragged &&
             self.electrobunMouseDown) {
    NSPoint start = self.electrobunMouseDown.locationInWindow;
    NSPoint current = event.locationInWindow;
    if (hypot(current.x - start.x, current.y - start.y) > 4.0) {
      self.electrobunMouseDragged = YES;
      if (self.electrobunDoubleClickRequested) {
        NSEvent *original = self.electrobunMouseDown;
        [self electrobunClearMouseDown];
        if ([self electrobunHasPressedMouseButton])
          [self performWindowDragWithEvent:original];
      }
    }
  } else if (event.type == NSEventTypeLeftMouseUp &&
             self.electrobunMouseDown) {
    self.electrobunMouseReleased = YES;
    if (self.electrobunDoubleClickRequested) {
      BOOL activate = !self.electrobunMouseDragged && event.clickCount == 2;
      [self electrobunClearMouseDown];
      if (activate)
        [self electrobunPerformTitlebarDoubleClick];
    } else if (self.electrobunMouseDown.clickCount != 2) {
      [self electrobunClearMouseDown];
    }
  }
}

- (void)sendEvent:(NSEvent *)event {
  [self electrobunRecordMouseEvent:event];
  [super sendEvent:event];
}

- (BOOL)electrobunHasPressedMouseButton {
  return (NSEvent.pressedMouseButtons & 1) != 0;
}

- (void)electrobunBeginWindowMoveWithTimestamp:(double)timestamp
                                  clickCount:(uint32_t)clickCount {
  // The browser request may have waited behind work while a newer mouse-down
  // reached AppKit. Never bind a request for that older gesture to a new click.
  // Browser timer precision can round timestamps; allow that small difference.
  if (!std::isfinite(timestamp) || timestamp <= 0 ||
      !self.electrobunMouseDown ||
      clickCount != self.electrobunMouseDown.clickCount ||
      std::abs(timestamp - self.electrobunMouseDownTimestamp) > 20.0)
    return;
  [self electrobunBeginWindowMove];
}

- (void)electrobunBeginWindowMove {
  NSEvent *original = self.electrobunMouseDown;
  if (!original)
    return;
  if (!self.movable || self.attachedSheet) {
    [self electrobunClearMouseDown];
    return;
  }
  if (original.clickCount == 2 && !self.electrobunMouseDragged) {
    if (self.electrobunMouseReleased) {
      // A quick double-click can release before the DOM bridge reaches us.
      // Only accept a recent pair; stale app requests must not resize a window.
      BOOL recent = NSProcessInfo.processInfo.systemUptime - original.timestamp
                    <= [NSEvent doubleClickInterval];
      [self electrobunClearMouseDown];
      if (recent)
        [self electrobunPerformTitlebarDoubleClick];
    } else {
      // Match AppKit: activate on release, and allow a subsequent actual drag
      // to cancel the double-click action.
      self.electrobunDoubleClickRequested = YES;
    }
    return;
  }
  BOOL released = self.electrobunMouseReleased;
  [self electrobunClearMouseDown];
  if (!released && [self electrobunHasPressedMouseButton])
    [self performWindowDragWithEvent:original];
}

- (void)resignKeyWindow {
  [self electrobunClearMouseDown];
  [super resignKeyWindow];
}

- (void)close {
  [self electrobunClearMouseDown];
  [super close];
}
@end
