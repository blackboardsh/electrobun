#include "save_as.h"
#include <cassert>
#include <thread>

// No NSApplication, windows, sheets or filesystem access in this fixture.
@interface MockOwner : NSObject
@property(nonatomic, strong) NSWindow *attachedSheet;
@end
@implementation MockOwner
@end

@interface MockPanel : NSObject
@property(nonatomic, strong) NSURL *directoryURL;
@property(nonatomic, strong) NSURL *URL;
@property(nonatomic, copy) NSArray *allowedFileTypes;
@property(nonatomic) BOOL allowsOtherFileTypes;
@property(nonatomic, copy) NSString *nameFieldStringValue;
@property(nonatomic, weak) NSWindow *owner;
@property(nonatomic, copy) void (^reply)(NSModalResponse);
@property(nonatomic) BOOL dismissed;
@end

@implementation MockPanel
- (void)beginSheetModalForWindow:(NSWindow *)owner completionHandler:(void (^)(NSModalResponse))reply {
  assert(NSThread.isMainThread);
  self.owner = owner;
  self.reply = reply;
}
- (void)cancel:(id)sender {
  self.dismissed = YES;
  self.reply(NSModalResponseCancel);
}
@end

static MockOwner *owner;
static MockPanel *panel;
static std::atomic<bool> stopping;
static uint32_t status;
static NSString *path;
static int calls, panels;

static NSWindow *resolve(void *ptr, uint32_t id) {
  assert(NSThread.isMainThread);
  return ptr == (__bridge void *)owner && id == 17 ? (NSWindow *)owner : nil;
}
static NSSavePanel *makePanel() {
  panels++;
  panel = [MockPanel new];
  panel.allowsOtherFileTypes = YES;
  return (NSSavePanel *)panel;
}
static void done(uint64_t token, uint32_t result, const char *value) {
  assert(token == UINT64_MAX && (value != nullptr) == (result == 0));
  calls++;
  status = result;
  path = value ? [NSString stringWithUTF8String:value] : nil;
}
static uint32_t start(uint32_t id = 17, const char *filename = "", const char *types = "") {
  return electrobun::saveAs((__bridge void *)owner, id, "/tmp", filename, types,
                            UINT64_MAX, done, stopping, resolve, makePanel);
}
static void drain() {
  __block bool ready = false;
  dispatch_async(dispatch_get_main_queue(), ^{ ready = true; });
  for (int i = 0; i < 100 && !ready; i++)
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
  assert(ready);
}
int main() {
  @autoreleasepool {
    owner = [MockOwner new];
    std::thread([] {
      char filename[] = "café.tar.gz", types[] = "tar.gz,txt";
      assert(start(17, filename, types) == 0);
      filename[0] = types[0] = 'x';
    }).join();
    assert(!panel && !calls && start() == 5);
    assert(electrobun::saveAs((__bridge void *)owner, 17, "", "", "", 2,
                              done, stopping, resolve, makePanel) == 8);
    drain();
    assert(panel.owner == (NSWindow *)owner && [panel.directoryURL.path isEqual:@"/tmp"]);
    assert([panel.nameFieldStringValue isEqual:@"café.tar.gz"]);
    assert(([panel.allowedFileTypes isEqual:@[@"tar.gz", @"txt"]]) && !panel.allowsOtherFileTypes);
    panel.URL = [NSURL fileURLWithPath:@"/tmp/renamed 🐝.txt" isDirectory:NO];
    panel.reply(NSModalResponseOK);
    assert(calls == 1 && status == 0 && [path isEqual:panel.URL.path]);

    assert(start(18) == 0);
    drain();
    assert(calls == 2 && status == 6 && panels == 1);
    owner.attachedSheet = (NSWindow *)owner;
    assert(start() == 0);
    drain();
    owner.attachedSheet = nil;
    assert(calls == 3 && status == 8 && panels == 1);

    assert(start() == 0);
    std::thread([] { electrobun::cancelSaveAs(UINT64_MAX); }).join();
    drain();
    assert(calls == 4 && status == 3 && panels == 1);
    assert(start() == 0);
    drain();
    assert(!panel.allowedFileTypes && !panel.nameFieldStringValue);
    auto late = panel.reply;
    electrobun::cancelSaveAs(UINT64_MAX);
    drain();
    assert(panel.dismissed && calls == 5 && status == 3);

    assert(start() == 0);
    drain();
    late(NSModalResponseOK);
    assert(calls == 5);
    electrobun::closeSavePanels((NSWindow *)owner);
    assert(calls == 6 && status == 9 && panel.dismissed);
    assert(start() == 0);
    drain();
    panel.reply(NSModalResponseCancel);
    assert(calls == 7 && status == 3);
    assert(start() == 0);
    drain();
    panel.reply(NSModalResponseOK); // No file URL.
    assert(calls == 8 && status == 4);
    assert(start() == 0);
    stopping = true;
    electrobun::closeSavePanels(nil);
    drain();
    assert(calls == 9 && status == 9 && start() == 9 && !saveRequests().count);
  }
  puts("macOS Save As lifecycle passed");
}
