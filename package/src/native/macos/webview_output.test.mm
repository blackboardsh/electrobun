#include "webview_output.h"
#include <atomic>
#include <cassert>
#include <cstdio>

using namespace electrobun;
static std::atomic<uint64_t> finished;
static uint32_t result;
static NSData *encoded;
static void done(uint64_t token, uint32_t status, const uint8_t *data, uint32_t length) {
  assert(!finished.load());
  if (data) {
    assert(!NSThread.isMainThread && !status && length);
    encoded = [NSData dataWithBytes:data length:length];
  } else {
    assert(!length);
    encoded = nil;
  }
  result = status;
  finished.store(token);
}

static void waitFor(BOOL (^ready)()) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:12];
  while (!ready() && deadline.timeIntervalSinceNow > 0)
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                           beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  assert(ready());
}

static void expect(uint64_t token, uint32_t status) {
  waitFor(^BOOL { return finished.load() != 0; });
  assert(finished.load() == token && result == status && !webviewOutputs().count);
  finished.store(0);
}

// No system panel or printer is ever created. The real WebKit view is
// subclassed to ensure even an accidental submission hits the fake operation.
static unsigned submitted;
static void (^duringPreparation)();
static NSPrintInfo *offered;
static void (^respond)(NSPrintPanelResult);
@interface MockPanel : NSObject
@end
@implementation MockPanel
- (void)beginSheetUsingPrintInfo:(NSPrintInfo *)info onWindow:(NSWindow *)window
             completionHandler:(void (^)(NSPrintPanelResult))handler {
  assert(window);
  offered = info;
  respond = handler;
}
@end
static NSPrintPanel *mockPanel() {
  if (duringPreparation) duringPreparation();
  return (NSPrintPanel *)[MockPanel new];
}

@interface MockOperation : NSObject
@property(nonatomic) BOOL showsPrintPanel;
@end
@implementation MockOperation
- (void)runOperationModalForWindow:(NSWindow *)window delegate:(id)delegate
    didRunSelector:(SEL)selector contextInfo:(void *)context {
  assert(window && !_showsPrintPanel && selector == @selector(printed:success:contextInfo:));
  submitted++;
  [delegate printed:(NSPrintOperation *)self success:YES contextInfo:context];
}
@end

@interface OutputTestView : WKWebView
@property(nonatomic) BOOL deferPDF;
@property(nonatomic, copy) void (^reply)(NSData *, NSError *);
@end
@implementation OutputTestView
- (NSPrintOperation *)printOperationWithPrintInfo:(NSPrintInfo *)info {
  assert(info == offered);
  return (NSPrintOperation *)[MockOperation new];
}
- (void)createPDFWithConfiguration:(WKPDFConfiguration *)config
                completionHandler:(void (^)(NSData *, NSError *))completion {
  if (_deferPDF) self.reply = completion;
  else [super createPDFWithConfiguration:config completionHandler:completion];
}
@end

