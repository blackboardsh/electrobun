#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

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

extern "C" bool hopThunder(void *view, void *handle) {
    auto handlers = (SetHandlers)dlsym(RTLD_DEFAULT,"wgpuViewSetUIHandlers");
    metrics = (Metrics)dlsym(RTLD_DEFAULT,"wgpuViewGetMetrics");
    requestFrame = (void (*)(void *))dlsym(RTLD_DEFAULT,"wgpuViewRequestFrame");
    if (!handlers || !metrics || !requestFrame) return false;
    layer = (__bridge CAMetalLayer *)handle;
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
    handlers(view,view,pointer,nullptr,nullptr,draw);
    requestFrame(view);
    return true;
}

extern "C" bool hopThunderTest() {
    pointer(nullptr,1,40,40,0,0,0);
    pointer(nullptr,0,75,60,0,0,0);
    pointer(nullptr,2,75,60,0,0,0);
    return frames > 1 && dx > 0 && !dragging;
}

#include "presenter.mm"
