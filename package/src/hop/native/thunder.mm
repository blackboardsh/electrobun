#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include "indexed.h"
#include "scene_input.h"
#include "applications.mm"

// Cookie and website-data APIs pump the main run loop while awaiting
// WebKit. A dispatch_main callback would prevent that nested run loop
// from servicing WebKit's own main-queue completions.
extern "C" void sparkScheduleSession(void (*callback)(void *)) {
    NSTimer *timer = [NSTimer timerWithTimeInterval:0 repeats:NO block:^(NSTimer *) {
        callback(nullptr);
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSDefaultRunLoopMode];
}

static CALayer *bitmapLayer(CAMetalLayer *parent) {
    CALayer *bitmap = [CALayer layer];
    bitmap.frame = parent.bounds;
    bitmap.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [parent addSublayer:bitmap];
    return bitmap;
}

static bool presentBitmap(CALayer *bitmap, unsigned w, unsigned h, const void *rgba) {
    // Core Animation can retain the frame beyond the lifetime of the Zig image.
    auto data = CFDataCreate(nullptr, (const UInt8 *)rgba, size_t(w)*h*4);
    if (!data) return false;
    auto provider = CGDataProviderCreateWithCFData(data);
    CFRelease(data);
    if (!provider) return false;
    auto space = CGColorSpaceCreateDeviceRGB();
    auto image = CGImageCreate(w, h, 8, 32, w*4, space,
        kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaPremultipliedLast,
        provider, nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    if (!image) return false;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    bitmap.contents = (__bridge id)image;
    [CATransaction commit];
    CGImageRelease(image);
    return true;
}

static CALayer *sceneBitmap;
static SoftwareScene scene;
static NSData *cpuVertices;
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
static CAMetalLayer *layer;

static id<MTLCommandQueue> queue;
#include "fullscreen.mm"
static id<MTLRenderPipelineState> pipeline, indexedPipeline, transparentPipeline;
static id<MTLDepthStencilState> depthState, transparentDepth;
static id<MTLBuffer> resources[maxResources + 1];

static void freeGPUResource(unsigned slot) { resources[slot] = nil; }

static id<MTLBuffer> bufferFor(unsigned slot) {
    if (!resources[slot]) {
        const Resource &r = retained.slots[slot];
        const uint32_t white = 0xffffffff;
        resources[slot] = [layer.device newBufferWithBytes:slot ? r.data : &white
            length:slot ? r.size() : 4 options:MTLResourceStorageModeShared];
    }
    return resources[slot];
}

static bool drawIndexed(id<MTLRenderCommandEncoder> enc) {
    if (!retained.count) return true;
    auto draws = [layer.device newBufferWithBytes:retained.draws length:retained.count*sizeof(DrawRecord)
        options:MTLResourceStorageModeShared];
    if (!draws) return false;
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    for (unsigned i = 0; i < retained.count;) {
        const DrawRecord &d = retained.draws[i];
        const Resource &geometry = retained.slots[d.geometry()];
        id<MTLBuffer> mesh = bufferFor(d.geometry()), pixels = bufferFor(d.texture());
        if (!mesh || !pixels) return false;
        [enc setRenderPipelineState:d.transparent() ? transparentPipeline : indexedPipeline];
        [enc setDepthStencilState:d.transparent() ? transparentDepth : depthState];
        [enc setCullMode:d.value[46] ? MTLCullModeNone : MTLCullModeBack];
        [enc setVertexBuffer:mesh offset:0 atIndex:0];
        [enc setVertexBuffer:draws offset:i*sizeof(d) atIndex:1];
        unsigned instances = retained.instances(i);
        [enc setFragmentBuffer:pixels offset:0 atIndex:0];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:geometry.indexCount
            indexType:MTLIndexTypeUInt32 indexBuffer:mesh indexBufferOffset:geometry.bytes instanceCount:instances];
        i += instances;
    }
    return true;
}

static id<MTLTexture> depth;
static id<MTLBuffer> vertices;
static uint32_t count;
static double x0, lastY, dx, dy, lastTick;
static bool dragging;
static unsigned frames;
extern "C" bool thunderFrame(float,float,float,float,int32_t);

extern "C" bool thunderUpload(const void *data, uint32_t n) {
    if (sceneBitmap) {
        cpuVertices = [NSData dataWithBytes:data length:n*28];
        count = n;
        return cpuVertices != nil;
    }
    count = n;
    vertices = n ? [layer.device newBufferWithBytes:data length:n*28 options:MTLResourceStorageModeShared] : nil;
    return !n || vertices;
}

static void pointer(void *, uint32_t kind, double x, double y, double button, double scroll, uint32_t) {
    if (kind == 3) sceneInput.wheel -= scroll;
    if ((kind == 1 || kind == 2) && button == 1) sceneInput.secondary = kind == 1;
    if (kind == 1 && button == 0) dragging = true;
    else if (kind == 0 && dragging) { dx += x-x0; dy += y-lastY; }
    else if (kind == 2) dragging = false;
    x0 = x;
    lastY = y;
    sceneInput.x = x;
    sceneInput.y = y;
    sceneInput.moved = true;
}

extern "C" bool thunderOverlayEnabled();
extern "C" void thunderOverlayPointer(uint32_t kind,double x,double y,double button,double scroll) {
    pointer(nullptr,kind,x,y,button,scroll,0);
}
extern "C" bool thunderOverlayKey(uint32_t code,uint32_t mods,uint32_t down,const char *key) {
    return sceneKey(nullptr,code,mods,down,0,"",key);
}
@protocol SparkHostView
@property (readonly) NSView *nsView;
@end
static __weak NSView *rootUI;
static void stackOverlay(void *);

static void draw(void *view, double time) {
    // Keep the independent UI responsive when the scene needs a shader
    // backend. Sending unsupported passes would mark the whole guest failed.
    if (sceneBitmap && thunderOverlayEnabled()) {
        fprintf(stderr, "Thunder programmable passes require Metal. GPU UI remains available.\n");
        return;
    }
    double w,h,scale;
    metrics(view,&w,&h,&scale);
    if (w < 1 || h < 1) return;
    // GPU surfaces follow the cursor even beyond the view bounds.
    if ([layer.delegate isKindOfClass:NSView.class]) {
        NSView *surface = (NSView *)layer.delegate;
        NSWindow *window = surface.window;
        if (window) {
            NSPoint p = [surface convertPoint:window.mouseLocationOutsideOfEventStream fromView:nil];
            sceneInput.x = p.x;
            sceneInput.y = surface.isFlipped ? p.y : h - p.y;
            sceneInput.moved = true;
        }
    }
    sceneInput.width = w;
    sceneInput.height = h;
    sceneInput.reducedMotion = thunderOverlayEnabled() && NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    const double ratio = fmin(scale,fmin(2.,2048./fmax(w,h)));
    sceneInput.pixelWidth = round(w*ratio);
    sceneInput.pixelHeight = round(h*ratio);
    full::ctx.begin(sceneInput.pixelWidth,sceneInput.pixelHeight);
    FrameScope frameScope;
    bool ok = thunderFrame(fmin(.05,fmax(0.,time-lastTick)),w/h,dx,dy,dragging);
    sceneInput.wheel=0;
    if (!ok) { fprintf(stderr,"Thunder frame failed\n");return; }
    dx = dy = 0;
    lastTick = time;
    CGSize pixels = CGSizeMake(round(w*scale),round(h*scale));
    if (thunderOverlayEnabled()) {
        if (full::ctx.presented && !frames++) fprintf(stderr,"Thunder Metal fullscreen %dx%d\n",full::ctx.width,full::ctx.height);
        requestFrame(view);
        return;
    }
    if (sceneBitmap) {
        bool drawn = retained.active ? retained.render(scene, pixels.width, pixels.height) :
            scene.render(pixels.width, pixels.height, (const float *)cpuVertices.bytes, count);
        if (drawn && presentBitmap(sceneBitmap, pixels.width, pixels.height, scene.rgba) &&
            (retained.active || count)) {
            if (!frames) fprintf(stderr, "Thunder CPU scene\n");
            frames++;
        }
        requestFrame(view);
        return;
    }
    if (!depth || !CGSizeEqualToSize(pixels,layer.drawableSize) ||
        depth.width != pixels.width || depth.height != pixels.height) {
        layer.drawableSize = pixels;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
            width:pixels.width height:pixels.height mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageRenderTarget;
        depth = [layer.device newTextureWithDescriptor:desc];
    }
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (drawable && depth) {
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        const float *bg = retained.clear;
        pass.colorAttachments[0].clearColor = retained.active ?
            MTLClearColorMake(bg[0], bg[1], bg[2], bg[3]) : MTLClearColorMake(0,0,0,0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.depthAttachment.texture = depth;
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = 1;
        auto cmd = [queue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:pipeline];
        [enc setDepthStencilState:depthState];
        if (retained.active) {
            if (drawIndexed(enc)) frames++;
        } else if (vertices && count) {
            [enc setVertexBuffer:vertices offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:count];
            frames++;
        }
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
    }
    requestFrame(view);
}

static bool initMetalScene() {
    layer.presentsWithTransaction = NO;
    layer.allowsNextDrawableTimeout = YES;
    id<MTLDevice> device = layer.device;
    queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:shader options:nil error:&error];
    if (!lib) { NSLog(@"Thunder shader: %@",error); return false; }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    full::ctx.triangle=[lib newFunctionWithName:@"fullscreenVertex"];
    desc.vertexFunction = [lib newFunctionWithName:@"projectVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"shade"];
    desc.colorAttachments[0].pixelFormat = layer.pixelFormat;
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    desc.vertexFunction = [lib newFunctionWithName:@"meshVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"meshPixel"];
    indexedPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    auto color = desc.colorAttachments[0];
    color.blendingEnabled = YES;
    color.destinationRGBBlendFactor = color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    transparentPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!transparentPipeline || !indexedPipeline || !pipeline || !queue) { NSLog(@"Thunder pipeline: %@",error); return false; }
    auto state = [MTLDepthStencilDescriptor new];
    state.depthWriteEnabled = YES;
    state.depthCompareFunction = MTLCompareFunctionLess;
    depthState = [device newDepthStencilStateWithDescriptor:state];
    state.depthWriteEnabled = NO;
    transparentDepth = [device newDepthStencilStateWithDescriptor:state];
    return depthState && transparentDepth;
}

static void releaseScene(void *) {
    full::ctx.close();
    [sceneBitmap removeFromSuperlayer];
    sceneBitmap = nil;
    cpuVertices = nil;
    scene.close();
    sceneInput = {};
    retained.close();
    resources[0] = nil;
    indexedPipeline = nil;
    transparentPipeline = nil;
    transparentDepth = nil;
    layer = nil;
    vertices = nil;
    depth = nil;
    depthState = nil;
    pipeline = nil;
    queue = nil;
    count = frames = 0;
}

extern "C" bool hopThunder(void *view, void *handle) {
    auto handlers = (SetHandlers)dlsym(RTLD_DEFAULT,"wgpuViewSetUIHandlers");
    metrics = (Metrics)dlsym(RTLD_DEFAULT,"wgpuViewGetMetrics");
    requestFrame = (void (*)(void *))dlsym(RTLD_DEFAULT,"wgpuViewRequestFrame");
    if (!handlers || !metrics || !requestFrame) return false;
    layer = (__bridge CAMetalLayer *)handle;
    auto destroy = (void (*)(void *, void *, void (*)(void *)))dlsym(RTLD_DEFAULT, "wgpuViewSetUIDestroyHandler");
    if (!layer || !destroy) return false;
    layer.opaque = NO;
    if (thunderOverlayEnabled()) stackOverlay(view);
    full::ctx.profile = getenv("SPARK_PROFILE_PASSES") != nullptr;
    if (forceSoftware() || !layer.device || !initMetalScene())
        sceneBitmap = bitmapLayer(layer);
    destroy(view,view,releaseScene);
    handlers(view,view,pointer,sceneKey,nullptr,draw);
    requestFrame(view);
    return true;
}

extern "C" bool hopThunderReady() { return uiFrames && frames > 1; }

extern "C" bool hopThunderTest() {
    pointer(nullptr,1,40,40,0,0,0);
    pointer(nullptr,0,75,60,0,0,0);
    pointer(nullptr,2,75,60,0,0,0);
    fprintf(stderr, "Thunder presented %u UI frames, %u scene frames\n", uiFrames, frames);
    return hopThunderReady() && dx > 0 && !dragging;
}

#include "presenter.mm"

static void stackOverlay(void *view) {
    NSView *sceneView = [(__bridge id<SparkHostView>)view nsView];
    NSView *root = rootUI;
    if (!root.superview || root.superview != sceneView.superview) return;
    [root.superview addSubview:root positioned:NSWindowAbove relativeTo:sceneView];
    auto uiLayer = uiSurfaces[0].uiLayer;
    uiLayer.zPosition=1;
    uiLayer.opaque=NO;
    [root.window makeFirstResponder:root];
}
