#import "EBGPUViewController.h"
#import <QuartzCore/CAMetalLayer.h>
#include "engine.h"

@interface EBGPUViewController ()
- (void)didDrawWithDelay:(int32_t)delay backend:(int32_t)backend;
@end

// The view owns the native state and is the display link target. Keep the
// controller weak so it can invalidate the link and release the view.
@interface EBGPUSurface : UIView <UIKeyInput>
- (instancetype)initWithController:(EBGPUViewController *)controller;
- (void)drawFrame:(CADisplayLink *)link;
- (void)cancelContact;
@end

@implementation EBGPUViewController {
    EBGPUSurface *_surface;
    CADisplayLink *_link;
    NSTimer *_timer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _surface = [[EBGPUSurface alloc] initWithController:self];
    if (!_surface) {
        [self showFailure];
        return;
    }

    _surface.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_surface];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    // The keyboard guide follows the bottom safe area when hidden or floating.
    [NSLayoutConstraint activateConstraints:@[
        [_surface.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_surface.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_surface.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_surface.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
    ]];
}

- (void)showFailure {
    [self suspend:nil];
    [_surface resignFirstResponder];
    _surface.hidden = YES;
    UILabel *error = [[UILabel alloc] initWithFrame:self.view.bounds];
    error.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    error.textAlignment = NSTextAlignmentCenter;
    error.text = @"Unable to display Spark.";
    [self.view addSubview:error];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
        ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
}

- (void)viewIsAppearing:(BOOL)animated {
    [super viewIsAppearing:animated];
    if (!_surface) return;
    // Scope notifications to this window. A second iPad scene can be inactive
    // at the same time as this one is visible and receiving input.
    UIScene *scene = self.view.window.windowScene;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(resume:)
        name:scene ? UISceneDidActivateNotification : UIApplicationDidBecomeActiveNotification object:scene];
    [center addObserver:self selector:@selector(suspend:)
        name:scene ? UISceneWillDeactivateNotification : UIApplicationWillResignActiveNotification object:scene];
    if (scene ? scene.activationState == UISceneActivationStateForegroundActive
              : UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        [self resume:nil];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in @[UISceneDidActivateNotification, UISceneWillDeactivateNotification,
            UIApplicationDidBecomeActiveNotification, UIApplicationWillResignActiveNotification]) {
        [center removeObserver:self name:name object:nil];
    }
    [self suspend:nil];
    [_surface resignFirstResponder];
}

- (void)resume:(NSNotification *)notification {
    if (_link || !_surface || _surface.hidden) return;
    _link = [CADisplayLink displayLinkWithTarget:_surface selector:@selector(drawFrame:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)suspend:(NSNotification *)notification {
    [_timer invalidate];
    _timer = nil;
    [_link invalidate];
    _link = nil;
    [_surface cancelContact];
}

- (void)dealloc {
    [_timer invalidate];
    [_link invalidate];
}

- (void)wake {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self wake]; });
        return;
    }
    [_timer invalidate];
    _timer = nil;
    _link.paused = NO;
}

- (void)didDrawWithDelay:(int32_t)delay backend:(int32_t)backend {
    if (delay < -1) {
        _rendererBackend = 0;
        [self showFailure];
        return;
    }
    _rendererBackend = backend;
    if (backend != 0) _hasRenderedFrame = YES;
    // A reentrant wake during the frame takes precedence over its deadline.
    if (!_link.paused || delay < 0) return;
    if (delay <= 1000.0 * (_link.targetTimestamp - _link.timestamp)) {
        _link.paused = NO;
        return;
    }
    __weak EBGPUViewController *owner = self;
    _timer = [NSTimer timerWithTimeInterval:delay / 1000.0 repeats:NO block:^(NSTimer *) {
        [owner wake];
    }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
@end

@implementation EBGPUSurface {
    __weak EBGPUViewController *_controller;
    EBGPUHost *_host;
    CGSize _viewport;
    CGFloat _scale;
    int32_t _keyboard;
    UITouch *_contact;
    CGPoint _origin, _previous;
    BOOL _dragging, _scrolling;
}

+ (Class)layerClass { return CAMetalLayer.class; }

- (instancetype)initWithController:(EBGPUViewController *)controller {
    if ((self = [super initWithFrame:CGRectZero])) {
        _controller = controller;
        NSString *resources = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"spark"];
        _host = ebgpu_create((__bridge void *)self.layer, resources.fileSystemRepresentation);
        if (!_host) return nil;

        // Scroll wheels and trackpads supply translations without a direct touch.
        UIPanGestureRecognizer *wheel = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(wheel:)];
        wheel.allowedTouchTypes = @[];
        wheel.allowedScrollTypesMask = UIScrollTypeMaskAll;
        [self addGestureRecognizer:wheel];
    }
    return self;
}

