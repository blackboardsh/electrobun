#import "EBGPUViewController.h"
#import <QuartzCore/CAMetalLayer.h>
#include "engine.h"
#import "EBGPUAccessibility.h"
#import "EBGPUTextInput.h"
#include <string_view>

@interface EBGPUViewController ()
@property(nonatomic, copy) dispatch_block_t pendingFrame;
- (void)didDrawWithDelay:(int32_t)delay backend:(int32_t)backend;
@end

// The view owns the native state and is the display link target. Keep the
// controller weak so it can invalidate the link and release the view.
@interface EBGPUSurface : EBGPUTextInput <EBGPUAXHost>
- (instancetype)initWithController:(EBGPUViewController *)controller;
- (void)drawFrame:(CADisplayLink *)link;
- (void)cancelContact;
- (void)setSceneActive:(BOOL)active;
- (void)stopScrolling;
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
    dispatch_block_t completion = self.pendingFrame;
    self.pendingFrame = nil;
    if (completion) completion();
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
    [_surface setSceneActive:YES];
    _link = [CADisplayLink displayLinkWithTarget:_surface selector:@selector(drawFrame:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)suspend:(NSNotification *)notification {
    if (_link) [_surface setSceneActive:NO];
    [_timer invalidate];
    _timer = nil;
    [_link invalidate];
    _link = nil;
    [_surface cancelContact];
    [_surface cancelComposition];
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

- (void)afterNextFrame:(dispatch_block_t)completion {
    NSAssert(NSThread.isMainThread, @"Register frame callbacks on the main thread");
    if (completion && self.isViewLoaded && (!_surface || _surface.hidden)) {
        completion();
        return;
    }
    self.pendingFrame = completion;
    if (completion) [self wake];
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

// Direct touches supply points and timestamps. Use UIKit's per-millisecond
// deceleration rate and integrate over elapsed time, independent of refresh rate.
struct EBScrollMotion {
    CGPoint velocity = {};
    double last = 0, until = 0;

    static double decay() {
        static const double rate = -1000 * log(UIScrollViewDecelerationRateNormal);
        return rate;
    }
    bool active() const { return until > last; }

    void sample(CGPoint delta, double time, bool moved) {
        double dt = time - last;
        last = time;
        // A custom wheel handler or a scroll boundary owns this last delta.
        if (!moved || dt <= 0 || dt > 0.08) {
            velocity = {};
            return;
        }
        // Smooth recent samples without carrying speed across a reversal.
        double weight = delta.x * velocity.x + delta.y * velocity.y > 0 ? -expm1(-dt / 0.028) : 1;
        velocity.x += (delta.x / dt - velocity.x) * weight;
        velocity.y += (delta.y / dt - velocity.y) * weight;
    }

    void release(double time, double now, bool reducedMotion) {
        // Discard sideways jitter on a predominantly one-axis swipe.
        if (fabs(velocity.x) < fabs(velocity.y) * 0.25) velocity.x = 0;
        if (fabs(velocity.y) < fabs(velocity.x) * 0.25) velocity.y = 0;
        double speed = hypot(velocity.x, velocity.y);
        if (reducedMotion || time < last || time - last > 0.065 || speed < 100) {
            *this = {};
            return;
        }
        if (speed > 4000) {
            velocity.x *= 4000 / speed;
            velocity.y *= 4000 / speed;
            speed = 4000;
        }
        last = now;
        until = now + log(speed / 10) / decay();
    }

    CGPoint advance(double now, bool reducedMotion) {
        if (!active()) return {};
        // Never replay missed frames after a stall or a suspended scene.
        if (reducedMotion || now <= last || now - last > 0.1) {
            *this = {};
            return {};
        }
        double next = fmin(now, until);
        double factor = exp(-decay() * (next - last));
        double distance = (1 - factor) / decay();
        CGPoint delta = {velocity.x * distance, velocity.y * distance};
        velocity.x *= factor;
        velocity.y *= factor;
        last = next;
        return delta;
    }
};

@implementation EBGPUSurface {
    __weak EBGPUViewController *_controller;
    EBGPUAXMirror *_ax;
    BOOL _axDirty;
    CGSize _viewport;
    CGFloat _scale;
    int32_t _keyboard;
    EBGPUKeyboardTraits _hints;
    UIView *_silentInput;
    UITouch *_contact;
    CGPoint _origin, _previous;
    BOOL _dragging, _scrolling, _braking, _watchingPull, _watchingHold;
    EBScrollMotion _motion;
}

+ (Class)layerClass { return CAMetalLayer.class; }

- (void)setSceneActive:(BOOL)active {
    if (_host) ebgpu_active(_host, active);
}

- (instancetype)initWithController:(EBGPUViewController *)controller {
    if ((self = [super initWithFrame:CGRectZero])) {
        _controller = controller;
        self.multipleTouchEnabled = YES; // A second finger cancels an armed hold.
        NSString *resources = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"spark"];
        _host = ebgpu_create((__bridge void *)self.layer, resources.fileSystemRepresentation);
        if (!_host) return nil;
        ebgpu_reduce_motion(_host, UIAccessibilityIsReduceMotionEnabled());
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[UIAccessibilityReduceMotionStatusDidChangeNotification,
                UIAccessibilityVoiceOverStatusDidChangeNotification, UIAccessibilitySwitchControlStatusDidChangeNotification])
            [center addObserver:self selector:@selector(assistiveSettingsChanged:) name:name object:nil];
        // Use this view's category so per-scene overrides work too.
        if (@available(iOS 17.0, *)) {
            [self registerForTraitChanges:@[UITraitPreferredContentSizeCategory.class]
                withAction:@selector(updateTextScale:)];
        } else {
            [center addObserver:self selector:@selector(updateTextScale:)
                name:UIContentSizeCategoryDidChangeNotification object:nil];
        }

        // Scroll wheels and trackpads supply translations without a direct touch.
        UIPanGestureRecognizer *wheel = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(wheel:)];
        wheel.allowedTouchTypes = @[];
        wheel.allowedScrollTypesMask = UIScrollTypeMaskAll;
        [self addGestureRecognizer:wheel];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_host) ebgpu_destroy(_host);
}

