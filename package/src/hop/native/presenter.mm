#include "component_metal.h"
static MetalUI uiSurfaces[33];
extern "C" bool thunderUISoftware(unsigned slot) { return uiSurfaces[slot].uiBitmap != nil; }
extern "C" void thunderUIRelease(unsigned slot) {
    if (sceneViews[slot]) releaseScene(sceneViews[slot]);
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
extern "C" bool thunderUIRender(unsigned slot,unsigned w,unsigned h,float scale,const void *bytes,size_t len,bool raster) {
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
