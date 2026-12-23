// Compare retained tile updates with the normal single-image layer offscreen.
// No window, GPU or test account required. Run from package/src/hop/native:
//   out=$(mktemp -d)
//   python3 shader.py "$out"
//   xcrun clang++ -std=c++20 -fobjc-arc -I"$out" -framework Cocoa -framework Metal -framework QuartzCore component_bitmap_test.mm -o "$out/tiles"
//   "$out/tiles"
#include "component_presenter.mm"
#include <vector>
#include <cassert>
using Pixels = std::vector<uint32_t>;

static Pixels snapshot(CALayer *layer, unsigned w, unsigned h) {
    Pixels pixels(w*h,0);
    auto cs=CGColorSpaceCreateDeviceRGB();
    auto ctx=CGBitmapContextCreate(pixels.data(),w,h,8,w*4,cs,
        kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    assert(ctx);
    CGContextScaleCTM(ctx,w/layer.bounds.size.width,h/layer.bounds.size.height);
    [layer renderInContext:ctx];
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    return pixels;
}

static void compare(ComponentBitmap &grid, CALayer *a, CALayer *b, int scale) {
    const unsigned w=674, h=394;
    const size_t n=size_t(w)*h*4;
    a.frame=b.frame=CGRectMake(0,0,w/scale,h/scale);
    Pixels src(w*h);
    for (unsigned i=0; i<w*h; ++i) src[i]=0xff000000|(i*12345 & 0xffffff);
    auto data=(uint8_t*)src.data();
    const uint32_t all[]={0,0,w,h};
    assert(grid.render(a,w,h,data,n,all)==n);
    auto check=[&]{
        assert(presentBitmap(b,w,h,data));
        assert(snapshot(a,w,h)==snapshot(b,w,h));
    };
    check();
    id before=grid.tiles.firstObject.contents;
    id old=grid.tiles.lastObject.contents;
    src.back()=0; // Alpha must replace the old contents.
    const uint32_t edge[]={w-1,h-1,1,1};
    assert(grid.render(a,w,h,data,n,edge)==size_t(w%128)*(h%128)*4);
    assert(grid.tiles.firstObject.contents==before && grid.tiles.lastObject.contents!=old);
    check();
    const uint32_t crossing[]={127,127,3,3};
    for(unsigned y=127;y<130;++y)for(unsigned x=127;x<130;++x)src[y*w+x]=0xffffffff;
    assert(grid.render(a,w,h,data,n,crossing)==size_t(4*128*128*4));
    assert(grid.tiles.firstObject.contents!=before);
    check();
    const uint32_t islands[][4]={{5,4,1,1},{20,4,1,1},{w-2,h-1,1,1}};
    id untouched=grid.tiles[2].contents;
    src[4*w+5]=src[4*w+20]=src[w*h-2]=0xff716655;
    assert(grid.renderRegions(a,w,h,data,n,islands,3)==size_t(128*128+(w%128)*(h%128))*4);
    assert(grid.tiles[2].contents==untouched);
    check();
    const uint32_t invalidList[][4]={{0,0,1,1},{w,0,1,1}};
    id unchanged=grid.tiles.firstObject.contents;
    assert(!grid.renderRegions(a,w,h,data,n,invalidList,2));
    assert(grid.tiles.firstObject.contents==unchanged);
    const uint32_t invalid[]={w-2,h-1,6,1};
    assert(!grid.render(a,w,h,data,n,invalid) && !grid.render(a,w,h,data,n-1,edge));
    // Retained images never alias mutable CPU memory.
    auto image=snapshot(a,w,h);
    assert(image[0] && image[w*h-1]==0);
    src.clear();src.shrink_to_fit();
    assert(snapshot(a,w,h)==image);
}

int main() {
    @autoreleasepool {
        ComponentBitmap bitmap;
        CALayer *a=[CALayer layer],*b=[CALayer layer];
        compare(bitmap,a,b,1);
        compare(bitmap,a,b,2);
        const uint32_t changed[]={1,1,1,1};
        const uint32_t tiny[]={0,0xff000000,0xffffffff,0};
        assert(bitmap.render(a,2,2,(const uint8_t*)tiny,sizeof(tiny),changed)==sizeof(tiny));
        assert(a.sublayers.count==1);
    }
}
