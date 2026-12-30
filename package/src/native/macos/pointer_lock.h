#pragma once
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>

namespace electrobun {
// Main thread only. AppKit continues delivering mouse deltas even though
// Quartz no longer moves the on-screen pointer.
class MacPointerLock {
    NSWindow *owner = nil;
    id monitor = nil, blur = nil, close = nil;
    bool accepted = false;
    double dx = 0, dy = 0;

    void release() {
        if (!owner) return;
        [NSEvent removeMonitor:monitor];
        [NSNotificationCenter.defaultCenter removeObserver:blur];
        [NSNotificationCenter.defaultCenter removeObserver:close];
        monitor = blur = close = nil;
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
        owner.acceptsMouseMovedEvents = accepted;
        owner = nil;
    }

public:
    bool update(NSWindow *window, uint32_t operation, double *delta) {
        if (operation == 1) {
            if (owner || !window.keyWindow || !window.visible || window.ignoresMouseEvents ||
                CGAssociateMouseAndMouseCursorPosition(false) != kCGErrorSuccess) return false;
            owner = window;
            dx = dy = 0;
            accepted = window.acceptsMouseMovedEvents;
            window.acceptsMouseMovedEvents = YES;
            [NSCursor hide];
            auto *center = NSNotificationCenter.defaultCenter;
            blur = [center addObserverForName:NSWindowDidResignKeyNotification object:window
                queue:nil usingBlock:^(NSNotification *) { release(); }];
            close = [center addObserverForName:NSWindowWillCloseNotification object:window
                queue:nil usingBlock:^(NSNotification *) { release(); }];
            monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved |
                NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
                NSEventMaskOtherMouseDragged | NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
                    if (event.type == NSEventTypeKeyDown) {
                        if (event.keyCode == 53) release();
                    } else if (owner.keyWindow) {
                        dx += event.deltaX;
                        dy += event.deltaY;
                    }
                    return event;
                }];
            if (!monitor) { release(); return false; }
            return true;
        }
        if (owner != window) return false;
        if (!operation || !window.keyWindow || !window.visible) { release(); return false; }
        delta[0] = dx;
        delta[1] = dy;
        dx = dy = 0;
        return true;
    }
};
} // namespace electrobun
