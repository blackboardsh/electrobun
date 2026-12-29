// Run with the macOS command line tools and Mac Catalyst UIKit, without an iOS simulator.
//   sdk=$(xcrun --show-sdk-path)
//   output=$(mktemp -d)
//   frameworks="$sdk/System/iOSSupport/System/Library/Frameworks"
//   clang++ -std=c++20 -fobjc-arc -target "$(uname -m)-apple-ios17.0-macabi" -isysroot "$sdk" -iframework "$frameworks" -Wl,-F"$frameworks" -isystem "$sdk/System/iOSSupport/usr/include" -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics controller_test.mm -o "$output/test"
//   "$output/test"
#import "EBGPUViewController.mm"
#include <cassert>
#include <string>
#include <vector>

// A recording engine receives events from the real controller and its layer.
struct EBGPUHost {};
struct Input { int kind; double x, y, dx, dy; };
struct Key { std::string key, text; uint32_t mods; };
static std::vector<Input> inputs;
static std::vector<Key> keys;
static EBGPUHost host;
static bool destroyed, drag, scrollable, sceneActive;
void ebgpu_active(EBGPUHost *h, bool active) { assert(h == &host); sceneActive = active; }
static int continuations;
static int mode, calls, backend, delay = -1;
static __weak CAMetalLayer *surfaceLayer;
static bool synchronizedFrame;
static CGSize viewport;
static CGFloat scale;

EBGPUHost *ebgpu_create(void *handle, const char *dir) {
    assert([(__bridge id)handle isKindOfClass:CAMetalLayer.class]);
    surfaceLayer = (__bridge CAMetalLayer *)handle;
    assert([@(dir) hasSuffix:@"/spark"]);
    return &host;
}
void ebgpu_destroy(EBGPUHost *h) { assert(h == &host && !destroyed); destroyed = true; }
void ebgpu_resize(EBGPUHost *, double x, double y, double s) { viewport = {x, y}; scale = s; }
int32_t ebgpu_frame(EBGPUHost *) {
    calls++;
    synchronizedFrame = surfaceLayer.presentsWithTransaction;
    return delay;
}
int32_t ebgpu_backend(EBGPUHost *) { return backend; }
static std::vector<uint8_t> semantics;
static unsigned reads, preferenceChanges;
static uint32_t lastNode;
static uint8_t lastAction;
size_t ebgpu_accessibility_read(EBGPUHost *, const uint8_t **p) {
    ++reads;
    *p = semantics.data();
    return semantics.size();
}
void ebgpu_accessibility_discard(EBGPUHost *) {}
bool ebgpu_accessibility_action(EBGPUHost *, uint32_t node, uint8_t action) {
    lastNode = node;
    lastAction = action;
    return true;
}
bool ebgpu_reduce_motion(EBGPUHost *, bool) { ++preferenceChanges; return true; }
static std::vector<double> textScales;
static bool usesTextScale;
bool ebgpu_preferred_text_scale(EBGPUHost *h, double value) {
    assert(h == &host && value > 0 && std::isfinite(value));
    textScales.push_back(value);
    return usesTextScale;
}
void ebgpu_pointer(EBGPUHost *, int32_t kind, double x, double y, double dx, double dy) {
    inputs.push_back({kind, x, y, dx, dy});
}
bool ebgpu_scroll(EBGPUHost *h, double x, double y, double dx, double dy) {
    ebgpu_pointer(h, EBGPU_SCROLL, x, y, dx, dy);
    return scrollable;
}
static bool acceptsPull;
static std::vector<int> pulls;
bool ebgpu_pull(EBGPUHost *, int32_t kind, double, double) {
    if (!acceptsPull) return false;
    pulls.push_back(kind);
    return kind == EBGPU_DOWN || kind == EBGPU_MOVE;
}
bool ebgpu_continue_scroll(EBGPUHost *h, double x, double y, double dx, double dy) {
    ++continuations;
    if (!scrollable) return false;
    ebgpu_pointer(h, EBGPU_SCROLL, x, y, dx, dy);
    return true;
}
void ebgpu_keyboard_inset(EBGPUHost *, double) {}
bool ebgpu_dragging(EBGPUHost *) { return drag; }
static bool holdTarget, holdFired;
static int holdsArmed;
bool ebgpu_long_press(EBGPUHost *, int32_t kind) {
    if (kind == EBGPU_DOWN) {
        if (holdTarget) ++holdsArmed;
        return holdTarget;
    }
    return holdFired;
}
void ebgpu_key(EBGPUHost *, const char *k, const char *t, uint32_t mods) { keys.push_back({k, t, mods}); }
int32_t ebgpu_keyboard(EBGPUHost *) { return mode; }
static EBGPUKeyboardTraits hints = {};
int32_t ebgpu_keyboard_traits(EBGPUHost *, EBGPUKeyboardTraits *out) { *out = hints; return mode; }
static uint64_t owner = 1;
static std::string draft;
static NSRange cursor;
uint64_t ebgpu_ime_focus(EBGPUHost *) { return mode && mode != 2 ? owner : 0; }
bool ebgpu_ime_active(EBGPUHost *h, uint64_t token) {
    return token && token == ebgpu_ime_focus(h) && !draft.empty();
}
bool ebgpu_ime_edit(EBGPUHost *h, uint64_t token, uint32_t action, const char *text, size_t loc, size_t len) {
    if (!token || token != ebgpu_ime_focus(h)) {
        draft.clear();
        return false;
    }
    if (action == EBGPU_IME_MARK) {
        draft = text;
        cursor = NSMakeRange(loc, len);
        return !draft.empty();
    }
    assert(!draft.empty());
    keys.push_back({"commit", action == EBGPU_IME_CONFIRM ? draft : text, 0});
    draft.clear();
    return true;
}
bool ebgpu_ime_caret(EBGPUHost *, double rect[4]) {
    rect[0] = 36;
    rect[1] = 85;
    rect[2] = 0;
    rect[3] = 17;
    return true;
}

