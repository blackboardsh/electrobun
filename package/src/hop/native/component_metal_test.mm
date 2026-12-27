// Offscreen pixel test. Run from package/src/hop/native on a macOS Metal host.
//   out=$(mktemp -d)
//   python3 shader.py "$out"
//   xcrun clang++ -std=c++20 -fobjc-arc -I"$out" -framework Cocoa -framework Metal -framework QuartzCore component_metal_test.mm -o "$out/test"
//   "$out/test"
#include "component_presenter.mm"

// Host just the Spark UI bridge. The scene view is never mounted here.
@protocol SparkHostView
@property (readonly) NSView *nsView;
@end
static struct { __weak NSView *rootUI; } scenes[33];
static void *sceneViews[33];
static void releaseScene(void *) { abort(); }
static unsigned uiFrames;
#include "presenter.mm"

@interface TestLayer : CAMetalLayer
@property(nonatomic,strong) id<MTLTexture> result;
@property(nonatomic) unsigned acquisitions;
@property(nonatomic) BOOL unavailable;
@end
@implementation TestLayer
-(id<CAMetalDrawable>)nextDrawable {
    self.acquisitions++;
    if (self.unavailable) return nil;
    auto d=[super nextDrawable];
    self.result=d.texture;
    return d;
}
@end

// The queue and drawable are valid, but texture creation through the layer's
// nil device returns nil. Exercise failure without exhausting system memory.
@interface MissingUploadLayer : CAMetalLayer
@property(nonatomic,strong) id<CAMetalDrawable> drawable;
@end
@implementation MissingUploadLayer
-(id<CAMetalDrawable>)nextDrawable { return self.drawable; }
@end

// Read the drawable, not the backing texture. This also checks that the
// retained pixels were copied onto each fresh drawable.
static NSData *readback(MetalUI &m, TestLayer *layer) {
    const auto w=layer.result.width, h=layer.result.height;
    auto frame=[layer.device newBufferWithLength:w*h*4 options:MTLResourceStorageModeShared];
    auto cmd=[m.uiQueue commandBuffer];
    auto blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:layer.result sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
          sourceSize:MTLSizeMake(w,h,1) toBuffer:frame destinationOffset:0 destinationBytesPerRow:w*4 destinationBytesPerImage:w*h*4];
    [blit endEncoding];
    [cmd commit]; [cmd waitUntilCompleted];
    return cmd.error ? nil : [NSData dataWithBytes:frame.contents length:w*h*4];
}

