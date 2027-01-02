// AppKit host for standalone Spark scenes. All callbacks run on the main
// run loop, including tray actions, so guest execution stays serialized.
#import <Cocoa/Cocoa.h>
#include "platform.h"
#include "../scene_metal.h"
#include "../component_metal.h"
#include "../applications.mm"

static MetalScene scene;

static void freeGPUResource(unsigned slot) {
    scene.resources[slot] = nil;
}

static NSWindow *appWindow;
static NSStatusItem *tray;

static void stopLoop() {
    [NSApp stop:nil];
    // stop: from a timer won't return from run until the next event.
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
        location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
        context:nil subtype:0 data1:0 data2:0] atStart:YES];
}

static void showWindow() {
    if (appWindow.miniaturized) [appWindow deminiaturize:nil];
    if (compact::window.passthrough || compact::smoke) {
        [appWindow orderFrontRegardless];
    } else {
        [appWindow makeKeyAndOrderFront:nil];
        [NSApp activate];
    }
}

@interface SparkCompactWindow : NSWindow
@end
@implementation SparkCompactWindow
- (BOOL)canBecomeKeyWindow { return !compact::window.passthrough; }
@end

static unsigned modifiers(NSEvent *event) {
    NSEventModifierFlags flags = event.modifierFlags;
    return ((flags & NSEventModifierFlagShift) ? 1 : 0) |
           ((flags & NSEventModifierFlagControl) ? 2 : 0) |
           ((flags & NSEventModifierFlagOption) ? 4 : 0) |
           ((flags & NSEventModifierFlagCommand) ? 8 : 0);
}

static void updatePosition(NSView *view, NSPoint position) {
    NSPoint p = [view convertPoint:position fromView:nil];
    compact::input.x = p.x;
    compact::input.y = view.bounds.size.height - p.y;
    compact::input.moved = true;
}

@interface SparkCompactView : NSView
@end
@implementation SparkCompactView
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent *)e {
    if (modifiers(e) & 14) { [super keyDown:e]; return; }
    compact::key(e.keyCode, nullptr, modifiers(e), true, e.isARepeat);
}
- (void)keyUp:(NSEvent *)e { compact::key(e.keyCode, nullptr, modifiers(e), false, false); }
- (void)flagsChanged:(NSEvent *)e {
    if (e.keyCode == 56 || e.keyCode == 60)
        compact::key(e.keyCode, nullptr, modifiers(e), modifiers(e) & 1, false);
}
- (void)mouseDown:(NSEvent *)e {
    [self.window makeFirstResponder:self];
    updatePosition(self, e.locationInWindow);
    auto &input = compact::input;
    input.down = input.clicked = true;
    input.pressX = input.x;
    input.pressY = input.y;
    input.pressShift = (modifiers(e) & 1) != 0;
}
- (void)mouseDragged:(NSEvent *)e {
    if (compact::input.down) {
        compact::input.dx += e.deltaX;
        compact::input.dy += e.deltaY;
    }
}
- (void)mouseUp:(NSEvent *)e { compact::input.down = false; }
- (void)rightMouseDown:(NSEvent *)e { compact::input.secondary = true; }
- (void)rightMouseUp:(NSEvent *)e { compact::input.secondary = false; }
- (void)scrollWheel:(NSEvent *)e {
    compact::input.wheel -= e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1.0 : 10.0);
}
@end

@interface SparkCompactActions : NSObject <NSWindowDelegate>
@end

@implementation SparkCompactActions
- (void)windowDidResignKey:(NSNotification *)note {
    auto &i = compact::input;
    i.keys = i.pressed = 0;
    i.down = i.clicked = i.secondary = i.pressShift = false;
    i.dx = i.dy = i.wheel = 0;
}
- (void)windowWillClose:(NSNotification *)note { stopLoop(); }
- (void)activateItem:(NSMenuItem *)sender { compact::activate((unsigned)sender.tag); }
- (void)show:(id)sender { showWindow(); }
- (void)quit:(id)sender { stopLoop(); }
@end

static SparkCompactActions *owner;

