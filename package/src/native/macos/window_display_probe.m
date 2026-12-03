// Test-only display host for the packaged macOS geometry regression.
// CGVirtualDisplay is intentionally feature-detected here, never linked into
// the shipped native wrapper. All display configuration is application-only.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "window_display_readiness.h"

@interface CGVirtualDisplayDescriptor : NSObject
@property unsigned int vendorID, productID, serialNum, serialNumber;
@property unsigned int maxPixelsWide, maxPixelsHigh;
@property(strong) NSString *name;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(strong) id queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (id)initWithWidth:(unsigned int)width
            height:(unsigned int)height
       refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(strong) NSArray *modes;
@property unsigned int hiDPI, rotation;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
- (id)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// Hold every original mode, not only the primary display's mode, until cleanup.
@interface OriginalDisplay : NSObject
@property CGDirectDisplayID displayID;
@property CGDirectDisplayID mirrorOf;
@property CGRect bounds;
@property CGDisplayModeRef mode;
@end

@implementation OriginalDisplay
- (void)dealloc {
  if (_mode) CGDisplayModeRelease(_mode);
}
@end

static NSDictionary *rectInfo(CGRect rect) {
  return @{
    @"x": @(rect.origin.x), @"y": @(rect.origin.y),
    @"width": @(rect.size.width), @"height": @(rect.size.height)
  };
}

static NSDictionary *modeInfo(CGDisplayModeRef mode) {
  if (!mode) return @{};
  return @{
    @"id": @(CGDisplayModeGetIODisplayModeID(mode)),
    @"width": @(CGDisplayModeGetWidth(mode)),
    @"height": @(CGDisplayModeGetHeight(mode)),
    @"pixelWidth": @(CGDisplayModeGetPixelWidth(mode)),
    @"pixelHeight": @(CGDisplayModeGetPixelHeight(mode))
  };
}

static NSArray<NSNumber *> *onlineDisplayIDs(void) {
  uint32_t count = 0;
  CGError error = CGGetOnlineDisplayList(0, NULL, &count);
  if (error != kCGErrorSuccess)
    @throw [NSException exceptionWithName:@"DisplayInventory"
      reason:[NSString stringWithFormat:@"CGGetOnlineDisplayList failed: %d", error]
      userInfo:nil];
  CGDirectDisplayID *ids = calloc(MAX(count, 1), sizeof(CGDirectDisplayID));
  if (!ids)
    @throw [NSException exceptionWithName:@"DisplayInventory"
      reason:@"Could not allocate display inventory" userInfo:nil];
  error = CGGetOnlineDisplayList(count, ids, &count);
  NSMutableArray<NSNumber *> *result = [NSMutableArray array];
  if (error == kCGErrorSuccess)
    for (uint32_t i = 0; i < count; ++i) [result addObject:@(ids[i])];
  free(ids);
  if (error != kCGErrorSuccess)
    @throw [NSException exceptionWithName:@"DisplayInventory"
      reason:[NSString stringWithFormat:@"CGGetOnlineDisplayList failed: %d", error]
      userInfo:nil];
  return [result sortedArrayUsingSelector:@selector(compare:)];
}

static NSArray<NSDictionary *> *inventory(void) {
  NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
  for (NSNumber *number in onlineDisplayIDs()) {
    CGDirectDisplayID display = number.unsignedIntValue;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    NSMutableDictionary *entry = [@{
      @"id": number, @"main": @(display == CGMainDisplayID()),
      @"bounds": rectInfo(CGDisplayBounds(display)),
      @"active": @(CGDisplayIsActive(display)),
      @"mirrorOf": @(CGDisplayMirrorsDisplay(display)),
      @"mode": modeInfo(mode)
    } mutableCopy];
    if (mode) CGDisplayModeRelease(mode);
    for (NSScreen *screen in NSScreen.screens) {
      if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display) {
        entry[@"backingScale"] = @(screen.backingScaleFactor);
        entry[@"screenFrame"] = rectInfo(screen.frame);
        entry[@"name"] = screen.localizedName;
        break;
      }
    }
    [result addObject:entry];
  }
  return result;
}

