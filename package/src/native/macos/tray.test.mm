// Real offscreen menu objects, fake status item and no popup or system tray.
#include "tray.h"
#include <cassert>
#include <string>
#include <vector>

@interface TrayFixture : NSObject
@property(nonatomic, strong) NSMenu *menu;
@property(nonatomic, strong) NSButton *button;
@end
@implementation TrayFixture
@end

@interface TrayProbe : EBTrayTarget
@property(nonatomic) NSPoint point;
@property(nonatomic) unsigned popups;
@property(nonatomic) BOOL hidden;
@end
@implementation TrayProbe
- (BOOL)frame:(NSRect *)frame primaryHeight:(CGFloat *)height {
  *frame = NSMakeRect(-170, 1120, 24, 20);
  *height = 1080;
  return !self.hidden;
}
- (void)showMenu:(NSPoint)point {
  self.point = point;
  ++self.popups;
}
@end

static std::vector<std::string> clicks;
static void legacy(uint32_t, const char *) { abort(); }
static void detail(uint32_t, const char *) { abort(); }
static void capture(electrobun::StatusItemHandler handler, uint32_t id, const char *data) {
  assert(id == 71 && NSThread.isMainThread);
  assert(handler == legacy || handler == detail);
  clicks.push_back(std::string(handler == legacy ? "legacy:" : "detail:") + data);
}

static void drain(TrayProbe *probe) {
  NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:1];
  while (probe.queued && limit.timeIntervalSinceNow > 0)
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  assert(!probe.queued);
}

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    electrobun::configureMenuCallbackDispatcher(capture);
    TrayFixture *fixture = [TrayFixture new];
    fixture.button = [NSButton new];
    TrayProbe *probe = [TrayProbe new];
    probe.item = (NSStatusItem *)fixture;
    probe.trayId = 71;
    probe.legacy = legacy;
    objc_setAssociatedObject(fixture, &trayTargetKey, probe, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void *ptr = (__bridge void *)fixture;
    assert(electrobunSetTrayTooltip(ptr, "Hello") == 0 && [fixture.button.toolTip isEqual:@"Hello"]);
    assert(electrobunSetTrayTooltip(ptr, "\xff") == 5 && [fixture.button.toolTip isEqual:@"Hello"]);
    assert(electrobunSetTrayTooltip(ptr, "") == 0 && !fixture.button.toolTip);
    assert(electrobunPopupTrayMenu(ptr, 0, 0, 0) == 1);
    assert(electrobunSetTrayClickHandler(ptr, detail) == 0);
    auto modifiers = electrobun::trayModifiers(NSEventModifierFlagShift | NSEventModifierFlagOption |
                                               NSEventModifierFlagCommand | NSEventModifierFlagCapsLock);
    [probe activate:1 modifiers:modifiers];
    assert((clicks == std::vector<std::string>{"detail:{\"button\":1,\"modifiers\":13}", "legacy:"}));
    clicks.clear();
    assert(electrobunUpdateTrayMenu(ptr, R"([{"label":"Open","action":"open","enabled":true}])") == 0);
    NSMenu *old = probe.menu;
    assert(!fixture.menu && old.numberOfItems == 1);
    for (const char *bad : {"", "{}", "[null]", "[{\"submenu\":[{\"checked\":1}]}]",
                            "[{\"modifierMask\":-1}]", "[{\"action\":null}]"}) {
      assert(electrobunUpdateTrayMenu(ptr, bad) == 5 && probe.menu == old);
    }
    assert(electrobunSetTrayMenuTrigger(ptr, 2) == 0 && clicks.empty());
    [probe activate:1 modifiers:0];
    assert(!probe.queued && clicks.size() == 1);
    [probe activate:2 modifiers:2];
    assert(probe.queued && clicks.size() == 2 && probe.popups == 0);
    assert(electrobunPopupTrayMenu(ptr, 0, 0, 0) == 8);
    drain(probe);
    assert(probe.popups == 1 && NSEqualPoints(probe.point, NSMakePoint(-170,1120)));
    [probe menuWillOpen:old];
    assert(electrobunUpdateTrayMenu(ptr, "[]") == 8 && probe.menu == old);
    assert(electrobunSetTrayClickHandler(ptr, nullptr) == 8);
    [probe menuItemClicked:old.itemArray.firstObject];
    assert(clicks.size() == 3 && clicks.back() == "legacy:open");
    [probe menuDidClose:old];
    assert(electrobunSetTrayMenuTrigger(ptr, 4) == 0);
    [probe activate:2 modifiers:0];
    assert(!probe.queued);
    assert(electrobunPopupTrayMenu(ptr, 2, NAN, 1) == 5);
    assert(electrobunPopupTrayMenu(ptr, 2, -80, -20) == 0);
    drain(probe);
    assert(probe.popups == 2 && NSEqualPoints(probe.point, NSMakePoint(-80,1100)));
    double bounds[4];
    assert(electrobunGetTrayBounds(ptr, bounds) == 0);
    assert(bounds[0] == -170 && bounds[1] == -60 && bounds[2] == 24 && bounds[3] == 20);
    probe.hidden = YES;
    assert(electrobunGetTrayBounds(ptr, bounds) == 1 && electrobunPopupTrayMenu(ptr, 0, 0, 0) == 1);
    probe.hidden = NO;
    assert(electrobunSetTrayMenuTrigger(ptr, 0) == 0);
    assert(electrobunSetTrayClickHandler(ptr, nullptr) == 0 && fixture.menu == old);
    assert(electrobunPopupTrayMenu(ptr, 0, 0, 0) == 0);
    probe.item = nil;
    drain(probe);
    assert(probe.popups == 2 && electrobunGetTrayBounds(ptr, bounds) == 6);
    electrobun::configureMenuCallbackDispatcher(nullptr);
  }
  puts("PASS: mocked macOS tray events, menu validation, tracking and geometry");
}
