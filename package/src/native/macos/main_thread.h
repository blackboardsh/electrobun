#pragma once

#import <Foundation/Foundation.h>

namespace electrobun {

// AppKit and Carbon initialization must happen on the UI thread even when a
// synchronous SDK request arrives before the first application window.
static inline void runMacOSMainThread(void (^operation)(void)) {
  if ([NSThread isMainThread]) {
    operation();
  } else {
    dispatch_sync(dispatch_get_main_queue(), operation);
  }
}

} // namespace electrobun