- (void)dealloc {
    if (_host) ebgpu_destroy(_host);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    CGFloat scale = self.traitCollection.displayScale;
    if (CGSizeEqualToSize(size, _viewport) && scale == _scale) return;
    [self cancelContact];
    _viewport = size;
    _scale = scale;
    if (size.width <= 0 || size.height <= 0 || scale <= 0) return;
    self.contentScaleFactor = scale;
    ebgpu_resize(_host, size.width, size.height, scale);
    [_controller wake];
}

- (void)drawFrame:(CADisplayLink *)link {
    link.paused = YES;
    if (_viewport.width <= 0 || _viewport.height <= 0 || _scale <= 0) return;
    int32_t delay = ebgpu_frame(_host);
    if (delay >= -1 && !_contact) [self syncKeyboard:NO];
    [_controller didDrawWithDelay:delay backend:ebgpu_backend(_host)];
}

- (void)wheel:(UIPanGestureRecognizer *)wheel {
    if (_contact) return;
    CGPoint point = [wheel locationInView:self];
    CGPoint delta = [wheel translationInView:self];
    [wheel setTranslation:CGPointZero inView:self];
    if (delta.x == 0 && delta.y == 0) return;
    ebgpu_pointer(_host, EBGPU_SCROLL, point.x, point.y, -delta.x, -delta.y);
    [_controller wake];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_contact) return;
    _contact = touches.anyObject;
    _origin = _previous = [_contact locationInView:self];
    _scrolling = NO;
    ebgpu_pointer(_host, EBGPU_DOWN, _origin.x, _origin.y, 0, 0);
    _dragging = _contact.type != UITouchTypeDirect || ebgpu_dragging(_host);
    [_controller wake];
}

- (void)moveTo:(CGPoint)point {
    if (CGPointEqualToPoint(point, _previous)) return;
    if (_dragging) {
        ebgpu_pointer(_host, EBGPU_MOVE, point.x, point.y, 0, 0);
    } else {
        // Take over the press exactly once. Keep wheel hit testing anchored
        // to the original scroll container even if the finger leaves its bounds.
        if (!_scrolling) {
            CGFloat dx = point.x - _origin.x, dy = point.y - _origin.y;
            if (dx * dx + dy * dy < 8 * 8) return;
            _scrolling = YES;
            ebgpu_pointer(_host, EBGPU_CANCEL, _origin.x, _origin.y, 0, 0);
        }
        ebgpu_pointer(_host, EBGPU_SCROLL, _origin.x, _origin.y, _previous.x - point.x, _previous.y - point.y);
    }
    _previous = point;
    [_controller wake];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_contact && [touches containsObject:_contact]) [self moveTo:[_contact locationInView:self]];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_contact || ![touches containsObject:_contact]) return;
    CGPoint point = [_contact locationInView:self];
    [self moveTo:point];
    _contact = nil;
    if (!_scrolling) {
        ebgpu_pointer(_host, EBGPU_UP, point.x, point.y, 0, 0);
        [self syncKeyboard:YES];
    }
    [_controller wake];
}

- (void)cancelContact {
    if (!_contact) return;
    _contact = nil;
    if (!_scrolling) ebgpu_pointer(_host, EBGPU_CANCEL, _previous.x, _previous.y, 0, 0);
    [_controller wake];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_contact && [touches containsObject:_contact]) [self cancelContact];
}