namespace compact {
static CGFloat desktopTop() { return NSMaxY(NSScreen.screens.firstObject.frame); }

// start() runs before window creation. Preserve the last requested origin
// rather than briefly centering an overlay that explicitly positions itself.
static bool positioned;
static NSPoint origin;
void move(int x, int y) {
    positioned = true;
    origin = NSMakePoint(x, desktopTop() - y);
    [appWindow setFrameTopLeftPoint:origin];
}

bool cursor(double xy[2]) {
    NSPoint p = NSEvent.mouseLocation;
    xy[0] = p.x;
    xy[1] = desktopTop() - p.y;
    return true;
}

unsigned displays(double *records, unsigned capacity, bool primary) {
    unsigned count = 0;
    CGFloat top = desktopTop();
    for (NSScreen *screen in NSScreen.screens) {
        if (count >= capacity) break;
        NSRect b = screen.frame, v = screen.visibleFrame;
        double record[] = {
            [screen.deviceDescription[@"NSScreenNumber"] doubleValue],
            NSMinX(b), top - NSMaxY(b), NSWidth(b), NSHeight(b),
            NSMinX(v), top - NSMaxY(v), NSWidth(v), NSHeight(v),
            screen.backingScaleFactor, double(count == 0),
        };
        memcpy(records + count * 11, record, sizeof record);
        ++count;
        if (primary) break;
    }
    return count;
}

bool reducedMotion() {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}

void refreshMenu() {
    if (!tray) return;
    NSMenu *list = [NSMenu new];
    auto append = [&](const Item &item, SEL action, NSString *key) {
        NSMenuItem *row = [list addItemWithTitle:@(item.title) action:action keyEquivalent:key];
        row.target = owner;
        if (item.checkbox && item.checked) row.state = NSControlStateValueOn;
        return row;
    };
    // A guest can relabel Show or Quit. These actions always stay native.
    Item show = {menu.show}, quit = {"Quit"};
    for (unsigned i = 0; i < menu.count; ++i) {
        const Item &item = menu.items[i];
        if (!strcmp(item.action, "@show")) show = item;
        if (!strcmp(item.action, "@quit")) quit = item;
    }
    append(show, @selector(show:), @"");
    for (unsigned i = 0; i < menu.count; ++i) {
        const Item &item = menu.items[i];
        if (strcmp(item.action, "@show") && strcmp(item.action, "@quit"))
            append(item, @selector(activateItem:), @"").tag = i;
    }
    [list addItem:NSMenuItem.separatorItem];
    append(quit, @selector(quit:), @"q");
    tray.menu = list;
}

static bool installTray() {
    tray = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    if (!tray.button) return false;
    NSString *path = [NSBundle.mainBundle pathForResource:@"icon" ofType:@"png"];
    NSImage *icon = path ? [[NSImage alloc] initWithContentsOfFile:path] : nil;
    if (!icon) icon = [NSImage imageWithSystemSymbolName:@"app" accessibilityDescription:appWindow.title];
    icon.size = NSMakeSize(18,18);
    tray.button.image = icon;
    tray.button.toolTip = appWindow.title;
    refreshMenu();
    return true;
}

static CGSize pixels;

void mount(void *handle, void *, Bitmap) {
    NSView *view = (__bridge NSView *)handle;
    id<MTLDevice> device = forceSoftware() ? nil : MTLCreateSystemDefaultDevice();
    if (device) {
        scene.layer = [CAMetalLayer layer];
        scene.layer.device = device;
        scene.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (!initMetalScene(scene)) scene = {};
    }
    if (!scene.layer) scene.sceneBitmap = [CALayer layer];
    view.layer = scene.layer ?: scene.sceneBitmap;
    view.layer.opaque = NO;
    view.wantsLayer = YES;
}

void resize(unsigned w, unsigned h) {
    pixels = CGSizeMake(w, h);
    input.pixelWidth = w;
    input.pixelHeight = h;
}

bool present(const void *vertices, unsigned count) {
    unsigned w = pixels.width, h = pixels.height;
    if (!w || !h || appWindow.miniaturized) return true;
    if (w > 16384 || h > 16384) return false;
    bool report = smoke && scene.frames == 0;
    if (scene.layer) {
        scene.count = count;
        if (count) {
            scene.vertices = [scene.layer.device newBufferWithBytes:vertices
                length:size_t(count) * 28 options:MTLResourceStorageModeShared];
        }
        bool unavailable = false;
        if ((!count || scene.vertices) && presentMetalScene(scene, pixels, report, &unavailable)) {
            if (report) fprintf(stderr, "Thunder Metal\n");
            return true;
        }
        // Do not permanently abandon Metal over a transient unavailable
        // drawable during resize or when another window covers this one.
        if (unavailable && !smoke) return true;
        CALayer *bitmap = bitmapLayer(scene.layer);
        scene = {};
        scene.sceneBitmap = bitmap;
    }
    const bool drawn = retainedScene().active
        ? retainedScene().render(scene.scene, w, h)
        : scene.scene.render(w, h, (const float *)vertices, count);
    if (!drawn || !presentBitmap(scene.sceneBitmap, w, h, scene.scene.rgba)) return false;
    if (report) fprintf(stderr, "Thunder CPU\n");
    ++scene.frames;
    return true;
}

void unmount() {
    scene.scene.close();
    for (unsigned i = 1; i <= maxResources; ++i)
        if (RetainedScene::slots[i].data) retainedScene().release(i);
    retainedScene().close();
    scene = {};
}

int run() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!start()) return 1;
        bool accessory = smoke || (window.passthrough && menu.show[0]);
        [NSApp setActivationPolicy:accessory ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
        if (!accessory) hopInstallDefaultMenu();
        owner = [SparkCompactActions new];
        NSWindowStyleMask style = window.transparent ? NSWindowStyleMaskBorderless :
            NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        appWindow = [[SparkCompactWindow alloc] initWithContentRect:NSMakeRect(0,0,window.width,window.height)
            styleMask:style backing:NSBackingStoreBuffered defer:NO];
        if (!appWindow) return 1;
        appWindow.releasedWhenClosed = NO;
        appWindow.delegate = owner;
        appWindow.contentView = [[SparkCompactView alloc] initWithFrame:appWindow.contentView.bounds];
        [appWindow makeFirstResponder:appWindow.contentView];
        appWindow.title = @(window.title);
        if (window.transparent) {
            appWindow.opaque = NO;
            appWindow.backgroundColor = NSColor.clearColor;
            appWindow.hasShadow = NO;
        }
        if (window.topmost) appWindow.level = NSFloatingWindowLevel;
        if (window.passthrough) {
            appWindow.ignoresMouseEvents = YES;
            appWindow.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                           NSWindowCollectionBehaviorFullScreenAuxiliary;
        }
        if (positioned) [appWindow setFrameTopLeftPoint:origin];
        else [appWindow center];
        if (menu.show[0] && !installTray()) return 1;
        mount((__bridge void *)appWindow.contentView, nullptr, nullptr);
        showWindow();

        __block double last = CACurrentMediaTime();
        NSTimer *timer = [NSTimer timerWithTimeInterval:1./60 repeats:YES block:^(NSTimer *) {
            @autoreleasepool {
                double now = CACurrentMediaTime();
                NSSize size = appWindow.contentView.bounds.size;
                if (size.width < 1 || size.height < 1) return;
                window.width = round(size.width);
                window.height = round(size.height);
                updatePosition(appWindow.contentView, appWindow.mouseLocationOutsideOfEventStream);
                CGFloat scale = appWindow.backingScaleFactor;
                resize(round(size.width * scale), round(size.height * scale));
                if (!frame(now - last)) stopLoop();
                last = now;
            }
        }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
        [NSApp run];
        [timer invalidate];
        unmount();
        if (tray) [NSStatusBar.systemStatusBar removeStatusItem:tray];
        tray = nil;
        appWindow.delegate = nil;
        [appWindow orderOut:nil];
        appWindow = nil;
        positioned = false;
        owner = nil;
        return 0;
    }
}
}
