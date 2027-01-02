#pragma once
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "indexed.h"

// Shared by the native wrapper and the standalone Spark window. Neither
// the indexed scene nor plain triangles require a programmable pass context.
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
static id<MTLBuffer> bufferFor(MetalScene &state, unsigned slot) {
    if (!state.resources[slot]) {
        const Resource &r = RetainedScene::slots[slot];
        const uint32_t white = 0xffffffff;
        state.resources[slot] = [state.layer.device newBufferWithBytes:slot ? r.data : &white
            length:slot ? r.size() : 4 options:MTLResourceStorageModeShared];
    }
    return state.resources[slot];
}

static bool drawIndexed(MetalScene &state, id<MTLRenderCommandEncoder> enc) {
    if (!retainedScene().count) return true;
    auto draws = [state.layer.device newBufferWithBytes:retainedScene().draws length:retainedScene().count*sizeof(DrawRecord)
        options:MTLResourceStorageModeShared];
    if (!draws) return false;
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    for (unsigned i = 0; i < retainedScene().count;) {
        const DrawRecord &d = retainedScene().draws[i];
        const Resource &geometry = RetainedScene::slots[d.geometry()];
        id<MTLBuffer> mesh = bufferFor(state, d.geometry()), pixels = bufferFor(state, d.texture());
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

static bool initMetalScene(MetalScene &state, id<MTLFunction> __strong *fullscreen = nullptr) {
    state.layer.presentsWithTransaction = NO;
    state.layer.allowsNextDrawableTimeout = YES;
    id<MTLDevice> device = state.layer.device;
    state.queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:shader options:nil error:&error];
    if (!lib) { NSLog(@"Thunder shader: %@",error); return false; }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    if (fullscreen) *fullscreen = [lib newFunctionWithName:@"fullscreenVertex"];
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

static bool presentMetalScene(MetalScene &state, CGSize pixels, bool synchronous = false,
                              bool *unavailable = nullptr) {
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
    if (!drawable && unavailable) *unavailable = true;
    if (!drawable || !state.depth) return false;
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
    if (!enc) return false;
    [enc setRenderPipelineState:state.pipeline];
    [enc setDepthStencilState:state.depthState];
    if (retainedScene().active) {
        if (!drawIndexed(state, enc)) { [enc endEncoding]; return false; }
    } else if (state.vertices && state.count) {
        [enc setVertexBuffer:state.vertices offset:0 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:state.count];
    }
    [enc endEncoding];
    [cmd presentDrawable:drawable];
    [cmd commit];
    if (synchronous) {
        [cmd waitUntilCompleted];
        if (cmd.status != MTLCommandBufferStatusCompleted) return false;
    }
    if (retainedScene().active || state.count) state.frames++;
    return true;
}