static void report(NSString *phase, NSDictionary *extra) {
  NSArray<NSDictionary *> *displays = extra[@"displays"] ?: inventory();
  NSMutableDictionary *value = [@{@"phase": phase, @"displays": displays} mutableCopy];
  if (extra) [value addEntriesFromDictionary:extra];
  NSData *json = [NSJSONSerialization dataWithJSONObject:value
    options:NSJSONWritingSortedKeys error:nil];
  fwrite(json.bytes, 1, json.length, stdout);
  putchar('\n');
  fflush(stdout);
}

static void pump(double seconds) {
  double deadline = NSProcessInfo.processInfo.systemUptime + seconds;
  while (NSProcessInfo.processInfo.systemUptime < deadline) {
    @autoreleasepool {
      // NSScreen tracks WindowServer changes through AppKit's event queue.
      // Running NSRunLoop alone can leave that queue (and its screen cache)
      // untouched. Dispatch genuine events as a normal application would.
      NSTimeInterval remaining = deadline - NSProcessInfo.processInfo.systemUptime;
      NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
        untilDate:[NSDate dateWithTimeIntervalSinceNow:MIN(0.01, MAX(0, remaining))]
        inMode:NSDefaultRunLoopMode dequeue:YES];
      if (event) [NSApp sendEvent:event];
    }
  }
}

static NSArray<OriginalDisplay *> *retainOriginalDisplays(void) {
  NSMutableArray<OriginalDisplay *> *result = [NSMutableArray array];
  for (NSNumber *number in onlineDisplayIDs()) {
    OriginalDisplay *display = [OriginalDisplay new];
    display.displayID = number.unsignedIntValue;
    display.bounds = CGDisplayBounds(display.displayID);
    display.mirrorOf = CGDisplayMirrorsDisplay(display.displayID);
    display.mode = CGDisplayCopyDisplayMode(display.displayID);
    if (!display.mode)
      @throw [NSException exceptionWithName:@"DisplayInventory"
        reason:@"Could not retain an original display mode" userInfo:nil];
    [result addObject:display];
  }
  return result;
}

static BOOL originalModeMatches(OriginalDisplay *display) {
  CGDisplayModeRef current = CGDisplayCopyDisplayMode(display.displayID);
  BOOL matches = current && [modeInfo(current) isEqual:modeInfo(display.mode)];
  if (current) CGDisplayModeRelease(current);
  return matches;
}

static BOOL originalConfigurationMatches(NSArray<OriginalDisplay *> *originals) {
  NSArray<NSNumber *> *online = onlineDisplayIDs();
  if (online.count != originals.count) return NO;
  for (OriginalDisplay *display in originals) {
    if (![online containsObject:@(display.displayID)] ||
        !CGRectEqualToRect(CGDisplayBounds(display.displayID), display.bounds) ||
        CGDisplayMirrorsDisplay(display.displayID) != display.mirrorOf ||
        !originalModeMatches(display)) return NO;
  }
  return YES;
}

static CGError restoreOriginalConfiguration(NSArray<OriginalDisplay *> *originals) {
  CGDisplayConfigRef configuration = NULL;
  CGError error = CGBeginDisplayConfiguration(&configuration);
  if (error != kCGErrorSuccess) return error;
  for (OriginalDisplay *display in originals) {
    error = CGConfigureDisplayWithDisplayMode(configuration, display.displayID,
      display.mode, NULL);
    if (error != kCGErrorSuccess) break;
    error = CGConfigureDisplayMirrorOfDisplay(configuration, display.displayID,
      display.mirrorOf);
    if (error != kCGErrorSuccess) break;
    error = CGConfigureDisplayOrigin(configuration, display.displayID,
      (int32_t)display.bounds.origin.x, (int32_t)display.bounds.origin.y);
    if (error != kCGErrorSuccess) break;
  }
  if (error != kCGErrorSuccess) {
    CGCancelDisplayConfiguration(configuration);
    return error;
  }
  return CGCompleteDisplayConfiguration(configuration, kCGConfigureForAppOnly);
}

static NSString *waitForCleanup(void) {
  double deadline = NSProcessInfo.processInfo.systemUptime + 45;
  while (NSProcessInfo.processInfo.systemUptime < deadline) {
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN | POLLHUP};
    int ready = poll(&input, 1, 0);
    if (ready < 0 && errno != EINTR) return @"stdin-error";
    if (ready > 0) {
      if (input.revents & (POLLERR | POLLNVAL)) return @"stdin-error";
      if (input.revents & (POLLIN | POLLHUP)) {
        char bytes[256];
        ssize_t count = read(STDIN_FILENO, bytes, sizeof(bytes));
        if (!count) return @"stdin-eof";
        if (count < 0 && errno != EINTR && errno != EAGAIN) return @"stdin-error";
        if (count > 0 && memchr(bytes, '\n', (size_t)count)) return @"stdin-newline";
      }
    }
    pump(0.02);
  }
  return @"45-second-timeout";
}

