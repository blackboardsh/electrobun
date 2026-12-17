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
}
