#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include "indexed.h"
#include "scene_input.h"
#include "applications.mm"
#include "managed_updates_macos.h"
#include "pointer_passthrough.h"
#include "ray/metal.mm"

// Cookie and website-data APIs pump the main run loop while awaiting
// WebKit. A dispatch_main callback would prevent that nested run loop
// from servicing WebKit's own main-queue completions.
extern "C" void sparkScheduleSession(void (*callback)(void *)) {
    NSTimer *timer = [NSTimer timerWithTimeInterval:0 repeats:NO block:^(NSTimer *) {
        callback(nullptr);
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSDefaultRunLoopMode];
}

#include "component_metal.h"

static unsigned uiFrames;

#include "scene_metal.h"

using Pointer = void (*)(void *, uint32_t, double, double, double, double, uint32_t);
using Frame = void (*)(void *, double);
using SetHandlers = void (*)(void *, void *, Pointer, SceneKey, void *, Frame);
using Metrics = void (*)(void *, double *, double *, double *);
static Metrics metrics;
static void (*requestFrame)(void *);
static MetalScene scenes[sceneSlots];
static MetalScene &metalScene() { return scenes[currentSlot]; }
#include "fullscreen.mm"
static void freeGPUResource(unsigned slot) {
    for (auto &window : scenes) window.resources[slot] = nil;
}

extern "C" bool thunderFrame(unsigned,float,float,float,float,int32_t);

// Copy the shader's triangle output entirely on-device. Snapshot at submit
// so the next dispatch (or dispose) can't race an in-flight scene draw.
extern "C" int thunderRayPresent(ThunderRayScene *s, uint32_t count) {
    if (!s || currentSlot >= sceneSlots || !count || count > 98304 || count%3 ||
        count*28 > s->storage.length) return 0;
    auto &state = metalScene();
    if (state.sceneBitmap || state.layer.device != s->device) return 0;
    auto output = [s->device newBufferWithLength:count*28 options:MTLResourceStorageModePrivate];
    auto cmd = [s->queue commandBuffer];
    if (!output || !cmd) return 0;
    auto blit = [cmd blitCommandEncoder];
    if (!blit) return 0;
    [blit copyFromBuffer:s->storage sourceOffset:0 toBuffer:output destinationOffset:0 size:count*28];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) return 0;
    state.vertices = output;
    state.count = count;
    return 1;
}

extern "C" bool thunderUpload(const void *data, uint32_t n) {
    auto &state = metalScene();
    if (state.sceneBitmap) {
        state.cpuVertices = [NSData dataWithBytes:data length:n*28];
        state.count = n;
        return state.cpuVertices != nil;
    }
    state.count = n;
    state.vertices = n ? [state.layer.device newBufferWithBytes:data length:n*28 options:MTLResourceStorageModeShared] : nil;
    return !n || state.vertices;
}

extern "C" bool thunderOverlayEnabled();
extern "C" bool thunderSceneBlur(unsigned slot) {
    if (slot >= sceneSlots) return false;
    SceneScope scope(slot);
    auto &state = metalScene();
    return releaseSceneControls(state.dragging, state.dx, state.dy);
}
// macOS has a separate Metal scene underneath the root UI. Requesting
// the UI view alone does not wake its display link.
extern "C" bool thunderOverlayRequestFrame(unsigned slot) {
    if (slot >= sceneSlots || !sceneViews[slot] || !requestFrame ||
        !thunderOverlayEnabled() || scenes[slot].sceneBitmap) return false;
    requestFrame(sceneViews[slot]);
    return true;
}
static void pointer(void *view, uint32_t kind, double x, double y, double button, double scroll, uint32_t mods) {
    SceneScope scope(view ? slotForView(view) : currentSlot);
    if (currentSlot >= sceneSlots) return;
    if (kind == 3) sceneInput().wheel -= scroll;
    if ((kind == 1 || kind == 2) && button == 1) sceneInput().secondary = kind == 1;
    auto &state = metalScene();
    if (kind == 1 && button == 0) {
        if (view && !thunderOverlayEnabled()) sceneInput().press(x, y, mods);
        state.dragging = true;
    } else if (kind == 0 && state.dragging) { state.dx += x-state.x0; state.dy += y-state.lastY; }
    else if (kind == 2) state.dragging = false;
    state.x0 = x;
    state.lastY = y;
    sceneInput().x = x;
    sceneInput().y = y;
    sceneInput().moved = true;
    if (sceneInput().waiting) thunderOverlayRequestFrame(currentSlot);
}