- (void)syncKeyboard:(BOOL)tapped {
    int32_t mode = ebgpu_keyboard(_host);
    BOOL changed = mode != _keyboard;
    if (!changed && !tapped) return;
    _keyboard = mode;
    if (!mode) [self resignFirstResponder];
    else if (!self.isFirstResponder) [self becomeFirstResponder];
    else if (changed) [self reloadInputViews];
}

- (BOOL)canBecomeFirstResponder { return _keyboard != 0; }
// Only Spark knows the backing text. Always forward deletes to its selection.
- (BOOL)hasText { return _keyboard != 0; }
- (BOOL)isSecureTextEntry { return _keyboard == 2; }
- (UIKeyboardType)keyboardType { return _keyboard == 3 ? UIKeyboardTypeEmailAddress : UIKeyboardTypeDefault; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextSpellCheckingType)spellCheckingType { return UITextSpellCheckingTypeNo; }
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
- (UITextSmartDashesType)smartDashesType { return UITextSmartDashesTypeNo; }

- (void)deleteBackward {
    ebgpu_key(_host, "Backspace", "", 0);
    [_controller wake];
}

- (void)insertText:(NSString *)text {
    if ([text isEqualToString:@"\n"] || [text isEqualToString:@"\r"] || [text isEqualToString:@"\r\n"]) {
        ebgpu_key(_host, "Enter", "", 0);
    } else if ([text isEqualToString:@"\t"]) {
        ebgpu_key(_host, "Tab", "", 0);
    } else {
        const char *bytes = text.UTF8String;
        if (!bytes || !*bytes || strlen(bytes) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return;
        ebgpu_key(_host, "", bytes, 0);
    }
    [_controller wake];
}

static NSString *namedKey(UIKey *key) {
    switch (key.keyCode) {
        case UIKeyboardHIDUsageKeyboardEscape: return @"Escape";
        case UIKeyboardHIDUsageKeyboardTab: return @"Tab";
        case UIKeyboardHIDUsageKeyboardDeleteOrBackspace: return @"Backspace";
        case UIKeyboardHIDUsageKeyboardDeleteForward: return @"Delete";
        case UIKeyboardHIDUsageKeyboardReturnOrEnter:
        case UIKeyboardHIDUsageKeypadEnter: return @"Enter";
        case UIKeyboardHIDUsageKeyboardUpArrow: return @"ArrowUp";
        case UIKeyboardHIDUsageKeyboardDownArrow: return @"ArrowDown";
        case UIKeyboardHIDUsageKeyboardLeftArrow: return @"ArrowLeft";
        case UIKeyboardHIDUsageKeyboardRightArrow: return @"ArrowRight";
        case UIKeyboardHIDUsageKeyboardHome: return @"Home";
        case UIKeyboardHIDUsageKeyboardEnd: return @"End";
        case UIKeyboardHIDUsageKeyboardPageUp: return @"PageUp";
        case UIKeyboardHIDUsageKeyboardPageDown: return @"PageDown";
        default: return (key.modifierFlags & UIKeyModifierControl) ? key.charactersIgnoringModifiers : nil;
    }
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSMutableSet *remaining = presses.mutableCopy;
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        NSString *name = namedKey(key);
        if (!name.length) continue;
        UIKeyModifierFlags flags = key.modifierFlags;
        uint32_t mods = (flags & UIKeyModifierShift ? 1 : 0) | (flags & UIKeyModifierControl ? 2 : 0)
            | (flags & UIKeyModifierAlternate ? 4 : 0) | (flags & UIKeyModifierCommand ? 8 : 0);
        ebgpu_key(_host, name.UTF8String, "", mods);
        [remaining removeObject:press];
        [_controller wake];
    }
    // Let UIKit handle the current keyboard layout and deliver committed text.
    if (remaining.count) [super pressesBegan:remaining withEvent:event];
}
@end
