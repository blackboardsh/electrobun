#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include "software.h"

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
)metal";

using Pointer = void (*)(void *, uint32_t, double, double, double, double, uint32_t);
using Frame = void (*)(void *, double);
using SetHandlers = void (*)(void *, void *, Pointer, void *, void *, Frame);
using Metrics = void (*)(void *, double *, double *, double *);
static Metrics metrics;
static void (*requestFrame)(void *);
static CAMetalLayer *layer;

static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> pipeline;

static id<MTLDepthStencilState> depthState;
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

static void pointer(void *, uint32_t kind, double x, double y, double button, double, uint32_t) {
    if (kind == 1 && button == 0) dragging = true;
    else if (kind == 0 && dragging) { dx += x-x0; dy += y-lastY; }
    else if (kind == 2) dragging = false;
    x0 = x;
    lastY = y;
}

static void draw(void *view, double time) {
    double w,h,scale;
    metrics(view,&w,&h,&scale);
    if (w < 1 || h < 1) return;
    if (!thunderFrame(fmin(.05,fmax(0.,time-lastTick)),w/h,dx,dy,dragging)) return;
    dx = dy = 0;
    lastTick = time;
    CGSize pixels = CGSizeMake(round(w*scale),round(h*scale));
    if (sceneBitmap) {
        if (scene.render(pixels.width, pixels.height, (const float *)cpuVertices.bytes, count) &&
            presentBitmap(sceneBitmap, pixels.width, pixels.height, scene.rgba) && count) {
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
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.depthAttachment.texture = depth;
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = 1;
        auto cmd = [queue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:pipeline];
        [enc setDepthStencilState:depthState];
        if (vertices && count) {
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
    desc.vertexFunction = [lib newFunctionWithName:@"projectVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"shade"];
    desc.colorAttachments[0].pixelFormat = layer.pixelFormat;
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline || !queue) { NSLog(@"Thunder pipeline: %@",error); return false; }
    auto state = [MTLDepthStencilDescriptor new];
    state.depthWriteEnabled = YES;
    state.depthCompareFunction = MTLCompareFunctionLess;
    depthState = [device newDepthStencilStateWithDescriptor:state];
    return depthState != nil;
}

static void releaseScene(void *) {
    [sceneBitmap removeFromSuperlayer];
    sceneBitmap = nil;
    cpuVertices = nil;
    scene.close();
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
    if (forceSoftware() || !layer.device || !initMetalScene())
        sceneBitmap = bitmapLayer(layer);
    destroy(view,view,releaseScene);
    handlers(view,view,pointer,nullptr,nullptr,draw);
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