- (void)updateTextScale:(id)sender {
    UITraitCollection *traits = self.traitCollection;
    if ([sender isKindOfClass:NSNotification.class]) {
        UIContentSizeCategory category = [sender userInfo][UIContentSizeCategoryNewValueKey];
        if (category) traits = [UITraitCollection traitCollectionWithPreferredContentSizeCategory:category];
    }
    // Body's size at the default category is the unit. Read points from
    // UIKit rather than embedding a per-version Dynamic Type lookup table.
    UITraitCollection *base = [UITraitCollection traitCollectionWithPreferredContentSizeCategory:UIContentSizeCategoryLarge];
    CGFloat standard = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:base].pointSize;
    CGFloat preferred = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:traits].pointSize;
    if (standard > 0 && ebgpu_preferred_text_scale(_host, preferred / standard)) [_controller wake];
}

- (void)assistiveSettingsChanged:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self assistiveSettingsChanged:notification]; });
        return;
    }
    if (ebgpu_reduce_motion(_host, UIAccessibilityIsReduceMotionEnabled())) [_controller wake];
    if (!UIAccessibilityIsVoiceOverRunning() && !UIAccessibilityIsSwitchControlRunning() && _ax) {
        _ax = nil;
        ebgpu_accessibility_discard(_host);
    }
}

- (BOOL)isAccessibilityElement { return NO; }

- (NSArray *)accessibilityElements {
    if (!_host || self.hidden || CGRectIsEmpty(self.bounds)) return @[];
    if (!_ax) {
        _ax = [EBGPUAXMirror new];
        _axDirty = YES;
    }
    if (_axDirty) {
        _axDirty = NO;
        [_ax read:_host forView:self announce:NO];
    }
    return _ax.elements ?: @[];
}

