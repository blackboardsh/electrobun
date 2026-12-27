#pragma once

#import <AppKit/AppKit.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <atomic>
#include <cmath>
#include "main_thread.h"

namespace electrobun {

struct MacPower {
  static constexpr uint32_t external = 1, battery = 2, charging = 4, capacity = 8, sleep = 32;
  uint32_t available = 0, flags = 0, percent = 0;

  static MacPower read(NSString *providing, NSArray<NSDictionary *> *sources) {
    MacPower value;
    if ([providing isEqual:@kIOPSACPowerValue]) {
      value.available |= external;
      value.flags |= external;
    } else if ([providing isEqual:@kIOPSBatteryPowerValue]) {
      value.available |= external;
    }
    // UPS and accessory batteries do not describe the internal battery.
    bool complete = sources != nil;
    for (NSDictionary *source in sources) {
      if (!source[@kIOPSTypeKey]) complete = false;
      if (![source[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType]) continue;
      NSNumber *present = source[@kIOPSIsPresentKey];
      if (![present isKindOfClass:NSNumber.class]) { complete = false; continue; }
      if (!present.boolValue) continue;
      value.available |= battery;
      value.flags |= battery;
      NSNumber *chargingNow = source[@kIOPSIsChargingKey];
      if ([chargingNow isKindOfClass:NSNumber.class]) {
        value.available |= charging;
        if (chargingNow.boolValue) value.flags |= charging;
      }
      NSNumber *now = source[@kIOPSCurrentCapacityKey], *max = source[@kIOPSMaxCapacityKey];
      if ([now isKindOfClass:NSNumber.class] && [max isKindOfClass:NSNumber.class] &&
          max.doubleValue > 0 && std::isfinite(max.doubleValue) &&
          now.doubleValue >= 0 && now.doubleValue <= max.doubleValue) {
        value.available |= capacity;
        value.percent = std::lround(100 * (now.doubleValue / max.doubleValue));
      }
      return value;
    }
    if (complete) value.available |= battery;
    return value;
  }
};

static inline MacPower macPowerSnapshot() {
  __attribute__((objc_precise_lifetime)) id snapshot = CFBridgingRelease(IOPSCopyPowerSourcesInfo());
  if (!snapshot) return {};
  CFTypeRef info = (__bridge CFTypeRef)snapshot;
  NSArray *list = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
  NSMutableArray *sources = list ? [NSMutableArray arrayWithCapacity:list.count] : nil;
  for (id source in list) {
    NSDictionary *description = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
    [sources addObject:description ?: @{}];
  }
  return MacPower::read((__bridge NSString *)IOPSGetProvidingPowerSourceType(info), sources);
}

class MacPowerChanges {
public:
  using Handler = void (*)(uint32_t, uint32_t, uint32_t, uint32_t);
  using Snapshot = MacPower (*)();
  using Source = CFRunLoopSourceRef (*)(IOPowerSourceCallbackType, void *);
  using Center = NSNotificationCenter *(*)();

  explicit MacPowerChanges(const std::atomic<bool> &closed,
      Snapshot snapshot = macPowerSnapshot, Source source = IOPSNotificationCreateRunLoopSource,
      Center workspace = [] { return NSWorkspace.sharedWorkspace.notificationCenter; })
      : closed(closed), snapshot(snapshot), source(source), workspace(workspace) {}

  uint32_t get(uint32_t *available, uint32_t *flags, uint32_t *percent) {
    if (!available || !flags || !percent) return 5;
    if (closed.load()) return 9;
    __block uint32_t result = 0;
    runMacOSMainThread(^{
      @autoreleasepool {
        if (closed.load()) { result = 9; return; }
        auto state = snapshot();
        if (workspace()) state.available |= MacPower::sleep;
        if (!state.available) { result = 1; return; }
        *available = state.available;
        *flags = state.flags;
        *percent = state.percent;
      }
    });
    return result;
  }

