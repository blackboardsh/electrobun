#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

@interface SparkAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation SparkAppDelegate
@end

@interface SparkSceneDelegate : UIResponder <UIWindowSceneDelegate, WKNavigationDelegate>
@property(nonatomic, strong) UIWindow *window;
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
    WKWebView *view = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.navigationDelegate = self;
    view.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [controller.view addSubview:view];
    UILayoutGuide *safe = controller.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [view.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    self.entry = [NSBundle.mainBundle URLForResource:@"index" withExtension:@"html" subdirectory:@"www"];
    [view loadFileURL:self.entry allowingReadAccessToURL:self.entry.URLByDeletingLastPathComponent];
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
