#pragma once

#include "webview_lifecycle.h"
#include "../shared/webview_output.h"
#include <cmath>

// WebKit caches optional navigation selectors at delegate installation.
// Request termination callbacks only while capturing a document, preserving
// the usual recovery behavior for legacy views outside output operations.
@class EBWebviewOutput;
@interface EBOutputNavigation : EBWebviewLifecycle
@property(nonatomic) BOOL committedDocument;
@property(nonatomic) BOOL observesTermination;
@property(nonatomic) BOOL restoringLegacyDelegate;
@property(nonatomic, weak) EBWebviewOutput *output;
- (void)invalidateOutput;
@end

using EBMakePrintPanel = NSPrintPanel *(*)();

@interface EBWebviewOutput : NSObject
@property(nonatomic) uint64_t token;
@property(nonatomic) EBWebviewOutputDone done;
@property(nonatomic, strong) WKWebView *view;
@property(nonatomic, strong) EBOutputNavigation *navigation;
@property(nonatomic) BOOL refreshDelegate;
@property(nonatomic, strong) NSPrintPanel *panel;
@property(nonatomic, weak) NSWindow *sheet;
@property(nonatomic, strong) NSPrintOperation *operation;
- (void)finish:(uint32_t)status data:(NSData *)data;
@end

// Registry and WebKit objects are confined to the main queue. An async
// completion never looks up a new view by the original numeric view ID.
static NSMutableDictionary<NSNumber *, EBWebviewOutput *> *webviewOutputs() {
  static auto *requests = [NSMutableDictionary<NSNumber *, EBWebviewOutput *> new];
  return requests;
}

@implementation EBOutputNavigation
- (BOOL)respondsToSelector:(SEL)selector {
  if (selector == @selector(webViewWebContentProcessDidTerminate:) ||
      selector == @selector(webView:didStartProvisionalNavigation:)) {
    if (self.output) return YES;
    // Core may install a transient lifecycle handler immediately before
    // output begins. Remember what WebKit actually requested at binding.
    BOOL enabled = !self.restoringLegacyDelegate && [super respondsToSelector:selector];
    if (selector == @selector(webViewWebContentProcessDidTerminate:))
      self.observesTermination = enabled;
    return enabled;
  }
  return [super respondsToSelector:selector];
}

- (void)invalidateOutput {
  self.committedDocument = NO;
  [self.output finish:3 data:nil];
}

- (void)webView:(WKWebView *)view didStartProvisionalNavigation:(WKNavigation *)navigation {
  [self.output finish:3 data:nil];
  [super webView:view didStartProvisionalNavigation:navigation];
}

- (void)webView:(WKWebView *)view didCommitNavigation:(WKNavigation *)navigation {
  // Same-URL reloads are also new main documents.
  [self invalidateOutput];
  self.committedDocument = self.isLiveLifecycleSource;
  [super webView:view didCommitNavigation:navigation];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
  [self invalidateOutput];
  if ([super respondsToSelector:_cmd]) [super webViewWebContentProcessDidTerminate:view];
}
@end

// AppKit may finish after cancellation and after the request was removed.
// Never pass a borrowed request pointer as a modal delegate or context.
@interface EBPrintCompletion : NSObject
@end
@implementation EBPrintCompletion
- (void)printed:(NSPrintOperation *)operation success:(BOOL)success contextInfo:(void *)context {
  EBWebviewOutput *request = webviewOutputs()[@(reinterpret_cast<uintptr_t>(context))];
  if (request.operation == operation) [request finish:success ? 0 : 4 data:nil];
}
@end

static bool validSnapshotSize(CGFloat width, CGFloat height) {
  return width > 0 && height > 0 && width <= 16384 && height <= 16384 &&
         width * height <= 64 * 1024 * 1024;
}

@implementation EBWebviewOutput
- (BOOL)currentDocument {
  return _navigation.committedDocument && _navigation.output == self &&
         _view.navigationDelegate == _navigation && _navigation.isLiveLifecycleSource;
}

- (void)finish:(uint32_t)status data:(NSData *)data {
  __attribute__((objc_precise_lifetime)) EBWebviewOutput *hold = webviewOutputs()[@(_token)];
  if (hold != self) return;
  if (![self currentDocument]) status = 3;
  uint64_t token = _token;
  EBWebviewOutputDone done = _done;
  [webviewOutputs() removeObjectForKey:@(token)];
  _navigation.output = nil;
  if (_refreshDelegate && _view.navigationDelegate == _navigation) {
    _navigation.restoringLegacyDelegate = YES;
    _view.navigationDelegate = nil;
    _view.navigationDelegate = _navigation;
    _navigation.restoringLegacyDelegate = NO;
  }
  if (_sheet.sheetParent && _panel) [_sheet.sheetParent endSheet:_sheet returnCode:NSModalResponseCancel];
  _panel = nil;
  _operation = nil;
  if (!status && data) {
    // Only retain immutable bytes on the worker. Core may synchronously
    // validate and write the payload before returning from this callback.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      done(token, 0, static_cast<const uint8_t *>(data.bytes), uint32_t(data.length));
    });
  } else {
    done(token, status, nullptr, 0);
  }
}

