// Standalone AppKit test. No window, application activation, or system-wide events.
#import <Cocoa/Cocoa.h>
#include <cassert>
#include "applications.mm"

@interface SparkQuitVeto : NSObject <NSApplicationDelegate>
@property(nonatomic) NSUInteger attempts;
@end
@implementation SparkQuitVeto
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    self.attempts++;
    return NSTerminateCancel;
}
@end

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        assert(!NSApp.isActive);
        SparkQuitVeto *guard = [SparkQuitVeto new];
        NSApp.delegate = guard;
        NSEvent *quit = [NSEvent keyEventWithType:NSEventTypeKeyDown
            location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0
            windowNumber:0 context:nil characters:@"q" charactersIgnoringModifiers:@"q"
            isARepeat:NO keyCode:12];
        assert(NSApp.mainMenu.numberOfItems == 0);
        assert(![NSApp.mainMenu performKeyEquivalent:quit]);
        assert(guard.attempts == 0);
        hopInstallDefaultMenu();
        NSMenu *bar = NSApp.mainMenu;
        assert(bar.numberOfItems == 1);
        NSMenu *app = [bar itemAtIndex:0].submenu;
        assert(app.numberOfItems == 1);
        NSMenuItem *item = [app itemAtIndex:0];
        assert(item.action == @selector(terminate:));
        assert(item.target == nil);
        assert([item.title hasPrefix:@"Quit "]);
        assert([bar performKeyEquivalent:quit]);
        assert(guard.attempts == 1);
        [app performActionForItemAtIndex:0];
        assert(guard.attempts == 2);
        hopInstallDefaultMenu();
        assert(NSApp.mainMenu == bar && app.numberOfItems == 1);
        // A running programmatic app has a bar with an empty app submenu.
        NSMenu *shell = [[NSMenu alloc] initWithTitle:@""];
        NSString *title = NSProcessInfo.processInfo.processName;
        NSMenuItem *root = [shell addItemWithTitle:title action:nil keyEquivalent:@""];
        NSMenu *empty = [[NSMenu alloc] initWithTitle:title];
        root.submenu = empty;
        NSApp.mainMenu = shell;
        hopInstallDefaultMenu();
        hopInstallDefaultMenu();
        assert(NSApp.mainMenu == shell && shell.numberOfItems == 1);
        assert(root.submenu == empty && empty.numberOfItems == 1);
        NSMenuItem *fallback = [empty itemAtIndex:0];
        assert(fallback.action == @selector(terminate:) && fallback.target == nil);
        assert([fallback.keyEquivalent isEqualToString:@"q"]);
        assert(fallback.keyEquivalentModifierMask == NSEventModifierFlagCommand);
        NSMenu *custom = [[NSMenu alloc] initWithTitle:@"Custom"];
        NSMenuItem *original = [custom addItemWithTitle:@"App" action:nil keyEquivalent:@""];
        original.submenu = [[NSMenu alloc] initWithTitle:@"App"];
        NSApp.mainMenu = custom;
        hopInstallDefaultMenu();
        assert(NSApp.mainMenu == custom && custom.numberOfItems == 1);
        assert([custom itemAtIndex:0] == original && original.submenu.numberOfItems == 0);
        assert(!NSApp.isActive);
        puts("Command-Q and Quit reached delegate, vetoes and custom menu preserved");
    }
}
