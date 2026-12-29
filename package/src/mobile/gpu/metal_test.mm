// Offscreen macOS test of the direct layer ABI. From package/src/mobile/gpu:
//   out=$(mktemp -d)
//   python3 ../../hop/native/shader.py "$out" ../../ui-core/src/render/ui.wgsl
//   xcrun clang++ -std=c++20 -fobjc-arc -I"$out" -framework Foundation -framework CoreGraphics -framework QuartzCore -framework Metal metal_test.mm -o "$out/test"
//   "$out/test"
#include "metal.mm"
#include <cassert>

@interface MobileTestLayer : CAMetalLayer
@property(nonatomic) BOOL unavailable;
@property(nonatomic,strong) id<MTLTexture> result;
@end
@implementation MobileTestLayer
- (id<CAMetalDrawable>)nextDrawable {
    if (self.unavailable) return nil;
    auto drawable = [super nextDrawable];
    self.result = drawable.texture;
    return drawable;
}
@end

static constexpr unsigned side = 256;
static uint8_t pixels[side*side*4];

static void software(MobileTestLayer *layer) {
    setenv("HOP_FORCE_CPU", "1", 1);
    auto device = componentMetalCreate(0, (__bridge void *)layer);
    unsetenv("HOP_FORCE_CPU");
    assert(device && componentMetalSoftware(device));
    auto bitmap = layer.sublayers.firstObject;
    const uint32_t region[][4] = {{0, 0, 1, 1}};
    auto paint = [&] {
        return componentMetalRasterRegions(device, side, side, pixels, sizeof pixels, region, 1);
    };
    // Two sparse submissions switch from one full snapshot to a tiled one.
    assert(paint() == sizeof pixels && bitmap.contents);
    assert(paint() == sizeof pixels && bitmap.sublayers.count == 4);
    assert(CGRectEqualToRect(bitmap.sublayers.firstObject.frame, CGRectMake(0,0,64,64)));
    id bottom = bitmap.sublayers.lastObject.contents;
    pixels[0] = pixels[3] = 255;
    assert(paint() == 128*128*4 && bitmap.sublayers.lastObject.contents == bottom);
    layer.bounds = CGRectMake(0,0,side,side);
    assert(paint() == sizeof pixels && CGRectEqualToRect(bitmap.frame, layer.bounds));
    componentMetalDestroy(device);
    assert(!bitmap.superlayer);
}

static void hardware(MobileTestLayer *layer) {
    auto device = componentMetalCreate(0, (__bridge void *)layer);
    assert(device && !componentMetalSoftware(device));
    assert(layer.device && !layer.framebufferOnly && layer.pixelFormat == MTLPixelFormatBGRA8Unorm);
    float quad[56] = {};
    quad[2] = quad[3] = side/2;
    quad[4] = quad[5] = -1;
    quad[6] = quad[7] = 1e6;
    quad[12] = quad[15] = quad[32] = quad[35] = 1;
    quad[42] = quad[43] = side;
    auto draw = [&] {
        return componentMetalRender(device, side, side, 2, (const uint8_t *)quad, sizeof quad,
                                    false, nullptr, 0, nullptr, 0);
    };
    layer.unavailable = YES;
    assert(!draw() && componentMetalSoftware(device));
    assert(componentMetalRasterRegions(device, side, side, pixels, sizeof pixels, nullptr, 0) == sizeof pixels);
    assert(layer.sublayers.firstObject.contents);
    layer.unavailable = NO;
#if TARGET_OS_IOS || TARGET_OS_MACCATALYST
    // A host can opt in for one frame to sync a UIKit overlay transition.
    [CATransaction begin];
    layer.presentsWithTransaction = YES;
    assert(draw() && !layer.sublayers.count);
    layer.presentsWithTransaction = NO;
    [CATransaction commit];
#endif
    assert(draw() && !layer.sublayers.count);
    assert(layer.result.width == side && layer.result.height == side);
    // Read the lower right corner to verify the physical size and 2x scale.
    auto result = [layer.device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto cmd = [device->metal.uiQueue commandBuffer];
    auto copy = [cmd blitCommandEncoder];
    [copy copyFromTexture:layer.result sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(side-1,side-1,0)
               sourceSize:MTLSizeMake(1,1,1) toBuffer:result destinationOffset:0
               destinationBytesPerRow:256 destinationBytesPerImage:256];
    [copy endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const uint8_t red[] = {0,0,255,255};
    assert(!cmd.error && !memcmp(result.contents, red, sizeof red));
    componentMetalDestroy(device);
}

int main() {
    @autoreleasepool {
        assert(!componentMetalCreate(0, nullptr));
        auto layer = [MobileTestLayer layer];
        layer.contentsScale = 2;
        layer.bounds = CGRectMake(0,0,side/2,side/2);
        software(layer);
        if (!MTLCreateSystemDefaultDevice()) return 2;
        layer.bounds = CGRectMake(0,0,side/2,side/2);
        hardware(layer);
    }
}
