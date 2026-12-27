#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>

#include <cstdio>
#include <functional>
#include "window_geometry.h"
#include "window_controls.h"
#include "window_input.h"
#include "mirror_geometry.h"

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

static void pumpApplication(double seconds)
{
    const double deadline = NSProcessInfo.processInfo.systemUptime + seconds;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]
                inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
        }
    }
}

static bool nearPoint(NSPoint a, NSPoint b)
{
    return std::abs(a.x - b.x) < 0.000001 && std::abs(a.y - b.y) < 0.000001;
}

static void testMirrorGeometry()
{
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 300, 420, 300)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 300)];
    container.wantsLayer = YES;
    window.contentView = container;
    const NSRect initial = NSMakeRect(17, 23, 340, 220);
    ElectrobunWebView *webView = [[ElectrobunWebView alloc] initWithFrame:initial
        configuration:[WKWebViewConfiguration new]];
    webView.autoresizingMask = NSViewNotSizable;
    [container addSubview:webView];
    webView.wantsLayer = YES;
    ElectrobunMirrorGeometry *geometry = [ElectrobunMirrorGeometry new];
    [geometry setMirrored:YES forView:webView];

    // This exact startup order makes AppKit synchronize the layer to the
    // parked NSView on the first presentation. No layer corruption is injected.
    [window makeKeyAndOrderFront:nil];
    [webView loadHTMLString:@"<!doctype html><style>body{margin:0;background:orange}</style><h1>Mirror layout regression</h1>"
        baseURL:nil];
    pumpApplication(0.4);
    CHECK(nearPoint(webView.layer.frame.origin, initial.origin),
        "first native presentation keeps a mirrored WebKit layer at its visible origin");
    CHECK(NSEqualRects([geometry renderFrameForView:webView], initial),
        "mirrored hit-test geometry does not inherit AppKit's parked origin");
    [geometry setMirrored:NO forView:webView];
    CHECK(NSEqualRects(webView.frame, initial), "startup unmirror restores the intended frame");
    NSView *hit = [container hitTest:NSMakePoint(initial.origin.x + 10, initial.origin.y + 10)];
    CHECK(hit == webView || [hit isDescendantOf:webView],
        "the real AppKit hit-test reaches WebKit after unmirroring");

    // A real native frame-size change synchronizes the backing layer before
    // another draw. Input and unmirror must already use the intended origin,
    // while retaining the native size change rather than restoring stale size.
    [geometry setMirrored:YES forView:webView];
    const NSRect resized = NSMakeRect(29, 31, 310, 190);
    [geometry setRenderFrame:resized forView:webView];
    [webView setFrameSize:NSMakeSize(311, 191)];
    const NSRect externallyResized = NSMakeRect(29, 31, 311, 191);
    CHECK(NSEqualRects([geometry renderFrameForView:webView], externallyResized),
        "hit-test geometry preserves its origin and follows native size changes before drawing");
    CHECK(NSPointInRect(NSMakePoint(339.5, 221.5), [geometry renderFrameForView:webView]),
        "new native bounds are hittable before a redraw");
    [geometry setMirrored:NO forView:webView];
    CHECK(NSEqualRects(webView.frame, externallyResized),
        "unmirror before redraw preserves the native size and visible origin");

    CALayer *layer = webView.layer;
    CAShapeLayer *mask = [CAShapeLayer layer];
    CGPathRef maskPath = CGPathCreateWithRect(CGRectMake(5, 7, 80, 60), NULL);
    mask.path = maskPath;
    layer.mask = mask;
    layer.opacity = 0.75;
    const CGFloat scale = layer.contentsScale;
    [geometry setMirrored:YES forView:webView];
    // AppKit performs another backing synchronization on remove/readd.
    [webView removeFromSuperview];
    [container addSubview:webView];
    webView.needsDisplay = YES;
    [window displayIfNeeded];
    pumpApplication(0.2);
    CHECK(nearPoint(webView.layer.frame.origin, externallyResized.origin),
        "native remove/readd and drawing retain the intended mirrored presentation");
    CHECK(webView.layer == layer && layer.mask == mask && layer.opacity == 0.75 &&
          layer.contentsScale == scale && CGPathEqualToPath(mask.path, maskPath),
        "presentation repair preserves the renderer layer, clipping mask, opacity, and backing scale");
    [geometry setMirrored:YES forView:webView];
    [geometry setMirrored:NO forView:webView];
    CHECK(NSEqualRects(webView.frame, externallyResized),
        "repeated mirror requests never replace canonical geometry with a parked frame");
    const NSRect interactive = NSMakeRect(41, 43, 280, 170);
    webView.frame = interactive;
    CHECK(NSEqualRects([geometry renderFrameForView:webView], interactive),
        "unmirrored native layouts remain authoritative");
    CGPathRelease(maskPath);
    [window close];
}

