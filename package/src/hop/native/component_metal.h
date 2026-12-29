#pragma once
#import <TargetConditionals.h>
#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#else
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#endif
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "software.h"
#include "component_backdrop.h"

static CALayer *bitmapLayer(CAMetalLayer *parent) {
    CALayer *bitmap = [CALayer layer];
    bitmap.frame = parent.bounds;
#if TARGET_OS_OSX
    bitmap.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
#endif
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

// A Metal drawable has no guaranteed previous contents. For repeated sparse
// updates, retain one private color texture and copy it to each new drawable.
// The submitted shared buffer already holds an immutable primitive snapshot.
struct MetalUIDamage {
    MTLScissorRect regions[8];
    size_t count;

    static size_t area(MTLScissorRect r) { return r.width * r.height; }

    // Match vs_main's device-space quad. Rotations, skew, layer composites
    // and large coordinates take the normal full path rather than rounding
    // a possibly imprecise bound inward.
    static bool bounds(const float *p, float scale, unsigned w, unsigned h, MTLScissorRect &r) {
        if (p[32] != 1 || p[33] != 0 || p[34] != 0 || p[35] != 1 || !(p[38] < 7)) return false;
        for (int i=0; i<4; ++i) if (!(fabsf(p[i]) < 65536)) return false;
        if (!(fabsf(p[36]) < 65536 && fabsf(p[37]) < 65536) || p[2] < 0 || p[3] < 0) return false;
        const double x = (double(p[0])+p[36])*scale, y = (double(p[1])+p[37])*scale;
        auto left = (size_t)fmax(0, floor(x)-2), top = (size_t)fmax(0, floor(y)-2);
        auto right = (size_t)fmax(0, fmin(w, ceil(x + p[2]*scale)+2));
        auto bottom = (size_t)fmax(0, fmin(h, ceil(y + p[3]*scale)+2));
        r = right <= left || bottom <= top ? MTLScissorRect{} : MTLScissorRect{left,top,right-left,bottom-top};
        return true;
    }

    // Avoid multiplying the image bindings and draw calls by the number of
    // regions. Only submit a batch to the scissors it can actually touch.
    unsigned mask(const float *p, size_t n, float s, unsigned w, unsigned h) const {
        const unsigned all = (1u << count)-1;
        unsigned bits = 0;
        for (size_t i=0; i<n && bits!=all; ++i) {
            MTLScissorRect a;
            if (!bounds(p+56*i,s,w,h,a)) return all;
            for (size_t j=0; j<count; ++j) {
                auto b = regions[j];
                if (a.x < b.x+b.width && a.y < b.y+b.height && b.x < a.x+a.width && b.y < a.y+a.height)
                    bits |= 1u<<j;
            }
        }
        return bits;
    }

    bool add(const float *p, float scale, unsigned w, unsigned h) {
        MTLScissorRect r;
        if (!bounds(p,scale,w,h,r)) return false;
        if (!r.width || !r.height) return true;
        for (size_t i=0; i<count;) {
            auto a = regions[i];
            size_t l = MIN(a.x,r.x), t = MIN(a.y,r.y);
            MTLScissorRect merged{l,t,MAX(a.x+a.width,r.x+r.width)-l,MAX(a.y+a.height,r.y+r.height)-t};
            // Overlapping scissors would blend translucent pixels twice.
            // A nearby pair also merits one draw when little area is wasted.
            bool overlap = merged.width < a.width+r.width && merged.height < a.height+r.height;
            if (overlap || area(merged) <= area(a)+area(r)+2048) {
                r = merged;
                regions[i] = regions[--count];
                i = 0;
            } else ++i;
        }
        if (count == 8) return false;
        regions[count++] = r;
        return true;
    }
};

struct MetalUIHistory {
    id<MTLBuffer> batch;
    id<MTLTexture> texture;
    NSData *images, *layers;
    unsigned width, height;
    float scale;

    static bool match(NSData *d, const void *bytes, size_t n) {
        return d.length == n && (!n || !memcmp(d.bytes,bytes,n));
    }

    // A scissored redraw replays the opaque document background first.
    // Enforce the canonical full-surface quad from render/gpu.zig, including
    // its oversized square fill and device clip, before reusing old pixels.
    static bool covers(const float *p, unsigned w, unsigned h, float scale) {
        return p[0]==0 && p[1]==0 && p[2]==float(w)/scale && p[3]==float(h)/scale &&
               p[4]==-1 && p[5]==-1 && p[6]==1e6f && p[7]==1e6f &&
               p[8]==0 && p[9]==0 && p[10]==0 && p[11]==0 && p[15]==1 &&
               p[32]==1 && p[33]==0 && p[34]==0 && p[35]==1 &&
               p[36]==0 && p[37]==0 && p[38]==0 && p[39]==0 &&
               p[40]<=0 && p[41]<=0 && p[42]>=w && p[43]>=h;
    }

    bool sparse(MetalUIDamage &damage, const void *bytes, size_t len,
                unsigned w, unsigned h, float s) const {
        if (!batch || width!=w || height!=h || scale!=s || batch.length!=len) return false;
        const auto from = static_cast<const float *>(batch.contents);
        const auto to = static_cast<const float *>(bytes);
        for (size_t i=0; i<len/sizeof(float); i+=56) {
            if (memcmp(from+i,to+i,224)==0) continue;
            if (!i || !damage.add(from+i,s,w,h) || !damage.add(to+i,s,w,h)) return false;
        }
        size_t area=0;
        for (size_t i=0; i<damage.count; ++i) area+=damage.area(damage.regions[i]);
        // Extra draw calls and a whole-frame copy are only worthwhile on
        // small regions. Also cap total vertex work across all scissors.
        return area*3 < size_t(w)*h && len*damage.count <= 4*1024*1024;
    }

    bool prepare(MetalUIDamage &damage, id<MTLTexture> output, unsigned w, unsigned h, float s,
                 const void *bytes, size_t len, const uintptr_t (*records)[6], size_t imageCount,
                 const uint32_t (*ops)[2], size_t opCount) {
        if (output.framebufferOnly || output.pixelFormat != MTLPixelFormatBGRA8Unorm ||
            output.width != w || output.height != h || size_t(w)*h > 8*1024*1024 ||
            !(s>=1 && s<=8) || !len || len%224 || len>2*1024*1024 ||
            imageCount>1024 || opCount>1024 || !covers(static_cast<const float *>(bytes),w,h,s))
            return false;
        // A backdrop samples pixels outside the scissors. Opacity groups
        // are legal because they are rendered in full into separate layers.
        for (size_t i=0; i<opCount; ++i) if (ops[i][1]>1 || !ops[i][0]) return false;
        size_t nr=imageCount*sizeof(*records), no=opCount*sizeof(*ops);
        if (!match(images,records,nr) || !match(layers,ops,no)) {
            images = nr ? [NSData dataWithBytes:records length:nr] : nil;
            layers = no ? [NSData dataWithBytes:ops length:no] : nil;
            batch = nil;
        }
        if (!sparse(damage,bytes,len,w,h,s)) {
            texture = nil;
            damage.count = 0;
        } else if (!texture && damage.count) {
            // Avoid allocating for static windows. The first sparse change
            // seeds the texture in full, subsequent changes load and patch it.
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:output.pixelFormat
                                   width:w height:h mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageRenderTarget;
            texture = [output.device newTextureWithDescriptor:d];
            damage.count = 0;
        }
        width=w;
        height=h;
        scale=s;
        batch=nil; // A failed render must not leave a valid snapshot.
        return true;
    }
};

// Single-pass GPU UI presentation. The shader is generated by shader.py.
static NSString *const uiShader =
#include "ui.inc"
;
// Slot 0 belongs to the primary surface. Child slots never share an atlas,
// command queue or drawable layer with another UI document.
struct MetalUI {
    CAMetalLayer *uiLayer;
    CALayer *uiBitmap;
    unsigned retryInterval = 0, bitmapFramesLeft = 0;
    unsigned frames;
    unsigned timingID;
    MetalUIHistory history;
    NSData *lastGradient;
    id<MTLCommandQueue> uiQueue;
    id<MTLRenderPipelineState> uiPipeline, blitPipeline, backdropPipeline;
    id<MTLSamplerState> uiSampler;
    id<MTLTexture> maps[4];
    id<MTLTexture> layers[8];
    NSMutableDictionary<NSNumber *, id<MTLTexture>> *images;

    // A zero interval on a bitmap means forced software or unavailable Metal.
    // Only count submissions. The host queries this several times per frame.
    bool software() const {
        return uiBitmap && (!retryInterval || bitmapFramesLeft);
    }

    void bitmapSubmitted() {
        if (bitmapFramesLeft) --bitmapFramesLeft;
    }

    bool submitBitmap(unsigned w, unsigned h, const void *bytes, size_t len) {
        if (!uiBitmap || len != size_t(w)*h*4 || !presentBitmap(uiBitmap,w,h,bytes)) return false;
        bitmapSubmitted();
        if (!frames++) fprintf(stderr, "Thunder CPU UI\n");
        return true;
    }

    void clearBitmap() {
        [uiBitmap removeFromSuperlayer];
        uiBitmap = nil;
        retryInterval = bitmapFramesLeft = 0;
    }

    id<MTLTexture> atlasTexture(unsigned w, unsigned h, bool mono) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
            mono ? MTLPixelFormatR8Unorm : MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        return [uiLayer.device newTextureWithDescriptor:d];
    }

    void thunderUIRelease() {
        for (auto &tex : maps) tex = nil;
        for (auto &tex : layers) tex = nil;
        images = nil;
        clearBitmap();
        history = {};
        lastGradient = nil;
        frames = 0;
        timingID = 0;
        uiLayer = nil;
        uiQueue = nil;
        uiPipeline = nil;
        blitPipeline = nil;
        backdropPipeline = nil;
        uiSampler = nil;
    }

    bool initMetalUI() {
        static unsigned nextTimingID;
        const char *trace = getenv("HOP_UI_METAL_TIMING");
        timingID = trace && !strcmp(trace,"1") ? __atomic_add_fetch(&nextTimingID,1,__ATOMIC_RELAXED) : 0;
        history = {};
        lastGradient = nil;
        uiLayer.presentsWithTransaction = NO;
        id<MTLDevice> device = uiLayer.device;
        uiQueue = [device newCommandQueue];
        NSError *error = nil;
        auto lib = [device newLibraryWithSource:uiShader options:nil error:&error];
        if (!lib) { NSLog(@"Thunder UI shader: %@",error); return false; }
        auto desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [lib newFunctionWithName:@"vs_main"];
        desc.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
        auto color = desc.colorAttachments[0];
        color.pixelFormat = uiLayer.pixelFormat;
        color.blendingEnabled = YES;
        color.destinationRGBBlendFactor = color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        uiPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        desc.vertexFunction = [lib newFunctionWithName:@"vs_fullscreen"];
        desc.fragmentFunction = [lib newFunctionWithName:@"fs_blit"];
        blitPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        // Like WebGPU, the second blur pass replaces just the scissored
        // pixels. Blending here would double the alpha of a clear window.
        if (!uiLayer.framebufferOnly) {
            color.blendingEnabled = NO;
            desc.fragmentFunction = [lib newFunctionWithName:@"fs_backdrop"];
            if (desc.fragmentFunction)
                backdropPipeline = [device newRenderPipelineStateWithDescriptor:desc error:nullptr];
        }
        auto sampler = [MTLSamplerDescriptor new];
        sampler.minFilter = sampler.magFilter = MTLSamplerMinMagFilterLinear;
        uiSampler = [device newSamplerStateWithDescriptor:sampler];
        maps[0] = atlasTexture(1024,1024,true);
        maps[1] = atlasTexture(1024,1024,false);
        maps[2] = atlasTexture(256,512,false);
        maps[3] = atlasTexture(1,1,false);
        if (!uiPipeline || !blitPipeline || !uiQueue || !uiSampler) {
            NSLog(@"Thunder UI pipeline: %@",error);
            return false;
        }
        for (auto tex : maps) if (!tex) return false;
        return true;
    }

    bool attachLayer(CAMetalLayer *layer) {
        uiLayer = layer;
        if (!uiLayer) return false;
        if (forceSoftware() || !uiLayer.device || !initMetalUI())
            uiBitmap = bitmapLayer(uiLayer);
        return true;
    }

#if TARGET_OS_OSX
    bool thunderUIInit(void *view) {
        auto handle = (void *(*)(void *))dlsym(RTLD_DEFAULT, "wgpuViewGetNativeHandle");
        return handle && attachLayer((__bridge CAMetalLayer *)handle(view));
    }
#endif

    void thunderAtlas(unsigned i,unsigned x,unsigned y,unsigned w,unsigned h,const void *bytes) {
        if (i >= 3 || x+w > maps[i].width || y+h > maps[i].height) return;
        // The engine submits the same LUT again when a gradient moves.
        // Skip identical uploads. A real atlas edit revokes retained pixels.
        if (i == 2) {
            if (!x && !y && w == 256) {
                const size_t len = size_t(w)*h*4;
                if (MetalUIHistory::match(lastGradient,bytes,len)) return;
                lastGradient = [NSData dataWithBytes:bytes length:len];
            } else lastGradient = nil;
        }
        history.batch = nil;
        [maps[i] replaceRegion:MTLRegionMake2D(x,y,w,h) mipmapLevel:0 withBytes:bytes bytesPerRow:w*(i ? 4 : 1)];
    }

    // Same primitive, image, opacity and backdrop stream as the WebGPU host.
    // Images are owned by this document. The version changes on replacement.
    bool thunderUIRender(unsigned w,unsigned h,float scale,const void *bytes,size_t len,bool raster,
                         const uintptr_t (*records)[6] = nullptr, size_t imageCount = 0,
                         const uint32_t (*ops)[2] = nullptr, size_t opCount = 0) {
        if (raster && uiBitmap) return submitBitmap(w,h,bytes,len);
        if (software()) return false;
        if (!CGSizeEqualToSize(uiLayer.drawableSize,CGSizeMake(w,h))) uiLayer.drawableSize=CGSizeMake(w,h);
        const double acquire = timingID ? CACurrentMediaTime() : 0;
        auto surface = [uiLayer nextDrawable];
        const double acquired = timingID ? CACurrentMediaTime() : 0;
        if (!surface) {
            history = {};
            // Retry on the next real frame, backing off if drawables stay
            // unavailable. The fallback for this frame never probes again.
            if (!uiBitmap) uiBitmap = bitmapLayer(uiLayer);
            retryInterval = retryInterval ? MIN(32u, retryInterval*2) : 1;
            bitmapFramesLeft = retryInterval;
            return raster && submitBitmap(w,h,bytes,len);
        }
        MetalUIDamage damage{};
        bool eligible = !raster && history.prepare(damage,surface.texture,w,h,scale,bytes,len,records,imageCount,ops,opCount);
        if (!eligible) history = {};
        auto target = history.texture ?: surface.texture;
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = damage.count ? MTLLoadActionLoad : MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        auto cmd = [uiQueue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) return false;
        [enc setFragmentSamplerState:uiSampler atIndex:0];
        if (raster) {
            auto texture = atlasTexture(w,h,false);
            if (!texture) { [enc endEncoding]; return false; }
            [texture replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:bytes bytesPerRow:w*4];
            [enc setRenderPipelineState:blitPipeline];
            [enc setFragmentTexture:texture atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else if (len) {
            auto buffer = [uiLayer.device newBufferWithBytes:bytes length:len options:MTLResourceStorageModeShared];
            if (!buffer) { [enc endEncoding]; return false; }
            auto bind = [&] {
                float params[] = {float(w),float(h),scale,0};
                uint32_t size = uint32_t(len);
                [enc setRenderPipelineState:uiPipeline];
                [enc setFragmentSamplerState:uiSampler atIndex:0];
                [enc setVertexBytes:params length:16 atIndex:0];
                [enc setFragmentBytes:params length:16 atIndex:0];
                [enc setVertexBuffer:buffer offset:0 atIndex:1];
                [enc setFragmentBuffer:buffer offset:0 atIndex:1];
                [enc setVertexBytes:&size length:4 atIndex:2];
                [enc setFragmentBytes:&size length:4 atIndex:2];
                for (unsigned i=0; i<3; i++) [enc setFragmentTexture:maps[i] atIndex:i];
            };
            bind();
            NSUInteger first = 0, next = 0, depth = 0, peak = 0;
            // Damage implies identical image bindings and a complete previous set.
            auto current = damage.count ? images : (imageCount ? [NSMutableDictionary dictionaryWithCapacity:imageCount] : nil);
            auto draw = [&](NSUInteger end, id<MTLTexture> texture) {
                if (end <= first) return;
                const size_t clips = depth ? 0 : damage.count;
                const unsigned mask = clips ? damage.mask(static_cast<const float *>(bytes)+56*first,end-first,scale,w,h) : 1;
                if (mask) [enc setFragmentTexture:texture atIndex:3];
                for (size_t i=0; i<(clips ? clips : 1); ++i) {
                    if (!(mask & (1u<<i))) continue;
                    if (clips) [enc setScissorRect:damage.regions[i]];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                         instanceCount:end-first baseInstance:first];
                }
                first = end;
            };
            auto until = [&](NSUInteger end) -> bool {
                while (next < imageCount && records[next][0] < end) {
                    const auto &r = records[next++];
                    draw(r[0], maps[3]);
                    auto key = @((uint64_t(r[1]) << 32) | r[2]);
                    id<MTLTexture> tex = current[key] ?: images[key];
                    if (!tex) {
                        tex = atlasTexture(r[3],r[4],false);
                        if (!tex) return false;
                        [tex replaceRegion:MTLRegionMake2D(0,0,r[3],r[4]) mipmapLevel:0
                             withBytes:reinterpret_cast<const void *>(r[5]) bytesPerRow:r[3]*4];
                    }
                    if (!damage.count) current[key] = tex;
                    draw(r[0]+1, tex);
                }
                draw(end, maps[3]);
                return true;
            };
            auto reserve = [&](NSUInteger level) -> bool {
                if (level >= 8) return false;
                auto &tex = layers[level];
                if (level + 1 > peak) peak = level + 1;
                if (!tex || tex.width!=w || tex.height!=h) {
                    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:uiLayer.pixelFormat
                               width:w height:h mipmapped:NO];
                    d.storageMode = MTLStorageModePrivate;
                    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                    tex = [uiLayer.device newTextureWithDescriptor:d];
                }
                return tex != nil;
            };
            for (size_t i=0; i<opCount; ++i) {
                auto at = ops[i][0];
                auto op = ops[i][1];
                if (at < first || at > len / 224 || op > 2 || !until(at)) { [enc endEncoding]; return false; }
                // A leaf opacity group samples its children at the same device
                // positions. When all child quads miss all damage (including
                // the filtering fringe), its clear texture contributes nothing.
                if (damage.count && !depth && op==1 && i+1<opCount && ops[i+1][1]==0) {
                    const auto end = ops[i+1][0];
                    if (end >= at && end < len/224 &&
                        static_cast<const float *>(bytes)[56*end+38] == 7 && !damage.mask(
                        static_cast<const float *>(bytes)+56*at,end-at,scale,w,h)) {
                        first = end+1;
                        while (next<imageCount && records[next][0]<first) ++next;
                        ++i;
                        continue;
                    }
                }
                [enc endEncoding];
                // Child layers are sampled only after ending their render
                // pass. Restore the parent with load, preserving prior draws.
                if (op == 2) {
                    // One top-level backdrop reuses layer zero. Zig provides
                    // the same linear-sampling taps used by the browser.
                    UIBackdrop blur{};
                    if (depth || !backdropPipeline || !blur.decode(ops+i,opCount-i,w,h) || !reserve(0))
                        return false;
                    i += 3 + blur.pairs;
                    for (int axis=0;axis<2;++axis) {
                        blur.axis(w,h,axis);
                        pass.colorAttachments[0].texture = axis ? surface.texture : layers[0];
                        pass.colorAttachments[0].loadAction = axis ? MTLLoadActionLoad : MTLLoadActionDontCare;
                        enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        [enc setRenderPipelineState:backdropPipeline];
                        [enc setScissorRect:MTLScissorRect{blur.x,blur.y,blur.right-blur.x,blur.bottom-blur.y}];
                        [enc setFragmentSamplerState:uiSampler atIndex:0];
                        [enc setFragmentBytes:blur.parameters length:sizeof(blur.parameters) atIndex:0];
                        [enc setFragmentTexture:(axis ? layers[0] : surface.texture) atIndex:0];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                } else if (op == 1) {
                    if (!reserve(depth)) return false;
                    ++depth;
                } else {
                    if (!depth || at >= len / 224) return false;
                    --depth;
                }
                pass.colorAttachments[0].texture = depth ? layers[depth-1] : target;
                pass.colorAttachments[0].loadAction = op == 1 ? MTLLoadActionClear : MTLLoadActionLoad;
                enc = [cmd renderCommandEncoderWithDescriptor:pass];
                if (!enc) return false;
                bind();
                if (op == 0) draw(at+1, layers[depth]);
            }
            if (depth || !until(len/224)) { [enc endEncoding]; return false; }
            // Only retain layers the frame used. Command buffers retain any
            // textures still in flight, including pre-resize allocations.
            for (auto i=peak; i<8; ++i) layers[i] = nil;
            images = current;
            if (eligible) history.batch = buffer;
        }
        [enc endEncoding];
        if (history.texture) {
            auto copy = [cmd blitCommandEncoder];
            if (!copy) { history = {}; return false; }
            [copy copyFromTexture:history.texture toTexture:surface.texture];
            [copy endEncoding];
        }
        // Opt-in trace, separate from aggregate HOP_UI_PROFILE counters.
        // Callbacks may arrive out of order, after release or slot reuse.
        // Capture only scalar values, never the presenter or drawable.
        if (timingID) {
            const unsigned stream = timingID, frame = frames + 1;
            const double submit = CACurrentMediaTime();
            [cmd addCompletedHandler:^(id<MTLCommandBuffer> done) {
                fprintf(stderr, "[hop-metal] stream=%u frame=%u acquire_s=%.9f acquired_s=%.9f submit_s=%.9f gpu_start_s=%.9f gpu_end_s=%.9f completed=%d\n",
                        stream,frame,acquire,acquired,submit,done.GPUStartTime,done.GPUEndTime,
                        done.status == MTLCommandBufferStatusCompleted);
            }];
#if !TARGET_OS_SIMULATOR
            // Simulator SDKs omit the drawable presentation timestamp API.
            [surface addPresentedHandler:^(id<MTLDrawable> shown) {
                // Zero means skipped or unavailable, never a latency sample.
                fprintf(stderr, "[hop-metal] stream=%u frame=%u presented_s=%.9f\n",
                        stream,frame,shown.presentedTime);
            }];
#endif
        }
#if TARGET_OS_IOS || TARGET_OS_MACCATALYST
        if (uiLayer.presentsWithTransaction) {
            // Opt-in UIKit updates must be committed with the new drawable.
            // presentDrawable: would present asynchronously outside this transaction.
            [cmd commit];
            [cmd waitUntilScheduled];
            [surface present];
        } else
#endif
        {
            [cmd presentDrawable:surface];
            [cmd commit];
        }
        // Leave the previous bitmap visible through acquisition and encoding.
        if (uiBitmap) clearBitmap();
        frames++;
        return true;
    }
};
