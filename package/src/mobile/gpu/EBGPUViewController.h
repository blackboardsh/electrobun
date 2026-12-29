#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Hosts the linked Spark component using resources under <app bundle>/spark.
API_AVAILABLE(ios(15.0))
@interface EBGPUViewController : UIViewController

/// Request a frame after an external update. May be called from any queue.
- (void)wake;

/// Request a frame and run one UIKit update in the same presentation transaction.
/// Also runs if the view is up to date (no repaint), or showing a renderer error.
/// Main thread only. A new request replaces the previous one. Pass nil to cancel.
- (void)afterNextFrame:(nullable dispatch_block_t)completion;

/// Main-thread diagnostics. The first frame counts once submitted for presentation.
@property(nonatomic, readonly) BOOL hasRenderedFrame;
@property(nonatomic, readonly) NSInteger rendererBackend; // 0 unavailable, 1 Metal, 2 CPU
@end

NS_ASSUME_NONNULL_END