@interface TestTouch : NSObject
@property(nonatomic) CGPoint point;
@property(nonatomic) UITouchType type;
@property(nonatomic) NSTimeInterval timestamp;
@end
@implementation TestTouch
- (CGPoint)locationInView:(UIView *)view { return _point; }
@end

// Give each frame a deterministic target time while exercising the real
// display link's pause/wake path, without sleeping between samples.
@interface TestFrame : NSObject
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic) CFTimeInterval targetTimestamp;
@end
@implementation TestFrame
- (void)setPaused:(BOOL)paused { _link.paused = paused; }
@end

@interface TestPress : NSObject
@property(nonatomic) UIKeyboardHIDUsage keyCode;
@property(nonatomic) UIKeyModifierFlags modifierFlags;
@end
@implementation TestPress
- (UIKey *)key { return (UIKey *)self; }
- (NSString *)charactersIgnoringModifiers { return @"c"; }
@end

static CADisplayLink *testFrames(EBGPUViewController *controller, EBGPUSurface *view) {
    // No window scene supplies the keyboard guide or display scale offscreen.
    [view removeFromSuperview];
    view.traitOverrides.displayScale = 2;
    view.frame = CGRectMake(0, 0, 400, 800);
    [view updateTraitsIfNeeded];
    [view layoutIfNeeded];
    assert(viewport.width == 400 && viewport.height == 800 && scale == 2);
    view.frame = CGRectMake(0, 0, 780, 360);
    view.traitOverrides.displayScale = 3;
    [view updateTraitsIfNeeded];
    [view layoutIfNeeded];
    assert(viewport.width == 780 && viewport.height == 360 && scale == 3);
    assert(view.layer.contentsScale == 3);

    [controller resume:nil];
    assert(sceneActive);
    CADisplayLink *link = [controller valueForKey:@"link"];
    assert(link && !link.paused);
    [view drawFrame:link];
    assert(!controller.hasRenderedFrame && link.paused && calls == 1);
    assert(!textScales.empty());
    size_t samples = textScales.size();
    view.traitOverrides.preferredContentSizeCategory = UIContentSizeCategoryAccessibilityExtraExtraExtraLarge;
    [view updateTraitsIfNeeded];
    // Catalyst may supply a constant point size even for accessibility
    // categories. Verify the trait observer and conditional wake directly.
    assert(textScales.size() > samples && link.paused);
    usesTextScale = true;
    view.traitOverrides.preferredContentSizeCategory = UIContentSizeCategoryLarge;
    [view updateTraitsIfNeeded];
    assert(!link.paused && textScales.back() == 1 && scale == 3);
    usesTextScale = false;
    link.paused = YES;
    [controller wake];
    assert(!link.paused);
    backend = 1;
    delay = 500;
    [view drawFrame:link];
    NSTimer *timer = [controller valueForKey:@"timer"];
    assert(controller.hasRenderedFrame && controller.rendererBackend == 1 && link.paused);
    assert(timer.valid);
    [timer fire];
    assert(!timer.valid && !link.paused);
    delay = 0;
    [view drawFrame:link];
    assert(!link.paused);
    delay = -1;
    [view drawFrame:link];
    assert(link.paused && !synchronizedFrame);

    // A resumed, unchanged document returns idle without another paint.
    // Even then a one-shot cover must clear after reconciliation, and
    // pausing/resuming must not incur an ongoing display-link cost.
    [controller suspend:nil];
    int before = calls;
    __block int revealed = 0;
    [controller afterNextFrame:^{
        assert(calls == before + 1 && sceneActive);
        ++revealed;
    }];
    assert(!revealed);
    [controller resume:nil];
    link = [controller valueForKey:@"link"];
    assert(link && !link.paused && !revealed);
    [view drawFrame:link];
    assert(revealed == 1 && link.paused && synchronizedFrame);
    assert(!surfaceLayer.presentsWithTransaction);
    [controller wake];
    [view drawFrame:link];
    assert(revealed == 1 && !synchronizedFrame);

    [controller afterNextFrame:^{ assert(false); }];
    assert(!link.paused);
    [controller afterNextFrame:nil];
    [view drawFrame:link];
    assert(!synchronizedFrame && link.paused);
    [controller afterNextFrame:^{ assert(false); }];
    [controller afterNextFrame:^{ ++revealed; }];
    [view drawFrame:link];
    assert(revealed == 2 && synchronizedFrame);
    return link;
}

