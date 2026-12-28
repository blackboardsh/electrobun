#include "system_appearance.h"
#include "ui_motion.h"
#include <cassert>
#include <cstdio>

using namespace electrobun;

static MacAppearance sample = {15, 9, 0x0033AAFF};
static std::atomic<unsigned> calls;
static std::atomic<bool> stopping;
static MacAppearanceChanges changes(stopping, [] {
  assert(NSThread.isMainThread);
  return sample;
});

static void receive(uint32_t available, uint32_t flags, uint32_t rgba) {
  assert(NSThread.isMainThread);
  assert(available == sample.available && flags == sample.flags && rgba == sample.rgba);
  ++calls;
}

static void unsubscribeOnDark(uint32_t a, uint32_t f, uint32_t c) {
  receive(a, f, c);
  if (f == MacAppearance::dark) assert(changes.set(nullptr) == 0);
}

static void testUIMotion() {
  // A private center lets us change just the sampled value, never user settings.
  NSNotificationCenter *center = [NSNotificationCenter new];
  __block bool reduced = false;
  __block unsigned delivered = 0;
  auto snapshot = ^bool { return reduced; };
  auto notify = ^{
    [center postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
  };
  auto receiveMotion = ^(EBUIMotionObserver *sender, bool value) {
    assert(sender && NSThread.isMainThread && value == reduced);
    ++delivered;
  };
  __weak EBUIMotionObserver *retired = nil;
  @autoreleasepool {
    EBUIMotionObserver *observer = [EBUIMotionObserver new];
    retired = observer;
    [observer observe:nil snapshot:snapshot change:receiveMotion];
    assert(delivered == 0);
    [observer observe:center snapshot:snapshot change:receiveMotion];
    assert(delivered == 1);
    notify();
    reduced = true;
    [center postNotificationName:NSSystemColorsDidChangeNotification object:nil];
    assert(delivered == 1);
    notify();
    notify();
    assert(delivered == 2 && observer == retired);
  }
  assert(!retired);
  reduced = false;
  notify();
  assert(delivered == 2);

  // Initial delivery can retire the attachment synchronously.
  @autoreleasepool {
    __block EBUIMotionObserver *observer = [EBUIMotionObserver new];
    retired = observer;
    [observer observe:center snapshot:snapshot change:^(EBUIMotionObserver *sender, bool value) {
      receiveMotion(sender, value);
      observer = nil;
    }];
    assert(!observer && delivered == 3);
  }
  reduced = true;
  notify();
  assert(!retired && delivered == 3);
}

int main() {
  @autoreleasepool {
    testUIMotion();
    MacAppearance light, dark, unknown;
    light.readScheme(@{});
    dark.readScheme(@{@"AppleInterfaceStyle": @"Dark"});
    unknown.readScheme(@{@"AppleInterfaceStyle": @1});
    unknown.readAccent(nil);
    assert(light.available == 1 && !light.flags);
    assert(dark.available == 1 && dark.flags == 1);
    assert(!unknown.available && !unknown.flags && !unknown.rgba);
    light.readAccent([NSColor colorWithSRGBRed:1 green:0.5 blue:0 alpha:0.25]);
    assert(light.available == 3 && light.rgba == 0xFF800040);

    // Exercise dynamic system colors under both local drawing overrides.
    // Neither changes app settings, user defaults, or distributed settings.
    for (NSAppearanceName name in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
      NSAppearance *override = [NSAppearance appearanceNamed:name];
      const auto before = macSystemAppearance();
      [override performAsCurrentDrawingAppearance:^{
        const auto value = macSystemAppearance();
        assert(value.available == 15);
        assert(value.flags == before.flags && value.rgba == before.rgba);
        assert(NSAppearance.currentDrawingAppearance == override);
      }];
    }

    uint32_t a, f, c;
    assert(changes.get(nullptr, &f, &c) == 5);
    assert(changes.get(&a, nullptr, &c) == 5);
    assert(changes.get(&a, &f, nullptr) == 5);
    assert(changes.get(&a, &f, &c) == 0 && a == 15 && f == 9 && c == 0x0033AAFF);
    auto colors = [] {
      [NSNotificationCenter.defaultCenter postNotificationName:NSSystemColorsDidChangeNotification
                                                       object:nil];
    };
    colors();
    assert(!calls);
    assert(changes.set(receive) == 0 && calls == 1);
    sample = {12, 4, 0};
    [NSWorkspace.sharedWorkspace.notificationCenter
        postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
    assert(calls == 2);
    sample = {};
    assert(changes.get(&a, &f, &c) == 1);
    assert(changes.set([](uint32_t, uint32_t, uint32_t) { abort(); }) == 1 && calls == 2);
    sample = {1, 0, 0};
    colors();
    assert(calls == 3); // failed replacement preserved the original handler
    assert(changes.set(unsubscribeOnDark) == 0 && calls == 4);
    sample.flags = MacAppearance::dark;
    colors(); // unregister reentrantly while the notification is in flight
    assert(calls == 5);
    colors();
    assert(calls == 5);
    sample.flags = 0;
    assert(changes.set(nullptr) == 0);

    // SDK calls may originate on a worker. Keep the main run loop live.
    std::atomic<bool> done{false};
    auto *finished = &done;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      uint32_t a, f, c;
      assert(changes.get(&a, &f, &c) == 0 && a == 1 && f == 0 && c == 0);
      assert(changes.set(receive) == 0 && calls == 6);
      assert(changes.set(nullptr) == 0);
      finished->store(true);
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!done.load() && deadline.timeIntervalSinceNow > 0)
      [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(done.load());
    colors();
    assert(calls == 6);
    assert(changes.set(receive) == 0 && calls == 7);
    stopping.store(true);
    colors();
    assert(changes.get(&a, &f, &c) == 9 && changes.set(receive) == 9 && calls == 7);
    assert(changes.set(nullptr) == 0);
    puts("macOS system appearance passed");
  }
}
