#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <sys/wait.h>
#include <unistd.h>
#include "global_shortcuts.h"

static const char *resultPath = nullptr;
static void recordResult(const char *value) {
  if (!resultPath) return;
  FILE *file = fopen(resultPath, "w");
  if (file) { fputs(value, file); fclose(file); }
}
#define CHECK(condition, message) do { if (!(condition)) { \
  fprintf(stderr, "FAIL: %s\n", message); recordResult("FAIL\n"); exit(1); } } while (0)

static electrobun::MacGlobalShortcuts shortcuts;
static int calls = 0;
static std::string lastShortcut;
static bool removeDuringCallback = false;
static void triggered(const char *accelerator) {
  CHECK([NSThread isMainThread], "hot-key callback runs on the main thread");
  ++calls;
  lastShortcut = accelerator;
  if (removeDuringCallback) shortcuts.unregisterAccelerator(accelerator);
}

static OSStatus sendHotKey(UInt32 id, OSType signature = 0x4542474e) {
  EventRef event = nullptr;
  CHECK(CreateEvent(nullptr, kEventClassKeyboard, kEventHotKeyPressed,
                    GetCurrentEventTime(), kEventAttributeNone, &event) == noErr,
        "create Carbon hot-key event");
  const EventHotKeyID hotKey = {signature, id};
  CHECK(SetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                          sizeof(hotKey), &hotKey) == noErr,
        "attach native hot-key identity");
  const OSStatus result = SendEventToEventTarget(event, GetApplicationEventTarget());
  ReleaseEvent(event);
  return result;
}

static int childProbe(const char *executable) {
  const pid_t child = fork();
  CHECK(child >= 0, "fork collision probe");
  if (child == 0) {
    execl(executable, executable, "--probe", nullptr);
    _exit(99);
  }
  int status = 0;
  CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status), "collision probe exits");
  return WEXITSTATUS(status);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc == 3 && std::string(argv[1]) == "--result") resultPath = argv[2];
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    [NSApp finishLaunching];
    if (argc == 2 && std::string(argv[1]) == "--probe") {
      EventHotKeyRef ref = nullptr;
      const OSStatus result = RegisterEventHotKey(kVK_F18, controlKey | optionKey | shiftKey,
          EventHotKeyID{0x54455354, 1}, GetApplicationEventTarget(), kEventHotKeyExclusive, &ref);
      if (result == noErr) UnregisterEventHotKey(ref);
      return result == noErr ? 0 : 2;
    }

    CHECK(!shortcuts.registerAccelerator("Control+Option+Shift+F18"), "callback required");
    shortcuts.setCallback(triggered);
    CHECK(!shortcuts.registerAccelerator("Command+NotAKey"), "invalid key rejected");
    CHECK(shortcuts.registerAccelerator("Control+Option+Shift+F18"), "register real system hot key");
    CHECK(!shortcuts.registerAccelerator("Ctrl+Alt+Shift+F18"), "equivalent combination rejected");
    CHECK(shortcuts.isRegistered("Control+Option+Shift+F18"), "registered state is tracked");
    CHECK(childProbe(argv[0]) == 2, "second process cannot claim the registered combination");

    CHECK(sendHotKey(1) == noErr && calls == 1 && lastShortcut == "Control+Option+Shift+F18",
          "native Carbon handler dispatches the original accelerator");
    sendHotKey(1, 0x4f544852);
    sendHotKey(999);
    CHECK(calls == 1, "foreign and stale hot-key identities do not dispatch");
    removeDuringCallback = true;
    CHECK(sendHotKey(1) == noErr && calls == 2, "callback can unregister itself safely");
    CHECK(!shortcuts.isRegistered("Control+Option+Shift+F18"), "reentrant unregister removes state");
    CHECK(childProbe(argv[0]) == 0, "unregister releases system registration to another process");

    // Runtime FFI calls come from a worker, including before the first window.
    std::atomic<bool> done{false};
    auto *donePointer = &done;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @autoreleasepool {
        CHECK(shortcuts.registerAccelerator("Control+Option+Shift+F18"), "worker registration succeeds");
        CHECK(shortcuts.isRegistered("Control+Option+Shift+F18"), "worker can query registration");
        shortcuts.clear();
        CHECK(!shortcuts.isRegistered("Control+Option+Shift+F18"), "worker clear releases state");
        donePointer->store(true);
      }
    });
    const auto *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done.load() && deadline.timeIntervalSinceNow > 0)
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    CHECK(done.load(), "worker calls complete without deadlock");
    CHECK(childProbe(argv[0]) == 0, "clear releases the native hot key");
    CHECK(shortcuts.registerAccelerator("Control+Option+Shift+F18"), "register after clear");
    shortcuts.setCallback(nullptr);
    CHECK(!shortcuts.isRegistered("Control+Option+Shift+F18"), "callback teardown unregisters hot keys");
    CHECK(childProbe(argv[0]) == 0, "callback teardown releases native resources");
    if (resultPath) {
      CHECK(!AXIsProcessTrusted(), "fresh test app has no Accessibility permission");
    }
    recordResult("PASS\n");
    fprintf(stdout, "PASS: Carbon registration, cross-process collisions, dispatch, reentrancy, worker calls and cleanup (Accessibility trusted: %s)\n",
            AXIsProcessTrusted() ? "yes" : "no");
  }
}