static CGError placeDisplayToTheRight(CGDirectDisplayID display, CGFloat rightEdge, CGFloat top) {
  CGDisplayConfigRef configuration = NULL;
  CGError error = CGBeginDisplayConfiguration(&configuration);
  if (error != kCGErrorSuccess) return error;
  error = CGConfigureDisplayMirrorOfDisplay(configuration, display, kCGNullDirectDisplay);
  if (error == kCGErrorSuccess)
    error = CGConfigureDisplayOrigin(configuration, display,
      (int32_t)rightEdge, (int32_t)top);
  if (error != kCGErrorSuccess) {
    CGCancelDisplayConfiguration(configuration);
    return error;
  }
  return CGCompleteDisplayConfiguration(configuration, kCGConfigureForAppOnly);
}

static CGRect rectFromInfo(NSDictionary *value) {
  return CGRectMake([value[@"x"] doubleValue], [value[@"y"] doubleValue],
    [value[@"width"] doubleValue], [value[@"height"] doubleValue]);
}

static NSDictionary *displayInfo(NSArray<NSDictionary *> *displays, CGDirectDisplayID display) {
  for (NSDictionary *entry in displays)
    if ([entry[@"id"] unsignedIntValue] == display) return entry;
  return nil;
}

static BOOL screenMappingMatches(NSArray<NSDictionary *> *displays, CGDirectDisplayID primary) {
  NSDictionary *main = displayInfo(displays, primary);
  if (!main[@"screenFrame"] || ![main[@"main"] boolValue]) return NO;
  CGRect mainBounds = rectFromInfo(main[@"bounds"]);
  CGRect mainFrame = rectFromInfo(main[@"screenFrame"]);
  for (NSDictionary *entry in displays) {
    if (!entry[@"screenFrame"]) {
      if ([entry[@"active"] boolValue] && [entry[@"mirrorOf"] unsignedIntValue] == 0)
        return NO;
      continue;
    }
    CGRect bounds = rectFromInfo(entry[@"bounds"]);
    CGRect expected = CGRectMake(
      mainFrame.origin.x + bounds.origin.x - mainBounds.origin.x,
      CGRectGetMaxY(mainFrame) - (bounds.origin.y - mainBounds.origin.y) - bounds.size.height,
      bounds.size.width, bounds.size.height);
    if (!CGRectEqualToRect(rectFromInfo(entry[@"screenFrame"]), expected)) return NO;
  }
  return YES;
}