- (void)capturePDF {
  __weak EBWebviewOutput *weak = self;
  [_view createPDFWithConfiguration:nil completionHandler:^(NSData *data, NSError *error) {
    if (error || data.length < 5 || data.length > 64 * 1024 * 1024 ||
        memcmp(data.bytes, "%PDF-", 5) != 0)
      return [weak finish:4 data:nil];
    [weak finish:0 data:data];
  }];
}

- (void)captureViewport {
  __weak EBWebviewOutput *weak = self;
  [_view takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *image, NSError *error) {
    if (![weak currentDocument]) return [weak finish:3 data:nil];
    CGImageRef frame = error ? nullptr : [image CGImageForProposedRect:nullptr context:nil hints:nil];
    if (!frame || !validSnapshotSize(CGImageGetWidth(frame), CGImageGetHeight(frame)))
      return [weak finish:4 data:nil];
    CGImageRetain(frame);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
        NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:frame];
        CGImageRelease(frame);
        NSData *data = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!data.length || data.length > 32 * 1024 * 1024)
            return [weak finish:4 data:nil];
          [weak finish:0 data:data];
        });
      }
    });
  }];
}

- (void)print:(NSPrintInfo *)info window:(NSWindow *)window {
  // Prompt separately so we can check document identity after the user
  // confirms and before WebKit is allowed to submit anything.
  __weak EBWebviewOutput *weak = self;
  [_panel beginSheetUsingPrintInfo:info onWindow:window completionHandler:^(NSPrintPanelResult result) {
    EBWebviewOutput *request = weak;
    if (!request || !request.panel) return;
    request.panel = nil;
    request.sheet = nil;
    if (result != NSPrintPanelResultPrinted || !request.currentDocument ||
        request.view.window != window) return [request finish:3 data:nil];
    @try {
      NSPrintOperation *operation = [request.view printOperationWithPrintInfo:info];
      if (!operation || !request.currentDocument) return [request finish:4 data:nil];
      request.operation = operation;
      operation.showsPrintPanel = NO; // The user already confirmed this exact NSPrintInfo.
      static EBPrintCompletion *completion = [EBPrintCompletion new];
      [operation runOperationModalForWindow:window delegate:completion
          didRunSelector:@selector(printed:success:contextInfo:)
          contextInfo:reinterpret_cast<void *>(request.token)];
    } @catch (NSException *) {
      [request finish:4 data:nil];
    }
  }];
  if (_panel) _sheet = window.attachedSheet;
}
@end

namespace electrobun {

static inline void cancelWebviewOutput(uint64_t token) {
  [webviewOutputs()[@(token)] finish:3 data:nil];
}

static inline void closeWebviewOutputs() {
  for (EBWebviewOutput *request in webviewOutputs().allValues)
    [request finish:3 data:nil];
}

static inline uint32_t startWebviewOutput(WKWebView *view, uint32_t kind,
    const EBPageSettings *settings, uint64_t token, EBWebviewOutputDone done,
    EBMakePrintPanel factory = []() { return NSPrintPanel.printPanel; }) {
  if (!token || !done || (kind != 1 && kind != 2 && kind != 4)) return 5;
  if (settings && kind != 1) return 1;
  EBOutputNavigation *navigation = (EBOutputNavigation *)view.navigationDelegate;
  if (![navigation isKindOfClass:EBOutputNavigation.class] || !navigation.isLiveLifecycleSource) return 6;
  if (!navigation.committedDocument || view.loading || navigation.output ||
      webviewOutputs()[@(token)]) return 8;
  if (kind == 4) {
    CGFloat scale = view.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor;
    if (!validSnapshotSize(ceil(view.bounds.size.width * scale), ceil(view.bounds.size.height * scale)))
      return 5;
  }

  NSPrintInfo *info = nil;
  EBWebviewOutput *request = [EBWebviewOutput new];
  if (kind == 1) {
    if (!view.window) return 1;
    if (view.window.attachedSheet) return 8;
    info = NSPrintInfo.sharedPrintInfo.copy;
    request.panel = factory();
    if (!info || !request.panel) return 1;
    if (settings) {
      info.paperSize = NSMakeSize(settings->width, settings->height);
      info.topMargin = settings->marginTop;
      info.rightMargin = settings->marginRight;
      info.bottomMargin = settings->marginBottom;
      info.leftMargin = settings->marginLeft;
    }
  }
  request.token = token;
  request.done = done;
  request.view = view;
  request.navigation = navigation;
  request.refreshDelegate = !navigation.observesTermination;
  navigation.output = request;
  webviewOutputs()[@(token)] = request;
  @try {
    if (request.refreshDelegate) {
      view.navigationDelegate = nil;
      view.navigationDelegate = navigation;
    }
    if (kind == 1) [request print:info window:view.window];
    if (kind == 2) [request capturePDF];
    if (kind == 4) [request captureViewport];
  } @catch (NSException *) {
    [request finish:4 data:nil];
  }
  return 0;
}

} // namespace electrobun
