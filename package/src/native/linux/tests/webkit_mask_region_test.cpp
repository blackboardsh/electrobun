#include "../webkit_mask_region.h"
#include <cassert>
#include <limits>

int main() {
    const double infinity = std::numeric_limits<double>::infinity();
    auto* region = electrobun::webKitVisibleRegion(96, 48, -10, -5, {
        {20.5, 15.5, 10.25, 10.25},
        {27, 22, 8, 8},
        {0, 0, 12, 7},
        {100, 50, 1e250, 1e250},
        {40, 40, -5, 2},
        {20, 5, infinity, 20},
    });
    assert(cairo_region_status(region) == CAIRO_STATUS_SUCCESS);
    assert(!cairo_region_contains_point(region, 0, 0));
    assert(cairo_region_contains_point(region, 2, 2));
    assert(!cairo_region_contains_point(region, 10, 10));
    assert(!cairo_region_contains_point(region, 20, 11));
    assert(cairo_region_contains_point(region, 21, 11));
    assert(!cairo_region_contains_point(region, 24, 24));
    assert(cairo_region_contains_point(region, 25, 24));
    assert(!cairo_region_contains_point(region, 95, 47));
    cairo_region_destroy(region);

    for (int offset : {0, 10}) {
        region = electrobun::webKitVisibleRegion(100, 80, -offset, 0,
            {{10, 10, 80, 40, 20}, {30, 10, 10, 10}});
        assert(cairo_region_contains_point(region, 11 - offset, 11));
        assert(!cairo_region_contains_point(region, 35 - offset, 11));
        assert(!cairo_region_contains_point(region, 40 - offset, 30));
        cairo_region_destroy(region);
    }

    // The same bands drive Win32 and X11 drawing and input. Check every
    // pixel against a circle clipped at the left client edge.
    for (double scale : {1.0, 1.25, 1.5, 2.0}) {
        const double r = 20 * scale;
        bool pixels[100][100]{};
        electrobun::overlayRows(-5 * scale, 0, 2 * r, 2 * r, r, 100, 100,
            [&](int left, int top, int right, int bottom) {
                for (int y = top; y < bottom; ++y)
                    for (int x = left; x < right; ++x) pixels[y][x] = true;
            });
        for (int y = 0; y < 100; ++y) for (int x = 0; x < 100; ++x) {
            const double dx = x + 0.5 - 15 * scale;
            const double dy = y + 0.5 - r;
            assert(pixels[y][x] == (dx * dx + dy * dy < r * r));
        }
    }
}
