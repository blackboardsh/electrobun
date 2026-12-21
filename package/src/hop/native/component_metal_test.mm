// Offscreen pixel test. Run from package/src/hop/native on a macOS Metal host.
//   out=$(mktemp -d)
//   python3 shader.py "$out"
//   xcrun clang++ -std=c++20 -fobjc-arc -I"$out" -framework Cocoa -framework Metal -framework QuartzCore component_metal_test.mm -o "$out/test"
//   "$out/test"
#include "component_metal.h"

@interface TestLayer : CAMetalLayer
@property(nonatomic,strong) id<MTLTexture> result;
@end
@implementation TestLayer
-(id<CAMetalDrawable>)nextDrawable {
    auto d=[super nextDrawable];
    self.result=d.texture;
    return d;
}
@end

int main() {
    @autoreleasepool {
        auto layer=[TestLayer layer];layer.device=MTLCreateSystemDefaultDevice();
        if (!layer.device) return 2;
        layer.framebufferOnly=NO;
        layer.frame=CGRectMake(0,0,64,64);
        MetalUI m{};
        m.uiLayer=layer;
        if(!m.initMetalUI())return 1;
        float instances[4][56]={};
        for (auto &r: instances) {
            r[2]=r[3]=r[6]=r[7]=64;
            r[28]=r[32]=r[35]=1;
            r[42]=r[43]=64;
            r[54]=r[55]=1;
        }
        // Black base + red texel nested at half opacity twice.
        instances[0][15]=1;
        instances[1][38]=6;
        for(int i=2;i<4;++i){instances[i][38]=7;instances[i][28]=0.5;}
        uint8_t texel[4]={255,0,0,255};
        const uintptr_t images[][6]={{1,1,1,1,1,(uintptr_t)texel}};
        const uint32_t layers[][2]={{1,1},{1,1},{2,0},{3,0}};
        if(!m.thunderUIRender(64,64,1,instances,sizeof(instances),false,images,1,layers,4))return 3;
        auto result=[layer.device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto command=[m.uiQueue commandBuffer];
        auto enc=[command blitCommandEncoder];
        [enc copyFromTexture:layer.result sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(31,31,0)
          sourceSize:MTLSizeMake(1,1,1) toBuffer:result destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
        [enc endEncoding];
        [command commit]; [command waitUntilCompleted];
        uint8_t *bgra=(uint8_t *)result.contents;
        printf("BGRA: %d %d %d %d\n",bgra[0],bgra[1],bgra[2],bgra[3]);
        if (bgra[0] || bgra[1] || abs(bgra[2]-64)>1 || bgra[3]!=255) return 4;
        // White left half, black right half. Blur only below row 8, then
        // paint a red foreground box with a perfectly sharp left edge.
        float scene[3][56] = {};
        for (auto &r : scene) {
            r[2]=r[3]=r[6]=r[7]=64;
            r[32]=r[35]=1;
            r[42]=r[43]=64;
            r[15]=1;
        }
        scene[1][2]=scene[1][6]=32;
        scene[1][12]=scene[1][13]=scene[1][14]=1;
        scene[2][0]=scene[2][4]=44;
        scene[2][1]=scene[2][5]=32;
        scene[2][12]=1;
        // Separable [1,2,1]/4 kernel: center weight .5, one pair at 1.
        const uint32_t blur[][2]={{2,2},{0,8},{64,64},{0x3f000000,1},{0x3f800000,0x3e800000}};
        if (!m.thunderUIRender(64,64,1,scene,sizeof(scene),false,nullptr,0,blur,5)) return 5;
        auto frame=[layer.device newBufferWithLength:64*256 options:MTLResourceStorageModeShared];
        command=[m.uiQueue commandBuffer];
        enc=[command blitCommandEncoder];
        [enc copyFromTexture:layer.result sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
          sourceSize:MTLSizeMake(64,64,1) toBuffer:frame destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:64*256];
        [enc endEncoding];
        [command commit]; [command waitUntilCompleted];
        if (command.error) return 6;
        auto check = [&](unsigned x, unsigned y, int red, int other) {
            const auto pixel=static_cast<const uint8_t *>(frame.contents)+y*256+x*4;
            return abs(pixel[0]-other)<=1 && abs(pixel[1]-other)<=1 && abs(pixel[2]-red)<=1 && pixel[3]==255;
        };
        if (!check(31,7,255,255) || !check(32,7,0,0) ||
            !check(31,25,191,191) || !check(32,25,64,64) ||
            !check(43,34,0,0) || !check(44,34,255,0)) return 7;
        if (!m.layers[0] || m.layers[1]) return 8;
        // The retained texture must be released after dismissing the scrim.
        if (!m.thunderUIRender(64,64,1,scene,sizeof(scene),false) || m.layers[0]) return 9;
        m.thunderUIRelease();
    }
}