- (BOOL)performAX:(EBGPUAXElement *)element action:(uint8_t)action {
    if (!_ax || self.hidden) return NO;
    if (_axDirty) [self accessibilityElements];
    if (_ax.nodes[@(element.node)] != element ||
        (element.accessibilityTraits & UIAccessibilityTraitNotEnabled)) return NO;
    [self cancelContact];
    if (!ebgpu_accessibility_action(_host,element.node,action)) return NO;
    [self syncKeyboard:YES];
    [_controller wake];
    return YES;
}

- (BOOL)scrollAX:(EBGPUAXElement *)element direction:(UIAccessibilityScrollDirection)direction {
    if (!_ax || self.hidden) return NO;
    if (_axDirty) [self accessibilityElements];
    if (_ax.nodes[@(element.node)] != element) return NO;
    CGRect frame = element.accessibilityFrameInContainerSpace;
    CGFloat dx = 0, dy = 0;
    switch (direction) {
        case UIAccessibilityScrollDirectionDown:
        case UIAccessibilityScrollDirectionNext: dy = 1; break;
        case UIAccessibilityScrollDirectionUp:
        case UIAccessibilityScrollDirectionPrevious: dy = -1; break;
        case UIAccessibilityScrollDirectionRight: dx = 1; break;
        case UIAccessibilityScrollDirectionLeft: dx = -1; break;
        default: return NO;
    }
    [self cancelContact];
    BOOL moved = ebgpu_scroll(_host,CGRectGetMidX(frame),CGRectGetMidY(frame),
        dx * _viewport.width * 0.8,dy * _viewport.height * 0.8);
    [_controller wake];
    if (moved) UIAccessibilityPostNotification(UIAccessibilityPageScrolledNotification, nil);
    return moved;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    CGFloat scale = self.traitCollection.displayScale;
    if (CGSizeEqualToSize(size, _viewport) && scale == _scale) return;
    if (_scale == 0) [self updateTextScale:nil];
    [self cancelContact];
    _viewport = size;
    _scale = scale;
    if (size.width <= 0 || size.height <= 0 || scale <= 0) return;
    self.contentScaleFactor = scale;
    ebgpu_resize(_host, size.width, size.height, scale);
    CGFloat safeBottom = CGRectGetMaxY(self.superview.safeAreaLayoutGuide.layoutFrame);
    ebgpu_keyboard_inset(_host, MAX(0, safeBottom - CGRectGetMaxY(self.frame)));
    [_controller wake];
}

- (void)drawFrame:(CADisplayLink *)link {
    link.paused = YES;
    if (_viewport.width <= 0 || _viewport.height <= 0 || _scale <= 0) return;
    if (_motion.active()) {
        CGPoint delta = _motion.advance(link.targetTimestamp, UIAccessibilityIsReduceMotionEnabled());
        if ((delta.x || delta.y) && !ebgpu_continue_scroll(_host, _origin.x, _origin.y, delta.x, delta.y))
            [self stopScrolling];
    }
    EBGPUViewController *controller = _controller;
    dispatch_block_t completion = controller.pendingFrame;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    BOOL synchronize = completion && !layer.presentsWithTransaction;
    if (completion) controller.pendingFrame = nil;
    if (synchronize) layer.presentsWithTransaction = YES;
    int32_t delay = ebgpu_frame(_host);
    if (synchronize) layer.presentsWithTransaction = NO;
    if (delay >= -1 && _ax) {
        _axDirty = !(UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning());
        if (!_axDirty) [_ax read:_host forView:self announce:YES];
    }
    if (delay >= -1 && !_contact) [self syncKeyboard:NO];
    if (delay >= -1 && _motion.active()) delay = 0;
    [controller didDrawWithDelay:delay backend:ebgpu_backend(_host)];
    if (completion) completion();
}

- (void)stopScrolling {
    _motion = {};
}

