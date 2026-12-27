#include "component_metal.h"
#include "component_bitmap.h"
static ComponentBitmap uiBitmaps[33];
static MetalUI uiSurfaces[33];
extern "C" bool thunderUISoftware(unsigned slot) { return uiSurfaces[slot].uiBitmap != nil; }
extern "C" void thunderUIRelease(unsigned slot) {
    if (sceneViews[slot]) releaseScene(sceneViews[slot]);
    uiBitmaps[slot] = {};
    uiSurfaces[slot].thunderUIRelease();
    if (!slot) uiFrames = 0;
}
extern "C" bool thunderUIInit(unsigned slot, void *view, bool) {
    scenes[slot].rootUI = [(__bridge id<SparkHostView>)view nsView];
    return uiSurfaces[slot].thunderUIInit(view);
}
extern "C" void thunderAtlas(unsigned slot, unsigned i,unsigned x,unsigned y,unsigned w,unsigned h,const void *bytes) {
    uiSurfaces[slot].thunderAtlas(i,x,y,w,h,bytes);
}
// Borrow the retained frame only for this call. Each updated tile owns
// immutable pixels until Core Animation releases its snapshot.
extern "C" size_t thunderUIBitmapRegions(unsigned slot, unsigned w, unsigned h,
                                          const uint8_t *rgba, size_t len,
                                          const uint32_t (*regions)[4], size_t count) {
    if (slot >= sizeof(uiSurfaces)/sizeof(*uiSurfaces)) return 0;
    auto &surface = uiSurfaces[slot];
    const size_t copied = uiBitmaps[slot].renderRegions(surface.uiBitmap,w,h,rgba,len,regions,count,true);
    if (!copied) return 0;
    if (!surface.frames++) fprintf(stderr, "Thunder CPU UI\n");
    if (!slot) uiFrames = surface.frames;
    return copied;
}

extern "C" bool thunderUIRender(unsigned slot,unsigned w,unsigned h,float scale,const void *bytes,size_t len,bool raster) {
    // Keep the complete-frame entry point usable after a tiled submission.
    if (raster && uiSurfaces[slot].uiBitmap) {
        const uint32_t all[][4] = {{0,0,w,h}};
        return thunderUIBitmapRegions(slot,w,h,(const uint8_t *)bytes,len,all,1) != 0;
    }
    bool ok = uiSurfaces[slot].thunderUIRender(w,h,scale,bytes,len,raster);
    if (!slot) uiFrames = uiSurfaces[0].frames;
    return ok;
}

extern "C" bool thunderUIMetalRender(unsigned slot, unsigned w, unsigned h, float scale,
                                     const void *bytes, size_t len,
                                     const uintptr_t (*images)[6], size_t imageCount,
                                     const uint32_t (*layers)[2], size_t layerCount) {
    bool ok = uiSurfaces[slot].thunderUIRender(w, h, scale, bytes, len, false,
                                              images, imageCount, layers, layerCount);
    if (!slot) uiFrames = uiSurfaces[0].frames;
    return ok;
}
