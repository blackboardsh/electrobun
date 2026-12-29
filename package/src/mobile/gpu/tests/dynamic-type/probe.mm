// Observe the real view without forcing a redraw. This also tests that a
// preference change wakes an idle host, and that VoiceOver's frames reflow.
#import "EBGPUViewController.h"

@interface Probe : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation Probe
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    EBGPUViewController *host = [EBGPUViewController new];
    self.window.rootViewController = host;
    [self.window makeKeyAndVisible];
    NSString *report = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/result"];
    __block NSString *previous;
    __block UIAccessibilityElement *initial;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
        UIView *surface = host.view.subviews.firstObject;
        UITraitCollection *traits = surface.traitCollection;
        NSArray *elements = surface.accessibilityElements;
        UIAccessibilityElement *copy = elements.firstObject, *fixed = elements.lastObject;
        if (!initial) initial = copy;
        double body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:traits].pointSize;
        UIContentSizeCategory size = traits.preferredContentSizeCategory;
        NSString *category = [size isEqual:UIContentSizeCategoryLarge] ? @"large" :
            [size isEqual:UIContentSizeCategoryExtraSmall] ? @"extra-small" :
            [size isEqual:UIContentSizeCategoryAccessibilityExtraExtraExtraLarge] ? @"accessibility-extra-extra-extra-large" : size;
        CGRect a = copy.accessibilityFrameInContainerSpace, b = fixed.accessibilityFrameInContainerSpace;
        BOOL expected = [size isEqual:UIContentSizeCategoryLarge] ? body == 17 :
            [size isEqual:UIContentSizeCategoryExtraSmall] ? body < 17 : body > 17;
        BOOL valid = expected && host.rendererBackend == 1 && elements.count == 2 && initial == copy &&
            [copy.accessibilityLabel isEqual:@"Scale"] && [fixed.accessibilityLabel isEqual:@"Fixed"] &&
            fabs(a.size.height - 2 * body) < 0.1 && fabs(b.origin.y - CGRectGetMaxY(a)) < 0.1 &&
            fabs(b.size.height - 26) < 0.1 && surface.contentScaleFactor == traits.displayScale;
        NSString *result = [NSString stringWithFormat:@"%@ %@ body=%g scaled=%g fixed=%g density=%g backend=%ld",
            valid ? @"OK" : @"WAIT", category, body, a.size.height, b.size.height,
            surface.contentScaleFactor, (long)host.rendererBackend];
        if (![result isEqual:previous] && [result writeToFile:report atomically:YES encoding:NSUTF8StringEncoding error:nil])
            previous = result;
    }];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, nil); }
}