static uint32_t keyInput(void *view, uint32_t code, uint32_t mods, uint32_t down, uint32_t repeat,
                         const char *chars, const char *key) {
    if (view && !thunderOverlayEnabled())
        return sceneKey(view, code, mods, down, repeat, chars, key);
    SceneScope scope(view ? slotForView(view) : currentSlot);
    const auto handled = sceneKey(nullptr, code, mods, down, repeat, chars, key);
    if (handled && sceneInput().waiting) thunderOverlayRequestFrame(currentSlot);
    return handled;
}
extern "C" void thunderOverlayPointer(unsigned slot,uint32_t kind,double x,double y,double button,double scroll) {
    SceneScope scope(slot);
    pointer(nullptr,kind,x,y,button,scroll,0);
}
extern "C" bool thunderOverlayKey(unsigned slot,uint32_t code,uint32_t mods,uint32_t down,const char *key) {
    SceneScope scope(slot);
    return keyInput(nullptr,code,mods,down,0,"",key);
}
@protocol SparkHostView
@property (readonly) NSView *nsView;
@end

static void stackOverlay(void *);

static void draw(void *view, double time) {
    SceneScope scope(slotForView(view));
    if (currentSlot >= sceneSlots) return;
    // Keep the independent UI responsive when the scene needs a shader
    // backend. Sending unsupported passes would mark the whole guest failed.
    auto &state = metalScene();
    if (state.sceneBitmap && thunderOverlayEnabled()) {
        fprintf(stderr, "Thunder programmable passes require Metal. GPU UI remains available.\n");
        return;
    }
    double w,h,scale;
    metrics(view,&w,&h,&scale);
    if (w < 1 || h < 1) return;
    // GPU surfaces follow the cursor even beyond the view bounds.
    if ([state.layer.delegate isKindOfClass:NSView.class]) {
        NSView *surface = (NSView *)state.layer.delegate;
        // A synchronous resize can run before the pending unhide. The
        // presenter requests another callback when the pane is shown.
        if (sceneInput().waiting && [surface isHiddenOrHasHiddenAncestor]) return;
        NSWindow *window = surface.window;
        if (window) {
            NSPoint p = [surface convertPoint:window.mouseLocationOutsideOfEventStream fromView:nil];
            sceneInput().x = p.x;
            sceneInput().y = surface.isFlipped ? p.y : h - p.y;
            sceneInput().moved = true;
        }
    }
    sceneInput().width = w;
    sceneInput().height = h;
    const double ratio = fmin(scale,fmin(2.,2048./fmax(w,h)));
    sceneInput().pixelWidth = round(w*ratio);
    sceneInput().pixelHeight = round(h*ratio);
    full::contexts[currentSlot].begin(sceneInput().pixelWidth,sceneInput().pixelHeight);
    FrameScope frameScope;
    bool ok;
    {
        OverlayTick tick(thunderOverlayEnabled());
        ok = thunderFrame(currentSlot,fmin(.05,fmax(0.,time-state.lastTick)),w/h,state.dx,state.dy,
                          sceneInput().sampleButton(state.dragging));
    }
    sceneInput().wheel=0;
    if (!ok) {
        full::contexts[currentSlot].clearFrame();
        fprintf(stderr,"Thunder frame failed\n");
        return;
    }
    sceneInput().clearPresses();
    state.dx = state.dy = 0;
    state.lastTick = time;
    CGSize pixels = CGSizeMake(round(w*scale),round(h*scale));
    if (thunderOverlayEnabled()) {
        if (full::contexts[currentSlot].presented && !state.frames++) fprintf(stderr,"Thunder Metal fullscreen %dx%d\n",full::contexts[currentSlot].width,full::contexts[currentSlot].height);
        if (sceneInput().waiting) full::contexts[currentSlot].clearFrame();
        else requestFrame(view);
        return;
    }
    if (state.sceneBitmap) {
        bool drawn = retainedScene().active ? retainedScene().render(state.scene, pixels.width, pixels.height) :
            state.scene.render(pixels.width, pixels.height, (const float *)state.cpuVertices.bytes, state.count);
        if (drawn && presentBitmap(state.sceneBitmap, pixels.width, pixels.height, state.scene.rgba) &&
            (retainedScene().active || state.count)) {
            if (!state.frames) fprintf(stderr, "Thunder CPU scene\n");
            state.frames++;
        }
        requestFrame(view);
        return;
    }
    presentMetalScene(state, pixels);
    requestFrame(view);
}

