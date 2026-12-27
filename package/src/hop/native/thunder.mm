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

static NSString *const shader = @R"metal(
#include <metal_stdlib>
using namespace metal;
struct Vertex { packed_float4 position; packed_float3 color; };
struct Output { float4 position [[position]]; float3 color; };
vertex Output projectVertex(uint id [[vertex_id]], device const Vertex *v [[buffer(0)]]) {
    return { float4(v[id].position), float3(v[id].color) };
}
fragment float4 shade(Output v [[stage_in]]) { return float4(v.color,1); }

struct MeshVertex { packed_float3 p, rgb, normal; packed_float2 uv; };
struct Draw {
    float4x4 mvp;
    float4 n0, n1, n2, dir, ambient, light, tint, flags;
};
struct Lit {
    float4 position [[position]];
    float3 rgb;
    float2 uv;
    float2 size [[flat]];
    float alpha [[flat]];
};
vertex Lit meshVertex(uint id [[vertex_id]], device const MeshVertex *mesh [[buffer(0)]],
                      device const Draw *draws [[buffer(1)]], uint instance [[instance_id]]) {
    const auto d = draws[instance];
    auto v = mesh[id];
    auto normal = float3x3(d.n0.xyz, d.n1.xyz, d.n2.xyz) * float3(v.normal);
    normal *= rsqrt(max(1.e-12f,dot(normal,normal)));
    float diffuse = max(0.f,dot(normal,d.dir.xyz));
    auto color = d.n0.w != 0 ? normal*.5f+.5f :
        float3(v.rgb) * d.tint.xyz * (d.ambient.xyz + diffuse * d.light.xyz);
    return { d.mvp * float4(float3(v.p),1), color, float2(v.uv), float2(d.light.w,d.tint.w), d.ambient.w != 0 ? d.dir.w : -1.f };
}
fragment float4 meshPixel(Lit v [[stage_in]], device const uchar4 *pixels [[buffer(0)]]) {
    uint2 xy = min(uint2(saturate(v.uv)*v.size), uint2(v.size)-1);
    float4 tex = float4(pixels[xy.y*uint(v.size.x)+xy.x])/255.f;
    float alpha = v.alpha < 0 ? 1 : tex.w * v.alpha;
    return float4(v.rgb * tex.xyz * alpha, alpha);
}
vertex float4 fullscreenVertex(uint i [[vertex_id]]) {
    return float4(i==1 ? 3.0 : -1.0, i==2 ? 3.0 : -1.0,0,1);
}
)metal";

using Pointer = void (*)(void *, uint32_t, double, double, double, double, uint32_t);
using Frame = void (*)(void *, double);
using SetHandlers = void (*)(void *, void *, Pointer, SceneKey, void *, Frame);
using Metrics = void (*)(void *, double *, double *, double *);
static Metrics metrics;
static void (*requestFrame)(void *);
struct MetalScene {
    CALayer *sceneBitmap;
    SoftwareScene scene;
    NSData *cpuVertices;
    CAMetalLayer *layer;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline, indexedPipeline, transparentPipeline;
    id<MTLDepthStencilState> depthState, transparentDepth;
    id<MTLBuffer> resources[maxResources + 1];
    id<MTLTexture> depth;
    id<MTLBuffer> vertices;
    uint32_t count;
    double x0, lastY, dx, dy, lastTick;
    bool dragging;
    unsigned frames;
    __weak NSView *rootUI;
};
static MetalScene scenes[sceneSlots];
static MetalScene &metalScene() { return scenes[currentSlot]; }
#include "fullscreen.mm"
static void freeGPUResource(unsigned slot) {
    for (auto &window : scenes) window.resources[slot] = nil;
}

static id<MTLBuffer> bufferFor(unsigned slot) {
    auto &state = metalScene();
    if (!state.resources[slot]) {
        const Resource &r = RetainedScene::slots[slot];
        const uint32_t white = 0xffffffff;
        state.resources[slot] = [state.layer.device newBufferWithBytes:slot ? r.data : &white
            length:slot ? r.size() : 4 options:MTLResourceStorageModeShared];
    }
    return state.resources[slot];
}

