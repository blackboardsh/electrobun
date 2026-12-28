#pragma once

#import <AppKit/AppKit.h>

// One registration per attachment, independent of Core's appearance listener.
// The owning view stores it before the synchronous initial delivery.
@interface EBUIMotionObserver : NSObject
- (void)observe:(NSNotificationCenter *)center
       snapshot:(bool (^)(void))snapshot
         change:(void (^)(EBUIMotionObserver *, bool))change;
@end

@implementation EBUIMotionObserver {
  NSNotificationCenter *_center;
  id _token;
}

- (void)observe:(NSNotificationCenter *)center
       snapshot:(bool (^)(void))snapshot
         change:(void (^)(EBUIMotionObserver *, bool))change {
  if (!center) return;
  _center = center;
  __weak EBUIMotionObserver *weakSelf = self;
  __block int last = -1;
  void (^sample)(NSNotification *) = ^(NSNotification *) {
    EBUIMotionObserver *current = weakSelf;
    if (!current) return;
    const bool reduced = snapshot();
    if (last == reduced) return;
    last = reduced;
    change(current, reduced);
  };
  _token = [center addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                              object:nil queue:NSOperationQueue.mainQueue usingBlock:sample];
  sample(nil);
}

- (void)dealloc {
  if (_token) [_center removeObserver:_token];
}
@end
