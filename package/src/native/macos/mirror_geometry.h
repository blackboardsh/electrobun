#pragma once

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@protocol ElectrobunMirrorPresentationOwner <NSObject>
- (BOOL)allowsMirrorPresentationRepairForView:(NSView *)view;
@end

static const char electrobunMirrorGeometryKey = 0;

// AppKit can copy a layer-backed NSView's parked native frame into its backing
// layer during a later layout pass. Keep the visible origin independently so
// presentation and hit testing recover without resizing the renderer or
// rebuilding its clipping mask.
@interface ElectrobunMirrorGeometry : NSObject {
@private
  NSRect _renderFrame;
  BOOL _mirrored;
}
@property(nonatomic, readonly) BOOL mirrored;
@property(nonatomic, weak) id<ElectrobunMirrorPresentationOwner> presentationOwner;
- (NSRect)renderFrameForView:(NSView *)view;
- (void)setMirrored:(BOOL)enabled forView:(NSView *)view;
- (void)setRenderFrame:(NSRect)frame forView:(NSView *)view;
- (void)repairPresentationForView:(NSView *)view;
@end

@implementation ElectrobunMirrorGeometry
- (BOOL)mirrored {
  return _mirrored;
}

- (NSRect)renderFrameForView:(NSView *)view {
  if (!view)
    return NSZeroRect;
  // WebKit remains authoritative while interactive, including inspector and
  // fullscreen layouts that can change the native frame independently.
  NSRect frame = view.frame;
  // AppKit can also resize a parked view. Preserve that live size while
  // retaining the visible origin independently of backing-layer geometry.
  if (_mirrored)
    frame.origin = _renderFrame.origin;
  return frame;
}

- (void)repairPresentationForView:(NSView *)view {
  CALayer *layer = view.layer;
  if (!_mirrored || !layer)
    return;
  id<ElectrobunMirrorPresentationOwner> owner = self.presentationOwner;
  if (owner && ![owner allowsMirrorPresentationRepairForView:view])
    return;

  // Translate the current layer frame to the saved origin. Using the existing
  // frame/position relationship preserves its anchor, bounds and transform.
  CGRect frame = layer.frame;
  CGPoint position = layer.position;
  CGPoint restored = CGPointMake(position.x + _renderFrame.origin.x - frame.origin.x,
                                 position.y + _renderFrame.origin.y - frame.origin.y);
  if (CGPointEqualToPoint(position, restored))
    return;

  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  layer.position = restored;
  [CATransaction commit];
}

- (void)setMirrored:(BOOL)enabled forView:(NSView *)view {
  if (!view)
    return;
  // The view retains only the geometry policy, which holds no view reference
  // and only a weak owner. Native lifecycle hooks can recover its presentation
  // without introducing an owner/view retain cycle.
  objc_setAssociatedObject(view, &electrobunMirrorGeometryKey, self,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (_mirrored == enabled) {
    [self repairPresentationForView:view];
    return;
  }

  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  if (enabled) {
    _renderFrame = view.frame;
    _mirrored = YES;
    view.frame = CGRectOffset(_renderFrame, -20000, -20000);
    [self repairPresentationForView:view];
  } else {
    NSRect frame = [self renderFrameForView:view];
    _mirrored = NO;
    view.frame = frame;
  }
  [CATransaction commit];
}

- (void)setRenderFrame:(NSRect)frame forView:(NSView *)view {
  if (!view)
    return;
  objc_setAssociatedObject(view, &electrobunMirrorGeometryKey, self,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  _renderFrame = frame;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  if (_mirrored) {
    view.frame = NSMakeRect(-20000, -20000, frame.size.width, frame.size.height);
    [self repairPresentationForView:view];
  } else {
    view.frame = frame;
  }
  [CATransaction commit];
}
@end

static inline void electrobunRepairMirrorPresentationForView(NSView *view) {
  ElectrobunMirrorGeometry *geometry =
      objc_getAssociatedObject(view, &electrobunMirrorGeometryKey);
  [geometry repairPresentationForView:view];
}
