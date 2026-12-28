#import <AppKit/AppKit.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include "screen_api.h"
#include "global_shortcuts.h"

#define CHECK(condition, message) do { if (!(condition)) { \
  fprintf(stderr, "FAIL: %s\n", message); exit(1); } } while (0)

@interface StartupInputView : NSView
@property(nonatomic) int mouseEvents;
@property(nonatomic) int keyEvents;
@end
@implementation StartupInputView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event { ++self.mouseEvents; }
- (void)keyDown:(NSEvent *)event { ++self.keyEvents; }
@end

static std::atomic<bool> stopping{false};
static electrobun::MacDisplayChanges changes(stopping);
static unsigned revision = 0, calls = 0, snapshots = 0;

static NSArray<NSDictionary *> *testScreens() {
  CHECK(NSThread.isMainThread, "screen snapshots run on the UI thread");
  snapshots++;
  return @[@{@"id": @1, @"scaleFactor": @(revision + 1)}];
}

static void testScreenChanges() {
  auto notify = [] {
    [NSNotificationCenter.defaultCenter
        postNotificationName:NSApplicationDidChangeScreenParametersNotification object:NSApp];
  };
  changes.set(nullptr);
  notify();
  CHECK(snapshots == 0, "no observer installed by default");
  changes.set([] { ++calls; }, testScreens);
  notify();
  CHECK(calls == 0, "initial and unchanged screen lists do not wake the host");
  ++revision;
  notify();
  notify();
  CHECK(calls == 1, "one wake for a scale change");
  changes.set([] {
    CHECK(NSThread.isMainThread, "screen changes arrive on the UI thread");
    ++calls;
    changes.set(nullptr);
  }, testScreens);
  ++revision;
  notify();
  const unsigned reads = snapshots;
  ++revision;
  notify();
  changes.set(nullptr);
  CHECK(calls == 2 && snapshots == reads, "replacement and reentrant unsubscribe stop observation");
  changes.set([] { ++calls; }, testScreens);
  stopping.store(true);
  ++revision;
  notify();
  changes.set(nullptr);
  CHECK(calls == 2, "shutdown suppresses callbacks before UI teardown");
  electrobun::freeMacOSDisplayJSON(nullptr);
}

int main() {
  @autoreleasepool {
    // Exercise the ordering reported in #598: the runtime worker uses Screen
    // and GlobalShortcut before NSApplication or the first window is created.
    std::atomic<bool> complete{false};
    auto *completePointer = &complete;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @autoreleasepool {
        for (int iteration = 0; iteration < 5; ++iteration) {
          const char *allJSON = electrobun::copyMacOSDisplaysJSON(false);
          const char *primaryJSON = electrobun::copyMacOSDisplaysJSON(true);
          NSArray *all = [NSJSONSerialization JSONObjectWithData:
              [[NSString stringWithUTF8String:allJSON] dataUsingEncoding:NSUTF8StringEncoding]
              options:0 error:nil];
          NSDictionary *primary = [NSJSONSerialization JSONObjectWithData:
              [[NSString stringWithUTF8String:primaryJSON] dataUsingEncoding:NSUTF8StringEncoding]
              options:0 error:nil];
          electrobun::freeMacOSDisplayJSON(allJSON);
          electrobun::freeMacOSDisplayJSON(primaryJSON);
          CHECK([all isKindOfClass:[NSArray class]] && all.count > 0, "worker sees a real screen");
          CHECK([primary[@"isPrimary"] boolValue], "primary display is present");
          CHECK([primary[@"bounds"][@"width"] intValue] > 0, "screen geometry is valid");
          NSDictionary *point = [NSJSONSerialization JSONObjectWithData:
              [electrobun::macOSCursorPointJSON() dataUsingEncoding:NSUTF8StringEncoding]
              options:0 error:nil];
          CHECK(point[@"x"] && point[@"y"], "worker can query pointer position");
        }
        electrobun::MacGlobalShortcuts shortcuts;
        shortcuts.setCallback([](const char *) {});
        CHECK(shortcuts.registerAccelerator("Control+Option+Shift+F19"), "register before first window");
        shortcuts.clear();
        completePointer->store(true);
      }
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!complete.load() && deadline.timeIntervalSinceNow > 0)
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    CHECK(complete.load(), "pre-window Screen/Shortcut calls complete");

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp finishLaunching];
    testScreenChanges();
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(40, 40, 240, 160)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    StartupInputView *view = [[StartupInputView alloc] initWithFrame:window.contentView.bounds];
    window.contentView = view;
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    CHECK(window.firstResponder == view, "first window accepts keyboard focus");

    // Deliver native AppKit events through NSApplication's normal event route.
    // This requires neither Accessibility nor input-monitoring permissions.
    NSEvent *mouse = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
        location:NSMakePoint(20, 20) modifierFlags:0 timestamp:0 windowNumber:window.windowNumber
        context:nil eventNumber:1 clickCount:1 pressure:1];
    NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil
        characters:@"a" charactersIgnoringModifiers:@"a" isARepeat:NO keyCode:0];
    [NSApp sendEvent:mouse];
    [NSApp sendEvent:key];
    CHECK(view.mouseEvents == 1, "first window receives native mouse input");
    CHECK(view.keyEvents == 1, "first window receives native keyboard input");
    [window close];
    fprintf(stdout, "PASS: worker Screen/Shortcut calls before first window preserve native input\n");
  }
}