static void testTouches(EBGPUViewController *controller, EBGPUSurface *view, CADisplayLink *link) {
    TestTouch *touch = [[TestTouch alloc] init];
    touch.point = {20, 40};
    NSSet *touches = [NSSet setWithObject:touch];
    [view touchesBegan:touches withEvent:nil];
    assert(!link.paused);
    touch.point = {21, 38};
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 2 && inputs[0].kind == EBGPU_DOWN && inputs[1].kind == EBGPU_UP);

    holdTarget = true;
    assert(view.multipleTouchEnabled);
    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    [view touchesEnded:touches withEvent:nil];
    assert(holdsArmed == 1 && inputs.size() == 2 && inputs.back().kind == EBGPU_UP);
    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    holdFired = true;
    touch.point = {21, 90}; // after recognition, cannot transfer to scroll
    [view touchesMoved:touches withEvent:nil];
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 1 && inputs.front().kind == EBGPU_DOWN);
    holdFired = false;
    inputs.clear();
    touch.point = {21, 38};
    [view touchesBegan:touches withEvent:nil];
    [view touchesBegan:[NSSet setWithObject:[TestTouch new]] withEvent:nil];
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 2 && inputs.back().kind == EBGPU_CANCEL);

    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    touch.point = {21, 25};
    [view touchesMoved:touches withEvent:nil];
    touch.point = {21, 16};
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 4 && inputs[0].kind == EBGPU_DOWN && inputs[1].kind == EBGPU_CANCEL);
    assert(inputs[2].kind == EBGPU_SCROLL && inputs[2].dy == 13 && inputs[2].y == 38);
    assert(inputs[3].kind == EBGPU_SCROLL && inputs[3].dy == 9 && inputs[3].y == 38);

    // iOS can coalesce the entire swipe into the final touch.
    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    touch.point = {21, 46};
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 3 && inputs[1].kind == EBGPU_CANCEL && inputs[2].dy == -30);

    inputs.clear();
    drag = true;
    [view touchesBegan:touches withEvent:nil];
    touch.point = {23, 16};
    [view touchesMoved:touches withEvent:nil];
    touch.point = {96, 16};
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 4 && inputs[1].kind == EBGPU_MOVE && inputs[2].kind == EBGPU_MOVE && inputs[3].kind == EBGPU_UP);
    assert(holdsArmed == 5); // captured controls never arm a hold
    holdTarget = false;

    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    delay = 500;
    [view drawFrame:link];
    NSTimer *timer = [controller valueForKey:@"timer"];
    assert(timer.valid);
    [controller suspend:nil];
    assert(!sceneActive);
    [view touchesCancelled:touches withEvent:nil];
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 2 && inputs[1].kind == EBGPU_CANCEL);
    assert(!timer.valid && ![controller valueForKey:@"link"]);
}

