// Only the UI renderer. No Spark application host, scene callbacks or WebKit.
#include "component_metal.h"

static MetalUI presenters[33];

// Each layer keeps its own immutable snapshot. Changing a caret or hovering a
// row should not send the rest of a large retained CPU surface to Core Animation.
// Use a bounded grid, no history of overlapping snapshots or transparent holes.
struct ComponentBitmap {
    unsigned width = 0, height = 0;
    CGRect bounds = {};
    NSArray<CALayer *> *tiles = nil;

    static CGImageRef copyTile(const uint8_t *source, size_t stride, unsigned w, unsigned h,
                               CGColorSpaceRef space) {
        const size_t row = size_t(w)*4, bytes = row*h;
        auto *copy = (uint8_t *)malloc(bytes);
        if (!copy) return nullptr;
        for (unsigned y=0; y<h; ++y) memcpy(copy + y*row, source + y*stride, row);
        auto provider = CGDataProviderCreateWithData(nullptr, copy, bytes,
            [](void *,const void *data,size_t){free((void *)data);});
        if (!provider) { free(copy); return nullptr; }
        auto image = CGImageCreate(w,h,8,32,row,space,
            kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaPremultipliedLast,
            provider,nullptr,false,kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
        return image;
    }

    size_t render(CALayer *parent, unsigned w, unsigned h,
                  const uint8_t *rgba, size_t len, const uint32_t dirty[4]) {
        if (!dirty) return 0;
        const uint32_t rect[][4]={{dirty[0],dirty[1],dirty[2],dirty[3]}};
        return renderRegions(parent,w,h,rgba,len,rect,1);
    }

    size_t renderRegions(CALayer *parent, unsigned w, unsigned h,
                         const uint8_t *rgba, size_t len, const uint32_t (*regions)[4], size_t count) {
        if (!parent || !rgba || !w || !h || w>65536 || h>65536 || len!=size_t(w)*h*4 ||
            !regions || !count) return 0;
        const CGRect box=parent.bounds;
        const bool rebuild=!tiles || w!=width || h!=height || !CGRectEqualToRect(bounds,box);
        unsigned step=128;
        while (step*16<w || step*16<h) step*=2;
        const unsigned cols=(w+step-1)/step, rows=(h+step-1)/step;
        // Mark before touching the layer tree. Multiple disjoint changes can
        // share a tile, which only needs one snapshot and one contents update.
        bool changed[16*16]={};
        for (size_t k=0; k<count; ++k) {
            const auto &r=regions[k];
            if (r[0]>=w || r[1]>=h || !r[2] || !r[3] || r[2]>w-r[0] || r[3]>h-r[1]) return 0;
            const unsigned right=(r[0]+r[2]+step-1)/step, bottom=(r[1]+r[3]+step-1)/step;
            for (unsigned i=r[1]/step; i<bottom; ++i)
                for (unsigned j=r[0]/step; j<right; ++j) changed[i*cols+j]=true;
        }
        auto space=CGColorSpaceCreateDeviceRGB();
        if (!space) return 0;
        auto grid=rebuild?[NSMutableArray<CALayer *> arrayWithCapacity:rows*cols]:nil;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        size_t copied=0;
        bool complete=true;
        for (unsigned i=0; i<rows && complete; ++i) {
            for (unsigned j=0; j<cols; ++j) {
                if (!rebuild && !changed[i*cols+j]) continue;
                const unsigned x=j*step, y=i*step;
                const unsigned tw=MIN(step,w-x), th=MIN(step,h-y);
                auto image=copyTile(rgba+4*(size_t(y)*w+x),size_t(w)*4,tw,th,space);
                if (!image) {complete=false;break;}
                CALayer *tile;
                if (rebuild) {
                    // Local CALayer coordinates are bottom-up. Pixel data is
                    // top-down, just like the single-image presentation path.
                    const CGFloat sx=box.size.width/w, sy=box.size.height/h;
                    tile=[CALayer layer];
                    tile.frame=CGRectMake(box.origin.x+x*sx,box.origin.y+(h-y-th)*sy,tw*sx,th*sy);
                    tile.edgeAntialiasingMask=0;
                    [grid addObject:tile];
                } else tile=tiles[i*cols+j];
                tile.contents=(__bridge id)image;
                CGImageRelease(image);
                copied+=size_t(tw)*th*4;
            }
        }
        if (complete && rebuild) {
            width=w; height=h; bounds=box; tiles=grid;
            parent.contents=nil;
            parent.sublayers=tiles;
        }
        [CATransaction commit];
        CGColorSpaceRelease(space);
        // The caller invalidates its damage cache and retries a full
        // raster if a snapshot could not be allocated.
        return complete ? copied : 0;
    }
};

static ComponentBitmap bitmaps[33];

extern "C" size_t componentMetalRasterRegions(MetalUI *metal, unsigned w, unsigned h,
                                              const uint8_t *rgba, size_t len,
                                              const uint32_t (*regions)[4], size_t count) {
    return bitmaps[metal-presenters].renderRegions(metal->uiBitmap,w,h,rgba,len,regions,count);
}

extern "C" size_t componentMetalRaster(MetalUI *metal, unsigned w, unsigned h,
                                       const uint8_t *rgba, size_t len, const uint32_t dirty[4]) {
    return bitmaps[metal-presenters].render(metal->uiBitmap,w,h,rgba,len,dirty);
}

extern "C" void *componentMetalCreate(unsigned slot, void *view) {
    if (slot >= sizeof(presenters)/sizeof(*presenters)) return nullptr;
    auto *metal = &presenters[slot];
    if (metal->thunderUIInit(view)) return metal;
    metal->thunderUIRelease();
    return nullptr;
}

extern "C" void componentMetalDestroy(MetalUI *metal) {
    bitmaps[metal-presenters] = {};
    metal->thunderUIRelease();
}

extern "C" bool componentMetalSoftware(MetalUI *metal) {
    return metal->uiBitmap != nil;
}

extern "C" void componentMetalAtlas(MetalUI *metal, unsigned i, unsigned x, unsigned y,
                                    unsigned w, unsigned h, const void *pixels) {
    metal->thunderAtlas(i, x, y, w, h, pixels);
}

extern "C" bool componentMetalRender(MetalUI *metal, unsigned w, unsigned h, float scale,
                                     const void *bytes, size_t len, bool raster,
                                     const uintptr_t (*images)[6], size_t imageCount,
                                     const uint32_t (*layers)[2], size_t layerCount) {
    return metal->thunderUIRender(w, h, scale, bytes, len, raster, images, imageCount, layers, layerCount);
}

extern "C" void componentWakeAfter(uint32_t ms, uint64_t ticket, void (*wake)(uint64_t)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(ms) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ wake(ticket); });
}
