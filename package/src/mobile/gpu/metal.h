#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// component_device.zig ABI. Pass the UIView's CAMetalLayer on the main
// thread and set its bounds and contentsScale before submitting a frame.
// The presenter retains the layer until Destroy. Frame data is borrowed
// synchronously and all widths and heights are in physical pixels.
typedef struct MobileMetal MobileMetal;
MobileMetal *componentMetalCreate(uint32_t slot, void *layer);
void componentMetalDestroy(MobileMetal *device);
bool componentMetalSoftware(MobileMetal *device);
void componentMetalAtlas(MobileMetal *device, uint32_t kind, uint32_t x, uint32_t y,
                         uint32_t w, uint32_t h, const uint8_t *pixels);
bool componentMetalRender(MobileMetal *device, uint32_t w, uint32_t h, float scale,
                          const uint8_t *bytes, size_t len, bool raster,
                          const uintptr_t (*images)[6], size_t imageCount,
                          const uint32_t (*layers)[2], size_t layerCount);
size_t componentMetalRasterRegions(MobileMetal *device, uint32_t w, uint32_t h,
                                   const uint8_t *rgba, size_t len,
                                   const uint32_t (*regions)[4], size_t count);

#ifdef __cplusplus
}
#endif
