#import "webview_popup.h"
#include <cassert>

@interface PopupFixture : NSObject <WKUIDelegate>
@property(nonatomic, strong) EBNativePopup *popup;
@property(nonatomic) unsigned calls;
@end
@implementation PopupFixture
- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
   forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
  self.calls++;
  WKWebViewConfiguration *other = [WKWebViewConfiguration new];
  other.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  assert(![self.popup accept:action from:webView configuration:other]);
  assert(!self.popup.window);
  return [self.popup accept:action from:webView configuration:configuration];
}
@end

int main(int argc, char **argv) {
  @autoreleasepool {
    assert(argc == 2);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    PopupFixture *fixture = [PopupFixture new];
    fixture.popup = [EBNativePopup new];
    NSString *url = [NSString stringWithUTF8String:argv[1]];
    fixture.popup.destination = [url stringByAppendingString:@"/submit"];
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    config.preferences.javaScriptCanOpenWindowsAutomatically = YES;
    [config.userContentController addUserScript:[[WKUserScript alloc]
      initWithSource:@"window.marker = 'opener'" injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
    WKWebView *source = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 800, 600) configuration:config];
    source.UIDelegate = fixture;
    [source loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (deadline.timeIntervalSinceNow > 0) {
      [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
      WKWebView *popup = (WKWebView *)fixture.popup.window.contentView;
      if ([popup.title isEqualToString:@"accepted"]) break;
    }
    assert(fixture.calls == 1);
    WKWebView *popup = (WKWebView *)fixture.popup.window.contentView;
    assert([popup.title isEqualToString:@"accepted"]);
    assert(popup.configuration.websiteDataStore == source.configuration.websiteDataStore);
    assert(popup.configuration.userContentController != source.configuration.userContentController);
    assert(!popup.configuration.userContentController.userScripts.count);
    [fixture.popup close];
    assert(!fixture.popup.window);
  }
}