static void testWindowControls()
{
    using namespace electrobun;
    auto make = []() {
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 120, 270, 210)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:YES];
        w.releasedWhenClosed = NO;
        return w;
    };
    NSWindow *parent = make(), *child = make();
    auto identify = [](NSWindow *) -> uint32_t { return 7; };
    CHECK(liveWindow((__bridge void *)child, 7, identify) == child, "hidden windows resolve by pointer and ID");
    CHECK(!liveWindow((__bridge void *)child, 8, identify), "a mismatched window ID is stale");
    CHECK(!liveWindow(reinterpret_cast<void *>(1), 7, identify), "stale pointer is never dereferenced");

    NSRect before = child.frame;
    CHECK(setContentLimits(child, 320, 240, 420, 300) == 0, "apply content limits");
    CHECK(NSEqualSizes(child.contentView.bounds.size, NSMakeSize(320, 240)), "minimum excludes titlebar");
    CHECK(NSMaxY(child.frame) == NSMaxY(before), "changing limits preserves top edge");
    NSRect large = NSMakeRect(50, 60, 800, 700);
    NSRect bounded = constrainWindowFrame(child, large);
    CHECK(NSMaxY(bounded) == NSMaxY(large) &&
        NSEqualSizes([child contentRectForFrameRect:bounded].size, NSMakeSize(420, 300)),
        "programmatic resize respects maximum and keeps top edge");
    CHECK(setContentLimits(child, 200, 0, 110, 150) == 5 && child.contentMaxSize.width == 420,
        "invalid range preserves last valid limits");
    CHECK(setContentLimits(child, 0, 0, 200, 0) == 0 && child.contentView.bounds.size.width == 200,
        "limits can move below a previous minimum");
    CHECK(setContentLimits(child, 0, 0, 0, 0) == 0 && NSEqualRects(constrainWindowFrame(child, large), large),
        "reset clears constraints");
    NSView *content = child.contentView;
    [child standardWindowButton:NSWindowCloseButton].hidden = YES;
    const auto initial = child.styleMask;
    CHECK(setResizable(child, false) == 0 && child.styleMask == (initial & ~NSWindowStyleMaskResizable),
        "only the resizable bit changes");
    CHECK(setResizable(child, true) == 0 && child.styleMask == initial && child.contentView == content &&
        [child standardWindowButton:NSWindowCloseButton].hidden, "retain native view and hidden controls");

    [parent makeKeyAndOrderFront:nil];
    CHECK(setOwner(child, parent, true) == 0 && !child.visible && !parent.attachedSheet,
        "hidden modal does not show or disable its owner");
    CHECK(setOwner(parent, child, false) == 5, "hidden relationships still reject cycles");
    [child orderFront:nil];
    windowShown(child);
    CHECK(parent.attachedSheet == child, "visible modal is a native AppKit sheet");
    suspendOwnership(child);
    [child orderOut:nil];
    CHECK(!parent.attachedSheet && !child.visible, "hide dismisses sheet");
    [child orderFront:nil];
    windowShown(child);
    CHECK(parent.attachedSheet == child, "show restores sheet modality");
    CHECK(setOwner(child, nil, false) == 0 && !parent.attachedSheet && child.visible,
        "detach keeps sheet visible as a standalone window");
    CHECK(setOwner(child, parent, false) == 0 && child.parentWindow == parent,
        "modeless child uses native parent ordering");
    id closeToken = [NSNotificationCenter.defaultCenter
        addObserverForName:NSWindowWillCloseNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { windowClosing(note.object); }];
    NSWindow *sheet = make();
    [NSApp activateIgnoringOtherApps:YES];
    [sheet makeKeyAndOrderFront:nil];
    CHECK(setOwner(sheet, parent, true) == 0 && parent.attachedSheet == sheet,
        "attach already visible modal");
    pumpApplication(0.1);
    const bool focused = sheet.keyWindow;
    [sheet close];
    CHECK(!parent.attachedSheet && !owner(sheet), "closing a sheet resumes owner interaction");
    if (focused)
        CHECK(waitUntil([&] { return parent.keyWindow; }, 2.0), "focused modal returns focus to owner");
    NSWindow *survivor = make();
    [survivor orderFront:nil];
    CHECK(setOwner(survivor, parent, true) == 0 && parent.attachedSheet == survivor,
        "owner can present another sheet after close");
    [parent close];
    CHECK(child.visible && !child.parentWindow && !owner(child), "modeless child survives owner close");
    CHECK(survivor.visible && !survivor.sheetParent && !owner(survivor), "modal child survives owner close");
    [NSNotificationCenter.defaultCenter removeObserver:closeToken];
    [survivor close];
    [child close];
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        testWindowControls();
        testMirrorGeometry();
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
            std::puts("PASS: macOS mirror presentation/input, full-size refit, embedded Metal backing, and inspector geometry");
    }
    return failures ? 1 : 0;
}
