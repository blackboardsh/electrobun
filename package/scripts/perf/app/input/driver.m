// Linked only into the temporary input fixture's wrapper. All events go through
// the fixture NSWindow on its main queue, without moving the system pointer.
#import <AppKit/AppKit.h>
#import <time.h>

static const int samples = 20;
static int completed, attempts;

static void press(void);

static void again(unsigned delayMs) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ press(); });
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
    NSString *reply = [NSString stringWithFormat:@"Spark probe %d", completed + 1];
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [window sendEvent:pair[0]];
    [window sendEvent:pair[1]];
    // setTitle in the guest click callback enqueues a main-thread action.
    // Check the title behind that action to measure the entire response path.
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([window.title isEqualToString:reply]) {
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            ++completed;
            fprintf(stderr, "Studio input %d %llu\n", completed, (unsigned long long)elapsed);
            if (completed <= samples) again(33);
        } else if (completed == 0) {
            again(10);
        } else {
            fprintf(stderr, "Studio input failed\n");
        }
    });
}

__attribute__((constructor)) static void scheduleProbe(void) {
    again(10);
}
