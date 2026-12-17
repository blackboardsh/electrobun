#pragma once

#include <algorithm>
#include <cmath>
#include <vector>
#include <cairo.h>

struct MaskRect {
    double x, y, width, height;
};

namespace electrobun {

// GDK and Cairo both take widget coordinates. Round the edges outwards and
// clamp before converting to int, including for children scrolled offscreen.
inline cairo_region_t* webKitVisibleRegion(int width, int height, int offsetX, int offsetY,
                                          const std::vector<MaskRect>& masks) {
    const cairo_rectangle_int_t bounds{0, 0, width, height};
    auto* region = cairo_region_create_rectangle(&bounds);
    for (const auto& mask : masks) {
        if (!(mask.width > 0 && mask.height > 0) ||
            !std::isfinite(mask.x) || !std::isfinite(mask.y) ||
            !std::isfinite(mask.width) || !std::isfinite(mask.height)) continue;
        const auto edge = [](double coordinate, int limit) {
            return static_cast<int>(std::clamp(coordinate, 0.0, static_cast<double>(limit)));
        };
        const int left = edge(std::floor(mask.x + offsetX), width);
        const int top = edge(std::floor(mask.y + offsetY), height);
        const int right = edge(std::ceil(mask.x + offsetX + mask.width), width);
        const int bottom = edge(std::ceil(mask.y + offsetY + mask.height), height);
        if (right <= left || bottom <= top) continue;
        const cairo_rectangle_int_t cutout{left, top, right - left, bottom - top};
        cairo_region_subtract_rectangle(region, &cutout);
    }
    return region;
}

} // namespace electrobun
