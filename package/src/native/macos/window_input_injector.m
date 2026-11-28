#import <ApplicationServices/ApplicationServices.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void post(CGEventType type, double x, double y, int clickCount) {
  CGEventRef event = CGEventCreateMouseEvent(NULL, type, CGPointMake(x, y), kCGMouseButtonLeft);
  CGEventSetIntegerValueField(event, kCGMouseEventClickState, clickCount);
  CGEventPost(kCGHIDEventTap, event);
  CFRelease(event);
}

int main(int argc, const char **argv) {
  if (argc == 2 && !strcmp(argv[1], "status")) {
    CGEventRef event = CGEventCreate(NULL);
    CGPoint point = CGEventGetLocation(event);
    CFPropertyListRef preference = CFPreferencesCopyAppValue(CFSTR("AppleActionOnDoubleClick"), kCFPreferencesAnyApplication);
    const char *action = !preference ? "Maximize" :
      CFEqual(preference, CFSTR("Maximize")) ? "Maximize" :
      CFEqual(preference, CFSTR("Zoom")) ? "Zoom" :
      CFEqual(preference, CFSTR("Fill")) ? "Fill" :
      CFEqual(preference, CFSTR("Minimize")) ? "Minimize" : "None";
    printf("{\"trusted\":%s,\"postEvents\":%s,\"x\":%.2f,\"y\":%.2f,\"doubleClickAction\":\"%s\"}\n",
      AXIsProcessTrusted() ? "true" : "false", CGPreflightPostEventAccess() ? "true" : "false", point.x, point.y, action);
    if (preference) CFRelease(preference);
    CFRelease(event);
    return 0;
  }
  if (!CGPreflightPostEventAccess()) return 77;
  if (argc == 4 && !strcmp(argv[1], "move")) {
    post(kCGEventMouseMoved, atof(argv[2]), atof(argv[3]), 0);
    return 0;
  }
  if (argc == 4 && !strcmp(argv[1], "click")) {
    post(kCGEventMouseMoved, atof(argv[2]), atof(argv[3]), 0);
    usleep(100000);
    post(kCGEventLeftMouseDown, atof(argv[2]), atof(argv[3]), 1);
    usleep(80000);
    post(kCGEventLeftMouseUp, atof(argv[2]), atof(argv[3]), 1);
    return 0;
  }
  if (argc == 4 && !strcmp(argv[1], "double")) {
    double x = atof(argv[2]), y = atof(argv[3]);
    post(kCGEventMouseMoved, x, y, 0);
    usleep(100000);
    for (int count = 1; count <= 2; ++count) {
      post(kCGEventLeftMouseDown, x, y, count);
      usleep(80000);
      post(kCGEventLeftMouseUp, x, y, count);
      usleep(100000);
    }
    return 0;
  }
  if (argc == 6 && !strcmp(argv[1], "drag")) {
    double x = atof(argv[2]), y = atof(argv[3]);
    double dx = atof(argv[4]), dy = atof(argv[5]);
    post(kCGEventMouseMoved, x, y, 0);
    usleep(100000);
    post(kCGEventLeftMouseDown, x, y, 1);
    usleep(150000);
    for (int step = 1; step <= 20; ++step) {
      post(kCGEventLeftMouseDragged, x + dx * step / 20, y + dy * step / 20, 1);
      usleep(40000);
    }
    post(kCGEventLeftMouseUp, x + dx, y + dy, 1);
    return 0;
  }
  return 2;
}
