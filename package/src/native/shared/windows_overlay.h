#pragma once

#include "windows_dpi.h"
#include "overlay_rows.h"
#include <winrt/Windows.Data.Json.h>
#include <winrt/Windows.Foundation.Collections.h>

namespace electrobun {

// Rectangles are local client pixels. Use the same list for HWND clipping
// and for routing overlay mouse events, including partially visible arcs.
inline std::vector<RECT> overlayPixels(const std::string& json, int width, int height, UINT dpi) {
    std::vector<RECT> pixels;
    if (json.empty()) return pixels;
    const double scale = static_cast<double>(normalizeWindowsDpi(dpi)) / kWindowsDefaultDpi;
    try {
        const auto array = winrt::Windows::Data::Json::JsonArray::Parse(winrt::to_hstring(json));
        for (uint32_t i = 0; i < array.Size(); ++i) {
            const auto item = array.GetObjectAt(i);
            // The two frame edges round independently. Scaling the width
            // alone can undershoot the actual HWND by one physical pixel.
            if (item.GetNamedBoolean(L"fullCover", false)) return {{0, 0, width, height}};
            overlayRows(item.GetNamedNumber(L"x") * scale, item.GetNamedNumber(L"y") * scale,
                        item.GetNamedNumber(L"width") * scale, item.GetNamedNumber(L"height") * scale,
                        item.GetNamedNumber(L"radius", 0.0) * scale, width, height,
                        [&](int x, int y, int right, int bottom) { pixels.push_back({x, y, right, bottom}); });
        }
    } catch (const winrt::hresult_error&) {
        return {};
    }
    return pixels;
}

inline bool applyOverlayPixels(HWND child, const std::string& json, UINT dpi, std::vector<RECT>& applied) {
    RECT client{};
    if (!GetClientRect(child, &client)) return false;
    auto holes = overlayPixels(json, client.right, client.bottom, dpi);
    HRGN region = nullptr;
    if (!holes.empty()) {
        region = CreateRectRgnIndirect(&client);
        if (!region) return false;
        for (const auto& rect : holes) {
            HRGN hole = CreateRectRgnIndirect(&rect);
            if (!hole || !CombineRgn(region, region, hole, RGN_DIFF)) {
                if (hole) DeleteObject(hole);
                DeleteObject(region);
                return false;
            }
            DeleteObject(hole);
        }
    }
    if (!SetWindowRgn(child, region, TRUE)) {
        if (region) DeleteObject(region);
        return false;
    }
    applied = std::move(holes);
    return true;
}

} // namespace electrobun
