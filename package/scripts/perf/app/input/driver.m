// Linked only into temporary fixtures. Input stays within the benchmark
// window on its main queue, without moving the system pointer.
#import <AppKit/AppKit.h>
#import <time.h>
#ifdef INPUT_METAL_TIMING
#import <QuartzCore/QuartzCore.h>
#endif

static const int samples = 20;
static int completed, attempts;

static void press(void);

static void again(unsigned delayMs) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ press(); });
}

// The window action can reach the queue on a later turn. Never inject a
// second steady-state event when a reply is slow. Its full delay counts.
static void observeReply(NSWindow *window, NSString *expected, NSString *reply,
                         uint64_t start, double dispatched) {
    if ([window.title isEqualToString:reply]) {
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        ++completed;
#ifdef INPUT_METAL_TIMING
        // Only accepted dispatches count. Close the last observation
        // window on the same schedule as the other input intervals.
        fprintf(stderr, "Studio dispatch %d %.9f\n", completed, dispatched);
        if (completed > samples) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 33 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                fprintf(stderr, "Studio dispatch end %.9f\n", CACurrentMediaTime());
            });
        }
#endif
        fprintf(stderr, "Studio input %d %llu\n", completed, (unsigned long long)elapsed);
        if (completed <= samples) again(33);
    } else if ([window.title isEqualToString:expected] && completed == 0) {
        again(10);
    } else if ([window.title isEqualToString:expected] &&
               clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < NSEC_PER_SEC) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            observeReply(window, expected, reply, start, dispatched);
        });
    } else {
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
    // The document is ASCII. Set the initial insertion point with a single
    // zero-length replacement. Timed edits use the editor's own moving caret.
    NSRange target = NSMakeRange(completed ? NSNotFound : EDITOR_CARET, 0);
#else
    NSView *view = window.contentView;
    NSPoint center = NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds));
    NSPoint hit = [view convertPoint:center toView:nil];
    NSEvent *pair[2];
    for (int i = 0; i < 2; ++i) {
        pair[i] = [NSEvent mouseEventWithType:i ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown
                    location:hit modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                    windowNumber:window.windowNumber context:nil eventNumber:2*attempts+i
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