static void testMomentum(EBGPUViewController *controller, EBGPUSurface *view) {
    auto launch = [] {
        EBScrollMotion motion;
        motion.sample({1, 40}, 0.02, true);
        motion.release(0.03, 1, false);
        return motion;
    };
    // A 120 Hz and a 60 Hz display should carry the same flick equally far.
    auto distance = [&](double fps) {
        EBScrollMotion motion = launch();
        double total = 0;
        for (int i = 1; motion.active() && i < 4 * fps; i++) {
            CGPoint delta = motion.advance(1 + i / fps, false);
            assert(delta.x == 0 && delta.y > 0);
            total += delta.y;
        }
        assert(!motion.active() && motion.advance(6, false).y == 0);
        return total;
    };
    assert(distance(60) > 0 && fabs(distance(60) - distance(120)) < 0.001);
    EBScrollMotion motion = launch();
    assert(motion.advance(1.02, true).y == 0 && !motion.active());
    motion = launch();
    assert(motion.advance(2, false).y == 0 && !motion.active());
    motion.sample({0, 30}, 0.02, true);
    motion.release(0.03, 1, true);
    assert(!motion.active());
    motion.sample({0, 30}, 0.02, true);
    motion.release(0.3, 1, false);
    assert(!motion.active()); // finger rested before lift

    TestTouch *touch = [TestTouch new];
    NSSet *touches = [NSSet setWithObject:touch];
    TestFrame *frame = [TestFrame new];
    [controller resume:nil];
    frame.link = [controller valueForKey:@"link"];
    delay = -1;
    auto flick = [&] {
        inputs.clear();
        continuations = 0;
        touch.point = {40, 160};
        touch.timestamp = 10;
        [view touchesBegan:touches withEvent:nil];
        touch.point = {40, 120};
        touch.timestamp += 0.02;
        [view touchesEnded:touches withEvent:nil];
        frame.targetTimestamp = CACurrentMediaTime();
    };
    auto tick = [&] {
        frame.targetTimestamp += 1.0 / 60;
        [view drawFrame:(CADisplayLink *)frame];
    };
    // Captured control drags and terminal/custom wheel handlers cannot coast.
    drag = true;
    acceptsPull = true;
    flick();
    tick();
    assert(pulls.empty());
    assert(inputs.size() == 3 && inputs.back().kind == EBGPU_UP && frame.link.paused);
    drag = false;
    // Even a fast pull that would start momentum on a scrollable list
    // ends exactly once. A cancellation never requests a refresh.
    scrollable = true;
    for (bool cancel : { false, true }) {
        inputs.clear();
        pulls.clear();
        continuations = 0;
        touch.point = {40, 30};
        touch.timestamp = 9;
        [view touchesBegan:touches withEvent:nil];
        touch.point = {40, 120};
        touch.timestamp += 0.02;
        [view touchesMoved:touches withEvent:nil];
        if (cancel) [view touchesCancelled:touches withEvent:nil];
        [view touchesEnded:touches withEvent:nil];
        frame.targetTimestamp = CACurrentMediaTime();
        tick();
        assert(inputs.size() == 2 && inputs.back().kind == EBGPU_CANCEL);
        assert((pulls == std::vector<int>{ EBGPU_DOWN, EBGPU_MOVE, cancel ? EBGPU_CANCEL : EBGPU_UP }));
        assert(!continuations && frame.link.paused);
    }
    acceptsPull = false;
    scrollable = false;
    flick();
    tick();
    assert(inputs.size() == 3 && inputs.back().kind == EBGPU_SCROLL && frame.link.paused && !continuations);

    scrollable = true;
    flick();
    tick();
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        assert(!frame.link.paused && inputs.size() == 4 && inputs.back().dy > 0 && inputs.back().y == 160);
        // The original scroller reached its boundary or moved out from under
        // the gesture. Do not dispatch a fresh wheel at another control.
        scrollable = false;
        tick();
        assert(continuations == 2 && frame.link.paused && inputs.size() == 4 && ![controller valueForKey:@"timer"]);

        scrollable = true;
        flick();
        [view touchesBegan:touches withEvent:nil];
        [view touchesEnded:touches withEvent:nil];
        tick();
        assert(frame.link.paused && inputs.size() == 3); // stopping tap never clicks
        flick();
        [view insertText:@"x"];
        keys.clear();
        tick();
        assert(frame.link.paused && inputs.size() == 3);
        flick();
        view.frame = CGRectMake(0, 0, 780, 180);
        [view layoutIfNeeded];
        tick();
        assert(frame.link.paused && inputs.size() == 3);
        view.frame = CGRectMake(0, 0, 780, 360);
        [view layoutIfNeeded];
        flick();
        for (int i = 0; !frame.link.paused && i < 240; i++) tick();
        assert(inputs.size() > 3 && frame.link.paused && ![controller valueForKey:@"timer"]);
        flick();
    } else {
        assert(frame.link.paused && inputs.size() == 3);
    }
    [controller suspend:nil];
    [controller resume:nil];
    frame.link = [controller valueForKey:@"link"];
    tick();
    assert(frame.link.paused && inputs.size() == 3);
    [controller suspend:nil];
    scrollable = false;
}