int main() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    auto view = [[OutputTestView alloc] initWithFrame:NSMakeRect(0, 0, 320, 200)
                                      configuration:config];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:view.bounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = view;
    auto navigation = [EBOutputNavigation new];
    view.navigationDelegate = navigation;
    assert(!lifecycle::hasHandler());
    assert(startWebviewOutput(view, 2, nullptr, 1, done) == 8);
    [view loadHTMLString:@"<body style='background:#fe1000;height:600px;'>Output fixture</body>" baseURL:nil];
    waitFor(^BOOL { return navigation.committedDocument && !view.loading; });
    EBPageSettings page{612,792,10,20,30,40};
    assert(startWebviewOutput(view, 2, &page, 1, done) == 1);
    assert(startWebviewOutput(view, 4, &page, 1, done) == 1);
    assert(!finished.load());

    assert(startWebviewOutput(view, 2, nullptr, 1, done) == 0);
    expect(1, 0);
    assert([NSPDFImageRep imageRepWithData:encoded].pageCount > 0);
    assert(!window.visible);
    assert(startWebviewOutput(view, 4, nullptr, 2, done) == 0);
    expect(2, 0);
    NSBitmapImageRep *image = [NSBitmapImageRep imageRepWithData:encoded];
    assert(image.pixelsWide == 320 * window.backingScaleFactor);
    assert(image.pixelsHigh == 200 * window.backingScaleFactor);
    NSColor *pixel = [[image colorAtX:100 y:100] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    assert(pixel.redComponent > 0.8 && pixel.greenComponent < 0.3);

    view.deferPDF = YES;
    assert(startWebviewOutput(view, 2, nullptr, 3, done) == 0);
    assert(startWebviewOutput(view, 2, nullptr, 4, done) == 8);
    assert([navigation respondsToSelector:@selector(webViewWebContentProcessDidTerminate:)]);
    cancelWebviewOutput(3);
    cancelWebviewOutput(3);
    expect(3, 3);
    assert(![navigation respondsToSelector:@selector(webViewWebContentProcessDidTerminate:)]);
    auto late = view.reply;
    assert(startWebviewOutput(view, 2, nullptr, 4, done) == 0);
    late(nil,nil);
    assert(!finished.load());
    [navigation webViewWebContentProcessDidTerminate:view];
    expect(4, 3);
    assert(startWebviewOutput(view, 2, nullptr, 5, done) == 8);
    [navigation webView:view didCommitNavigation:nil];
    assert(startWebviewOutput(view, 2, nullptr, 5, done) == 0);
    view.reply(nil,nil);
    expect(5, 4);

    assert(startWebviewOutput(view, 1, &page, 6, done, mockPanel) == 0);
    page = {};
    assert(offered.paperSize.width == 612 && offered.paperSize.height == 792);
    assert(offered.topMargin == 10 && offered.rightMargin == 20 &&
           offered.bottomMargin == 30 && offered.leftMargin == 40);
    respond(NSPrintPanelResultCancelled);
    expect(6, 3);
    page = {792, 612, 20, 20, 20, 20};
    assert(startWebviewOutput(view, 1, &page, 7, done, mockPanel) == 0);
    assert(offered.paperSize.width == 792 && offered.paperSize.height == 612);
    [navigation webView:view didCommitNavigation:nil];
    expect(7, 3);
    respond(NSPrintPanelResultPrinted);
    assert(!submitted && !finished.load());
    assert(startWebviewOutput(view, 1, nullptr, 8, done, mockPanel) == 0);
    respond(NSPrintPanelResultPrinted);
    expect(8, 0);
    assert(submitted == 1);
    assert(startWebviewOutput(view, 2, nullptr, 9, done) == 0);
    closeWebviewOutputs();
    expect(9, 3);
    view.reply(nil,nil);
    assert(!finished.load());
    // Core can opt in to lifecycle events after WebKit already cached
    // delegate selectors. A same-URL replacement must still cancel output.
    assert(!navigation.observesTermination);
    lifecycle::setHandler([](uint32_t, uint32_t, const char *, int32_t, const char *) {});
    assert(startWebviewOutput(view, 2, nullptr, 10, done) == 0);
    [view loadHTMLString:@"<body>replacement</body>" baseURL:nil];
    expect(10, 3);
    lifecycle::setHandler(nullptr);
    waitFor(^BOOL { return !view.loading; });
    view.reply(nil,nil);
    assert(!finished.load() && !navigation.observesTermination);
    // The user may keep a Save As panel open across an arbitrary number
    // of navigation changes. Only the captured document can start output.
    uint64_t first = 0, repeated = 0, second = 0;
    assert(getWebviewOutputDocument(view, &first) == 0 && first);
    assert(getWebviewOutputDocument(view, &repeated) == 0 && repeated == first);
    assert(navigation.observesTermination);
    [view loadHTMLString:@"<body>same URL again</body>" baseURL:nil];
    waitFor(^BOOL { return !view.loading && navigation.documentID && navigation.documentID != first; });
    assert(getWebviewOutputDocument(view, &second) == 0 && first != second);
    assert(startWebviewOutput(view, 2, nullptr, 11, done, mockPanel, first) == 3);
    assert(!webviewOutputs().count && !finished.load());

    auto other = [[OutputTestView alloc] initWithFrame:view.bounds configuration:config];
    auto otherNavigation = [EBOutputNavigation new];
    other.navigationDelegate = otherNavigation;
    [other loadHTMLString:@"<body>another view</body>" baseURL:nil];
    waitFor(^BOOL { return otherNavigation.committedDocument && !other.loading; });
    uint64_t foreign = 0;
    assert(getWebviewOutputDocument(other, &foreign) == 0 && foreign != first && foreign != second);
    assert(startWebviewOutput(view, 2, nullptr, 11, done, mockPanel, foreign) == 3);
    assert(!webviewOutputs().count && !finished.load());
    view.deferPDF = NO;
    assert(startWebviewOutput(view, 2, nullptr, 11, done, mockPanel, second) == 0);
    expect(11, 0);
    assert([NSPDFImageRep imageRepWithData:encoded].pageCount > 0);

    duringPreparation = ^{ [navigation webView:view didStartProvisionalNavigation:nil]; };
    assert(startWebviewOutput(view, 1, nullptr, 12, done, mockPanel, second) == 3);
    duringPreparation = nil;
    assert(!webviewOutputs().count && !finished.load() && submitted == 1);
    assert(getWebviewOutputDocument(view, &repeated) == 8 && !repeated);
    assert(startWebviewOutput(view, 2, nullptr, 12, done, mockPanel, second) == 3);
    [navigation webView:view didCommitNavigation:nil];
    assert(getWebviewOutputDocument(view, &repeated) == 0);
    [navigation webView:view didFailNavigation:nil
               withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
    assert(startWebviewOutput(view, 2, nullptr, 12, done, mockPanel, repeated) == 3);
    assert(getWebviewOutputDocument(view, &repeated) == 8 && !repeated);
    // Explicit unguarded output remains available for the displayed page.
    assert(startWebviewOutput(view, 2, nullptr, 13, done) == 0);
    expect(13, 0);
    [otherNavigation webViewWebContentProcessDidTerminate:other];
    assert(startWebviewOutput(other, 2, nullptr, 12, done, mockPanel, foreign) == 3);
    assert(getWebviewOutputDocument(other, &repeated) == 8 && !repeated);
    assert(!webviewOutputs().count && !finished.load());
    other.navigationDelegate = nil;
    view.navigationDelegate = nil;
    puts("WebKit output passed (in-memory PDF, hidden PNG, simulated print)");
  }
}
