// No system settings, sleep assertions, real workstation events or user data.
#include "power.h"
#include <cassert>
#include <string>
#include <vector>

using namespace electrobun;

static NSNotificationCenter *center;
static MacPower state;
static CFRunLoopSourceRef fakeSource;
static std::vector<unsigned> events;
static MacPowerChanges *observer;
static bool detachOnEvent;

static void event(uint32_t code, uint32_t available, uint32_t flags, uint32_t percent) {
  assert(NSThread.isMainThread && available == (state.available | 32));
  assert(flags == state.flags && percent == state.percent);
  events.push_back(code);
  if (detachOnEvent) assert(observer->set(nullptr) == 0);
}

static void checkObserver() {
  std::atomic<bool> stopping{false};
  MacPowerChanges changes(stopping, [] { return state; },
    [](IOPowerSourceCallbackType callback, void *context) {
      CFRunLoopSourceContext spec{};
      spec.info = context;
      spec.perform = callback;
      return fakeSource = CFRunLoopSourceCreate(nullptr, 0, &spec);
    }, [] { return center; });
  observer = &changes;
  uint32_t available, flags, percent;
  assert(changes.get(nullptr, &flags, &percent) == 5);
  assert(changes.get(&available, &flags, &percent) == 1);
  assert(changes.set(event) == 4 && events.empty());
  center = [NSNotificationCenter new];
  state = {15, 7, 25};
  assert(changes.get(&available, &flags, &percent) == 0);
  assert(available == 47 && flags == 7 && percent == 25);
  assert(changes.set(event) == 0 && events == std::vector<unsigned>{0});
  state.percent++;
  CFRunLoopSourceSignal(fakeSource);
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
  [center postNotificationName:NSWorkspaceWillSleepNotification object:nil];
  state = {};
  detachOnEvent = true;
  [center postNotificationName:NSWorkspaceDidWakeNotification object:nil];
  [center postNotificationName:NSWorkspaceWillSleepNotification object:nil];
  assert((events == std::vector<unsigned>{0,0,1,2}));
  assert(changes.set(event) == 0);
  [center postNotificationName:NSWorkspaceDidWakeNotification object:nil];
  assert(events.size() == 5 && events.back() == 0);
  stopping = true;
  assert(changes.set(event) == 9 && changes.set(nullptr) == 0);
}

static void checkSources() {
  auto desktop = MacPower::read(@"AC Power", @[]);
  assert(desktop.available == 3 && desktop.flags == 1);
  auto unknown = MacPower::read(nil, @[@{}]);
  assert(!unknown.available && !unknown.flags);
  auto mobile = MacPower::read(@"Battery Power", @[
    @{@"Type": @"UPS", @"Is Present": @YES, @"Is Charging": @YES},
    @{@"Type": @"InternalBattery", @"Is Present": @YES, @"Is Charging": @NO,
      @"Current Capacity": @2, @"Max Capacity": @3}]);
  assert(mobile.available == 15 && mobile.flags == 2 && mobile.percent == 67);
  auto malformed = MacPower::read(nil, @[@{@"Type": @"InternalBattery", @"Is Present": @YES,
     @"Current Capacity": @1, @"Max Capacity": @0}]);
  assert(malformed.available == 2 && malformed.flags == 2 && !malformed.percent);
}

static unsigned acquisitions;
static std::vector<uint32_t> releases;
static bool failDisplay;
static IOReturn acquire(CFStringRef type, IOPMAssertionLevel level, CFStringRef name, IOPMAssertionID *out) {
  assert(level == kIOPMAssertionLevelOn && CFEqual(name, CFSTR("tests")));
  bool display = CFEqual(type, kIOPMAssertPreventUserIdleDisplaySleep);
  assert(display || CFEqual(type, kIOPMAssertPreventUserIdleSystemSleep));
  ++acquisitions;
  if (display && failDisplay) return kIOReturnNotPermitted;
  *out = display ? 42 : 31;
  return kIOReturnSuccess;
}
static IOReturn releaseMock(IOPMAssertionID id) {
  releases.push_back(id);
  return id == 42 ? kIOReturnError : kIOReturnSuccess;
}
static void checkAssertions() {
  const MacSleepAssertions assertions{acquire, releaseMock};
  uint64_t token = 0;
  assert(assertions.acquire(3, "tests", &token) == 1);
  assert(assertions.acquire(1, "", &token) == 5);
  assert(assertions.acquire(1, "\xff", &token) == 5);
  assert(assertions.acquire(1, std::string(256, 'x').c_str(), &token) == 5);
  assert(assertions.drop(0) == 6 && acquisitions == 0);
  assert(assertions.acquire(1, "tests", &token) == 0 && token && assertions.drop(token) == 0);
  failDisplay = true;
  token = 0;
  assert(assertions.acquire(2, "tests", &token) == 2 && !token);
  failDisplay = false;
  assert(assertions.acquire(2, "tests", &token) == 0 && token && assertions.drop(token) == 4);
  assert((releases == std::vector<uint32_t>{31,31,42,31}));
}

int main() {
  @autoreleasepool {
    checkSources();
    checkObserver();
    checkAssertions();
  }
  puts("PASS: mocked power snapshots, main-loop events and assertion rollback");
}