static void testAccessibility(EBGPUSurface *view, CADisplayLink *link) {
    using namespace EBGPUAX;
    assert(preferenceChanges && !reads); // drawing alone does not allocate a mirror
    unsigned previous = preferenceChanges;
    [NSNotificationCenter.defaultCenter postNotificationName:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    assert(preferenceChanges == previous+1 && !link.paused);
    mode = 0;
    auto add = [&](auto value) {
        auto bytes = reinterpret_cast<const uint8_t *>(&value);
        semantics.insert(semantics.end(),bytes,bytes+sizeof value);
    };
    auto row = [&](uint32_t id, Role role, uint16_t state, float y, const char *name, const char *value="") {
        add(Record{id,UINT32_MAX,role,0,state,10,y,180,40,0,100,40});
        for (const char *s : {name,value,""}) {
            add((uint32_t)strlen(s));
            semantics.insert(semantics.end(),s,s+strlen(s));
        }
    };
    add(uint32_t{6});
    row(1,Heading,0,-10,"Computers");
    row(2,TextField,Protected,30,"Password","must not reach UIKit");
    row(3,Button,Disabled,70,"Disabled");
    row(4,Slider,0,110,"Level");
    row(5,Switch,Checked,150,"Play");
    row(6,Button,0,900,"Outside");
    NSArray *elements = view.accessibilityElements;
    assert(reads==1 && elements.count==5 && !view.isAccessibilityElement);
    EBGPUAXElement *title = elements[0], *secret = elements[1], *disabled = elements[2];
    EBGPUAXElement *slider = elements[3], *toggle = elements[4];
    assert([title.accessibilityLabel isEqual:@"Computers"]);
    assert(title.accessibilityTraits & UIAccessibilityTraitHeader);
    assert(CGRectEqualToRect(title.accessibilityFrameInContainerSpace,CGRectMake(10,0,180,30)));
    assert(!secret.accessibilityValue && [secret accessibilityActivate]);
    assert(lastNode==2 && lastAction==EBGPU_AX_FOCUS);
    assert(![disabled accessibilityActivate] && lastNode==2);
    [slider accessibilityIncrement];
    assert(lastNode==4 && lastAction==EBGPU_AX_INCREMENT);
    [slider accessibilityDecrement];
    assert(lastAction==EBGPU_AX_DECREMENT);
    assert([toggle.accessibilityValue isEqual:@"On"] && [toggle accessibilityActivate]);
    assert(lastNode==5 && lastAction==EBGPU_AX_PRESS);
    scrollable = true;
    assert([toggle accessibilityScroll:UIAccessibilityScrollDirectionDown]);
    assert(inputs.back().kind==EBGPU_SCROLL && inputs.back().dy>0);
    scrollable = false;
    assert(![toggle accessibilityScroll:UIAccessibilityScrollDirectionUp]);
    semantics.clear();
    add(uint32_t{1});
    row(1,Heading,0,0,"Welcome");
    [view drawFrame:link];
    assert(view.accessibilityElements.count==1 && view.accessibilityElements[0]==title);
    assert([title.accessibilityLabel isEqual:@"Welcome"]);
    assert(![toggle accessibilityActivate] && ![secret accessibilityActivate]);
    semantics.pop_back(); // a truncated record clears stale controls safely
    [view drawFrame:link];
    assert(view.accessibilityElements.count==0);
}

static void testComposition(EBGPUSurface *view, CADisplayLink *link) {
    keys.clear();
    assert(mode == 4 && [view conformsToProtocol:@protocol(UITextInput)]);
    assert(view.tokenizer && !view.markedTextRange && view.selectedTextRange.empty);
    [view setMarkedText:@"🐇ねこ" selectedRange:NSMakeRange(2, 2)];
    assert(draft == "🐇ねこ" && NSEqualRanges(cursor, NSMakeRange(2, 2)));
    assert([[view textInRange:view.selectedTextRange] isEqualToString:@"ねこ"]);
    assert([[view textInRange:view.markedTextRange] isEqualToString:@"🐇ねこ"]);
    assert(CGRectEqualToRect([view firstRectForRange:view.markedTextRange], CGRectMake(36,85,1,17)));
    assert([view offsetFromPosition:view.beginningOfDocument toPosition:view.endOfDocument] == 4);
    assert(![view positionFromPosition:view.beginningOfDocument offset:1]); // surrogate
    assert(![view positionFromPosition:view.beginningOfDocument offset:NSIntegerMax]);
    UITextRange *old = view.markedTextRange;
    [view replaceRange:view.selectedTextRange withText:@"猫"];
    assert(draft == "🐇猫" && NSEqualRanges(cursor, NSMakeRange(3, 0)));
    [view replaceRange:old withText:@"stale"];
    assert(![view textInRange:old] && keys.empty());
    [view unmarkText];
    [view unmarkText];
    assert(!view.markedTextRange && keys.size() == 1 && keys.back().text == "🐇猫");
    assert([[view textInRange:view.selectedTextRange] isEqualToString:@""]);
    [view setMarkedText:@"に" selectedRange:NSMakeRange(1, 0)];
    [view setMarkedText:@"にほん" selectedRange:NSMakeRange(3, 0)];
    [view insertText:@"日本"];
    [view unmarkText];
    assert(keys.size() == 2 && keys.back().text == "日本");

    [view setMarkedText:@"a👩‍🚀" selectedRange:NSMakeRange(NSNotFound, 5)];
    [view deleteBackward];
    assert(draft == "a" && cursor.location == 1);
    [view deleteBackward];
    assert(!view.markedTextRange && draft.empty() && keys.size() == 2);
    [view setMarkedText:@"test" selectedRange:NSMakeRange(1, 2)];
    [view deleteBackward];
    assert(draft == "tt");
    TestPress *escape = [TestPress new];
    escape.keyCode = UIKeyboardHIDUsageKeyboardRightArrow;
    [view pressesBegan:[NSSet setWithObject:(UIPress *)escape] withEvent:nil];
    assert(keys.size() == 2 && draft == "tt");
    escape.keyCode = UIKeyboardHIDUsageKeyboardEscape;
    [view pressesBegan:[NSSet setWithObject:(UIPress *)escape] withEvent:nil];
    assert(!view.markedTextRange && draft.empty() && keys.size() == 2);
    [view setMarkedText:@"不要" selectedRange:NSMakeRange(2, 0)];
    old = view.markedTextRange;
    ++owner; // identical traits, different control
    assert(![view textInRange:old] && !view.markedTextRange);
    [view drawFrame:link];
    [view replaceRange:old withText:@"stale"];
    [view unmarkText];
    assert(keys.size() == 2 && draft.empty());

    [view setMarkedText:@"not for a password" selectedRange:NSMakeRange(0, 0)];
    mode = 2;
    [view insertText:@"late result"];
    [view drawFrame:link];
    [view setMarkedText:@"private" selectedRange:NSMakeRange(0, 0)];
    assert(!view.markedTextRange && keys.size() == 2 && draft.empty());
    [view insertText:@"a"];
    assert(keys.size() == 3 && keys.back().text == "a");
    assert([[view textInRange:view.selectedTextRange] isEqualToString:@""]);
    mode = 4;
    [view drawFrame:link];
}

int main() {
    @autoreleasepool {
        EBGPUViewController *controller = [EBGPUViewController new];
        EBGPUSurface *view = (EBGPUSurface *)controller.view.subviews.firstObject;
        assert([view isKindOfClass:EBGPUSurface.class]);
        CADisplayLink *link = testFrames(controller, view);
        testTouches(controller, view, link);
        testMomentum(controller, view);
        [controller resume:nil];
        link = [controller valueForKey:@"link"];
        delay = -1;
        mode = 2;
        hints = {.inputmode = "numeric", .enterkeyhint = "done", .autocomplete = "current-password"};
        [view drawFrame:link];
        assert(view.isSecureTextEntry && view.canBecomeFirstResponder);
        assert(view.keyboardType == UIKeyboardTypeNumberPad && view.returnKeyType == UIReturnKeyDone);
        assert([view.textContentType isEqualToString:UITextContentTypePassword]);
        mode = 3;
        hints = {.inputmode = "email", .enterkeyhint = "next", .autocomplete = "username"};
        [controller wake];
        [view drawFrame:link];
        assert(!view.isSecureTextEntry && view.keyboardType == UIKeyboardTypeEmailAddress);
        assert(view.returnKeyType == UIReturnKeyNext);
        assert([view.textContentType isEqualToString:UITextContentTypeUsername]);
        mode = 1;
        hints = {.inputmode = "decimal", .enterkeyhint = "go", .autocomplete = "one-time-code"};
        [view drawFrame:link];
        assert(view.keyboardType == UIKeyboardTypeDecimalPad && view.returnKeyType == UIReturnKeyGo);
        assert([view.textContentType isEqualToString:UITextContentTypeOneTimeCode]);
        hints = {"text", "send", "off", "sentences", "on", "true"};
        [view drawFrame:link];
        assert(view.keyboardType == UIKeyboardTypeDefault && view.returnKeyType == UIReturnKeySend);
        assert(view.autocorrectionType == UITextAutocorrectionTypeYes);
        assert(view.autocapitalizationType == UITextAutocapitalizationTypeSentences);
        assert(view.spellCheckingType == UITextSpellCheckingTypeYes && !view.textContentType);
        hints = {.inputmode = "none"};
        [view drawFrame:link];
        assert(view.inputView && view.canBecomeFirstResponder);
        hints = {.inputmode = "url", .autocomplete = "current-password"};
        [view drawFrame:link];
        assert(view.keyboardType == UIKeyboardTypeURL && !view.inputView && !view.textContentType);
        hints = {};
        mode = 4;
        [view drawFrame:link];
        assert(view.keyboardType == UIKeyboardTypeDefault && view.returnKeyType == UIReturnKeyDefault);
        assert(view.autocorrectionType == UITextAutocorrectionTypeNo && view.spellCheckingType == UITextSpellCheckingTypeNo);
        assert(view.autocapitalizationType == UITextAutocapitalizationTypeNone);
        [view insertText:@"résumé🙂"];
        [view insertText:@"\r\n"];
        [view insertText:@"\t"];
        [view deleteBackward];
        assert(keys.size() == 4 && keys[0].text == "résumé🙂" && keys[1].key == "Enter");
        assert(keys[2].key == "Tab" && keys[3].key == "Backspace");

        TestPress *press = [TestPress new];
        press.keyCode = UIKeyboardHIDUsageKeyboardC;
        press.modifierFlags = UIKeyModifierControl;
        [view pressesBegan:[NSSet setWithObject:(UIPress *)press] withEvent:nil];
        press.keyCode = UIKeyboardHIDUsageKeyboardLeftArrow;
        press.modifierFlags = UIKeyModifierCommand | UIKeyModifierShift;
        [view pressesBegan:[NSSet setWithObject:(UIPress *)press] withEvent:nil];
        assert(keys.size() == 6 && keys[4].key == "c" && keys[4].mods == 2);
        assert(keys[5].key == "ArrowLeft" && keys[5].mods == 9);

        testComposition(view, link);
        testAccessibility(view, link);
        __block int failures = 0;
        [controller afterNextFrame:^{ assert(view.hidden); ++failures; }];
        delay = -2;
        [view drawFrame:link];
        assert(view.hidden && controller.rendererBackend == 0 && ![controller valueForKey:@"link"]);
        assert(failures == 1);
        [controller afterNextFrame:^{ ++failures; }];
        assert(failures == 2);
    }
    assert(destroyed);
    puts("Spark UIKit frame scheduling, scaling, gestures and text input passed");
}
