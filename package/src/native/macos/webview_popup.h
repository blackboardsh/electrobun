#pragma once
#import <WebKit/WebKit.h>

// Let WebKit continue the original navigation. Creating a new request from
// the URL would lose the HTTP method, upload stream and browsing context.
@interface EBNativePopup : NSObject <WKUIDelegate, NSWindowDelegate>
@property(nonatomic, copy) NSString *destination;
@property(nonatomic, strong) NSWindow *window;
- (WKWebView *)accept:(WKNavigationAction *)action configuration:(WKWebViewConfiguration *)configuration;
- (void)close;
@end

@implementation EBNativePopup
- (WKWebView *)accept:(WKNavigationAction *)action configuration:(WKWebViewConfiguration *)configuration {
  if (self.window || action.targetFrame || !action.sourceFrame.isMainFrame ||
      ![self.destination isEqualToString:action.request.URL.absoluteString]) return nil;
  // Keep WebKit's process and website data store, without attaching the
  // opener's scripts or message handlers to a new (possibly redirected) page.
  configuration.userContentController = [WKUserContentController new];
  NSRect frame = NSMakeRect(0, 0, 800, 600);
  WKWebView *popup = [[WKWebView alloc] initWithFrame:frame configuration:configuration];
  popup.UIDelegate = self;
  NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
      backing:NSBackingStoreBuffered defer:NO];
  window.releasedWhenClosed = NO;
  window.contentView = popup;
  window.delegate = self;
  self.window = window;
  [window center];
  [window makeKeyAndOrderFront:nil];
  return popup;
}
- (void)windowWillClose:(NSNotification *)notification {
  if (notification.object != self.window) return;
  WKWebView *popup = (WKWebView *)self.window.contentView;
  popup.UIDelegate = nil;
  [popup stopLoading];
  self.window = nil;
}
- (void)webViewDidClose:(WKWebView *)view {
  if (self.window.contentView == view) [self close];
}
- (void)close {
  [self.window close];
}
@end