static NSDictionary *waitForSettledDisplay(CGDirectDisplayID created,
                                          CGDirectDisplayID primary,
                                          unsigned int scale,
                                          CGFloat primaryScale,
                                          NSArray<OriginalDisplay *> *originals,
                                          double startupStartedAt,
                                          unsigned int placementDelayMs) {
  // Creating a virtual display can change the original screens' modes. Derive
  // placement from their current bounds, then wait for exact requested bounds
  // and a stable CoreGraphics/AppKit inventory before publishing the snapshot.
  WindowDisplayReadinessBudget budget = windowDisplayReadinessBudget(
    startupStartedAt, NSProcessInfo.processInfo.systemUptime);
  double stableSince = -1;
  NSArray<NSDictionary *> *previous = nil;
  NSArray<NSDictionary *> *snapshot = nil;
  NSMutableArray<NSDictionary *> *changes = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *placements = [NSMutableArray array];
  CGRect target = CGRectZero;
  CGRect configuredTarget = CGRectZero;
  BOOL configured = NO;
  NSUInteger sampleCount = 0;
  NSUInteger configurationCount = 0;
  while (windowDisplayReadinessPending(&budget, NSProcessInfo.processInfo.systemUptime)) {
    snapshot = inventory();
    ++sampleCount;
    NSDictionary *main = displayInfo(snapshot, primary);
    NSDictionary *virtual = displayInfo(snapshot, created);
    BOOL originalsPresent = main != nil;
    CGRect mainBounds = rectFromInfo(main[@"bounds"]);
    CGFloat rightEdge = CGRectGetMaxX(mainBounds);
    for (OriginalDisplay *original in originals) {
      NSDictionary *current = displayInfo(snapshot, original.displayID);
      if (!current) originalsPresent = NO;
      else rightEdge = MAX(rightEdge, CGRectGetMaxX(rectFromInfo(current[@"bounds"])));
    }
    target = CGRectMake(rightEdge, mainBounds.origin.y, 1280, 800);
    NSDictionary *mode = virtual[@"mode"];
    BOOL modeDimensionsReady = [mode[@"width"] unsignedIntValue] == 1280 &&
      [mode[@"height"] unsignedIntValue] == 800 &&
      [mode[@"pixelWidth"] unsignedIntValue] == 1280 * scale &&
      [mode[@"pixelHeight"] unsignedIntValue] == 800 * scale;
    BOOL modeReady = modeDimensionsReady && [virtual[@"active"] boolValue] &&
      [virtual[@"mirrorOf"] unsignedIntValue] == 0 &&
      [virtual[@"backingScale"] doubleValue] == scale;
    // Registration is the placement prerequisite. On macOS 26, the display
    // may be online while CGDisplayCopyDisplayMode still returns nil and
    // NSScreen still has the old topology; committing its origin can complete
    // that transition. Validate mode and AppKit agreement only after placement.
    if (originalsPresent && virtual &&
        (!configured || !CGRectEqualToRect(configuredTarget, target))) {
      double placementStartedAt = NSProcessInfo.processInfo.systemUptime;
      // Fixture-only fault injection reproduces a synchronous WindowServer
      // commit outlasting the observation budget; no geometry is fabricated.
      if (placementDelayMs) {
        struct timespec remaining = {
          .tv_sec = placementDelayMs / 1000,
          .tv_nsec = (placementDelayMs % 1000) * 1000000L
        };
        while (nanosleep(&remaining, &remaining) != 0)
          if (errno != EINTR)
            @throw [NSException exceptionWithName:@"DisplayConfiguration"
              reason:@"Could not inject the requested placement delay" userInfo:nil];
      }
      CGError error = placeDisplayToTheRight(created, target.origin.x, target.origin.y);
      double placementFinishedAt = NSProcessInfo.processInfo.systemUptime;
      if (error != kCGErrorSuccess)
        @throw [NSException exceptionWithName:@"DisplayConfiguration"
          reason:[NSString stringWithFormat:@"App-only display placement failed: %d", error]
          userInfo:nil];
      configured = YES;
      configuredTarget = target;
      ++configurationCount;
      stableSince = -1;
      previous = nil;
      pump(0.02);
      double observationStartedAt = NSProcessInfo.processInfo.systemUptime;
      [placements addObject:@{
        @"placementMilliseconds": @((placementFinishedAt - placementStartedAt) * 1000),
        @"eventPumpMilliseconds": @((observationStartedAt - placementFinishedAt) * 1000),
        @"injectedDelayMilliseconds": @(placementDelayMs)
      }];
      windowDisplayPlacementCompleted(&budget, observationStartedAt);
      continue;
    }
    BOOL ready = configured && originalsPresent && modeReady &&
      [main[@"backingScale"] doubleValue] == primaryScale &&
      snapshot.count == originals.count + 1 &&
      CGRectEqualToRect(rectFromInfo(virtual[@"bounds"]), target) &&
      screenMappingMatches(snapshot, primary);
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!windowDisplayReadinessPending(&budget, now)) break;
    BOOL unchanged = previous && [snapshot isEqual:previous];
    if (!unchanged) {
      if (changes.count == 16) [changes removeObjectAtIndex:0];
      [changes addObject:@{@"uptime": @(now), @"displays": snapshot,
        @"expectedVirtualBounds": rectInfo(target), @"ready": @(ready)}];
    }
    if (!ready) stableSince = -1;
    else if (!unchanged || stableSince < 0) stableSince = now;
    if (ready && now - stableSince >= 0.25) {
      return @{@"displays": snapshot, @"expectedVirtualBounds": rectInfo(target),
        @"readinessSampleCount": @(sampleCount),
        @"readinessConfigurationCount": @(configurationCount),
        @"readinessStableMilliseconds": @((now - stableSince) * 1000),
        @"startupMilliseconds": @((now - startupStartedAt) * 1000),
        @"placements": placements,
        @"readinessChanges": changes};
    }
    previous = snapshot;
    pump(0.02);
  }
  report(@"readiness-timeout", @{@"displays": snapshot ?: @[],
    @"expectedVirtualBounds": rectInfo(target), @"readinessChanges": changes,
    @"readinessSampleCount": @(sampleCount),
    @"readinessConfigurationCount": @(configurationCount),
    @"startupMilliseconds": @((NSProcessInfo.processInfo.systemUptime - startupStartedAt) * 1000),
    @"placements": placements});
  @throw [NSException exceptionWithName:@"DisplayConfiguration"
    reason:@"Virtual display placement and CoreGraphics/AppKit inventory did not settle"
    userInfo:nil];
}

