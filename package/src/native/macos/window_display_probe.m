// Test-only display host for the packaged macOS geometry regression.
// CGVirtualDisplay is intentionally feature-detected here, never linked into
// the shipped native wrapper. All display configuration is application-only.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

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
  NSMutableDictionary *value = [@{@"phase": phase, @"displays": inventory()} mutableCopy];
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
    [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode
      beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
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

static BOOL virtualDisplayHasScale(CGDirectDisplayID display, unsigned int scale) {
  if (!CGDisplayIsOnline(display) || !CGDisplayIsActive(display) ||
      CGDisplayMirrorsDisplay(display) != kCGNullDirectDisplay) return NO;
  CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
  BOOL matchesScale = mode && CGDisplayModeGetWidth(mode) == 1280 &&
    CGDisplayModeGetHeight(mode) == 800 &&
    CGDisplayModeGetPixelWidth(mode) == 1280 * scale &&
    CGDisplayModeGetPixelHeight(mode) == 800 * scale;
  if (mode) CGDisplayModeRelease(mode);
  if (!matchesScale) return NO;
  for (NSScreen *screen in NSScreen.screens)
    if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
      return screen.backingScaleFactor == scale;
  return NO;
}

int main(int argc, const char *argv[]) {
  BOOL execute = argc == 2 && strcmp(argv[1], "--execute") == 0;
  BOOL statusOnly = argc == 2 && strcmp(argv[1], "--status") == 0;
  if (!execute && !statusOnly) {
    fprintf(stderr, "Usage: %s --status | --execute\n", argv[0]);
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
    CGRect originalBounds = CGDisplayBounds(primary);
    CGFloat primaryScale = 0;
    for (NSScreen *screen in NSScreen.screens)
      if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == primary)
        primaryScale = screen.backingScaleFactor;
    unsigned int virtualScale = primaryScale == 1 ? 2 : 1;
    CGFloat rightEdge = CGRectGetMaxX(originalBounds);
    for (OriginalDisplay *original in originals)
      rightEdge = MAX(rightEdge, CGRectGetMaxX(original.bounds));
    // The display must remain owned throughout the wait even in optimized
    // builds; cleanup explicitly releases it before restoring the inventory.
    __attribute__((objc_precise_lifetime)) CGVirtualDisplay *display = nil;
    CGDirectDisplayID created = kCGNullDirectDisplay;
    NSString *cleanupReason = @"error";
    int status = 0;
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
            25.4 * descriptor.maxPixelsWide / 220,
            25.4 * descriptor.maxPixelsHigh / 220);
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
              CGError configured = placeDisplayToTheRight(created, rightEdge, originalBounds.origin.y);
              if (configured != kCGErrorSuccess)
                @throw [NSException exceptionWithName:@"DisplayConfiguration"
                  reason:[NSString stringWithFormat:@"App-only display placement failed: %d", configured]
                  userInfo:nil];
              double deadline = NSProcessInfo.processInfo.systemUptime + 3;
              while (!virtualDisplayHasScale(created, virtualScale) && NSProcessInfo.processInfo.systemUptime < deadline)
                pump(0.02);
              if (!virtualDisplayHasScale(created, virtualScale))
                @throw [NSException exceptionWithName:@"DisplayConfiguration"
                  reason:[NSString stringWithFormat:
                    @"Configured display did not become a distinct active %ux screen", virtualScale]
                  userInfo:nil];
              report(@"ready", @{@"virtualDisplayID": @(created),
                @"primaryScale": @(primaryScale), @"expectedVirtualScale": @(virtualScale),
                @"configureError": @(configured), @"cleanupDeadlineSeconds": @45});
              cleanupReason = waitForCleanup();
            }
          }
        }
      }
    } @catch (NSException *error) {
      status = 1;
      report(@"error", @{@"message": error.reason ?: error.name});
    } @finally {
      // Releasing the only owning reference removes the ephemeral display.
      // The original inventory and retained modes remain alive until verified.
      display = nil;
      double deadline = NSProcessInfo.processInfo.systemUptime + 3;
      // CGDisplayIsOnline can keep returning true for a released virtual
      // display ID after it disappears from the current online inventory.
      // Use enumeration for removal, then verify the full original state.
      while (created != kCGNullDirectDisplay &&
             [onlineDisplayIDs() containsObject:@(created)] &&
             NSProcessInfo.processInfo.systemUptime < deadline) pump(0.02);
      BOOL removed = created == kCGNullDirectDisplay ||
        ![onlineDisplayIDs() containsObject:@(created)];
      CGError restoreError = kCGErrorSuccess;
      if (removed && !originalConfigurationMatches(originals)) {
        restoreError = restoreOriginalConfiguration(originals);
        pump(0.3);
      }
      BOOL restored = removed && restoreError == kCGErrorSuccess &&
        originalConfigurationMatches(originals) && CGMainDisplayID() == primary;
      BOOL primaryModeUnchanged = NO;
      for (OriginalDisplay *original in originals)
        if (original.displayID == primary) primaryModeUnchanged = originalModeMatches(original);
      report(@"cleaned", @{
        @"removed": @(removed), @"originalDisplaysRestored": @(restored),
        @"primaryModeUnchanged": @(primaryModeUnchanged),
        @"restoreError": @(restoreError), @"reason": cleanupReason,
        @"originalDisplays": before
      });
      if (!restored) status = 2;
    }
    return status;
  }
}
