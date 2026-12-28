// The application menu is independent of the guest's GPU view and status items.
// Skip an app-supplied menu. Never install a global shortcut or event monitor.
#import <Cocoa/Cocoa.h>

@interface SparkUpdateCommand : NSObject
@property(nonatomic) void (*callback)(void);
@end
@implementation SparkUpdateCommand
- (void)run:(id)sender {
    if (self.callback) self.callback();
}
@end

static NSMenuItem *sparkUpdateItem;
static SparkUpdateCommand *sparkUpdateTarget;

extern "C" bool hopInstallUpdates(void *, void (*callback)(void)) {
    if (!NSApp || !NSThread.isMainThread || !callback || sparkUpdateItem) return false;
    NSMenu *bar = NSApp.mainMenu;
    if (bar.numberOfItems != 1) return false;
    NSMenu *app = [bar itemAtIndex:0].submenu;
    // Only augment the plain desktop menu installed by hopInstallDefaultMenu.
    if (app.numberOfItems != 1 || [app itemAtIndex:0].action != @selector(terminate:)) return false;
    sparkUpdateTarget = [SparkUpdateCommand new];
    sparkUpdateTarget.callback = callback;
    sparkUpdateItem = [[NSMenuItem alloc] initWithTitle:@"Updates…" action:@selector(run:) keyEquivalent:@""];
    sparkUpdateItem.target = sparkUpdateTarget;
    [app insertItem:sparkUpdateItem atIndex:0];
    return true;
}

extern "C" void hopUpdateLabel(const char *title) {
    if (NSThread.isMainThread && sparkUpdateItem)
        sparkUpdateItem.title = [NSString stringWithUTF8String:title];
}