// Chromium's virtual-display tests remove two displays together for the first
// removal: releasing a single display can stall in WindowServer. Keep this
// workaround confined to teardown, after the packaged fixture has exited.
// https://chromium.googlesource.com/chromium/src/+/main/ui/display/mac/test/virtual_display_util_mac.mm
static void createRemovalCompanion(CGVirtualDisplay *__strong *companion,
                                   CGDirectDisplayID *created) {
  NSArray<NSNumber *> *existingDisplays = onlineDisplayIDs();
  Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
  Class displayClass = NSClassFromString(@"CGVirtualDisplay");
  Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
  Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
  CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
  CGVirtualDisplaySettings *settings = [settingsClass new];
  CGVirtualDisplayMode *mode = [[modeClass alloc]
    initWithWidth:1920 height:1080 refreshRate:60];
  if (!descriptor || !settings || !mode)
    @throw [NSException exceptionWithName:@"DisplayCleanup"
      reason:@"Could not create removal companion configuration" userInfo:nil];
  descriptor.name = @"Electrobun temporary removal companion";
  descriptor.vendorID = 0xEC7B;
  descriptor.productID = 0x576;
  descriptor.serialNum = (unsigned int)getpid() + 1;
  if ([descriptor respondsToSelector:@selector(setSerialNumber:)])
    descriptor.serialNumber = descriptor.serialNum;
  descriptor.maxPixelsWide = 1920;
  descriptor.maxPixelsHigh = 1080;
  descriptor.sizeInMillimeters = CGSizeMake(25.4 * 1920 / 96, 25.4 * 1080 / 96);
  descriptor.redPrimary = CGPointMake(0.64, 0.33);
  descriptor.greenPrimary = CGPointMake(0.30, 0.60);
  descriptor.bluePrimary = CGPointMake(0.15, 0.06);
  descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
  descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
  // Publish ownership before applying settings, so the caller's finally can
  // release the display even if a later operation throws under plain ARC.
  *companion = [[displayClass alloc] initWithDescriptor:descriptor];
  if (!*companion)
    @throw [NSException exceptionWithName:@"DisplayCleanup"
      reason:@"Removal companion creation returned nil" userInfo:nil];
  *created = [*companion displayID];
  if (*created == kCGNullDirectDisplay || [existingDisplays containsObject:@(*created)])
    @throw [NSException exceptionWithName:@"DisplayCleanup"
      reason:@"Removal companion has no distinct display ID" userInfo:nil];
  settings.hiDPI = 0;
  settings.rotation = 0;
  settings.modes = @[mode];
  if (![*companion applySettings:settings])
    @throw [NSException exceptionWithName:@"DisplayCleanup"
      reason:@"Host rejected removal companion settings" userInfo:nil];
  double deadline = NSProcessInfo.processInfo.systemUptime + 3;
  // This display is a lifecycle companion, not a rendering target. macOS may
  // register it in a mirrored/inactive mode; paired removal only requires its
  // distinct WindowServer registration. The tested display's exact mode and
  // backing assertions above remain separate, as do final removal/restoration.
  while (![onlineDisplayIDs() containsObject:@(*created)] &&
         NSProcessInfo.processInfo.systemUptime < deadline) pump(0.02);
  if (![onlineDisplayIDs() containsObject:@(*created)]) {
    report(@"removal-companion-timeout", @{@"companionDisplayID": @(*created)});
    @throw [NSException exceptionWithName:@"DisplayCleanup"
      reason:@"Removal companion did not register with WindowServer" userInfo:nil];
  }
}

