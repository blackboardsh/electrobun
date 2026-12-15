// The single cube in the Hello Hop fixture draws to Electrobun's CAMetalLayer.
// Keep device resources alive across display ticks. No separate render loop.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

static NSString *const shader = @R"metal(
#include <metal_stdlib>
using namespace metal;
vertex float4 fullscreen(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}
// Intersect a camera ray with a unit cube in its local coordinates. The
// nearest slab supplies the face and its two remaining axes supply UVs.
fragment float4 shade(float4 pixel [[position]], constant float4 &params [[buffer(0)]]) {
    float2 size = params.xy;
    float2 p = pixel.xy - size * .5;
    float3 bg = mix(float3(.25,.19,.416),float3(.106,.086,.216),saturate(length(p/size)*1.7));
    float cx=cos(params.z), sx=sin(params.z), cy=cos(params.w), sy=sin(params.w);
    float3x3 inv = float3x3(float3(cy,0,sy), float3(sx*sy,cx,-sx*cy), float3(-cx*sy,sx,cx*cy));
    float3 eye = inv * float3(0,0,6);
    float3 ray = inv * float3(p/(1.56*min(size.x,size.y)), -1);
    float3 lo = (-1-eye)/ray, hi = (1-eye)/ray;
    float3 near = min(lo,hi);
    float t = max3(near.x,near.y,near.z);
    if (t > min3(max(lo,hi).x,max(lo,hi).y,max(lo,hi).z)) return float4(bg,1);
    float3 hit = eye + t*ray;
    float2 uv;
    float3 rgb;
    if (t == near.x) {
        uv=hit.zy; rgb=hit.x>0 ? float3(82,235,205) : float3(55,205,185);
    } else if (t == near.y) {
        uv=hit.xz; rgb=hit.y>0 ? float3(255,202,126) : float3(255,150,108);
    } else {
        uv=hit.xy; rgb=hit.z>0 ? float3(172,138,255) : float3(136,113,255);
    }
    float edge = smoothstep(.964,1.,max(abs(uv.x),abs(uv.y)));
    return float4(mix(rgb/255.*(.925-.09*uv.y-.045*uv.x),float3(1),edge*.56),1);
}
)metal";

using Pointer = void (*)(void *, uint32_t, double, double, double, double, uint32_t);
using Frame = void (*)(void *, double);
using SetHandlers = void (*)(void *, void *, Pointer, void *, void *, Frame);
using Metrics = void (*)(void *, double *, double *, double *);
static Metrics metrics;
static void (*requestFrame)(void *);
static CAMetalLayer *layer;
static CATextLayer *hint;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> pipeline;
static double pitch = -.48, yaw = .65, velocity = .48;
static double lastTick, lastMove, dragX, dragY;
static bool dragging;
static unsigned frames;

static void pointer(void *, uint32_t kind, double x, double y, double button, double, uint32_t) {
    double now = CACurrentMediaTime();
    if (kind == 1 && button == 0) {
        dragging = true;
        [NSCursor.closedHandCursor set];
    } else if (kind == 0 && dragging) {
        double dx = (x-dragX)*.015;
        yaw += dx;
        pitch -= (y-dragY)*.015;
        velocity = fmin(6., fmax(-6., dx/fmax(.008,now-lastMove)));
    } else if (kind == 2 && dragging) {
        dragging = false;
        [NSCursor.arrowCursor set];
    } else return;
    lastMove = now;
    dragX = x;
    dragY = y;
}

static void draw(void *view, double time) {
    double w,h,scale;
    metrics(view,&w,&h,&scale);
    if (w < 1 || h < 1) return;
    double dt = fmin(.05, fmax(0.,time-lastTick));
    lastTick = time;
    if (!dragging) {
        yaw += velocity*dt;
        velocity += (.48-velocity)*(1-exp(-2*dt));
    }
    CGSize pixels = CGSizeMake(round(w*scale),round(h*scale));
    if (!CGSizeEqualToSize(pixels,layer.drawableSize) || hint.bounds.size.width != w) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.drawableSize = pixels;
        hint.contentsScale = scale;
        hint.frame = CGRectMake(0, 9, w, 16);
        hint.hidden = h < 160;
        [CATransaction commit];
    }
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (drawable) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:pipeline];
        float params[] = {(float)pixels.width,(float)pixels.height,(float)pitch,(float)yaw};
        [enc setFragmentBytes:params length:sizeof(params) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
        frames++;
    }
    requestFrame(view);
}

extern "C" bool hopCube(void *view, void *handle) {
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
    if (!lib) { NSLog(@"Hop cube shader: %@",error); return false; }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"fullscreen"];
    desc.fragmentFunction = [lib newFunctionWithName:@"shade"];
    desc.colorAttachments[0].pixelFormat = layer.pixelFormat;
    pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline || !queue) { NSLog(@"Hop cube pipeline: %@",error); return false; }
    hint = [CATextLayer layer];
    hint.string = @"Drag to spin";
    hint.alignmentMode = kCAAlignmentCenter;
    hint.fontSize = 12;
    hint.foregroundColor = [NSColor colorWithSRGBRed:.89 green:.85 blue:1 alpha:1].CGColor;
    [layer addSublayer:hint];
    handlers(view,view,pointer,nullptr,nullptr,draw);
    requestFrame(view);
    return true;
}

extern "C" bool hopCubeTest() {
    double before = yaw;
    pointer(nullptr,1,40,40,0,0,0);
    pointer(nullptr,0,75,60,0,0,0);
    pointer(nullptr,2,75,60,0,0,0);
    return frames > 1 && yaw > before && !dragging;
}
