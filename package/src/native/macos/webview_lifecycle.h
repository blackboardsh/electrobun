#pragma once

#import <WebKit/WebKit.h>
#include "../shared/webview_lifecycle.h"
#include "webview_policy.h"

// WebKit delivers these callbacks for the main document. Keep the navigation
// object, not just the URL: a reload can supersede a request to the same URL.
@interface EBWebviewLifecycle : NSObject <WKNavigationDelegate> {
  WKNavigation *_currentNavigation;
  BOOL _loading;
  BOOL _rendererGone;
  int32_t _responseStatus;
}
@property(nonatomic) uint32_t webviewId;
@property(nonatomic, strong) EBWebviewPolicy *policy;
@property(nonatomic, copy) BOOL (^navigationGuard)(NSString *url);
- (BOOL)guardAllowsAction:(WKNavigationAction *)action;
- (BOOL)isLiveLifecycleSource;
- (BOOL)allowGuardedHostURL:(NSString *)url;
- (void)blockedNavigation:(WKNavigationAction *)action;
@end

@implementation EBWebviewLifecycle
- (BOOL)isLiveLifecycleSource { return YES; }

// WebKit caches optional delegate methods when it installs the delegate.
// Preserve its default process recovery for apps without a subscriber.
- (BOOL)respondsToSelector:(SEL)selector {
  if (selector == @selector(webViewWebContentProcessDidTerminate:) ||
      selector == @selector(webView:didStartProvisionalNavigation:))
    return _policy || electrobun::lifecycle::hasHandler();
  return [super respondsToSelector:selector];
}

- (BOOL)guardAllowsAction:(WKNavigationAction *)action {
  if (!_navigationGuard) return YES;
  if (!action.targetFrame || action.shouldPerformDownload ||
      ((action.modifierFlags & NSEventModifierFlagCommand) &&
       action.navigationType == WKNavigationTypeLinkActivated)) return NO;
  return _navigationGuard(action.request.URL.absoluteString);
}

- (void)blockedURL:(NSString *)url {
  if (_rendererGone || !self.isLiveLifecycleSource) return;
  electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::blocked,
                              url.UTF8String, 0, "policy");
}

- (BOOL)allowGuardedHostURL:(NSString *)url {
  // Denied host loads never reach decidePolicyForNavigationAction.
  if (!_navigationGuard || _rendererGone || !self.isLiveLifecycleSource) return NO;
  if (_navigationGuard(url)) return YES;
  [self blockedURL:url];
  return NO;
}

- (void)blockedNavigation:(WKNavigationAction *)action {
  // Missing targets open a different window, not a navigation of this view.
  if (action.targetFrame.isMainFrame) [self blockedURL:action.request.URL.absoluteString];
}

- (void)webView:(WKWebView *)view didStartProvisionalNavigation:(WKNavigation *)navigation {
  if (_rendererGone || !self.isLiveLifecycleSource) return;
  [_policy revoke];
  _currentNavigation = navigation;
  _loading = YES;
  _responseStatus = 0;
  electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::started,
                              view.URL.absoluteString.UTF8String);
}

- (BOOL)acceptNavigation:(WKNavigation *)navigation terminal:(BOOL)terminal {
  if (!_loading || navigation != _currentNavigation || !self.isLiveLifecycleSource) return NO;
  if (terminal) {
    _loading = NO;
    _currentNavigation = nil;
  }
  return YES;
}

- (void)webView:(WKWebView *)view
    didReceiveServerRedirectForProvisionalNavigation:(WKNavigation *)navigation {
  if (_navigationGuard && !_navigationGuard(view.URL.absoluteString)) {
    [view stopLoading];
    return;
  }
  if ([self acceptNavigation:navigation terminal:NO])
    electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::redirected,
                                view.URL.absoluteString.UTF8String);
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationResponse:(WKNavigationResponse *)response
    decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
  // Redirects need not pass through the action delegate again. Check the
  // response before committing the new document or starting any download.
  if (_navigationGuard && (!response.canShowMIMEType ||
      !_navigationGuard(response.response.URL.absoluteString))) {
    decide(WKNavigationResponsePolicyCancel);
    return;
  }
  if (response.isForMainFrame && _loading && self.isLiveLifecycleSource) {
    if (!response.canShowMIMEType) {
      [_policy revoke];
      _loading = NO;
      _currentNavigation = nil;
      electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::cancelled,
          response.response.URL.absoluteString.UTF8String, 0, "download");
    } else if ([response.response isKindOfClass:NSHTTPURLResponse.class]) {
      _responseStatus = (int32_t)((NSHTTPURLResponse *)response.response).statusCode;
    }
  }
  decide(response.canShowMIMEType ? WKNavigationResponsePolicyAllow : WKNavigationResponsePolicyDownload);
}

- (void)webView:(WKWebView *)view didCommitNavigation:(WKNavigation *)navigation {
  if (![self acceptNavigation:navigation terminal:NO]) return;
  electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::committed,
                              view.URL.absoluteString.UTF8String);
  if (_policy && [self acceptNavigation:navigation terminal:NO]) [_policy commit];
}

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
  if ([self acceptNavigation:navigation terminal:YES])
    electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::finished,
                                view.URL.absoluteString.UTF8String, _responseStatus);
}

- (void)webView:(WKWebView *)view didFailNavigation:(WKNavigation *)navigation
    withError:(NSError *)error {
  if (![self acceptNavigation:navigation terminal:YES]) return;
  [_policy revoke];
  BOOL cancelled = [error.domain isEqual:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
  NSURL *url = error.userInfo[NSURLErrorFailingURLErrorKey];
  if (![url isKindOfClass:NSURL.class]) url = view.URL;
  electrobun::lifecycle::emit(_webviewId,
      cancelled ? electrobun::lifecycle::cancelled : electrobun::lifecycle::failed,
      url.absoluteString.UTF8String, (int32_t)error.code, cancelled ? "cancelled" : "network");
}

- (void)webView:(WKWebView *)view didFailProvisionalNavigation:(WKNavigation *)navigation
    withError:(NSError *)error {
  [self webView:view didFailNavigation:navigation withError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
  if (_rendererGone || !self.isLiveLifecycleSource) return;
  [_policy revoke];
  _rendererGone = YES;
  _loading = NO;
  _currentNavigation = nil;
  electrobun::lifecycle::emit(_webviewId, electrobun::lifecycle::rendererGone,
                              view.URL.absoluteString.UTF8String, 0, "terminated");
}
@end
