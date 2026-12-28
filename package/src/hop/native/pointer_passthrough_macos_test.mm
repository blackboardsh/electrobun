#import <Cocoa/Cocoa.h>
#include "pointer_passthrough.h"
#include <cassert>

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 80, 80)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        assert(!window.ignoresMouseEvents);
        assert(!hopEnablePointerPassthrough(nullptr, false));
        assert(hopEnablePointerPassthrough((__bridge void *)window, true));
        assert(window.ignoresMouseEvents && !window.visible);
        puts("AppKit pointer passthrough passed");
    }
}