// Drive both native bridges through a real layer, withholding selected
// drawables. A retry must never acquire again during the failed frame.
static int checkDrawableRecovery(id<MTLDevice> device, bool sdk) {
    constexpr unsigned slot=1, side=256;
    MetalUI &m=sdk ? presenters[slot] : uiSurfaces[slot];
    ComponentBitmap &grid=sdk ? bitmaps[slot] : uiBitmaps[slot];
    auto layer=[TestLayer layer];
    layer.frame=CGRectMake(0,0,side,side);
    layer.device=device;
    layer.framebufferOnly=NO;
    m.uiLayer=layer;
    if (!m.initMetalUI()) return 35;
    uint8_t pixels[side*side*4]={};
    const uint32_t dirty[][4]={{0,0,1,1}};
    float red[56]={};
    red[2]=red[3]=red[42]=red[43]=side;
    red[4]=red[5]=-1; red[6]=red[7]=1e6;
    red[12]=red[15]=red[32]=red[35]=1;
    auto software=[&] { return sdk ? componentMetalSoftware(&m) : thunderUISoftware(slot); };
    auto present=[&](bool invalid=false) {
        const uint32_t bad[][2]={{0,3}};
        return sdk ? componentMetalRender(&m,side,side,1,red,sizeof red,false,nullptr,0,invalid?bad:nullptr,invalid)
                   : thunderUIMetalRender(slot,side,side,1,red,sizeof red,nullptr,0,invalid?bad:nullptr,invalid);
    };
    auto tile=[&] {
        return sdk ? componentMetalRasterRegions(&m,side,side,pixels,sizeof pixels,dirty,1)
                   : thunderUIBitmapRegions(slot,side,side,pixels,sizeof pixels,dirty,1);
    };
    auto raster=[&] {
        return sdk ? componentMetalRender(&m,side,side,1,pixels,sizeof pixels,true,nullptr,0,nullptr,0)
                   : thunderUIRender(slot,side,side,1,pixels,sizeof pixels,true);
    };
    auto close=[&] { if (sdk) componentMetalDestroy(&m); else thunderUIRelease(slot); };

    layer.unavailable=YES;
    if (software() || present()) return 36;
    auto bitmap=m.uiBitmap;
    for (int i=0;i<8;++i) if (!software()) return 37;
    if (tile()!=sizeof pixels || software() || layer.acquisitions!=1) return 38;
    if (present() || !tile() || !software() || !tile() || software() || layer.acquisitions!=2) return 39;
    if (bitmap.superlayer!=layer || bitmap.sublayers.count!=4 || !grid.tiles) return 40;

    // Acquire, then fail during encoding. Keep the old tiles until commit.
    layer.unavailable=NO;
    @autoreleasepool {
        if (present(true) || m.uiBitmap!=bitmap || bitmap.superlayer!=layer || !grid.tiles) return 41;
    }
    if (!present() || m.uiBitmap || bitmap.superlayer || grid.tiles || grid.sparse) return 42;
    const uint8_t bgra[]={0,0,255,255};
    auto frame=readback(m,layer);
    if (frame.length!=sizeof pixels || memcmp(frame.bytes,bgra,4)) return 43;

    // A second outage at identical dimensions needs a fresh, complete grid.
    layer.unavailable=YES;
    if (present() || tile()!=sizeof pixels || m.uiBitmap==bitmap || software()) return 44;
    if (sdk ? m.uiBitmap.sublayers.count!=4 : !m.uiBitmap.contents) return 45;
    const auto before=layer.acquisitions;
    if (!raster() || layer.acquisitions!=before) return 46;
    layer.unavailable=NO;
    if (!present() || m.uiBitmap) return 47;

    // Persistent loss probes at 1,2,4,8,16,32,64,96. No extra polling.
    layer.unavailable=YES;
    const auto start=layer.acquisitions;
    // The initial failure can also occur during an unsupported-frame upload.
    if (!raster() || !m.uiBitmap || layer.acquisitions!=start+1) return 54;
    for (int i=1;i<96;++i) @autoreleasepool {
        if (!software() && present()) return 48;
        if (!software() || !tile()) return 49;
    }
    if (layer.acquisitions!=start+8) return 50;
    bitmap=m.uiBitmap;
    close();
    if (m.uiLayer || m.uiBitmap || bitmap.superlayer || grid.tiles) return 51;

    // Reuse the slot in the same state as forced or unavailable software.
    m.uiLayer=layer;
    m.uiBitmap=bitmapLayer(layer);
    layer.unavailable=NO;
    for (int i=0;i<34;++i) @autoreleasepool {
        if (!software() || !tile() || present()) return 52;
    }
    if (layer.acquisitions!=start+8) return 53;
    close();
    return 0;
}

static int checkBitmapFailure(MetalUI &m, TestLayer *layer) {
    uint8_t pixels[64*64*4] = {};
    for (size_t i=0; i<sizeof(pixels); i+=4) pixels[i]=pixels[i+3]=255;
    const auto before=m.frames;
    @autoreleasepool {
        auto missing=[MissingUploadLayer layer];
        missing.device=nil;
        missing.drawable=[layer nextDrawable];
        if (!missing.drawable || missing.device) return 26;
        m.uiLayer=missing;
        bool ok=m.thunderUIRender(64,64,1,pixels,sizeof(pixels),true);
        m.uiLayer=layer;
        if (ok || m.frames!=before || m.uiBitmap) return 27;
    }
    // A failed bitmap upload must not poison later submissions.
    if (!m.thunderUIRender(64,64,1,pixels,sizeof(pixels),true) || m.frames!=before+1) return 28;
    auto actual=readback(m,layer);
    const uint8_t red[]={0,0,255,255};
    if (!actual || memcmp(actual.bytes,red,sizeof red)!=0) return 29;
    return 0;
}

