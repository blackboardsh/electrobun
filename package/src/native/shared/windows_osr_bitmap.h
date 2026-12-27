#pragma once

#include <windows.h>
#include <cstdint>
#include <cstring>

namespace electrobun {

// CEF lends tightly packed, top-down BGRA pixels for the duration of OnPaint.
// Copy straight into a same-sized DIB. The caller owns the returned bitmap.
inline HBITMAP createOSRBitmap(HDC dc, const void* pixels, int width, int height) {
    // BITMAP::bmWidthBytes is a LONG and biSizeImage is a DWORD.
    if (!pixels || width <= 0 || height <= 0 || width > INT32_MAX / 4) return nullptr;
    const auto stride = static_cast<DWORD>(width) * 4;
    if (static_cast<DWORD>(height) > UINT32_MAX / stride) return nullptr;

    BITMAPINFO info{};
    auto& header = info.bmiHeader;
    header.biSize = sizeof(header);
    header.biWidth = width;
    header.biHeight = -height;
    header.biPlanes = 1;
    header.biBitCount = 32;
    header.biCompression = BI_RGB;
    header.biSizeImage = stride * static_cast<DWORD>(height);

    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!bitmap) return nullptr;
    if (!bits) {
        DeleteObject(bitmap);
        return nullptr;
    }
    std::memcpy(bits, pixels, header.biSizeImage);
    return bitmap;
}

} // namespace electrobun
