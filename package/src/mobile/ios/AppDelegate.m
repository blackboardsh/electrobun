#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

#if ELECTROBUN_NATIVE
extern const char *electrobun_mobile_dispatch(const char *message);
#endif

// The script handler is retained by WebKit. Keep the presenter weak so
// dismissing a scene releases the surface and its native bridge.
@interface SparkHost : NSObject <WKScriptMessageHandlerWithReply>
@property(nonatomic, weak) UIViewController *presenter;
@property(nonatomic, strong) NSURL *entry;
@property(nonatomic, strong) NSURL *store;
@property(nonatomic, strong) NSMutableDictionary *files;
@end

@implementation SparkHost
- (instancetype)init {
    if ((self = [super init])) {
        NSFileManager *manager = NSFileManager.defaultManager;
        NSURL *directory = [manager URLForDirectory:NSApplicationSupportDirectory
            inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:nil];
        self.store = [directory URLByAppendingPathComponent:@"SparkFiles.plist"];
        self.files = [NSMutableDictionary dictionaryWithContentsOfURL:self.store] ?: [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id, NSString *))reply {
    if (!message.frameInfo.isMainFrame || ![message.frameInfo.request.URL.path isEqualToString:self.entry.path]
            || !message.frameInfo.request.URL.isFileURL || ![message.body isKindOfClass:NSDictionary.class]) {
        reply(nil, @"Unexpected mobile document");
        return;
    }
    NSDictionary *body = message.body;
    NSString *op = body[@"op"], *text = body[@"text"];
    if (![op isKindOfClass:NSString.class] || ![text isKindOfClass:NSString.class] || text.length > 65536) {
        reply(nil, @"Invalid mobile command");
        return;
    }
    if ([op isEqualToString:@"file"]) {
        id data = body[@"data"];
        if (data == NSNull.null) [self.files removeObjectForKey:text];
        else if ([data isKindOfClass:NSString.class]) self.files[text] = data;
        else { reply(nil, @"Invalid file"); return; }
        reply(@([self.files writeToURL:self.store atomically:YES]), nil);
        return;
    }
    if ([op isEqualToString:@"share"] && self.presenter && !self.presenter.presentedViewController) {
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[text] applicationActivities:nil];
        UIView *view = self.presenter.view;
        sheet.popoverPresentationController.sourceView = view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds), 1, 1);
        [self.presenter presentViewController:sheet animated:YES completion:nil];
        reply(@YES, nil);
        return;
    }
#if ELECTROBUN_NATIVE
    if ([op isEqualToString:@"dispatch"]) {
        const char *input = text.UTF8String;
        if (!input || strlen(input) > 65536 || strlen(input) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
            reply(nil, @"Invalid UTF-8 message");
            return;
        }
        const char *result = electrobun_mobile_dispatch(input);
        NSString *answer = result ? [NSString stringWithUTF8String:result] : nil;
        reply(answer, answer ? nil : @"Native dispatch failed");
        return;
    }
#endif
    reply(nil, @"Mobile command unavailable");
}
@end

@interface SparkAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation SparkAppDelegate
@end

@interface SparkSceneDelegate : UIResponder <UIWindowSceneDelegate, WKNavigationDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, weak) WKWebView *surface;
@property(nonatomic, strong) NSURL *entry;
@end

@implementation SparkSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.systemBackgroundColor;
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    self.entry = [NSBundle.mainBundle URLForResource:@"index" withExtension:@"html" subdirectory:@"www"];
    SparkHost *host = [SparkHost new];
    host.entry = self.entry;
    host.presenter = controller;
    [config.userContentController addScriptMessageHandlerWithReply:host contentWorld:WKContentWorld.pageWorld name:@"spark"];
    NSData *json = [NSJSONSerialization dataWithJSONObject:host.files options:0 error:nil];
    NSString *snapshot = [NSString stringWithFormat:@"window.__sparkInitial='%@';", [json base64EncodedStringWithOptions:0]];
#if ELECTROBUN_NATIVE
    snapshot = [snapshot stringByAppendingString:@"window.__sparkNative=true;"];
#endif
    [config.userContentController addUserScript:[[WKUserScript alloc] initWithSource:snapshot
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
    WKWebView *view = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.surface = view;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.navigationDelegate = self;
    view.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [controller.view addSubview:view];
    UILayoutGuide *safe = controller.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [view.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:controller.view.keyboardLayoutGuide.topAnchor],
    ]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    [view loadFileURL:self.entry allowingReadAccessToURL:self.entry.URLByDeletingLastPathComponent];
}

- (void)sceneWillResignActive:(UIScene *)scene {
    [self.surface evaluateJavaScript:@"window.__sparkLifecycle?.(true)" completionHandler:nil];
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    [self.surface evaluateJavaScript:@"window.__sparkLifecycle?.(false)" completionHandler:nil];
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationAction:(WKNavigationAction *)action
 decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    NSURL *url = action.request.URL;
    BOOL local = url.isFileURL && [url.path isEqualToString:self.entry.path];
    decide(local ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

#if TARGET_OS_SIMULATOR
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--spark-smoke"]) {
        [self checkSpark:view attempts:100];
    }
}

- (void)checkSpark:(WKWebView *)view attempts:(int)attempts {
    [view evaluateJavaScript:@"window.__electrobunMobileReady === true" completionHandler:^(id ready, NSError *error) {
        if ([ready isEqual:@YES]) {
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"spark-ready"];
            [@"ready" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else if (attempts > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
                [self checkSpark:view attempts:attempts-1];
            });
        }
    }];
}
#endif
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(SparkAppDelegate.class));
    }
}
