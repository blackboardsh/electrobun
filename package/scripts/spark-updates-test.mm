// This translation unit is linked only by test-spark-updates-macos.mjs.
#import <Cocoa/Cocoa.h>
#include <unistd.h>

extern "C" void recordDecision(const char *event) {
    NSString *home = [NSString stringWithUTF8String:getenv("HOME")];
    NSString *allowed = [NSString stringWithContentsOfFile:[home stringByAppendingPathComponent:@"permit"]
                                                  encoding:NSUTF8StringEncoding error:nil];
    if (![allowed isEqualToString:NSBundle.mainBundle.bundleIdentifier]) _exit(3);
    if (!strcmp(event, "mounted")) {
        NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
        NSString *mark = [home stringByAppendingPathComponent:[@"mounted-" stringByAppendingString:version]];
        // A rollback may relaunch the old binary. Never start the script twice.
        FILE *once = fopen(mark.fileSystemRepresentation, "wx");
        if (!once) _exit(6);
        fclose(once);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 55 * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ _exit(7); });
    }
    FILE *log = fopen([home stringByAppendingPathComponent:@"events"].fileSystemRepresentation, "a");
    if (!log) _exit(4);
    fprintf(log, "%s %d %d\n", event, getpid(), getppid());
    fclose(log);
}

extern "C" void chooseUpdates() {
    NSMenu *menu = [NSApp.mainMenu itemAtIndex:0].submenu;
    NSInteger index = [menu indexOfItemWithTitle:@"Updates…"];
    if (!menu || index < 0 || ![menu itemAtIndex:index].enabled ||
        [menu indexOfItemWithTarget:nil andAction:@selector(terminate:)] < 0 ||
        !NSThread.isMainThread || NSApp.isActive) {
        recordDecision("missing-menu-or-active");
        _exit(5);
    }
    recordDecision("menu");
    [menu performActionForItemAtIndex:index];
}