  uint32_t set(Handler next) {
    if (closed.load() && !NSThread.isMainThread) return next ? 9 : 0;
    __block uint32_t result = 0;
    runMacOSMainThread(^{
      @autoreleasepool {
        if (!next) { detach(); return; }
        if (closed.load()) { result = 9; return; }
        if (!handler && !attach()) { detach(); result = 4; return; }
        auto state = snapshot();
        if (closed.load()) { detach(); result = 9; return; }
        handler = next;
        handler(0, state.available | MacPower::sleep, state.flags, state.percent);
      }
    });
    return result;
  }

private:
  const std::atomic<bool> &closed;
  Snapshot snapshot;
  Source source;
  Center workspace;
  Handler handler = nullptr;
  CFRunLoopSourceRef changes = nullptr;
  NSNotificationCenter *center = nil;
  id willSleep = nil, didWake = nil;
  NSObject *generation = nil;

  void emit(uint32_t event) {
    if (!handler || closed.load()) return;
    @autoreleasepool {
      auto state = snapshot();
      handler(event, state.available | MacPower::sleep, state.flags, state.percent);
    }
  }

  bool attach() {
    changes = source([](void *context) { static_cast<MacPowerChanges *>(context)->emit(0); }, this);
    if (!changes) return false;
    CFRunLoopAddSource(CFRunLoopGetMain(), changes, kCFRunLoopCommonModes);
    center = workspace();
    // Session switching is not a lock signal. Leave lock state unknown.
    NSObject *current = generation = [NSObject new];
    willSleep = [center addObserverForName:NSWorkspaceWillSleepNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
      if (generation == current) emit(1);
    }];
    didWake = [center addObserverForName:NSWorkspaceDidWakeNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
      if (generation == current) emit(2);
    }];
    return willSleep && didWake;
  }

  void detach() {
    handler = nullptr;
    generation = nil;
    if (willSleep) [center removeObserver:willSleep];
    if (didWake) [center removeObserver:didWake];
    willSleep = didWake = center = nil;
    if (changes) {
      CFRunLoopSourceInvalidate(changes);
      CFRelease(changes);
      changes = nullptr;
    }
  }
};

struct MacSleepAssertions {
  decltype(&IOPMAssertionCreateWithName) create = IOPMAssertionCreateWithName;
  decltype(&IOPMAssertionRelease) release = IOPMAssertionRelease;

  static uint32_t status(IOReturn code) {
    if (code == kIOReturnSuccess) return 0;
    if (code == kIOReturnUnsupported) return 1;
    if (code == kIOReturnNotPrivileged || code == kIOReturnNotPermitted) return 2;
    return 4;
  }

  uint32_t acquire(uint32_t kind, const char *reason, uint64_t *token) const {
    if (!token || !reason || !*reason || strnlen(reason, 256) == 256) return 5;
    if (kind != 1 && kind != 2) return 1;
    @autoreleasepool {
      NSString *text = [NSString stringWithUTF8String:reason];
      if (!text) return 5;
      IOPMAssertionID system = 0, display = 0;
      auto code = create(kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                         (__bridge CFStringRef)text, &system);
      if (code != kIOReturnSuccess) return status(code);
      if (!system) return 4;
      if (kind == 2) {
        code = create(kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                      (__bridge CFStringRef)text, &display);
        if (code != kIOReturnSuccess || !display) {
          release(system);
          return code == kIOReturnSuccess ? 4 : status(code);
        }
      }
      // The wrapper handle is private. Core owns the public token registry.
      *token = (uint64_t(display) << 32) | system;
      return 0;
    }
  }

  uint32_t drop(uint64_t token) const {
    const IOPMAssertionID system = uint32_t(token), display = uint32_t(token >> 32);
    if (!system) return 6;
    auto first = display ? release(display) : kIOReturnSuccess;
    auto second = release(system);
    return status(first != kIOReturnSuccess ? first : second);
  }
};

} // namespace electrobun