// Compare the folded image parameters emitted by gpu.zig with the original
// full-size opacity layer, including the intermediate UNORM rounding.
static int compareImageOpacity(MetalUI &m, TestLayer *layer) {
    uint8_t texels[]={128,0,0,128, 0,192,0,192, 0,0,255,255, 0,0,0,0};
    const uintptr_t images[][6]={{1,2,1,2,2,(uintptr_t)texels}};
    const uint32_t ops[][2]={{1,1},{2,0}};
    for (int i=0;i<4;++i) @autoreleasepool {
        float p[3][56]={};
        for (auto &r:p) {
            r[2]=r[3]=r[6]=r[7]=64;
            r[32]=r[35]=1;
            r[42]=r[43]=64;
        }
        p[0][15]=1; // black
        auto &img=p[1];
        img[38]=6;
        img[28]=.75f;
        img[29]=i%2;
        img[54]=img[55]=1;
        img[8]=img[9]=img[10]=img[11]=11.5f;
        p[2][38]=7;
        p[2][28]=i<2 ? .5f : .0625f;
        if (!m.thunderUIRender(64,64,1,p,sizeof(p),false,images,1,ops,2) || !m.layers[0]) return 30;
        auto expected=readback(m,layer);
        img[30]=img[28];
        img[31]=p[2][28];
        img[28]*=img[31];
        if (!m.thunderUIRender(64,64,1,p,2*sizeof(*p),false,images,1) || m.layers[0]) return 31;
        auto actual=readback(m,layer);
        if (expected.length!=64*64*4 || actual.length!=expected.length) return 32;
        const auto *a=static_cast<const uint8_t *>(actual.bytes);
        const auto *b=static_cast<const uint8_t *>(expected.bytes);
        if (!b[(16*64+16)*4+2] || b[2]) return 33; // visible image and clear rounded corner
        for (NSUInteger j=0;j<expected.length;++j) if (abs(a[j]-b[j])>1) return 34;
    }
    return 0;
}

// Compare the two encodings at fractional edges on clear and opaque backgrounds.
// HOP_UI_METAL_TIMING=1 repeats each variant at desktop size. Use the stream
// and frame ranges to match GPU timestamps, excluding readback and first use.
static int compareRectOpacity(MetalUI &m, TestLayer *layer) {
    const unsigned w=m.timingID ? 1280 : 64, h=m.timingID ? 720 : 64;
    const unsigned repeats=m.timingID ? 8 : 1;
    const uint32_t ops[][2]={{1,1},{2,0}};
    for (int i=0;i<4;++i) @autoreleasepool {
        float p[3][56]={};
        for (auto &r:p) {
            r[2]=r[6]=r[42]=w;
            r[3]=r[7]=r[43]=h;
            r[32]=r[35]=1;
        }
        if (i&1) p[0][14]=p[0][15]=1;
        auto &r=p[1];
        r[0]=7.25f; r[1]=9.5f; r[2]=46; r[3]=42;
        r[4]=8.25f; r[5]=10.5f; r[6]=44; r[7]=40;
        if (i) r[8]=r[9]=r[10]=r[11]=6.25f;
        r[12]=.47f; r[13]=.23f; r[14]=.15f; r[15]=i&1 ? 1 : .68f;
        if (i>=2) {
            r[39]=1;
            r[40]=13.25f; r[41]=12; r[42]=49; r[43]=47.75f;
            r[44]=13.25f; r[45]=12; r[46]=35.75f; r[47]=35.75f;
            r[48]=r[49]=r[50]=r[51]=9;
        }
        p[2][38]=7;
        p[2][28]=i==3 ? .0625f : .45f;
        auto draw=[&](bool folded) {
            if (m.timingID) fprintf(stderr,"rect-opacity stream=%u case=%d folded=%d frames=%u..%u\n",
                                    m.timingID,i,folded,m.frames+1,m.frames+repeats);
            for (unsigned k=0;k<repeats;++k) @autoreleasepool {
                if (!m.thunderUIRender(w,h,1,p,(folded ? 2 : 3)*sizeof(*p),false,
                                       nullptr,0,folded ? nullptr : ops,folded ? 0 : 2)) return false;
            }
            return true;
        };
        if (!draw(false) || !m.layers[0]) return 55;
        auto expected=readback(m,layer);
        r[31]=p[2][28];
        for (int j=0;j<4;++j) {
            r[16+j]=r[12+j];
            r[12+j]*=r[31];
        }
        if (!draw(true) || m.layers[0]) return 56;
        auto actual=readback(m,layer);
        if (expected.length!=w*h*4 || actual.length!=expected.length) return 57;
        const auto *a=static_cast<const uint8_t *>(actual.bytes);
        const auto *b=static_cast<const uint8_t *>(expected.bytes);
        if (!b[(30*w+30)*4+2] || b[2]) return 58;
        for (NSUInteger j=0;j<expected.length;++j) if (abs(a[j]-b[j])>1) return 59;
    }
    return 0;
}