static void releaseScene(void *view) {
    SceneScope scope(slotForView(view));
    if (currentSlot >= sceneSlots) return;
    sceneViews[currentSlot] = nullptr;
    full::contexts[currentSlot].close();
    auto &state = metalScene();
    [state.sceneBitmap removeFromSuperlayer];
    state.scene.close();
    sceneInput() = {};
    retainedScene().close();
    metalScene() = {};
}

extern "C" bool hopThunder(void *view, void *handle, unsigned slot) {
    SceneScope scope(slot);
    if (sceneViews[slot]) releaseScene(sceneViews[slot]);
    auto handlers = (SetHandlers)dlsym(RTLD_DEFAULT,"wgpuViewSetUIHandlers");
    metrics = (Metrics)dlsym(RTLD_DEFAULT,"wgpuViewGetMetrics");
    requestFrame = (void (*)(void *))dlsym(RTLD_DEFAULT,"wgpuViewRequestFrame");
    if (!handlers || !metrics || !requestFrame) return false;
    auto &state = metalScene();
    state.layer = (__bridge CAMetalLayer *)handle;
    auto destroy = (void (*)(void *, void *, void (*)(void *)))dlsym(RTLD_DEFAULT, "wgpuViewSetUIDestroyHandler");
    if (!state.layer || !destroy) return false;
    state.layer.opaque = NO;
    if (thunderOverlayEnabled()) stackOverlay(view);
    full::contexts[currentSlot].profile = getenv("SPARK_PROFILE_PASSES") != nullptr;
    if (forceSoftware() || !state.layer.device || !initMetalScene(state, &full::contexts[currentSlot].triangle))
        state.sceneBitmap = bitmapLayer(state.layer);
    sceneViews[slot] = view;
    destroy(view,view,releaseScene);
    handlers(view,view,pointer,keyInput,nullptr,draw);
    requestFrame(view);
    return true;
}

extern "C" bool hopThunderReady() { return uiFrames && metalScene().frames > 1; }

extern "C" bool hopThunderTest() {
    pointer(nullptr,1,40,40,0,0,0);
    pointer(nullptr,0,75,60,0,0,0);
    pointer(nullptr,2,75,60,0,0,0);
    auto &state = metalScene();
    fprintf(stderr, "Thunder presented %u UI frames, %u scene frames\n", uiFrames, state.frames);
    return hopThunderReady() && state.dx > 0 && !state.dragging;
}

#include "presenter.mm"

static void stackOverlay(void *view) {
    NSView *sceneView = [(__bridge id<SparkHostView>)view nsView];
    NSView *root = metalScene().rootUI;
    if (!root.superview || root.superview != sceneView.superview) return;
    [root.superview addSubview:root positioned:NSWindowAbove relativeTo:sceneView];
    auto uiLayer = uiSurfaces[currentSlot].uiLayer;
    uiLayer.zPosition=1;
    uiLayer.opaque=NO;
    [root.window makeFirstResponder:root];
}
