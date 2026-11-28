#pragma once

#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <WebKit/WebKit.h>

#include "inspector_layout.h"

@protocol ElectrobunWindowSizedView <NSObject>
@property(nonatomic, readonly) NSView *nsView;
@property(nonatomic, readonly) BOOL fullSize;
@property(nonatomic, readonly) BOOL isRemoved;
- (void)resize:(NSRect)frame withMasksJSON:(const char *)masksJSON;
@end

static inline void electrobunRefreshMetalBacking(NSView *view)
{
    if (![view.layer isKindOfClass:[CAMetalLayer class]] || !view.window)
        return;

    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    const CGFloat scale = view.window.backingScaleFactor;
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(view.bounds.size.width * scale,
                                    view.bounds.size.height * scale);
    [view setNeedsDisplay:YES];
}

// Screen and backing changes can update the content geometry without a
// windowDidResize notification. Keep this operation shared by all three
// delegate callbacks; using each renderer's resize entry point also notifies
// CEF and updates GPU surfaces.
static inline void electrobunRefitWindowViews(
    NSWindow *window, NSArray<id<ElectrobunWindowSizedView>> *views)
{
    NSView *container = window.contentView;
    if (!container)
        return;

    // A resize can synchronously call application code; snapshot the list so
    // removing a view during a callback does not invalidate enumeration.
    for (id<ElectrobunWindowSizedView> view in [views copy]) {
        NSView *nativeView = view.nsView;
        if (view.isRemoved || !nativeView || nativeView.superview != container)
            continue;

        // WebKit owns the split between its page and a docked inspector.
        // Refitting the inspected view to the entire container obscures it.
        const BOOL hasInspector = [nativeView isKindOfClass:[WKWebView class]] &&
            electrobunAttachedInspectorView((WKWebView *)nativeView);
        if (view.fullSize && !hasInspector)
            [view resize:container.bounds withMasksJSON:""];

        // Embedded GPU views retain their DOM frame and clipping mask when
        // only the backing scale changes, but still need new pixel dimensions.
        electrobunRefreshMetalBacking(nativeView);
    }
}
