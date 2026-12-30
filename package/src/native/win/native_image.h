#pragma once

#include <windows.h>
#include <shellapi.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

#pragma comment(lib, "windowscodecs.lib")

namespace electrobun::native_image {

using Microsoft::WRL::ComPtr;
using Emit = uint32_t (*)(void*, const uint8_t*, uint32_t, uint32_t, uint32_t);
constexpr UINT maxBytes = 32u << 20;

inline bool validSize(UINT width, UINT height) {
    return width && height && width <= 8192 && height <= 8192 && width * height <= (16u << 20);
}

// Never change an existing UI apartment. Codec work otherwise runs on the
// calling host worker and all COM objects are released before uninitializing.
struct Codec {
    HRESULT initialized = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ComPtr<IWICImagingFactory> factory;
    Codec() {
        if (SUCCEEDED(initialized) || initialized == RPC_E_CHANGED_MODE)
            CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
    }
    ~Codec() {
        factory.Reset();
        if (SUCCEEDED(initialized)) CoUninitialize();
    }
};

inline WICBitmapTransformOptions orientation(IWICBitmapFrameDecode* frame) {
    ComPtr<IWICMetadataQueryReader> metadata;
    if (FAILED(frame->GetMetadataQueryReader(&metadata))) return WICBitmapTransformRotate0;
    for (const auto* key : {L"/app1/ifd/{ushort=274}", L"/ifd/{ushort=274}"}) {
        PROPVARIANT value{};
        const HRESULT hr = metadata->GetMetadataByName(key, &value);
        const UINT tag = SUCCEEDED(hr) && value.vt == VT_UI2 ? value.uiVal : 0;
        PropVariantClear(&value);
        switch (tag) {
            case 2: return WICBitmapTransformFlipHorizontal;
            case 3: return WICBitmapTransformRotate180;
            case 4: return WICBitmapTransformFlipVertical;
            // WIC applies the mirror before the rotation.
            case 5: return WICBitmapTransformOptions(WICBitmapTransformRotate90 | WICBitmapTransformFlipVertical);
            case 6: return WICBitmapTransformRotate90;
            case 7: return WICBitmapTransformOptions(WICBitmapTransformRotate90 | WICBitmapTransformFlipHorizontal);
            case 8: return WICBitmapTransformRotate270;
        }
    }
    return WICBitmapTransformRotate0;
}

inline bool resize(Codec& codec, ComPtr<IWICBitmapSource>& source, UINT width, UINT height) {
    // Filter premultiplied pixels so transparent neighbours cannot tint edges.
    ComPtr<IWICBitmapSource> premultiplied;
    ComPtr<IWICBitmapScaler> scaler;
    if (FAILED(WICConvertBitmapSource(GUID_WICPixelFormat32bppPBGRA, source.Get(), &premultiplied)) ||
        FAILED(codec.factory->CreateBitmapScaler(&scaler)) ||
        FAILED(scaler->Initialize(premultiplied.Get(), width, height, WICBitmapInterpolationModeFant))) return false;
    source = scaler;
    return true;
}

inline uint32_t decode(const uint8_t* bytes, UINT len, UINT maxEdge, void* ctx, Emit emit) try {
    if (!bytes || !len || len > maxBytes || maxEdge > 8192 || !emit) return 5;
    const bool png = len >= 8 && !std::memcmp(bytes, "\x89PNG\r\n\x1a\n", 8);
    if (!png && (len < 3 || bytes[0] != 0xff || bytes[1] != 0xd8 || bytes[2] != 0xff)) return 4;
    Codec codec;
    if (!codec.factory) return 1;
    ComPtr<IWICStream> stream;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    UINT width, height;
    if (FAILED(codec.factory->CreateStream(&stream)) ||
        FAILED(stream->InitializeFromMemory(const_cast<BYTE*>(bytes), len)) ||
        FAILED(CoCreateInstance(png ? CLSID_WICPngDecoder : CLSID_WICJpegDecoder,
                                nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&decoder))) ||
        FAILED(decoder->Initialize(stream.Get(), WICDecodeMetadataCacheOnDemand)) ||
        FAILED(decoder->GetFrame(0, &frame)) || FAILED(frame->GetSize(&width, &height)) ||
        !validSize(width, height)) return 4;