static bool drawIndexed(id<MTLRenderCommandEncoder> enc) {
    if (!retainedScene().count) return true;
    auto &state = metalScene();
    auto draws = [state.layer.device newBufferWithBytes:retainedScene().draws length:retainedScene().count*sizeof(DrawRecord)
        options:MTLResourceStorageModeShared];
    if (!draws) return false;
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    for (unsigned i = 0; i < retainedScene().count;) {
        const DrawRecord &d = retainedScene().draws[i];
        const Resource &geometry = RetainedScene::slots[d.geometry()];
        id<MTLBuffer> mesh = bufferFor(d.geometry()), pixels = bufferFor(d.texture());
        if (!mesh || !pixels) return false;
        [enc setRenderPipelineState:d.transparent() ? state.transparentPipeline : state.indexedPipeline];
        [enc setDepthStencilState:d.transparent() ? state.transparentDepth : state.depthState];
        [enc setCullMode:d.value[46] ? MTLCullModeNone : MTLCullModeBack];
        [enc setVertexBuffer:mesh offset:0 atIndex:0];
        [enc setVertexBuffer:draws offset:i*sizeof(d) atIndex:1];
        unsigned instances = retainedScene().instances(i);
        [enc setFragmentBuffer:pixels offset:0 atIndex:0];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:geometry.indexCount
            indexType:MTLIndexTypeUInt32 indexBuffer:mesh indexBufferOffset:geometry.bytes instanceCount:instances];
        i += instances;
    }
    return true;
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
static void pointer(void *view, uint32_t kind, double x, double y, double button, double scroll, uint32_t) {
    SceneScope scope(view ? slotForView(view) : currentSlot);
    if (currentSlot >= sceneSlots) return;
    if (kind == 3) sceneInput().wheel -= scroll;
    if ((kind == 1 || kind == 2) && button == 1) sceneInput().secondary = kind == 1;
    auto &state = metalScene();
    if (kind == 1 && button == 0) {
        if (view && !thunderOverlayEnabled()) sceneInput().press(x, y);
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
    sceneInput().reducedMotion = thunderOverlayEnabled() && NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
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
    if (!state.depth || !CGSizeEqualToSize(pixels,state.layer.drawableSize) ||
        state.depth.width != pixels.width || state.depth.height != pixels.height) {
        state.layer.drawableSize = pixels;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
            width:pixels.width height:pixels.height mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageRenderTarget;
        state.depth = [state.layer.device newTextureWithDescriptor:desc];
    }
    id<CAMetalDrawable> drawable = [state.layer nextDrawable];
    if (drawable && state.depth) {
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        const float *bg = retainedScene().clear;
        pass.colorAttachments[0].clearColor = retainedScene().active ?
            MTLClearColorMake(bg[0], bg[1], bg[2], bg[3]) : MTLClearColorMake(0,0,0,0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.depthAttachment.texture = state.depth;
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = 1;
        auto cmd = [state.queue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:state.pipeline];
        [enc setDepthStencilState:state.depthState];
        if (retainedScene().active) {
            if (drawIndexed(enc)) state.frames++;
        } else if (state.vertices && state.count) {
            [enc setVertexBuffer:state.vertices offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:state.count];
            state.frames++;
        }
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
    }
    requestFrame(view);
}

static bool initMetalScene() {
    auto &state = metalScene();
    state.layer.presentsWithTransaction = NO;
    state.layer.allowsNextDrawableTimeout = YES;
    id<MTLDevice> device = state.layer.device;
    state.queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:shader options:nil error:&error];
    if (!lib) { NSLog(@"Thunder shader: %@",error); return false; }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    full::contexts[currentSlot].triangle=[lib newFunctionWithName:@"fullscreenVertex"];
    desc.vertexFunction = [lib newFunctionWithName:@"projectVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"shade"];
    desc.colorAttachments[0].pixelFormat = state.layer.pixelFormat;
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    state.pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    desc.vertexFunction = [lib newFunctionWithName:@"meshVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"meshPixel"];
    state.indexedPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    auto color = desc.colorAttachments[0];
    color.blendingEnabled = YES;
    color.destinationRGBBlendFactor = color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    state.transparentPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!state.transparentPipeline || !state.indexedPipeline || !state.pipeline || !state.queue) { NSLog(@"Thunder pipeline: %@",error); return false; }
    auto depthDesc = [MTLDepthStencilDescriptor new];
    depthDesc.depthWriteEnabled = YES;
    depthDesc.depthCompareFunction = MTLCompareFunctionLess;
    state.depthState = [device newDepthStencilStateWithDescriptor:depthDesc];
    depthDesc.depthWriteEnabled = NO;
    state.transparentDepth = [device newDepthStencilStateWithDescriptor:depthDesc];
    return state.depthState && state.transparentDepth;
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
    if (forceSoftware() || !state.layer.device || !initMetalScene())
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