- (void)wheel:(UIPanGestureRecognizer *)wheel {
    if (_contact) return;
    [self stopScrolling];
    CGPoint point = [wheel locationInView:self];
    CGPoint delta = [wheel translationInView:self];
    [wheel setTranslation:CGPointZero inView:self];
    if (delta.x == 0 && delta.y == 0) return;
    ebgpu_pointer(_host, EBGPU_SCROLL, point.x, point.y, -delta.x, -delta.y);
    [_controller wake];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_contact) {
        if (_watchingHold) [self cancelContact];
        return;
    }
    _contact = touches.anyObject;
    // A tap to stop motion must not activate a control that slid under it.
    // If the finger keeps moving it can immediately start another swipe.
    _braking = _motion.active() && _contact.type == UITouchTypeDirect;
    [self stopScrolling];
    _motion.last = _contact.timestamp;
    _origin = _previous = [_contact locationInView:self];
    _dragging = _scrolling = _watchingPull = _watchingHold = NO;
    if (_braking) return;
    [self cancelComposition];
    ebgpu_pointer(_host, EBGPU_DOWN, _origin.x, _origin.y, 0, 0);
    _dragging = _contact.type != UITouchTypeDirect || ebgpu_dragging(_host);
    _watchingPull = !_dragging && ebgpu_pull(_host, EBGPU_DOWN, _origin.x, _origin.y);
    _watchingHold = !_dragging && ebgpu_long_press(_host, EBGPU_DOWN);
    if (_watchingHold && touches.count > 1) [self cancelContact];
    [_controller wake];
}

- (void)moveTo:(CGPoint)point {
    if (CGPointEqualToPoint(point, _previous)) return;
    if (_watchingHold && ebgpu_long_press(_host, EBGPU_MOVE)) return;
    if (_dragging) {
        ebgpu_pointer(_host, EBGPU_MOVE, point.x, point.y, 0, 0);
    } else {
        // Take over the press exactly once. Keep wheel hit testing anchored
        // to the original scroll container even if the finger leaves its bounds.
        if (!_scrolling) {
            CGFloat dx = point.x - _origin.x, dy = point.y - _origin.y;
            if (dx * dx + dy * dy < 8 * 8) return;
            _scrolling = YES;
            _watchingHold = NO;
            if (!_braking) ebgpu_pointer(_host, EBGPU_CANCEL, _origin.x, _origin.y, 0, 0);
        }
        if (_watchingPull) _watchingPull = ebgpu_pull(_host, EBGPU_MOVE, point.x, point.y);
        if (!_watchingPull) {
            CGPoint delta = {_previous.x - point.x, _previous.y - point.y};
            bool moved = ebgpu_scroll(_host, _origin.x, _origin.y, delta.x, delta.y);
            _motion.sample(delta, _contact.timestamp, moved);
        }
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
    if (_watchingHold && ebgpu_long_press(_host, EBGPU_UP)) {
        _contact = nil;
        [_controller wake];
        return;
    }
    if (_watchingPull) ebgpu_pull(_host, _scrolling ? EBGPU_UP : EBGPU_CANCEL, point.x, point.y);
    else if (_scrolling) _motion.release(_contact.timestamp, CACurrentMediaTime(), UIAccessibilityIsReduceMotionEnabled());
    _contact = nil;
    if (!_scrolling && !_braking) {
        ebgpu_pointer(_host, EBGPU_UP, point.x, point.y, 0, 0);
        [self syncKeyboard:YES];
    }
    [_controller wake];
}

- (void)cancelContact {
    [self stopScrolling];
    if (!_contact) return;
    if (_watchingPull) ebgpu_pull(_host, EBGPU_CANCEL, _previous.x, _previous.y);
    _contact = nil;
    if (!_scrolling && !_braking) ebgpu_pointer(_host, EBGPU_CANCEL, _previous.x, _previous.y, 0, 0);
    [_controller wake];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_contact && [touches containsObject:_contact]) [self cancelContact];
}

- (void)syncKeyboard:(BOOL)tapped {
    [self syncComposition];
    EBGPUKeyboardTraits hints;
    int32_t mode = ebgpu_keyboard_traits(_host, &hints);
    // Two ordinary text fields can require different keyboards. Keep this
    // responder and refresh its traits only when the focused hints change.
    BOOL changed = mode != _keyboard || memcmp(&_hints, &hints, sizeof(hints)) != 0;
    if (!changed && !tapped) return;
    if (mode != _keyboard) [self stopScrolling];
    _keyboard = mode;
    _hints = hints;
    if (!mode) [self resignFirstResponder];
    else if (!self.isFirstResponder) [self becomeFirstResponder];
    else if (changed) [self reloadInputViews];
}