    ComPtr<IWICBitmapSource> source = frame;
    const UINT edge = (std::max)(width, height);
    if (maxEdge && maxEdge < edge) {
        width = (std::max)(1u, (width * maxEdge + edge / 2) / edge);
        height = (std::max)(1u, (height * maxEdge + edge / 2) / edge);
        if (!resize(codec, source, width, height)) return 4;
    }
    const auto transform = orientation(frame.Get());
    if (transform != WICBitmapTransformRotate0) {
        ComPtr<IWICBitmapFlipRotator> rotator;
        if (FAILED(codec.factory->CreateBitmapFlipRotator(&rotator)) ||
            FAILED(rotator->Initialize(source.Get(), transform)) ||
            FAILED(rotator->GetSize(&width, &height)) || !validSize(width, height)) return 4;
        source = rotator;
    }
    ComPtr<IWICBitmapSource> rgba;
    if (FAILED(WICConvertBitmapSource(GUID_WICPixelFormat32bppRGBA, source.Get(), &rgba))) return 4;
    const UINT length = width * height * 4;
    std::unique_ptr<BYTE[]> pixels(new BYTE[length]);
    if (FAILED(rgba->CopyPixels(nullptr, width * 4, length, pixels.get()))) return 4;
    return emit(ctx, pixels.get(), length, width, height);
} catch (...) { return 4; }

inline uint32_t encode(const uint8_t* rgba, UINT width, UINT height, UINT format, UINT quality,
                       void* ctx, Emit emit) try {
    const bool jpeg = format == 3;
    if (!rgba || !validSize(width, height) || !emit ||
        (jpeg ? !quality || quality > 100 : format != 2 || quality)) return 5;
    Codec codec;
    if (!codec.factory) return 1;
    ComPtr<IStream> storage;
    ComPtr<IWICStream> bounded;
    ComPtr<IWICBitmapEncoder> encoder;
    ComPtr<IWICBitmapFrameEncode> frame;
    ComPtr<IPropertyBag2> properties;
    ULARGE_INTEGER limit{};
    limit.QuadPart = maxBytes;
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &storage)) ||
        FAILED(codec.factory->CreateStream(&bounded)) ||
        FAILED(bounded->InitializeFromIStreamRegion(storage.Get(), {}, limit)) ||
        FAILED(codec.factory->CreateEncoder(jpeg ? GUID_ContainerFormatJpeg : GUID_ContainerFormatPng,
                                            &GUID_VendorMicrosoft, &encoder)) ||
        FAILED(encoder->Initialize(bounded.Get(), WICBitmapEncoderNoCache)) ||
        FAILED(encoder->CreateNewFrame(&frame, &properties))) return 4;
    if (jpeg) {
        PROPBAG2 option{};
        option.pstrName = const_cast<wchar_t*>(L"ImageQuality");
        VARIANT value{};
        value.vt = VT_R4;
        value.fltVal = quality / 100.f;
        if (!properties || FAILED(properties->Write(1, &option, &value))) return 4;
    }
    const auto requested = jpeg ? GUID_WICPixelFormat24bppBGR : GUID_WICPixelFormat32bppBGRA;
    auto actual = requested;
    if (FAILED(frame->Initialize(properties.Get())) || FAILED(frame->SetSize(width, height)) ||
        FAILED(frame->SetPixelFormat(&actual)) || actual != requested) return 4;

    // Convert a strip at a time rather than materializing another full frame.
    const UINT channels = jpeg ? 3 : 4;
    const UINT stride = width * channels;
    std::vector<BYTE> strip(stride * (std::min)(height, 16u));
    for (UINT y = 0; y < height; y += 16) {
        const UINT rows = (std::min)(height - y, 16u);
        BYTE* dst = strip.data();
        for (UINT i = 0; i < width * rows; ++i, rgba += 4) {
            *dst++ = rgba[2];
            *dst++ = rgba[1];
            *dst++ = rgba[0];
            if (!jpeg) *dst++ = rgba[3];
        }
        if (FAILED(frame->WritePixels(rows, stride, rows * stride, strip.data()))) return 4;
    }
    STATSTG info{};
    HGLOBAL memory = nullptr;
    if (FAILED(frame->Commit()) || FAILED(encoder->Commit()) ||
        FAILED(storage->Stat(&info, STATFLAG_NONAME)) || !info.cbSize.QuadPart ||
        info.cbSize.QuadPart > maxBytes || FAILED(GetHGlobalFromStream(storage.Get(), &memory))) return 4;
    const auto* bytes = static_cast<const BYTE*>(GlobalLock(memory));
    if (!bytes) return 4;
    struct Unlock { HGLOBAL memory; ~Unlock() { GlobalUnlock(memory); } } unlock{memory};
    return emit(ctx, bytes, info.cbSize.LowPart, width, height);
} catch (...) { return 4; }

