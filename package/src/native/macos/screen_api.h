#pragma once

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include "main_thread.h"
#include <atomic>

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

// Called only on the main thread. Compare native values instead of serialized
// dictionaries, whose keys need not be written in the same order.
static inline NSArray<NSDictionary *> *macOSDisplaySnapshot() {
  NSArray<NSScreen *> *screens = [NSScreen screens];
  const CGFloat primaryHeight = screens.firstObject.frame.size.height;
  const CGDirectDisplayID primaryId = CGMainDisplayID();
  NSMutableArray *displays = [NSMutableArray arrayWithCapacity:screens.count];
  for (NSScreen *screen in screens)
    [displays addObject:macOSDisplayInfo(screen, primaryHeight, primaryId)];
  return displays;
}

// Return an owned C string, matching the native Screen ABI. Capture the screen
// list and all its properties in one UI-thread turn so callers cannot cause
// AppKit to initialize on the runtime thread before the first window.
static inline const char *copyMacOSDisplaysJSON(bool primaryOnly) {
  __block char *result = nullptr;
  runMacOSMainThread(^{
    @autoreleasepool {
      NSArray<NSDictionary *> *displays = macOSDisplaySnapshot();
      id payload = displays;
      if (primaryOnly) {
        payload = @{};
        for (NSDictionary *display in displays) {
          if ([display[@"isPrimary"] boolValue]) {
            payload = display;
            break;
          }
        }
      }
      NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
      NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
      result = strdup(json.UTF8String ?: (primaryOnly ? "{}" : "[]"));
    }
  });
  return result;
}

static inline void freeMacOSDisplayJSON(const char *json) {
  free(const_cast<char *>(json));
}

// Confined to the main queue. Never create an observer for apps which only
// query Screen. The callback may reenter and unsubscribe during delivery.
class MacDisplayChanges {
public:
  using Wake = void (*)(void);
  using Snapshot = NSArray<NSDictionary *> *(*)();

  explicit MacDisplayChanges(const std::atomic<bool> &stopping) : stopping(stopping) {}

  void set(Wake handler, Snapshot snapshot = macOSDisplaySnapshot) {
    if (token) {
      [NSNotificationCenter.defaultCenter removeObserver:token];
      token = nil;
      previous = nil;
    }
    const uint64_t current = ++generation;
    if (!handler) return;
    previous = snapshot();
    token = [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidChangeScreenParametersNotification
                    object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *) {
      if (current != generation || stopping.load()) return;
      NSArray<NSDictionary *> *next = snapshot();
      if ([previous isEqualToArray:next]) return;
      previous = next;
      handler();
    }];
  }

private:
  const std::atomic<bool> &stopping;
  uint64_t generation = 0;
  id token = nil;
  NSArray<NSDictionary *> *previous = nil;
};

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
