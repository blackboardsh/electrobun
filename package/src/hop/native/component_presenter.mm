// Only the UI renderer. No Spark application host, scene callbacks or WebKit.
#include "component_metal.h"
#include "component_bitmap.h"

static MetalUI presenters[33];
static ComponentBitmap bitmaps[33];

extern "C" size_t componentMetalRasterRegions(MetalUI *metal, unsigned w, unsigned h,
                                              const uint8_t *rgba, size_t len,
                                              const uint32_t (*regions)[4], size_t count) {
    const auto copied = bitmaps[metal-presenters].renderRegions(metal->uiBitmap,w,h,rgba,len,regions,count);
    if (copied) metal->bitmapSubmitted();
    return copied;
}

extern "C" size_t componentMetalRaster(MetalUI *metal, unsigned w, unsigned h,
                                       const uint8_t *rgba, size_t len, const uint32_t dirty[4]) {
    if (!dirty) return 0;
    const uint32_t rect[][4] = {{dirty[0],dirty[1],dirty[2],dirty[3]}};
    return componentMetalRasterRegions(metal,w,h,rgba,len,rect,1);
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
    return metal->software();
}

extern "C" void componentMetalAtlas(MetalUI *metal, unsigned i, unsigned x, unsigned y,
                                    unsigned w, unsigned h, const void *pixels) {
    metal->thunderAtlas(i, x, y, w, h, pixels);
}

extern "C" bool componentMetalRender(MetalUI *metal, unsigned w, unsigned h, float scale,
                                     const void *bytes, size_t len, bool raster,
                                     const uintptr_t (*images)[6], size_t imageCount,
                                     const uint32_t (*layers)[2], size_t layerCount) {
    // A frame requiring rasterization can arrive while a retry is due.
    // Update the visible tiles instead of painting underneath them.
    if (raster && metal->uiBitmap) {
        const uint32_t all[] = {0,0,w,h};
        return componentMetalRaster(metal,w,h,(const uint8_t *)bytes,len,all) != 0;
    }
    const bool recovering = metal->uiBitmap != nil;
    bool ok = metal->thunderUIRender(w, h, scale, bytes, len, raster, images, imageCount, layers, layerCount);
    if (ok && recovering) bitmaps[metal-presenters] = {};
    return ok;
}

extern "C" void componentWakeAfter(uint32_t ms, uint64_t ticket, void (*wake)(uint64_t)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(ms) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ wake(ticket); });
}
