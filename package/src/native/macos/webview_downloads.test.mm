#import "webview_downloads.h"
#include <cassert>
#include <vector>

// No visible windows, remote network, user-chosen files or Downloads folder.
static EBDownloads *manager;
static NSString *target;
static uint32_t current;
static bool refuse, reenter, retired;
static std::vector<uint32_t> phases;
static uint32_t observe(uint32_t view, uint32_t identifier, uint32_t phase, uint32_t caps,
    int64_t received, int64_t total, const char *url, const char *filename,
    const char *destination, const char *error) {
  assert(NSThread.isMainThread && view == 55 && !caps && received >= 0 && total >= -1);
  assert(url && filename);
  if (phase == EBRequested) {
    assert(identifier > current && !destination);
    current = identifier;
    phases.clear();
  }
  assert(identifier == current);
  if (phase == EBStarted || phase == EBCompleted)
    assert(destination && [target isEqual:[NSString stringWithUTF8String:destination]]);
  phases.push_back(phase);
  if (phase == EBRequested && reenter)
    assert([manager control:current action:1 path:target] == 0);
  return phase == EBRequested && refuse ? 2 : 0;
}
static void waitFor(BOOL (^ready)()) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!ready() && deadline.timeIntervalSinceNow > 0)
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  assert(ready());
}
@interface TestDownload : NSObject
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSProgress *progress;
@property(nonatomic, strong) NSURL *stage;
@property(nonatomic) int decisions, cancellations;
@end
@implementation TestDownload
- (void)cancel:(void (^)(NSData *))callback {
  ++_cancellations;
  if (callback) callback(nil);
}
@end
static TestDownload *offer() {
  TestDownload *download = [TestDownload new];
  download.progress = [NSProgress progressWithTotalUnitCount:10];
  NSURLResponse *response = [[NSURLResponse alloc] initWithURL:[NSURL URLWithString:@"views://test/file"]
      MIMEType:@"application/octet-stream" expectedContentLength:10 textEncodingName:nil];
  [manager download:(WKDownload *)download decideDestinationUsingResponse:response
      suggestedFilename:@"../../untrusted" completionHandler:^(NSURL *stage) {
        download.decisions++;
        download.stage = stage;
      }];
  return download;
}
static void mockDownloads() {
  TestDownload *one = offer();
  assert(!one.decisions && phases.size() == 1);
  assert([manager control:current action:3 path:nil] == 1 && !one.decisions);
  [manager expire:current];
  assert(one.decisions == 1 && !one.stage && phases.back() == EBCancelled);
  [manager expire:current];
  assert(phases.size() == 2 && [manager control:current action:2 path:nil] == 6);
  reenter = refuse = true;
  TestDownload *denied = offer();
  assert(denied.decisions == 1 && !denied.stage && phases.back() == EBCancelled);
  reenter = refuse = false;

  NSData *original = [@"existing" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *incoming = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
  assert([original writeToFile:target atomically:NO]);
  TestDownload *race = offer();
  assert([manager control:current action:1 path:@"relative"] == 5);
  assert([manager control:current action:1 path:target] == 2 && !race.decisions);
  assert(!unlink(target.fileSystemRepresentation));
  assert([manager control:current action:1 path:target] == 0);
  assert(race.decisions == 1 && race.stage && phases.back() == EBStarted);
  assert([incoming writeToURL:race.stage atomically:NO]);
  race.progress.completedUnitCount = 4;
  waitFor(^BOOL{ return phases.back() == EBProgress; });
  assert([original writeToFile:target atomically:NO]);
  [manager downloadDidFinish:(WKDownload *)race];
  assert(phases.back() == EBFailed && [[NSData dataWithContentsOfFile:target] isEqual:original]);
  assert(![NSFileManager.defaultManager fileExistsAtPath:race.stage.path]);
  assert(!unlink(target.fileSystemRepresentation));

  TestDownload *running = offer();
  assert([manager control:current action:1 path:target] == 0);
  assert([incoming writeToURL:running.stage atomically:NO]);
  assert([manager control:current action:2 path:nil] == 0);
  [manager downloadDidFinish:(WKDownload *)running];
  assert(running.cancellations == 1 && phases.size() == 3 && phases.back() == EBCancelled);
  assert(![NSFileManager.defaultManager fileExistsAtPath:running.stage.path]);
  TestDownload *error = offer();
  assert([manager control:current action:1 path:target] == 0);
  [manager download:(WKDownload *)error didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
      code:NSURLErrorTimedOut userInfo:nil] resumeData:nil];
  assert(phases.back() == EBFailed);
}

@interface DownloadFixture : NSObject <WKNavigationDelegate>
@property(nonatomic) BOOL loaded;
@end
@implementation DownloadFixture
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
  self.loaded = YES;
}
- (void)webView:(WKWebView *)view decidePolicyForNavigationAction:(WKNavigationAction *)action
    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
  decide(action.shouldPerformDownload ? WKNavigationActionPolicyDownload : WKNavigationActionPolicyAllow);
}
- (void)webView:(WKWebView *)view navigationAction:(WKNavigationAction *)action
    didBecomeDownload:(WKDownload *)download {
  download.delegate = manager;
}
@end
static void realDownload() {
  DownloadFixture *fixture = [DownloadFixture new];
  WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
  configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 500, 300) configuration:configuration];
  view.navigationDelegate = fixture;
  [view loadHTMLString:@"<!doctype html><body>fixture" baseURL:nil];
  waitFor(^BOOL{ return fixture.loaded; });
  phases.clear();
  [view evaluateJavaScript:@R"JS(
    const a = document.createElement('a');
    a.href = URL.createObjectURL(new Blob([new Uint8Array([0, 42, 255])]));
    a.download = 'input.bin'; document.body.appendChild(a); a.click();
  )JS" completionHandler:nil];
  waitFor(^BOOL{ return !phases.empty(); });
  assert(phases.size() == 1 && phases.front() == EBRequested);
  assert(![NSFileManager.defaultManager fileExistsAtPath:target]);
  assert([manager control:current action:1 path:target] == 0);
  waitFor(^BOOL{ return phases.back() >= EBCompleted; });
  assert(phases[1] == EBStarted && phases.back() == EBCompleted);
  const unsigned char expected[] = {0, 42, 255};
  assert([[NSData dataWithContentsOfFile:target] isEqual:[NSData dataWithBytes:expected length:3]]);
  assert(!unlink(target.fileSystemRepresentation));
  view.navigationDelegate = nil;
}
int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    assert(!mkdir(dir.fileSystemRepresentation, 0700));
    target = [dir stringByAppendingPathComponent:@"authorized 🐝.bin"];
    manager = [EBDownloads new];
    manager.viewId = 55;
    manager.observer = observe;
    manager.live = ^BOOL{ return !retired; };
    mockDownloads();
    realDownload();
    TestDownload *pending = offer();
    retired = true;
    [manager close];
    assert(pending.decisions == 1 && !pending.stage && phases.back() == EBCancelled);
    TestDownload *late = offer();
    assert(late.decisions == 1 && !late.stage && !manager.observer);
    assert(!rmdir(dir.fileSystemRepresentation));
  }
  puts("PASS: deferred WebKit blob download, exclusive installation, cancellation and cleanup");
}
