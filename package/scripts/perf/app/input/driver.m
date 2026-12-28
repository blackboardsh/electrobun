// Linked only into temporary fixtures. Input stays within the benchmark
// window on its main queue, without moving the system pointer.
#import <AppKit/AppKit.h>
#import <time.h>
#ifdef INPUT_METAL_TIMING
#import <QuartzCore/QuartzCore.h>
#endif

static const int samples = 20;
static int completed, attempts;
#if defined(EDITOR_CARET) && defined(INPUT_METAL_TIMING)
static uint64_t insertNs, firstPollNs;
static unsigned polls;
static BOOL settled;
#import <objc/runtime.h>
typedef void (*SetTitleFn)(id, SEL, NSString *);
static SetTitleFn originalTitle;
static uint64_t titleStartNs, titleEndNs;
static void measureTitle(id win, SEL command, NSString *title) {
    uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    originalTitle(win, command, title);
    titleStartNs = t;
    titleEndNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
static void instrumentTitle(NSWindow *window) {
    if (originalTitle) return;
    Class cls = window.class;
    SEL key = @selector(setTitle:);
    Method m = class_getInstanceMethod(cls, key);
    originalTitle = (SetTitleFn)method_getImplementation(m);
    class_replaceMethod(cls, key, (IMP)measureTitle, method_getTypeEncoding(m));
}
// A dependent integer loop directly after the reported acknowledgment.
// Measure scheduling and effective CPU speed. Does not query hardware counters.
static uint64_t afterReply(void) {
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t cycles = 49152;
    __asm__ volatile("1: subs %0, %0, #1\n b.ne 1b" : "+r"(cycles) : : "cc");
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
}
#endif

#ifndef EDITOR_CARET
// Same wrapper entry point used by the native Spark mask hit-test probe.
// A resize can park the native input view offscreen while its layer stays
// visible. Synthetic clicks have no preceding physical pointer movement.
@interface NSView (StudioPointerRouting)
- (void)updateActiveWebviewForMousePosition:(NSPoint)point;
@end

static NSView *targetAt(NSView *view, NSPoint local) {
    return [view hitTest:[view convertPoint:local toView:view.superview]];
}

static const char *classNameOf(id object) {
    return object ? NSStringFromClass([object class]).UTF8String : "nil";
}

static BOOL routeClick(NSView *view, NSPoint center) {
    Class input = NSClassFromString(@"WGPUInputView");
    BOOL routes = [view respondsToSelector:@selector(updateActiveWebviewForMousePosition:)];
#ifdef STUDIO_TEST_PARK
    if (completed == 17) {
        if (routes) [view updateActiveWebviewForMousePosition:NSMakePoint(-1, -1)];
        if (!routes || [targetAt(view, center) isKindOfClass:input]) {
            fprintf(stderr, "Studio input failed to park the native input view\n");
            return NO;
        }
    }
#endif
    NSView *before = targetAt(view, center);
    if ([before isKindOfClass:input]) return YES;
    if (routes) [view updateActiveWebviewForMousePosition:center];
    NSView *after = targetAt(view, center);
    BOOL ready = [after isKindOfClass:input];
    if (completed || ready) {
        fprintf(stderr, "Studio %s click %d hit %s -> %s, responder %s\n",
                ready ? "routed" : "input failed", completed + 1,
                classNameOf(before), classNameOf(after), classNameOf(view.window.firstResponder));
    }
    return ready;
}
#endif

static void press(void);

static void again(unsigned delayMs) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ press(); });
}

// The window action can reach the queue on a later turn. Never inject a
// second steady-state event when a reply is slow. Its full delay counts.
static void observeReply(NSWindow *window, NSString *expected, NSString *reply,
                         uint64_t start, double dispatched) {
#if defined(EDITOR_CARET) && defined(INPUT_METAL_TIMING)
    if (polls++ == 0) firstPollNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
#endif
    if ([window.title isEqualToString:reply]) {
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        ++completed;
#ifdef INPUT_METAL_TIMING
        // Only accepted dispatches count. Close the last observation
        // window on the same schedule as the other input intervals.
#ifdef EDITOR_CARET
        fprintf(stderr, "Studio editor %d %llu %llu %u %llu %llu %llu %llu\n", completed, (unsigned long long)insertNs, (unsigned long long)firstPollNs, polls, (unsigned long long)elapsed,
                (unsigned long long)(titleStartNs > start ? titleStartNs - start : 0),
                (unsigned long long)(titleEndNs - titleStartNs), (unsigned long long)afterReply());
#endif
        fprintf(stderr, "Studio dispatch %d %.9f\n", completed, dispatched);
        if (completed > samples) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, EDITOR_GAP_MS * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                fprintf(stderr, "Studio dispatch end %.9f\n", CACurrentMediaTime());
            });
        }