// HICON owns independent copies of both bitmaps. Keep the shell's color
// bitmap top-down, with premultiplied BGR channels and an explicit AND mask.
inline HICON trayIcon(const uint8_t* rgba, UINT width, UINT height, UINT cx, UINT cy) try {
    if (!rgba || !validSize(width, height) || !validSize(cx, cy)) return nullptr;
    Codec codec;
    ComPtr<IWICBitmap> bitmap;
    if (!codec.factory || FAILED(codec.factory->CreateBitmapFromMemory(width, height,
        GUID_WICPixelFormat32bppRGBA, width * 4, width * height * 4,
        const_cast<BYTE*>(rgba), &bitmap))) return nullptr;
    ComPtr<IWICBitmapSource> source = bitmap;
    if ((width != cx || height != cy) && !resize(codec, source, cx, cy)) return nullptr;
    ComPtr<IWICBitmapSource> icon;
    if (FAILED(WICConvertBitmapSource(GUID_WICPixelFormat32bppPBGRA, source.Get(), &icon))) return nullptr;
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = static_cast<LONG>(cx);
    info.bmiHeader.biHeight = -static_cast<LONG>(cy);
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    struct Bitmap {
        HBITMAP handle;
        ~Bitmap() { if (handle) DeleteObject(handle); }
    };
    void* pixels = nullptr;
    Bitmap color{CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &pixels, nullptr, 0)};
    if (!color.handle || FAILED(icon->CopyPixels(nullptr, cx * 4, cx * cy * 4,
                                               static_cast<BYTE*>(pixels)))) return nullptr;
    std::vector<WORD> zeros(((cx + 15) / 16) * cy);
    Bitmap mask{CreateBitmap(cx, cy, 1, 1, zeros.data())};
    if (!mask.handle) return nullptr;
    ICONINFO descriptor{TRUE, 0, 0, mask.handle, color.handle};
    return CreateIconIndirect(&descriptor);
} catch (...) { return nullptr; }

struct PendingIcon {
    HICON handle;
    ~PendingIcon() {
        // A file load can return the shared application icon as a fallback.
        if (handle && handle != LoadIcon(nullptr, IDI_APPLICATION)) DestroyIcon(handle);
    }

    uint32_t publish(NOTIFYICONDATAW& current, decltype(&Shell_NotifyIconW) notify = Shell_NotifyIconW) {
        auto update = current;
        update.uFlags = NIF_ICON;
        update.hIcon = handle;
        if (!handle || !notify(NIM_MODIFY, &update)) return 4;
        if (current.hIcon && current.hIcon != LoadIcon(nullptr, IDI_APPLICATION)) DestroyIcon(current.hIcon);
        current.hIcon = handle;
        handle = nullptr;
        return 0;
    }
};

} // namespace electrobun::native_image
