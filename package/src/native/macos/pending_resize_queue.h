#pragma once

#import <Foundation/Foundation.h>

#include <mutex>
#include <unordered_set>

// A resize can outlive both the view's native hierarchy and global tracking.
// Retain each queued view, including after drain() transfers the batch to its
// caller. Cancelling an entry cannot invalidate a batch already being drained.
// The caller must still skip removed views before touching native resources.
class PendingViewResizeQueue {
public:
  void enqueue(id view) {
    if (!view) return;
    std::lock_guard<std::mutex> lock(mutex_);
    if (identities_.insert((__bridge void *)view).second) {
      if (!views_) views_ = [[NSMutableArray alloc] init];
      [views_ addObject:view];
    }
  }

  NSArray *drain() {
    std::lock_guard<std::mutex> lock(mutex_);
    NSArray *batch = views_;
    views_ = nil;
    identities_.clear();
    return batch;
  }

  void remove(id view) {
    if (!view) return;
    // Release a cancelled view after unlocking: its dealloc may itself cancel
    // other queued views. Keep this reference even under ARC optimization.
    __attribute__((objc_precise_lifetime)) id removed = nil;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (identities_.erase((__bridge void *)view)) {
        NSUInteger index = [views_ indexOfObjectIdenticalTo:view];
        removed = views_[index];
        [views_ removeObjectAtIndex:index];
      }
    }
  }

  bool empty() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return identities_.empty();
  }

private:
  mutable std::mutex mutex_;
  std::unordered_set<void *> identities_;
  NSMutableArray *views_ = nil;
};
