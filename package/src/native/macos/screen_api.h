#pragma once

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include "main_thread.h"

namespace electrobun {

static inline NSDictionary *macOSDisplayInfo(NSScreen *screen,
                                             CGFloat primaryHeight,
                                             CGDirectDisplayID primaryId) {
  const CGDirectDisplayID displayId =
      [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
  const NSRect frame = screen.frame;
  const NSRect work = screen.visibleFrame;
  return @{
    @"id": @(displayId),
    @"bounds": @{
      @"x": @((int)frame.origin.x),
      @"y": @((int)(primaryHeight - NSMaxY(frame))),
      @"width": @((int)frame.size.width), @"height": @((int)frame.size.height)
    },
    @"workArea": @{
      @"x": @((int)work.origin.x),
      @"y": @((int)(primaryHeight - NSMaxY(work))),
      @"width": @((int)work.size.width), @"height": @((int)work.size.height)
    },
    @"scaleFactor": @(screen.backingScaleFactor),
    @"isPrimary": @(displayId == primaryId)
  };
}

// Return an owned C string, matching the native Screen ABI. Capture the screen
// list and all its properties in one UI-thread turn so callers cannot cause
// AppKit to initialize on the runtime thread before the first window.
static inline const char *copyMacOSDisplaysJSON(bool primaryOnly) {
  __block char *result = nullptr;
  runMacOSMainThread(^{
    @autoreleasepool {
      NSArray<NSScreen *> *screens = [NSScreen screens];
      const CGFloat primaryHeight = screens.firstObject.frame.size.height;
      const CGDirectDisplayID primaryId = CGMainDisplayID();
      NSMutableArray *displays = [NSMutableArray array];
      NSDictionary *primary = @{};
      for (NSScreen *screen in screens) {
        NSDictionary *display = macOSDisplayInfo(screen, primaryHeight, primaryId);
        [displays addObject:display];
        if ([display[@"isPrimary"] boolValue]) primary = display;
      }
      NSData *data = [NSJSONSerialization dataWithJSONObject:primaryOnly ? primary : displays
                                                   options:0 error:nil];
      NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
      result = strdup(json.UTF8String ?: (primaryOnly ? "{}" : "[]"));
    }
  });
  return result;
}

static inline NSString *macOSCursorPointJSON() {
  __block NSString *result = nil;
  runMacOSMainThread(^{
    @autoreleasepool {
      const NSPoint point = [NSEvent mouseLocation];
      const CGFloat primaryHeight = [NSScreen screens].firstObject.frame.size.height;
      NSDictionary *coordinates = @{
        @"x": @((int)point.x), @"y": @((int)(primaryHeight - point.y))
      };
      NSData *data = [NSJSONSerialization dataWithJSONObject:coordinates options:0 error:nil];
      result = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"x\":0,\"y\":0}";
    }
  });
  return result;
}

} // namespace electrobun
