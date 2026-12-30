#pragma once

#include "../shared/overlay_rows.h"
#include <cmath>
#include <vector>
#include <cairo.h>

struct MaskRect {
    double x, y, width, height;
    double radius = 0;
};

namespace electrobun {

// GDK and Cairo both take widget coordinates. Round the edges outwards and
// clamp before converting to int, including for children scrolled offscreen.
inline cairo_region_t* webKitVisibleRegion(int width, int height, int offsetX, int offsetY,
                                          const std::vector<MaskRect>& masks) {
    const cairo_rectangle_int_t bounds{0, 0, width, height};
    auto* region = cairo_region_create_rectangle(&bounds);
    for (const auto& mask : masks) {
        overlayRows(mask.x + offsetX, mask.y + offsetY, mask.width, mask.height, mask.radius,
                    width, height, [&](int left, int top, int right, int bottom) {
            const cairo_rectangle_int_t cutout{left, top, right - left, bottom - top};
            cairo_region_subtract_rectangle(region, &cutout);
        });
    }
    return region;
}

} // namespace electrobun
