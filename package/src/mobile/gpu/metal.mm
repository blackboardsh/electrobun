#include "metal.h"
#include "../../hop/native/component_bitmap.h"
#include <new>

// Each UIKit scene owns its own layer and renderer. Multiple scenes can
// submit through the same Zig slot without sharing atlases or old pixels.
struct MobileMetal {
    MetalUI metal;
    ComponentBitmap bitmap;
};

MobileMetal *componentMetalCreate(uint32_t, void *handle) {
    auto layer = (__bridge CAMetalLayer *)handle;
    if (![layer isKindOfClass:CAMetalLayer.class]) return nullptr;
    auto *device = new (std::nothrow) MobileMetal{};
    if (!device) return nullptr;
    if (!forceSoftware()) {
        if (!layer.device) layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        // The backdrop pass samples the drawable. Retained frames blit to it.
        layer.framebufferOnly = NO;
    }
    device->metal.attachLayer(layer);
    return device;
}

void componentMetalDestroy(MobileMetal *device) {
    if (!device) return;
    device->metal.thunderUIRelease();
    delete device;
}

bool componentMetalSoftware(MobileMetal *device) {
    return device->metal.software();
}

void componentMetalAtlas(MobileMetal *device, uint32_t kind, uint32_t x, uint32_t y,
                         uint32_t w, uint32_t h, const uint8_t *pixels) {
    device->metal.thunderAtlas(kind, x, y, w, h, pixels);
}

size_t componentMetalRasterRegions(MobileMetal *device, uint32_t w, uint32_t h,
                                   const uint8_t *rgba, size_t len,
                                   const uint32_t (*regions)[4], size_t count) {
    auto &metal = device->metal;
    if (!metal.uiBitmap) return 0;
    // UIKit doesn't autoresize sublayers. A bounds change also invalidates
    // the previous tile geometry even if the physical dimensions are equal.
    if (!CGRectEqualToRect(metal.uiBitmap.frame, metal.uiLayer.bounds)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        metal.uiBitmap.frame = metal.uiLayer.bounds;
        [CATransaction commit];
    }
    const uint32_t all[][4] = {{0, 0, w, h}};
    const auto copied = device->bitmap.renderRegions(metal.uiBitmap, w, h, rgba, len,
        count ? regions : all, count ? count : 1, /*adaptive=*/true, /*topDown=*/true);
    if (copied) metal.bitmapSubmitted();
    return copied;
}

bool componentMetalRender(MobileMetal *device, uint32_t w, uint32_t h, float scale,
                          const uint8_t *bytes, size_t len, bool raster,
                          const uintptr_t (*images)[6], size_t imageCount,
                          const uint32_t (*layers)[2], size_t layerCount) {
    if (!w || !h || (len && !bytes) || (imageCount && !images) || (layerCount && !layers)) return false;
    if (raster ? len != size_t(w)*h*4 : len%224 != 0) return false;
    auto &metal = device->metal;
    // Unsupported frames can arrive when a retry is due. Keep updating
    // the visible bitmap until a primitive frame actually commits.
    if (raster && metal.uiBitmap)
        return componentMetalRasterRegions(device, w, h, bytes, len, nullptr, 0) != 0;
    const bool recovering = metal.uiBitmap != nil;
    const bool ok = metal.thunderUIRender(w, h, scale, bytes, len, raster,
                                          images, imageCount, layers, layerCount);
    if (ok && recovering) device->bitmap = {};
    return ok;
}
