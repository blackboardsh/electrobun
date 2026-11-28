#pragma once

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>

namespace electrobun {

// Construct the same visible region for rendering and native hit testing.
// The incoming rectangles are holes in top-left-origin view-local DIPs.
inline CAShapeLayer *createOverlayMask(CGRect bounds, bool geometryFlipped,
                                       NSArray<NSDictionary *> *rectangles) {
  if (rectangles.count == 0) return nil;
  NSMutableArray<NSValue *> *paths = [NSMutableArray array];
  for (NSDictionary *rect in rectangles) {
    CGFloat x = [rect[@"x"] doubleValue];
    CGFloat y = [rect[@"y"] doubleValue];
    CGFloat width = [rect[@"width"] doubleValue];
    CGFloat height = [rect[@"height"] doubleValue];
    if (!geometryFlipped) y = bounds.size.height - height - y;
    NSRect newRect = NSMakeRect(x, y, width, height);
    NSMutableArray<NSValue *> *overlaps = [NSMutableArray array];
    for (NSValue *value in paths) {
      NSRect overlap = NSIntersectionRect(value.rectValue, newRect);
      if (!NSIsEmptyRect(overlap)) [overlaps addObject:[NSValue valueWithRect:overlap]];
    }
    [paths addObject:[NSValue valueWithRect:newRect]];
    [paths addObjectsFromArray:overlaps];
  }
  CAShapeLayer *mask = [CAShapeLayer layer];
  mask.frame = bounds;
  CGMutablePathRef path = CGPathCreateMutable();
  CGPathAddRect(path, NULL, bounds);
  for (NSValue *value in paths) CGPathAddRect(path, NULL, value.rectValue);
  mask.fillRule = kCAFillRuleEvenOdd;
  mask.path = path;
  CGPathRelease(path);
  return mask;
}

} // namespace electrobun