static BOOL temporaryDisplaysRemoved(CGDirectDisplayID display, CGDirectDisplayID companion) {
  NSArray<NSNumber *> *online = onlineDisplayIDs();
  return (display == kCGNullDirectDisplay || ![online containsObject:@(display)]) &&
    (companion == kCGNullDirectDisplay || ![online containsObject:@(companion)]);
}

int main(int argc, const char *argv[]) {
  BOOL execute = (argc == 2 || argc == 3) && strcmp(argv[1], "--execute") == 0;
  BOOL statusOnly = argc == 2 && strcmp(argv[1], "--status") == 0;
  unsigned int placementDelayMs = 0;
  if (execute && argc == 3) {
    const char *prefix = "--placement-delay-ms=";
    char *end = NULL;
    unsigned long delay = 0;
    if (strncmp(argv[2], prefix, strlen(prefix)) == 0) {
      errno = 0;
      delay = strtoul(argv[2] + strlen(prefix), &end, 10);
    }
    if (!end || end == argv[2] + strlen(prefix) || *end || errno || delay > 10000)
      execute = NO;
    else placementDelayMs = (unsigned int)delay;
  }
  if (!execute && !statusOnly) {
    fprintf(stderr, "Usage: %s --status | --execute [--placement-delay-ms=0..10000]\n", argv[0]);
    return argc == 2 && strcmp(argv[1], "--help") == 0 ? 0 : 64;
  }
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    [NSApp finishLaunching];
    if (statusOnly) {
      report(@"status", nil);
      return 0;
    }

    NSArray<NSDictionary *> *before = inventory();
    NSArray<OriginalDisplay *> *originals = retainOriginalDisplays();
    CGDirectDisplayID primary = CGMainDisplayID();
    CGFloat primaryScale = 0;
    for (NSScreen *screen in NSScreen.screens)
      if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == primary)
        primaryScale = screen.backingScaleFactor;
    unsigned int virtualScale = primaryScale == 1 ? 2 : 1;
    // A 1x mode needs non-Retina physical density. Advertising 220 PPI with
    // hiDPI disabled can prevent the requested mode from becoming available.
    const double virtualPPI = virtualScale == 2 ? 220 : 96;
    // The display must remain owned throughout the wait even in optimized
    // builds; cleanup explicitly releases it before restoring the inventory.
    __attribute__((objc_precise_lifetime)) CGVirtualDisplay *display = nil;
    CGDirectDisplayID created = kCGNullDirectDisplay;
    NSString *cleanupReason = @"error";
    double startupStartedAt = NSProcessInfo.processInfo.systemUptime;
    int status = 0;
    @try {
      // Drain framework autoreleases before teardown while retaining our
      // explicit owning reference throughout the fixture's lifetime.
      @autoreleasepool {
        @try {
          report(@"before", @{@"primaryScale": @(primaryScale)});
          if (primaryScale != 1 && primaryScale != 2)
            @throw [NSException exceptionWithName:@"DisplayConfiguration"
              reason:[NSString stringWithFormat:@"Expected a 1x or 2x primary display, got %g", primaryScale]
              userInfo:nil];
          Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
          Class displayClass = NSClassFromString(@"CGVirtualDisplay");
          Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
          Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
          if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
            cleanupReason = @"unsupported";
            report(@"unsupported", @{@"reason": @"CGVirtualDisplay classes unavailable"});
          } else {
            CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
            CGVirtualDisplaySettings *settings = [settingsClass new];
            CGVirtualDisplayMode *mode = [[modeClass alloc]
              initWithWidth:1280 height:800 refreshRate:60];
            if (!descriptor || !settings || !mode) {
              cleanupReason = @"unsupported";
              report(@"unsupported", @{@"reason": @"Virtual display configuration creation returned nil"});
            } else {
              descriptor.name = [NSString stringWithFormat:@"Electrobun temporary %ux geometry test", virtualScale];
              descriptor.vendorID = 0xEC7B;
              descriptor.productID = 0x575;
              descriptor.serialNum = (unsigned int)getpid();
              if ([descriptor respondsToSelector:@selector(setSerialNumber:)])
                descriptor.serialNumber = (unsigned int)getpid();
              descriptor.maxPixelsWide = 1280 * virtualScale;
              descriptor.maxPixelsHigh = 800 * virtualScale;
              descriptor.sizeInMillimeters = CGSizeMake(
                25.4 * descriptor.maxPixelsWide / virtualPPI,
                25.4 * descriptor.maxPixelsHigh / virtualPPI);
              descriptor.redPrimary = CGPointMake(0.64, 0.33);
              descriptor.greenPrimary = CGPointMake(0.30, 0.60);
              descriptor.bluePrimary = CGPointMake(0.15, 0.06);
              descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
              descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
              display = [[displayClass alloc] initWithDescriptor:descriptor];
              if (!display) {
                cleanupReason = @"unsupported";
                report(@"unsupported", @{@"reason": @"Virtual display creation returned nil"});
              } else {
                created = display.displayID;
                pump(0.15);
                settings.hiDPI = virtualScale == 2 ? 1 : 0;
                settings.rotation = 0;
                settings.modes = @[mode];
                if (![display applySettings:settings]) {
                  cleanupReason = @"unsupported";
                  report(@"unsupported", @{@"reason": @"Host rejected virtual display settings"});
                } else {
                  pump(0.4);
                  NSMutableDictionary *ready = [waitForSettledDisplay(
                    created, primary, virtualScale, primaryScale, originals,
                    startupStartedAt, placementDelayMs) mutableCopy];
                  [ready addEntriesFromDictionary:@{@"virtualDisplayID": @(created),
                    @"primaryScale": @(primaryScale), @"expectedVirtualScale": @(virtualScale),
                    @"configureError": @(kCGErrorSuccess), @"cleanupDeadlineSeconds": @45}];
                  report(@"ready", ready);
                  cleanupReason = waitForCleanup();
                }
              }
            }
          }
        } @catch (NSException *error) {
          status = 1;
          report(@"error", @{@"message": error.reason ?: error.name});
        }
      }
    } @finally {
      CGDirectDisplayID companionID = kCGNullDirectDisplay;
      __weak CGVirtualDisplay *releasedDisplay = display;
      __weak CGVirtualDisplay *releasedCompanion = nil;
      NSString *removalError = nil;
      @autoreleasepool {
        __attribute__((objc_precise_lifetime)) CGVirtualDisplay *companion = nil;
        @try {
          if (display) {
            createRemovalCompanion(&companion, &companionID);
            report(@"removing", @{@"virtualDisplayID": @(created),
              @"companionDisplayID": @(companionID)});
          }
        } @catch (NSException *error) {
          removalError = error.reason ?: error.name;
          status = 2;
        } @finally {
          // Release both owners together, then drain framework temporaries
          // before waiting for WindowServer to remove their display IDs.
          releasedCompanion = companion;
          display = nil;
          companion = nil;
        }
      }
      double deadline = NSProcessInfo.processInfo.systemUptime + 5;
      // CGDisplayIsOnline can return stale state after removal. Enumerate the
      // actual online inventory, including the teardown companion, instead.
      while (!temporaryDisplaysRemoved(created, companionID) &&
             NSProcessInfo.processInfo.systemUptime < deadline) pump(0.02);
      BOOL removed = temporaryDisplaysRemoved(created, companionID);
      CGError restoreError = kCGErrorSuccess;
      // Attempt restoration even if removal failed; the final exact inventory
      // check still rejects a surviving temporary display.
      if (!originalConfigurationMatches(originals)) {
        restoreError = restoreOriginalConfiguration(originals);
        deadline = NSProcessInfo.processInfo.systemUptime + 3;
        while (restoreError == kCGErrorSuccess && !originalConfigurationMatches(originals) &&
               NSProcessInfo.processInfo.systemUptime < deadline) pump(0.02);
      }
      removed = temporaryDisplaysRemoved(created, companionID);
      BOOL restored = removed && restoreError == kCGErrorSuccess &&
        originalConfigurationMatches(originals) && CGMainDisplayID() == primary;
      BOOL primaryModeUnchanged = NO;
      for (OriginalDisplay *original in originals)
        if (original.displayID == primary) primaryModeUnchanged = originalModeMatches(original);
      report(@"cleaned", @{
        @"removed": @(removed), @"originalDisplaysRestored": @(restored),
        @"primaryModeUnchanged": @(primaryModeUnchanged),
        @"restoreError": @(restoreError), @"reason": cleanupReason,
        @"companionDisplayID": @(companionID),
        @"displayObjectReleased": @(releasedDisplay == nil),
        @"companionObjectReleased": @(releasedCompanion == nil),
        @"removalError": removalError ?: NSNull.null,
        @"originalDisplays": before
      });
      if (!restored) status = 2;
    }
    return status;
  }
}
