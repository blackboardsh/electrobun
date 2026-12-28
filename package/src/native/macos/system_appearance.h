#pragma once

#import <AppKit/AppKit.h>
#include <array>
#include <atomic>
#include <cmath>
#include "main_thread.h"

namespace electrobun {

struct MacAppearance {
  static constexpr uint32_t dark = 1, accent = 2, contrast = 4, motion = 8;
  uint32_t available = 0, flags = 0, rgba = 0;

  void readScheme(NSDictionary *domain) {
    if (!domain) return;
    // The global preference is absent in light mode. An unrecognized
    // preference is different from an absent preference.
    id style = domain[@"AppleInterfaceStyle"];
    if ([style isEqual:@"Dark"]) flags |= dark;
    else if (style && ![style isEqual:@"Light"]) return;
    available |= dark;
  }

  void readAccent(NSColor *color) {
    NSColor *rgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!rgb) return;
    auto byte = [](CGFloat value) -> uint32_t {
      return std::lround(std::fmax(0, std::fmin(1, value)) * 255);
    };
    rgba = byte(rgb.redComponent) << 24 | byte(rgb.greenComponent) << 16 |
           byte(rgb.blueComponent) << 8 | byte(rgb.alphaComponent);
    available |= accent;
  }
};

static inline MacAppearance macSystemAppearance() {
  __block MacAppearance result;
  result.readScheme([NSUserDefaults.standardUserDefaults persistentDomainForName:NSGlobalDomain]);
  NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
  if (workspace) {
    result.available |= MacAppearance::contrast | MacAppearance::motion;
    if (workspace.accessibilityDisplayShouldIncreaseContrast) result.flags |= MacAppearance::contrast;
    if (workspace.accessibilityDisplayShouldReduceMotion) result.flags |= MacAppearance::motion;
  }
  // controlAccentColor is dynamic. Resolve it in the system drawing
  // appearance, even when the caller or its window forces a different one.
  if (result.available & MacAppearance::dark) {
    const bool dark = result.flags & MacAppearance::dark;
    NSAppearanceName name = dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
    if (result.flags & MacAppearance::contrast)
      name = dark ? NSAppearanceNameAccessibilityHighContrastDarkAqua
                  : NSAppearanceNameAccessibilityHighContrastAqua;
    [[NSAppearance appearanceNamed:name] performAsCurrentDrawingAppearance:^{
      result.readAccent(NSColor.controlAccentColor);
    }];
  }
  return result;
}

class MacAppearanceChanges {
public:
  using Handler = void (*)(uint32_t, uint32_t, uint32_t);
  using Snapshot = MacAppearance (*)();

  explicit MacAppearanceChanges(const std::atomic<bool> &stopping,
                                Snapshot snapshot = macSystemAppearance)
      : stopping(stopping), snapshot(snapshot) {}

  uint32_t get(uint32_t *available, uint32_t *flags, uint32_t *rgba) {
    if (!available || !flags || !rgba) return 5;
    if (stopping.load()) return 9;
    __block uint32_t status = 0;
    runMacOSMainThread(^{
      @autoreleasepool {
        if (stopping.load()) { status = 9; return; }
        const auto value = snapshot();
        if (!value.available) { status = 1; return; }
        *available = value.available;
        *flags = value.flags;
        *rgba = value.rgba;
      }
    });
    return status;
  }

  uint32_t set(Handler handler) {
    if (stopping.load() && !NSThread.isMainThread) return handler ? 9 : 0;
    __block uint32_t status = 0;
    runMacOSMainThread(^{
      @autoreleasepool {
        if (!handler) { detach(); return; }
        if (stopping.load()) { status = 9; return; }
        status = install(handler);
      }
    });
    return status;
  }

private:
  // All state is confined to the main queue. Ignore an old notification
  // delivered after replacement, even if the C handler pointer was reused.
  const std::atomic<bool> &stopping;
  Snapshot snapshot;
  NSObject *registration = nil;
  struct Observation {
    NSNotificationCenter *center;
    NSNotificationName name;
    id token = nil;
    void reset() {
      if (token) [center removeObserver:token];
      token = nil;
      center = nil;
    }
  };
  using Watches = std::array<Observation, 4>;
  Watches observers = {};

  void detach() {
    registration = nil;
    for (auto &observer : observers) observer.reset();
  }

  uint32_t install(Handler handler) {
    NSNotificationCenter *local = NSNotificationCenter.defaultCenter;
    Watches next = {{
      {local, NSSystemColorsDidChangeNotification},
      {local, NSApplicationDidBecomeActiveNotification},
      {NSWorkspace.sharedWorkspace.notificationCenter, NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification},
      {NSDistributedNotificationCenter.defaultCenter, @"AppleInterfaceThemeChangedNotification"},
    }};
    NSObject *current = [NSObject new];
    for (auto &watch : next) {
      if (!watch.center) continue;
      watch.token = [watch.center addObserverForName:watch.name object:nil queue:NSOperationQueue.mainQueue
          usingBlock:^(NSNotification *) {
        if (current != registration || stopping.load()) return;
        const auto value = snapshot();
        if (value.available) handler(value.available, value.flags, value.rgba);
      }];
      if (!watch.token) {
        for (auto &observer : next) observer.reset();
        return 4;
      }
    }
    const auto value = snapshot();
    if (!value.available || stopping.load()) {
      for (auto &observer : next) observer.reset();
      return value.available ? 9 : 1;
    }
    detach();
    observers = next;
    registration = current;
    // Core uses this synchronous baseline to suppress initial delivery.
    // Reentrant calls may replace or detach this registration.
    handler(value.available, value.flags, value.rgba);
    return 0;
  }
};

} // namespace electrobun
