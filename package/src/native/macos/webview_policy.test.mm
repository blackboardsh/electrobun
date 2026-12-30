// Real WebKit in a non-persistent store. No window, external network,
// permission dialogs, renderer termination, or shared application state.
#import "webview_lifecycle.h"
#include <cassert>

static uint64_t epoch, lastRequest;
static unsigned requests, proofs;
static bool committed;
static void event(uint32_t id, uint32_t phase, const char *, int32_t, const char *) {
  assert(id == 7);
  if (phase == electrobun::lifecycle::started) committed = false;
  if (phase == electrobun::lifecycle::committed) committed = true;
}
static uint64_t current(uint32_t id, const char *origin, bool main) {
  assert(id == 7 && committed && main && !strcmp(origin, "views://fixture"));
  ++proofs;
  return ++epoch;
}
static uint32_t request(uint32_t id, uint64_t document, const char *origin, bool main,
                        uint64_t identifier, const char *method, const char *params) {
  assert(id == 7 && main && !strcmp(origin, "views://fixture") && document == epoch);
  assert(identifier && identifier != lastRequest);
  lastRequest = identifier;
  ++requests;
  if (!strcmp(method, "deny")) return 2;
  assert(!strcmp(method, "theme") && !strcmp(params, "42"));
  return 0;
}
@interface PolicyFixture : EBWebviewLifecycle <WKURLSchemeHandler>
@property(nonatomic) unsigned finished;
@end
@implementation PolicyFixture
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
  [super webView:view didFinishNavigation:navigation];
  self.finished++;
}
- (void)webView:(WKWebView *)view startURLSchemeTask:(id<WKURLSchemeTask>)task {
  NSString *html = @R"JS(<!doctype html><body>
    <iframe srcdoc="<p>Child</p>"></iframe>
    <script>
      window.result = "waiting";
      document.addEventListener("eb:ticket", e => window.ticket = JSON.parse(e.detail)[1]);
      window.electrobunPolicy.request("theme", 42).then(
        v => result = v.theme, () => result = "denied");
    </script>)JS";
  [task didReceiveResponse:[[NSURLResponse alloc] initWithURL:task.request.URL MIMEType:@"text/html"
                          expectedContentLength:-1 textEncodingName:@"utf-8"]];
  [task didReceiveData:[html dataUsingEncoding:NSUTF8StringEncoding]];
  [task didFinish];
}
- (void)webView:(WKWebView *)view stopURLSchemeTask:(id<WKURLSchemeTask>)task {}
@end

static void waitFor(BOOL (^ready)()) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while (!ready() && deadline.timeIntervalSinceNow > 0)
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  assert(ready());
}

static id js(WKWebView *view, NSString *script) {
  __block BOOL done = NO;
  __block id result;
  [view callAsyncJavaScript:script arguments:@{} inFrame:nil inContentWorld:WKContentWorld.pageWorld
      completionHandler:^(id value, NSError *error) {
        if (error) NSLog(@"%@", error);
        assert(!error);
        result = value;
        done = YES;
      }];
  waitFor(^BOOL{ return done; });
  return result;
}
int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    PolicyFixture *fixture = [PolicyFixture new];
    fixture.webviewId = 7;
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [configuration.userContentController addUserScript:EBIsolatedPreload(@R"JS(
      globalThis.privateMarker = "private";
      document.addEventListener("DOMContentLoaded", () => {
        document.body.dataset.fromPreload = globalThis.privateMarker;
      });
    )JS")];
    [configuration setURLSchemeHandler:fixture forURLScheme:@"views"];
    WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 500, 300) configuration:configuration];
    view.navigationDelegate = fixture;
    electrobun::lifecycle::setHandler(event);
    EBWebviewPolicy *policy = [EBWebviewPolicy new];
    policy.viewId = 7;
    policy.origin = @"views://fixture";
    policy.live = ^BOOL{ return YES; };
    policy.current = current;
    policy.request = request;
    fixture.policy = policy;
    [policy attach:view];
    view.navigationDelegate = nil;
    view.navigationDelegate = fixture;
    NSURLRequest *url = [NSURLRequest requestWithURL:[NSURL URLWithString:@"views://fixture/home"]];
    [view loadRequest:url];
    waitFor(^BOOL{ return fixture.finished && requests; });
    assert(proofs == 1 && requests == 1);
    assert([js(view, @"return typeof privateMarker") isEqual:@"undefined"]);
    assert([js(view, @"return document.body.dataset.fromPreload") isEqual:@"private"]);
    assert([js(view, @"return typeof frames[0].document.body.dataset.fromPreload") isEqual:@"undefined"]);
    assert([js(view, @"return typeof webkit.messageHandlers.ebDocument") isEqual:@"undefined"]);
    assert([js(view, @"return typeof frames[0].electrobunPolicy") isEqual:@"undefined"]);
    NSString *reuse = @"try { await webkit.messageHandlers.ebRequest.postMessage({ticket,method:'theme',params:'42'}); return false } catch { return true }";
    assert([js(view, reuse) boolValue] && requests == 1);
    assert([policy reply:lastRequest epoch:epoch success:YES result:@"{\"theme\":\"dark\"}"] == 0);
    assert([policy reply:lastRequest epoch:epoch success:YES result:@"null"] == 6);
    assert([js(view, @"return result") isEqual:@"dark"]);
    assert([js(view, @"try { await electrobunPolicy.request('deny'); return false } catch { return true }") boolValue]);
    assert(requests == 2);
    NSString *unspent = js(view, @R"JS(
      const proof = new Promise(resolve => document.addEventListener("eb:ticket",
        e => resolve(JSON.parse(e.detail)[1]), {once:true}));
      document.dispatchEvent(new CustomEvent("eb:request", {detail:"unclaimed"}));
      return proof;
    )JS");
    assert(unspent.length == 36);
    assert([js(view, @"try { await frames[0].webkit.messageHandlers.ebRequest.postMessage({ticket,method:'theme',params:'42'}); return false } catch { return true }") boolValue]);
    assert(requests == 2);
    [view loadRequest:url];
    waitFor(^BOOL{ return requests == 3 && fixture.finished == 2; });
    assert([js(view, [NSString stringWithFormat:@"window.ticket='%@';%@", unspent, reuse]) boolValue]);
    assert(requests == 3);
    assert([js(view, @"return document.body.dataset.fromPreload") isEqual:@"private"]);
    uint64_t stale = lastRequest, previous = epoch;
    [view loadRequest:url];
    waitFor(^BOOL{ return requests == 4 && fixture.finished == 3; });
    assert(proofs == 3 && epoch != previous);
    assert([policy reply:stale epoch:previous success:YES result:@"null"] == 9);
    assert([js(view, @"return result") isEqual:@"waiting"]);
    assert([policy reply:lastRequest epoch:epoch success:NO result:@"null"] == 0);
    assert([js(view, @"return result") isEqual:@"denied"]);
    [view loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"views://other/home"]]];
    waitFor(^BOOL{ return fixture.finished == 4; });
    assert([js(view, @"return result") isEqual:@"denied"]);
    assert(requests == 4 && proofs == 3);
    [policy detach];
    view.navigationDelegate = nil;
    electrobun::lifecycle::setHandler(nullptr);
  }
  puts("PASS: WebKit policy proof, scoped replies, denial and same-origin reload");
}
