#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>

#include <cstdio>
#include <functional>
#include "window_geometry.h"

static unsigned failures = 0;
#define CHECK(condition, message) do { \
    if (!(condition)) { std::fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (false)

// The geometry policy dispatches through a renderer-owned resize method. This
// adapter records those calls while laying out real AppKit/WebKit/Metal views.
@interface GeometryView : NSObject <ElectrobunWindowSizedView>
@property(nonatomic, strong) NSView *nsView;
@property(nonatomic, assign) BOOL fullSize;
@property(nonatomic, assign) BOOL isRemoved;
@property(nonatomic, assign) NSUInteger resizeCount;
@end

@implementation GeometryView
- (void)resize:(NSRect)frame withMasksJSON:(const char *)masksJSON
{
    CHECK(masksJSON && !masksJSON[0], "full-size refit supplies an empty mask list");
    self.resizeCount++;
    self.nsView.frame = frame;
}
@end

// Simulate changing backing factors without requiring two physical monitors.
// The real NSWindow and CAMetalLayer still perform view/layer conversion.
@interface GeometryWindow : NSWindow
@property(nonatomic, assign) CGFloat simulatedScale;
@end
@implementation GeometryWindow
- (CGFloat)backingScaleFactor { return self.simulatedScale ?: 1; }
@end

static bool waitUntil(const std::function<bool()> &condition, double seconds)
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!condition() && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return condition();
}

static GeometryView *addView(NSWindow *window, NSView *nativeView, BOOL fullSize)
{
    GeometryView *view = [GeometryView new];
    view.nsView = nativeView;
    view.fullSize = fullSize;
    [window.contentView addSubview:nativeView];
    return view;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        GeometryWindow *window = [[GeometryWindow alloc]
            initWithContentRect:NSMakeRect(80, 80, 720, 520)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 720, 520)];
        window.simulatedScale = 1;

        WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
        [configuration.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
        WKWebView *webView = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
            configuration:configuration];
        webView.autoresizingMask = NSViewNotSizable;
        GeometryView *mainView = addView(window, webView, YES);

        NSView *embedded = [[NSView alloc] initWithFrame:NSMakeRect(21, 34, 113, 87)];
        embedded.wantsLayer = YES;
        embedded.layer = [CAMetalLayer layer];
        ((CAMetalLayer *)embedded.layer).device = MTLCreateSystemDefaultDevice();
        CALayer *mask = [CALayer layer];
        embedded.layer.mask = mask;
        GeometryView *embeddedView = addView(window, embedded, NO);
        GeometryView *removedView = addView(window,
            [[NSView alloc] initWithFrame:NSMakeRect(1, 2, 3, 4)], YES);
        removedView.isRemoved = YES;
        GeometryView *detachedView = [GeometryView new];
        detachedView.fullSize = YES;
        detachedView.nsView = [[NSView alloc] initWithFrame:NSMakeRect(2, 3, 4, 5)];
        NSArray<id<ElectrobunWindowSizedView>> *views =
            @[mainView, embeddedView, removedView, detachedView];

        // Reproduce a stale main-view frame while the window/content frame is
        // already correct, then invoke the same policy used by screen/backing
        // notifications. No window resize is used to repair the view.
        electrobunRefitWindowViews(window, views);
        CHECK(NSEqualRects(webView.frame, window.contentView.bounds),
            "stale main webview refits to content bounds without a window resize");
        CHECK(mainView.resizeCount == 1, "main view uses its renderer resize method");
        CHECK(removedView.resizeCount == 0 && detachedView.resizeCount == 0,
            "removed and detached views are not resized");

        NSRect embeddedFrame = embedded.frame;
        const NSRect originalWindowFrame = window.frame;
        for (CGFloat scale : {2.0, 1.0, 2.0}) {
            window.simulatedScale = scale;
            webView.frame = NSMakeRect(0, 0, 240, 160);
            electrobunRefitWindowViews(window, views);
            CAMetalLayer *layer = (CAMetalLayer *)embedded.layer;
            CHECK(NSEqualRects(webView.frame, window.contentView.bounds),
                "backing-factor changes repair stale full-size view geometry");
            CHECK(NSEqualRects(window.frame, originalWindowFrame),
                "refitting never perturbs the native window frame");
            CHECK(NSEqualRects(embedded.frame, embeddedFrame) && embeddedView.resizeCount == 0,
                "embedded DOM frame is preserved");
            CHECK(layer.mask == mask, "embedded clipping mask is preserved");
            CHECK(layer.contentsScale == scale &&
                CGSizeEqualToSize(layer.drawableSize,
                    CGSizeMake(embedded.bounds.size.width * scale, embedded.bounds.size.height * scale)),
                "embedded Metal drawable pixels follow the backing factor");
        }

        // Exercise WebKit's real docked-inspector layout. A screen/backing
        // refit must not expand the inspected page over the inspector.
        [embedded removeFromSuperview];
        [removedView.nsView removeFromSuperview];
        [webView loadHTMLString:@"<h1>Window geometry regression</h1>" baseURL:nil];
        [window orderFront:nil];
        waitUntil([&] { return !webView.loading; }, 5);
        id inspector = electrobunInspectorForWebView(webView);
        SEL show = NSSelectorFromString(@"show");
        SEL attach = NSSelectorFromString(@"attach");
        CHECK([inspector respondsToSelector:show] && [inspector respondsToSelector:attach],
            "WebKit inspector can be attached for the layout regression");
        if ([inspector respondsToSelector:show] && [inspector respondsToSelector:attach]) {
            ((void (*)(id, SEL))objc_msgSend)(inspector, show);
            ((void (*)(id, SEL))objc_msgSend)(inspector, attach);
            const bool attached = waitUntil([&] {
                return electrobunAttachedInspectorView(webView) &&
                    webView.frame.size.height < window.contentView.bounds.size.height;
            }, 10);
            CHECK(attached, "WebKit reserves geometry for its attached inspector");
            if (attached) {
                const NSRect inspectedFrame = webView.frame;
                const NSUInteger resizeCount = mainView.resizeCount;
                electrobunRefitWindowViews(window, views);
                CHECK(NSEqualRects(webView.frame, inspectedFrame) && mainView.resizeCount == resizeCount,
                    "screen/backing refit preserves WebKit's docked inspector split");
            }
            SEL close = NSSelectorFromString(@"close");
            if ([inspector respondsToSelector:close])
                ((void (*)(id, SEL))objc_msgSend)(inspector, close);
        }
        [window close];
        if (!failures)
            std::puts("PASS: macOS full-size refit, embedded Metal backing, and inspector geometry");
    }
    return failures ? 1 : 0;
}
