#pragma once
#include "component_metal.h"

// The SDK component presenter and native Spark both draw into a dedicated
// bitmap sublayer. Keep a grid per live slot and release it before reusing it.
// Each layer keeps its own immutable snapshot. Changing a caret or hovering a
// row should not send the rest of a large retained CPU surface to Core Animation.
// Use a bounded grid, no history of overlapping snapshots or transparent holes.
struct ComponentBitmap {
    unsigned width = 0, height = 0;
    CGRect bounds = {};
    NSArray<CALayer *> *tiles = nil;
    bool sparse = false;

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
                         const uint8_t *rgba, size_t len, const uint32_t (*regions)[4], size_t count,
                         bool adaptive = false, bool topDown = false) {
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
        // For Spark, keep the single contiguous copy for scrolling, animation
        // and resize. A sparse grid needs a full, strided copy to initialize,
        // so avoid building one for an isolated small change between full frames.
        if (adaptive) {
            unsigned touched=0;
            for (unsigned i=0; i<rows*cols; ++i) touched+=changed[i];
            const bool small=touched*4<=rows*cols && !(tiles && rebuild);
            if (!small || (!tiles && !sparse)) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                const bool ok=presentBitmap(parent,w,h,rgba);
                if (ok) {
                    if (tiles) parent.sublayers=nil;
                    tiles=nil;
                    sparse=small;
                }
                [CATransaction commit];
                return ok ? len : 0;
            }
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
                    // UIKit and the pixel data both start at the top left.
                    // The desktop presenters use bottom-up CALayer coordinates.
                    const CGFloat sx=box.size.width/w, sy=box.size.height/h;
                    tile=[CALayer layer];
                    const unsigned rowY=topDown ? y : h-y-th;
                    tile.frame=CGRectMake(box.origin.x+x*sx,box.origin.y+rowY*sy,tw*sx,th*sy);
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