static int compareRetained(id<MTLDevice> device) {
    MetalUI &m = uiSurfaces[0], ref{};
    MetalUI *presenters[]={&m,&ref};
    for (MetalUI *ui : presenters) {
        auto layer=[TestLayer layer];
        layer.frame=CGRectMake(0,0,256,128);
        layer.device=device;
        layer.framebufferOnly=NO;
        ui->uiLayer=layer;
        if (!ui->initMetalUI()) return 10;
    }
    float p[6][56]={};
    auto rect=[&](int i,float x,float y,float w,float h) {
        p[i][0]=p[i][4]=x; p[i][1]=p[i][5]=y;
        p[i][2]=p[i][6]=w; p[i][3]=p[i][7]=h;
    };
    for (auto &r:p) {
        r[15]=r[28]=r[32]=r[35]=r[54]=r[55]=1;
        r[42]=r[43]=1e9;
    }
    // Two disjoint gradients, one image, and an isolated opacity group.
    rect(0,0,0,256,128);
    p[0][4]=p[0][5]=-1; p[0][6]=p[0][7]=1e6;
    for (int i=1;i<=2;++i) {
        rect(i,i==1 ? 4 : 200,i==1 ? 4 : 100,40,20);
        p[i][38]=3; p[i][16]=p[i][0]+20; p[i][18]=1; p[i][20]=40; p[i][24]=.5/512;
    }
    rect(3,120,70,16,16); p[3][38]=6;
    rect(4,4,90,40,20); p[4][12]=1;
    rect(5,0,0,256,128); p[5][38]=7; p[5][28]=.5;
    uint8_t lut[256][4]={}, texel[]={0,255,0,255};
    for (int i=0;i<256;++i) { lut[i][0]=i; lut[i][3]=255; }
    uintptr_t images[][6]={{3,1,1,1,1,(uintptr_t)texel}};
    uint32_t ops[][2]={{4,1},{5,0}};
    NSData *previous=nil;
    auto compare=[&](bool retained) -> bool {
        @autoreleasepool {
            ref.history={}; // always render a full frame
            for (MetalUI *ui : presenters) {
                ui->thunderAtlas(2,0,0,256,1,lut);
            }
            // Compare Spark's primary slot with direct full-frame component rendering.
            const unsigned before = uiFrames;
            if (!thunderUIMetalRender(0,p[0][2],128,1,p,sizeof(p),images,1,ops,2) ||
                uiFrames != before+1 ||
                !ref.thunderUIRender(p[0][2],128,1,p,sizeof(p),false,images,1,ops,2)) return false;
            auto actual=readback(m,(TestLayer *)m.uiLayer);
            auto expected=readback(ref,(TestLayer *)ref.uiLayer);
            if (!!m.history.texture!=retained || ![actual isEqualToData:expected] ||
                [actual isEqualToData:previous]) return false;
            previous=actual;
            return true;
        }
    };
    if (!compare(false)) return 11;
    auto move=[&] { ++p[1][16]; --p[2][16]; };
    move();
    if (!compare(true)) return 12; // seed
    move();
    MetalUIDamage damage{};
    if (!m.history.sparse(damage,p,sizeof(p),256,128,1) || damage.count!=2 ||
        !compare(true) || m.layers[0]) return 13; // untouched layer skipped
    p[4][36]=20;
    if (!compare(true) || !m.layers[0]) return 14;
    p[4][36]=p[4][37]=-1000;
    if (!compare(true)) return 15;
    ++images[0][2]; texel[0]=255;
    if (!compare(false)) return 16;
    move();
    if (!compare(true)) return 17;
    ops[0][0]=3; // include image in opacity group
    if (!compare(false)) return 18;
    move();
    if (!compare(true)) return 19;
    for (auto &t:lut) t[1]=255;
    if (!compare(false)) return 20;
    move();
    if (!compare(true)) return 21;
    p[0][2]=320;
    if (!compare(false)) return 22;
    move();
    if (!compare(true)) return 23;
    p[0][15]=.5;
    if (!compare(false)) return 24;
    thunderUIRelease(0);
    if (uiFrames) return 25;
    ref.thunderUIRelease();
    return 0;
}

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
        if (int code=checkBitmapFailure(m,layer)) return code;
        if (int code=compareImageOpacity(m,layer)) return code;
        if (int code=compareRectOpacity(m,layer)) return code;
        m.thunderUIRelease();
        if (int code=checkDrawableRecovery(layer.device,false)) return code;
        if (int code=checkDrawableRecovery(layer.device,true)) return code;
        return compareRetained(layer.device);
    }
}
