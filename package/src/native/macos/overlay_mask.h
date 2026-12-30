#pragma once

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>

namespace electrobun {

// Construct the same visible region for rendering and native hit testing.
// The incoming rectangles are holes in top-left-origin view-local DIPs.
inline CAShapeLayer *createOverlayMask(CGRect bounds, bool geometryFlipped,
                                       NSArray<NSDictionary *> *rectangles) {
  if (rectangles.count == 0) return nil;
  CGMutablePathRef holes = CGPathCreateMutable();
  for (NSDictionary *rect in rectangles) {
    CGFloat x = [rect[@"x"] doubleValue];
    CGFloat y = [rect[@"y"] doubleValue];
    CGFloat width = [rect[@"width"] doubleValue];
    CGFloat height = [rect[@"height"] doubleValue];
    if (!geometryFlipped) y = bounds.size.height - height - y;
    if (width <= 0 || height <= 0) continue;
    CGRect hole = CGRectMake(x, y, width, height);
    if (!CGRectIntersectsRect(bounds, hole)) continue;
    CGFloat radius = MIN([rect[@"radius"] doubleValue], MIN(width, height) / 2);
    if (radius > 0) CGPathAddRoundedRect(holes, NULL, hole, radius, radius);
    else CGPathAddRect(holes, NULL, CGRectIntersection(bounds, hole));
  }
  // Same-winding rectangles form a union. Subtract once so overlapping
  // menus never reveal the page or require exponential overlap paths.
  CGPathRef outer = CGPathCreateWithRect(bounds, NULL);
  CGPathRef path = CGPathCreateCopyBySubtractingPath(outer, holes, false);
  CGPathRelease(outer);
  CGPathRelease(holes);
  if (!path) return nil;
  CAShapeLayer *mask = [CAShapeLayer layer];
  mask.frame = bounds;
  mask.fillRule = kCAFillRuleEvenOdd;
  mask.path = path;
  CGPathRelease(path);
  return mask;
}

} // namespace electrobun
