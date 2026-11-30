#import <Foundation/Foundation.h>

#include <atomic>
#include <cstdio>
#include <thread>
#include <vector>

#include "pending_resize_queue.h"

static int failures = 0;
static std::atomic<unsigned> destroyed{0};
#define CHECK(condition, message) do { \
  if (!(condition)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (false)

@interface ResizeProbe : NSObject {
@public
  PendingViewResizeQueue *queueAtDeallocation;
}
@property(nonatomic) BOOL removed;
@property(nonatomic) unsigned applied;
@end

@implementation ResizeProbe
// Equal objects are still distinct native views: deduplicate by identity.
- (BOOL)isEqual:(id)other { return [other isKindOfClass:ResizeProbe.class]; }
- (NSUInteger)hash { return 1; }
- (void)dealloc {
  if (queueAtDeallocation) {
    CHECK(queueAtDeallocation->empty(), "cancelled view dealloc may re-enter the unlocked queue");
  }
  ++destroyed;
}
@end

static void queuedLifetime() {
  PendingViewResizeQueue queue;
  __weak ResizeProbe *weakView;
  unsigned before = destroyed;
  @autoreleasepool {
    ResizeProbe *view = [ResizeProbe new];
    weakView = view;
    queue.enqueue(nil);
    queue.enqueue(view);
    queue.enqueue(view);
    view = nil;
    CHECK(weakView != nil, "queue retains a view after native owners release it");
    __attribute__((objc_precise_lifetime)) NSArray *batch = queue.drain();
    CHECK(batch.count == 1, "repeated requests coalesce by view identity");
    CHECK(queue.empty(), "drain transfers every pending entry");
    CHECK(weakView != nil, "drained batch retains the view");
  }
  CHECK(weakView == nil, "finished batch releases the view");
  CHECK(destroyed == before + 1, "view is destroyed exactly once");
}

static void cancellationLifetime() {
  PendingViewResizeQueue queue;
  __weak ResizeProbe *weakView;
  @autoreleasepool {
    ResizeProbe *view = [ResizeProbe new];
    weakView = view;
    queue.enqueue(view);
    view = nil;
    queue.remove(weakView);
    CHECK(queue.empty(), "cancelling removes the pending entry");
    CHECK(queue.drain().count == 0, "cancelled view is not returned by drain");
  }
  CHECK(weakView == nil, "cancelling releases the queue's ownership");
}

static void removalDuringDrain() {
  PendingViewResizeQueue queue;
  __weak ResizeProbe *weakView;
  @autoreleasepool {
    ResizeProbe *view = [ResizeProbe new];
    weakView = view;
    queue.enqueue(view);
    __attribute__((objc_precise_lifetime)) NSArray<ResizeProbe *> *batch = queue.drain();
    // The view closes after the batch is taken. Removing a pending entry alone
    // cannot protect a raw-pointer batch from this exact lifetime transition.
    view.removed = YES;
    queue.remove(view);
    view = nil;
    CHECK(weakView != nil, "closed view remains valid until its batch finishes");
    for (ResizeProbe *candidate in batch) {
      if (candidate.removed) continue;
      ++candidate.applied;
    }
    CHECK(weakView.applied == 0, "retained removed view must not resize retired resources");
    // A later request belongs to a separate batch, without invalidating this one.
    queue.enqueue(weakView);
    queue.remove(weakView);
    CHECK(batch.count == 1 && weakView != nil, "cancelling next batch preserves current batch");
  }
  CHECK(weakView == nil, "drained removed view is eventually released");
}

static void cancellationDeallocReentry() {
  PendingViewResizeQueue queue;
  unsigned before = destroyed;
  @autoreleasepool {
    ResizeProbe *view = [ResizeProbe new];
    view->queueAtDeallocation = &queue;
    queue.enqueue(view);
    // The queue owns this otherwise-unretained pointer until remove takes its
    // temporary strong reference. Destruction must happen after it unlocks.
    __unsafe_unretained ResizeProbe *queued = view;
    view = nil;
    queue.remove(queued);
  }
  CHECK(destroyed == before + 1, "cancellation releases the last reference without deadlock");
}

static void concurrentEnqueue() {
  PendingViewResizeQueue queue;
  @autoreleasepool {
    ResizeProbe *first = [ResizeProbe new];
    ResizeProbe *second = [ResizeProbe new];
    std::vector<std::thread> producers;
    for (unsigned i = 0; i < 8; ++i) {
      producers.emplace_back([&queue, first, second] {
        @autoreleasepool {
          for (unsigned j = 0; j < 1000; ++j) {
            queue.enqueue(first);
            queue.enqueue(second);
          }
        }
      });
    }
    for (auto &producer : producers) producer.join();
    NSArray *batch = queue.drain();
    CHECK(batch.count == 2, "concurrent enqueue keeps both equal but distinct views once");
    CHECK(batch[0] == first && batch[1] == second, "enqueue order is preserved");
    CHECK(queue.empty(), "concurrent batch drains completely");
    queue.enqueue(first);
    CHECK(queue.drain().count == 1, "view may be enqueued in a later cycle");
  }
}

int main() {
  queuedLifetime();
  cancellationLifetime();
  removalDuringDrain();
  cancellationDeallocReentry();
  concurrentEnqueue();
  if (failures) return 1;
  std::puts("PASS: macOS pending resize queue owns queued and drained views");
  return 0;
}
