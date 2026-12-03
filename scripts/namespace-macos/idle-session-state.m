// Read-only diagnostic: no NSApplication, activation, windows, or posted input.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdio.h>

static id sessionBoolean(NSDictionary *session, NSString *key) {
  id value = session[key];
  return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()
    ? value : NSNull.null;
}

int main(void) {
  @autoreleasepool {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    NSRunningApplication *frontmost = NSWorkspace.sharedWorkspace.frontmostApplication;
    CGDirectDisplayID display = CGMainDisplayID();
    double idle = CGEventSourceSecondsSinceLastEventType(
      kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
    NSDictionary *state = @{
      @"uptimeSeconds": @(NSProcessInfo.processInfo.systemUptime),
      @"sessionAvailable": @(session != nil),
      @"onConsole": sessionBoolean(session, (__bridge NSString *)kCGSessionOnConsoleKey),
      @"loginDone": sessionBoolean(session, (__bridge NSString *)kCGSessionLoginDoneKey),
      // This optional WindowServer key is undocumented; absence is unknown.
      @"CGSSessionScreenIsLocked": sessionBoolean(session, @"CGSSessionScreenIsLocked"),
      @"frontmostPid": frontmost ? @(frontmost.processIdentifier) : NSNull.null,
      @"frontmostBundle": frontmost.bundleIdentifier ?: NSNull.null,
      @"mainDisplayId": @(display),
      @"displayActive": @(CGDisplayIsActive(display)),
      @"displayAsleep": @(CGDisplayIsAsleep(display)),
      @"inputIdleSeconds": isfinite(idle) ? @(idle) : NSNull.null
    };
    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:state
      options:NSJSONWritingSortedKeys error:&error];
    if (!json) {
      fprintf(stderr, "Could not encode selected session state\n");
      return 1;
    }
    fwrite(json.bytes, 1, json.length, stdout);
    putchar('\n');
  }
  return 0;
}