#endif
        fprintf(stderr, "Studio input %d %llu\n", completed, (unsigned long long)elapsed);
        if (completed <= samples) again(EDITOR_GAP_MS);
    } else if ([window.title isEqualToString:expected] && completed == 0) {
        again(10);
    } else if ([window.title isEqualToString:expected] &&
               clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < NSEC_PER_SEC) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            observeReply(window, expected, reply, start, dispatched);
        });
    } else {
#ifndef EDITOR_CARET
        NSView *view = window.contentView;
        NSPoint center = NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds));
        fprintf(stderr, "Studio click %d event %d final hit %s, responder %s\n",
                completed + 1, attempts, classNameOf(targetAt(view, center)), classNameOf(window.firstResponder));
#endif
        fprintf(stderr, "Studio input failed expected '%s', observed '%s' in window %ld, visible %d, key %d\n",
                reply.UTF8String, window.title.UTF8String, (long)window.windowNumber, window.isVisible, window.isKeyWindow);
    }
}

static void press(void) {
    // At startup, the window can be available before its view has a layout.
    if (++attempts > 250) {
        fprintf(stderr, "Studio input timeout\n");
        return;
    }
    NSString *expected = [NSString stringWithFormat:@"Spark probe %d", completed];
    NSWindow *window = nil;
    for (NSWindow *candidate in NSApp.windows) {
        if (candidate.isVisible && [candidate.title isEqualToString:expected]) {
            window = candidate;
            break;
        }
    }
    if (!window) {
        again(10);
        return;
    }
#ifdef EDITOR_CARET
    id<NSTextInputClient> editor = (id)window.firstResponder;
    if (![window.firstResponder respondsToSelector:@selector(insertText:replacementRange:)]) {
        again(10);
        return;
    }
#if defined(INPUT_METAL_TIMING) && EDITOR_DELAY_MS > 0
    if (!settled) {
        settled = YES;
        again(EDITOR_DELAY_MS);
        return;
    }
#endif
    // The document is ASCII. Set the initial insertion point with a single
    // zero-length replacement. Timed edits use the editor's own moving caret.
#ifdef INPUT_METAL_TIMING
    instrumentTitle(window);
    titleStartNs = titleEndNs = 0;
#endif
    NSRange target = NSMakeRange(completed ? NSNotFound : EDITOR_CARET, 0);
#else
    NSView *view = window.contentView;
    NSPoint center = NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds));
    if (!routeClick(view, center)) {
        if (completed == 0) again(10);
        return; // A missed steady-state target already failed the launch.
    }
    NSPoint hit = [view convertPoint:center toView:nil];
    // One event number identifies the down/up pair of a single click.
    NSEvent *pair[2];
    for (int i = 0; i < 2; ++i) {
        pair[i] = [NSEvent mouseEventWithType:i ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown
                    location:hit modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                    windowNumber:window.windowNumber context:nil eventNumber:attempts
                    clickCount:1 pressure:i ? 0 : 1];
    }
#endif
    NSString *reply = [NSString stringWithFormat:@"Spark probe %d", completed + 1];
#ifdef INPUT_METAL_TIMING
    // Use the same monotonic timebase as the native Metal presenter.
    const double dispatched = CACurrentMediaTime();
#else
    const double dispatched = 0;
#endif
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#ifdef EDITOR_CARET
    [editor insertText:@"x" replacementRange:target];
#ifdef INPUT_METAL_TIMING
    insertNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
    polls = 0;
#endif
#else
    [window sendEvent:pair[0]];
    [window sendEvent:pair[1]];
#endif
    dispatch_async(dispatch_get_main_queue(), ^{
        observeReply(window, expected, reply, start, dispatched);
    });
}

__attribute__((constructor)) static void scheduleProbe(void) {
    again(10);
}
