// A tiny native main process for test-macos-launch-events.sh. The real
// packaged launcher selects it, loads Core and starts AppKit as usual.
#import <AppKit/AppKit.h>
#include <cstdint>
#include <cstdio>
#include <dlfcn.h>
#include <unistd.h>

static FILE *results;
static uint32_t (*readEvent)(uint8_t *, uint32_t, uint32_t *);
static uint32_t (*setWake)(void (*)(void));
static void (*stopLoop)();
static unsigned count;

static void finish() {
  fprintf(results, "detach %u\n", setWake(nullptr));
  fflush(results);
  stopLoop();
}

static void wake() {
  dispatch_async(dispatch_get_main_queue(), ^{
    uint8_t bytes[4096];
    uint32_t n = 0;
    uint32_t status;
    while ((status = readEvent(bytes, sizeof(bytes), &n)) == 0) {
      fprintf(results, "event %.*s\n", (int)n, bytes);
      ++count;
    }
    if (status != 8) fprintf(results, "read error %u\n", status);
    fflush(results);
    if (count >= 3)
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC * 250),
                     dispatch_get_main_queue(), ^{ finish(); });
  });
}

int main() {
  @autoreleasepool {
    alarm(30);
    NSString *path = NSProcessInfo.processInfo.arguments.firstObject;
    // scratch/App.app/Contents/MacOS/main
    for (int i = 0; i < 4; ++i) path = path.stringByDeletingLastPathComponent;
    results = fopen([path stringByAppendingPathComponent:@"events.log"].fileSystemRepresentation, "a");
    if (!results) return 1;
    fprintf(results, "startup\n");
    fflush(results);

    void *core = dlopen("@executable_path/libElectrobunCore.dylib", RTLD_NOW);
    if (!core) return 2;
    readEvent = (decltype(readEvent))dlsym(core, "electrobunReadLaunchEvent");
    setWake = (decltype(setWake))dlsym(core, "electrobunSetLaunchWakeHandler");
    stopLoop = (decltype(stopLoop))dlsym(core, "stopEventLoop");
    auto run = (int (*)(const char *, const char *, const char *, int))
        dlsym(core, "electrobun_core_run_main_thread");
    if (!readEvent || !setWake || !stopLoop || !run) return 3;
    // Deliberately subscribe after AppKit has begun handling launch events.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      fprintf(results, "subscribe %u\n", setWake(wake));
      fflush(results);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ finish(); });
    return run(NSBundle.mainBundle.bundleIdentifier.UTF8String, "Launch Probe", "dev", 0);
  }
}
