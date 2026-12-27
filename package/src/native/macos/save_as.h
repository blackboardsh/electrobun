#pragma once

#import <AppKit/AppKit.h>
#include <atomic>

using EBSaveDone = void (*)(uint64_t, uint32_t, const char *);
using EBResolveOwner = NSWindow *(*)(void *, uint32_t);
using EBMakeSavePanel = NSSavePanel *(*)();

@interface EBSaveRequest : NSObject
@property(nonatomic) void *owner;
@property(nonatomic) uint64_t token;
@property(nonatomic) EBSaveDone done;
@property(atomic) BOOL cancelled;
@property(nonatomic, strong) NSSavePanel *panel;
@end

// Register before dispatch so a concurrent cancel or shutdown sees even
// requests that have not created their sheet. Only the UI thread touches
// panels or finishes requests. Never call out under the registry lock.
static NSMutableDictionary<NSNumber *, EBSaveRequest *> *saveRequests() {
  static auto *requests = [NSMutableDictionary<NSNumber *, EBSaveRequest *> new];
  return requests;
}

@implementation EBSaveRequest
- (BOOL)active {
  @synchronized(saveRequests()) {
    return saveRequests()[@(_token)] == self;
  }
}

- (void)finish:(uint32_t)status path:(NSString *)path dismiss:(BOOL)dismiss {
  @synchronized(saveRequests()) {
    if (saveRequests()[@(_token)] != self) return;
    [saveRequests() removeObjectForKey:@(_token)];
  }
  // cancel: can invoke the completion handler synchronously.
  if (dismiss && _panel) {
    @try {
      [_panel cancel:nil];
    } @catch (NSException *exception) {
      NSLog(@"Save panel dismissal failed: %@", exception.name);
    }
  }
  _panel = nil;
  _done(_token, status, path.UTF8String);
}

- (void)present:(NSWindow *)window folder:(NSString *)folder name:(NSString *)name
     extensions:(NSString *)extensions factory:(EBMakeSavePanel)factory {
  if (!window) return [self finish:6 path:nil dismiss:NO];
  if (window.attachedSheet) return [self finish:8 path:nil dismiss:NO];
  NSSavePanel *panel = factory();
  if (!panel) return [self finish:1 path:nil dismiss:NO];
  if (folder.length) panel.directoryURL = [NSURL fileURLWithPath:folder isDirectory:YES];
  if (extensions.length) {
    // As in openFileDialog, accept literal extensions including custom types.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    panel.allowedFileTypes = [extensions componentsSeparatedByString:@","];
#pragma clang diagnostic pop
    panel.allowsOtherFileTypes = NO;
  }
  if (name.length) panel.nameFieldStringValue = name;
  if (![self active]) return;
  _panel = panel;
  __weak EBSaveRequest *weakRequest = self;
  // Let AppKit confirm replacement. Return exactly the confirmed URL without
  // appending an extension or touching the destination.
  [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
    EBSaveRequest *request = weakRequest;
    if (!request) return;
    NSURL *url = response == NSModalResponseOK ? request.panel.URL : nil;
    NSString *path = url.isFileURL ? url.path : nil;
    if (path.isAbsolutePath && path.UTF8String)
      [request finish:0 path:path dismiss:NO];
    else
      [request finish:response == NSModalResponseCancel ? 3 : 4 path:nil dismiss:NO];
  }];
}
@end

namespace electrobun {
static uint32_t saveAs(void *owner, uint32_t windowId, const char *folder,
                       const char *filename, const char *extensions, uint64_t token,
                       EBSaveDone done, const std::atomic<bool> &stopping,
                       EBResolveOwner resolve, EBMakeSavePanel factory) {
  if (!owner || !windowId) return 6;
  if (!done) return 5;
  @autoreleasepool {
    NSString *directory = [NSString stringWithUTF8String:folder ?: ""];
    NSString *name = [NSString stringWithUTF8String:filename ?: ""];
    NSString *types = [NSString stringWithUTF8String:extensions ?: ""];
    if (!directory || !name || !types) return 5;
    EBSaveRequest *request = [EBSaveRequest new];
    request.owner = owner;
    request.token = token;
    request.done = done;
    @synchronized(saveRequests()) {
      if (stopping.load()) return 9;
      if (saveRequests()[@(token)]) return 5;
      for (EBSaveRequest *other in saveRequests().allValues)
        if (other.owner == owner) return 8;
      saveRequests()[@(token)] = request;
    }
    const auto *shutdown = &stopping;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (![request active]) return;
      if (shutdown->load()) return [request finish:9 path:nil dismiss:NO];
      if (request.cancelled) return [request finish:3 path:nil dismiss:NO];
      @try {
        [request present:resolve(owner, windowId) folder:directory name:name
              extensions:types factory:factory];
      } @catch (NSException *) {
        [request finish:4 path:nil dismiss:YES];
      }
    });
    return 0;
  }
}

static void cancelSaveAs(uint64_t token) {
  @autoreleasepool {
    EBSaveRequest *request;
    @synchronized(saveRequests()) {
      request = saveRequests()[@(token)];
      request.cancelled = YES;
    }
    if (request) dispatch_async(dispatch_get_main_queue(), ^{
      [request finish:3 path:nil dismiss:YES];
    });
  }
}

// Called on the UI thread when an owner closes or the event loop stops.
static void closeSavePanels(NSWindow *owner) {
  NSArray<EBSaveRequest *> *requests;
  @synchronized(saveRequests()) {
    requests = saveRequests().allValues;
  }
  for (EBSaveRequest *request in requests)
    if (!owner || request.owner == (__bridge void *)owner)
      [request finish:9 path:nil dismiss:YES];
}
} // namespace electrobun
