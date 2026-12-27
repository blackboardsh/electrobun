// Standalone AppKit smoke. No window, app activation or update request.
#import <Cocoa/Cocoa.h>
#include "applications.mm"
#include "managed_updates_macos.h"
#include <cassert>

static int clicks;
static void openMenu() { clicks++; }

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        assert(!NSApp.isActive);
        NSMenu *bar = [[NSMenu alloc] initWithTitle:@""];
        NSString *title = NSProcessInfo.processInfo.processName;
        NSMenuItem *entry = [bar addItemWithTitle:title action:nil keyEquivalent:@""];
        entry.submenu = [[NSMenu alloc] initWithTitle:title];
        NSApp.mainMenu = bar;
        NSMenu *app = entry.submenu;
        NSMenuItem *custom = [app addItemWithTitle:@"Existing" action:nil keyEquivalent:@""];
        assert(!hopInstallUpdates(nullptr, openMenu));
        assert(app.numberOfItems == 1 && [app itemAtIndex:0] == custom);
        [app removeItem:custom];
        hopInstallDefaultMenu();
        NSMenuItem *quit = [app itemAtIndex:0];
        assert(hopInstallUpdates(nullptr, openMenu));
        assert(!hopInstallUpdates(nullptr, openMenu));
        assert(NSApp.mainMenu == bar && app.numberOfItems == 2);
        assert([app itemAtIndex:1] == quit && quit.action == @selector(terminate:));
        assert([quit.keyEquivalent isEqualToString:@"q"]);
        assert(quit.keyEquivalentModifierMask == NSEventModifierFlagCommand);
        assert(clicks == 0);
        NSInteger index = [app indexOfItemWithTitle:@"Updates…"];
        assert(index >= 0);
        [app performActionForItemAtIndex:index];
        assert(clicks == 1);
        hopUpdateLabel("Cancel Update Download…");
        assert([app indexOfItemWithTitle:@"Cancel Update Download…"] == index);
        [app performActionForItemAtIndex:index];
        assert(clicks == 2);
        assert(!NSApp.isActive);
        puts("AppKit Updates menu passed");
    }
}