- (BOOL)canBecomeFirstResponder { return _keyboard != 0; }
- (BOOL)isSecureTextEntry { return _keyboard == 2; }
- (UIView *)inputView {
    // inputmode=none still accepts hardware keys.
    if (std::string_view(_hints.inputmode) != "none") return nil;
    if (!_silentInput) _silentInput = [[UIView alloc] initWithFrame:CGRectZero];
    return _silentInput;
}
- (UIKeyboardType)keyboardType {
    const std::string_view input(_hints.inputmode);
    if (input == "numeric") return UIKeyboardTypeNumberPad;
    if (input == "decimal") return UIKeyboardTypeDecimalPad;
    if (input == "tel") return UIKeyboardTypePhonePad;
    if (input == "url") return UIKeyboardTypeURL;
    if (input == "search") return UIKeyboardTypeWebSearch;
    if (input == "email") return UIKeyboardTypeEmailAddress;
    return UIKeyboardTypeDefault;
}
- (UIReturnKeyType)returnKeyType {
    const std::string_view hint(_hints.enterkeyhint);
    if (hint == "next") return UIReturnKeyNext;
    if (hint == "done") return UIReturnKeyDone;
    if (hint == "go") return UIReturnKeyGo;
    if (hint == "search") return UIReturnKeySearch;
    if (hint == "send") return UIReturnKeySend;
    return UIReturnKeyDefault;
}
- (UITextContentType)textContentType {
    const std::string_view type(_hints.autocomplete);
    if (type == "one-time-code") return UITextContentTypeOneTimeCode;
    if (self.isSecureTextEntry) {
        if (type == "current-password") return UITextContentTypePassword;
        if (type == "new-password") return UITextContentTypeNewPassword;
        return nil;
    }
    if (type == "username") return UITextContentTypeUsername;
    if (type == "email") return UITextContentTypeEmailAddress;
    if (type == "url") return UITextContentTypeURL;
    if (type == "tel") return UITextContentTypeTelephoneNumber;
    if (type == "name") return UITextContentTypeName;
    if (type == "given-name") return UITextContentTypeGivenName;
    if (type == "family-name") return UITextContentTypeFamilyName;
    if (type == "organization") return UITextContentTypeOrganizationName;
    if (type == "postal-code") return UITextContentTypePostalCode;
    return nil;
}
- (UITextAutocapitalizationType)autocapitalizationType {
    const std::string_view value(_hints.autocapitalize);
    if (value == "words") return UITextAutocapitalizationTypeWords;
    if (value == "characters") return UITextAutocapitalizationTypeAllCharacters;
    if (value == "sentences" || value == "on") return UITextAutocapitalizationTypeSentences;
    return UITextAutocapitalizationTypeNone;
}
- (UITextAutocorrectionType)autocorrectionType {
    return std::string_view(_hints.autocorrect) == "on" ? UITextAutocorrectionTypeYes : UITextAutocorrectionTypeNo;
}
- (UITextSpellCheckingType)spellCheckingType {
    return std::string_view(_hints.spellcheck) == "true" ? UITextSpellCheckingTypeYes : UITextSpellCheckingTypeNo;
}
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
- (UITextSmartDashesType)smartDashesType { return UITextSmartDashesTypeNo; }

- (void)inputChanged {
    [self stopScrolling];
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
    [self stopScrolling];
    NSMutableSet *remaining = presses.mutableCopy;
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        NSString *name = namedKey(key);
        if (!name.length) continue;
        UIKeyModifierFlags flags = key.modifierFlags;
        if (self.markedTextRange) {
            // Arrows, Return, Backspace and Tab can all drive an IME.
            // Let UIKit handle those before converting them to PTY keys.
            if ([name isEqualToString:@"Escape"]) {
                [self cancelComposition];
                [remaining removeObject:press];
                continue;
            }
            if (!(flags & UIKeyModifierControl)) continue;
            [self cancelComposition];
        }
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
