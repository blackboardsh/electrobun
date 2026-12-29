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
static bool destroyed, drag;
static int mode, calls, backend, delay = -1;
static CGSize viewport;
static CGFloat scale;

EBGPUHost *ebgpu_create(void *handle, const char *dir) {
    assert([(__bridge id)handle isKindOfClass:CAMetalLayer.class]);
    assert([@(dir) hasSuffix:@"/spark"]);
    return &host;
}
void ebgpu_destroy(EBGPUHost *h) { assert(h == &host && !destroyed); destroyed = true; }
void ebgpu_resize(EBGPUHost *, double x, double y, double s) { viewport = {x, y}; scale = s; }
int32_t ebgpu_frame(EBGPUHost *) { calls++; return delay; }
int32_t ebgpu_backend(EBGPUHost *) { return backend; }
void ebgpu_pointer(EBGPUHost *, int32_t kind, double x, double y, double dx, double dy) {
    inputs.push_back({kind, x, y, dx, dy});
}
bool ebgpu_dragging(EBGPUHost *) { return drag; }
void ebgpu_key(EBGPUHost *, const char *k, const char *t, uint32_t mods) { keys.push_back({k, t, mods}); }
int32_t ebgpu_keyboard(EBGPUHost *) { return mode; }

@interface TestTouch : NSObject
@property(nonatomic) CGPoint point;
@property(nonatomic) UITouchType type;
@end
@implementation TestTouch
- (CGPoint)locationInView:(UIView *)view { return _point; }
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
    CADisplayLink *link = [controller valueForKey:@"link"];
    assert(link && !link.paused);
    [view drawFrame:link];
    assert(!controller.hasRenderedFrame && link.paused && calls == 1);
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
    assert(link.paused);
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

    inputs.clear();
    [view touchesBegan:touches withEvent:nil];
    delay = 500;
    [view drawFrame:link];
    NSTimer *timer = [controller valueForKey:@"timer"];
    assert(timer.valid);
    [controller suspend:nil];
    [view touchesCancelled:touches withEvent:nil];
    [view touchesEnded:touches withEvent:nil];
    assert(inputs.size() == 2 && inputs[1].kind == EBGPU_CANCEL);
    assert(!timer.valid && ![controller valueForKey:@"link"]);
}

int main() {
    @autoreleasepool {
        EBGPUViewController *controller = [EBGPUViewController new];
        EBGPUSurface *view = (EBGPUSurface *)controller.view.subviews.firstObject;
        assert([view isKindOfClass:EBGPUSurface.class]);
        CADisplayLink *link = testFrames(controller, view);
        testTouches(controller, view, link);
        [controller resume:nil];
        link = [controller valueForKey:@"link"];
        delay = -1;
        mode = 2;
        [view drawFrame:link];
        assert(view.isSecureTextEntry && view.canBecomeFirstResponder);
        mode = 3;
        [controller wake];
        [view drawFrame:link];
        assert(!view.isSecureTextEntry && view.keyboardType == UIKeyboardTypeEmailAddress);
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

        delay = -2;
        [view drawFrame:link];
        assert(view.hidden && controller.rendererBackend == 0 && ![controller valueForKey:@"link"]);
    }
    assert(destroyed);
    puts("Spark UIKit frame scheduling, scaling, gestures and text input passed");
}
