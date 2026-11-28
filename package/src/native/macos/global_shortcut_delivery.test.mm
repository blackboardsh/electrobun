#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unistd.h>
#include "global_shortcuts.h"

static const char *resultPath = nullptr;
static electrobun::MacGlobalShortcuts shortcuts;
static void result(const char *message, int code) {
  fprintf(code ? stderr : stdout, "%s\n", message);
  if (resultPath) {
    FILE *file = fopen(resultPath, "w");
    if (file) { fprintf(file, "%s\n", message); fclose(file); }
  }
  shortcuts.clear();
  exit(code);
}
static void received(const char *accelerator) {
  if (!std::string(accelerator).compare("Control+Option+Shift+J"))
    result("PASS: AX-untrusted background app received OS global hot-key delivery", 0);
  result("FAIL: unexpected accelerator", 1);
}
int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc == 2 && std::string(argv[1]) == "--can-post") {
      if (!CGPreflightPostEventAccess()) {
        fprintf(stderr, "SKIP: OS shortcut injection requires an existing trusted input-posting test host; required Carbon registration/dispatch tests still run\n");
        return 77;
      }
      return 0;
    }
    if (argc == 2 && std::string(argv[1]) == "--inject") {
      fprintf(stdout, "Injector AX=%d post-access=%d\n", AXIsProcessTrusted(), CGPreflightPostEventAccess());
      if (!CGPreflightPostEventAccess()) return 1;
      struct Key { CGKeyCode code; bool down; CGEventFlags flags; };
      const CGEventFlags control = kCGEventFlagMaskControl;
      const CGEventFlags option = control | kCGEventFlagMaskAlternate;
      const CGEventFlags shift = option | kCGEventFlagMaskShift;
      const Key keys[] = {
        {kVK_Control, true, control}, {kVK_Option, true, option},
        {kVK_Shift, true, shift}, {kVK_ANSI_J, true, shift},
        {kVK_ANSI_J, false, shift}, {kVK_Shift, false, option},
        {kVK_Option, false, control}, {kVK_Control, false, 0},
      };
      // Include modifier key transitions, not only modifier flags on the J
      // event. This exercises WindowServer hot-key recognition as real input.
      CGEventRef events[8]{};
      CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
      for (int index = 0; index < 8; ++index) {
        events[index] = CGEventCreateKeyboardEvent(source, keys[index].code, keys[index].down);
        if (!events[index]) {
          for (CGEventRef event : events) if (event) CFRelease(event);
          if (source) CFRelease(source);
          return 2;
        }
        CGEventSetFlags(events[index], keys[index].flags);
      }
      for (CGEventRef event : events) {
        CGEventPost(kCGHIDEventTap, event);
        usleep(40000);
        CFRelease(event);
      }
      if (source) CFRelease(source);
      return 0;
    }
    if (argc != 3 || std::string(argv[1]) != "--result") return 2;
    resultPath = argv[2];
    // Backstop the run-loop deadline if startup itself stops making progress.
    alarm(20);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    if (AXIsProcessTrusted()) result("FAIL: target unexpectedly has Accessibility permission", 1);
    shortcuts.setCallback(received);
    if (!shortcuts.registerAccelerator("Control+Option+Shift+J")) result("FAIL: chord unavailable", 1);
    dispatch_async(dispatch_get_main_queue(), ^{
      const std::string path = std::string(resultPath) + ".ready";
      FILE *file = fopen(path.c_str(), "w");
      if (!file) result("FAIL: readiness file", 1);
      fclose(file);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        result("FAIL: OS global hot-key was not delivered within 15 seconds", 1);
      });
    });
    [NSApp run];
    result("FAIL: event loop ended before OS delivery", 1);
  }
}
