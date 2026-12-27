// cl /std:c++20 /EHsc native_image_test.cpp ole32.lib user32.lib gdi32.lib
#define NOMINMAX
#undef NDEBUG
#include "native_image.h"
#include <cassert>
#include <cstdio>

namespace image = electrobun::native_image;
struct Sample {
    std::vector<uint8_t> bytes;
    uint32_t width = 0, height = 0, calls = 0;
    static uint32_t receive(void* context, const uint8_t* data, uint32_t len, uint32_t width, uint32_t height) {
        auto& self = *static_cast<Sample*>(context);
        self.bytes.assign(data, data + len);
        self.width = width;
        self.height = height;
        ++self.calls;
        return 7; // Arbitrary consumer error must propagate.
    }
    uint32_t decode(Sample& target, uint32_t edge = 0) {
        return image::decode(bytes.data(), static_cast<uint32_t>(bytes.size()), edge, &target, receive);
    }
};

static BOOL WINAPI reject(DWORD event, NOTIFYICONDATAW* update) {
    assert(event == NIM_MODIFY && update->uFlags == NIF_ICON && update->hIcon);
    return FALSE;
}
static BOOL WINAPI accept(DWORD event, NOTIFYICONDATAW* update) {
    reject(event, update);
    return TRUE;
}

static void tray() {
    NOTIFYICONDATAW item{};
    item.hIcon = LoadIcon(nullptr, IDI_APPLICATION);
    const auto original = item.hIcon;
    BYTE red[] = {255, 0, 0, 128};
    for (int i = 0; i < 10; ++i) {
        image::PendingIcon icon{image::trayIcon(red, 1, 1, 24, 16)};
        const auto previous = item.hIcon;
        assert(icon.handle && icon.publish(item, reject) == 4 && item.hIcon == previous);
        assert(icon.publish(item, accept) == 0 && !icon.handle && item.hIcon != previous);
    }
    red[0] = 0; // The icon no longer borrows source pixels.
    ICONINFO info{};
    assert(GetIconInfo(item.hIcon, &info));
    BITMAP bitmap{};
    assert(GetObjectW(info.hbmColor, sizeof(bitmap), &bitmap));
    assert(bitmap.bmWidth == 24 && bitmap.bmHeight == 16 && bitmap.bmBitsPixel == 32);
    DWORD pixels[24 * 16]{};
    assert(GetBitmapBits(info.hbmColor, sizeof(pixels), pixels) == sizeof(pixels));
    assert(pixels[0] == 0x80800000);
    DeleteObject(info.hbmColor);
    DeleteObject(info.hbmMask);
    DestroyIcon(item.hIcon);
    assert(original == LoadIcon(nullptr, IDI_APPLICATION));
}

int main() {
    const std::vector<uint8_t> rgba{201, 49, 13, 0, 255, 1, 127, 128, 13, 23, 255, 255};
    Sample png, jpeg, decoded, thumb;
    assert(image::encode(rgba.data(), 3, 1, 2, 0, &png, Sample::receive) == 7);
    assert(png.calls == 1 && png.width == 3 && png.height == 1);
    assert(png.decode(decoded, 20) == 7 && decoded.bytes == rgba && decoded.calls == 1);
    assert(png.decode(thumb, 1) == 7 && thumb.width == 1 && thumb.height == 1);
    std::vector<uint8_t> white(24 * 18 * 4, 255);
    assert(image::encode(white.data(), 24, 18, 3, 93, &jpeg, Sample::receive) == 7);
    assert(jpeg.calls == 1 && jpeg.width == 24 && jpeg.height == 18);
    assert(jpeg.decode(decoded) == 7 && decoded.bytes == white);
    const BYTE rotate90[] = {0xff,0xe1,0,34,'E','x','i','f',0,0,'I','I',42,0,8,0,0,0,
        1,0,18,1,3,0,1,0,0,0,6,0,0,0,0,0,0,0};
    jpeg.bytes.insert(jpeg.bytes.begin() + 2, std::begin(rotate90), std::end(rotate90));
    assert(jpeg.decode(thumb, 10) == 7 && thumb.width == 8 && thumb.height == 10);
    // EXIF 5 transposes, 7 transposes across the opposite diagonal.
    std::vector<BYTE> bands(32 * 16 * 4, 255);
    for (UINT y = 0; y < 16; ++y) {
        for (UINT x = 0; x < 32; ++x) {
            BYTE* pixel = bands.data() + 4 * (y * 32 + x);
            pixel[0] = x < 16 ? 255 : 0;
            pixel[1] = x < 16 ? 0 : 255;
            pixel[2] = 0;
        }
    }
    assert(image::encode(bands.data(), 32, 16, 3, 95, &jpeg, Sample::receive) == 7);
    jpeg.bytes.insert(jpeg.bytes.begin() + 2, std::begin(rotate90), std::end(rotate90));
    for (BYTE tag : {BYTE(5), BYTE(7)}) {
        jpeg.bytes[2 + 28] = tag;
        assert(jpeg.decode(decoded) == 7 && decoded.width == 16 && decoded.height == 32);
        assert((decoded.bytes[0] > 200) == (tag == 5));
    }
    Sample untouched;
    assert(image::encode(rgba.data(), 8193, 1, 2, 0, &untouched, Sample::receive) == 5);
    assert(image::encode(rgba.data(), 8192, 8192, 2, 0, &untouched, Sample::receive) == 5);
    assert(image::encode(rgba.data(), 3, 1, 3, 0, &untouched, Sample::receive) == 5);
    assert(image::decode(png.bytes.data(), 10, 0, &untouched, Sample::receive) == 4);
    assert(image::decode(png.bytes.data(), image::maxBytes + 1, 0, &untouched, Sample::receive) == 5);
    // Valid 8193x1 PNG. Even a one-pixel thumbnail must reject its source.
    const BYTE oversized[] = {137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,32,1,0,0,0,1,8,6,0,0,0,153,137,75,94,0,0,0,54,73,68,65,84,120,156,237,193,1,13,0,0,0,194,160,247,79,237,102,14,160,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,128,27,128,5,0,1,29,11,40,72,0,0,0,0,73,69,78,68,174,66,96,130};
    assert(image::decode(oversized, sizeof(oversized), 1, &untouched, Sample::receive) == 4);
    assert(!untouched.calls);
    tray();
}
