#pragma once

#include <algorithm>
#include <cmath>

namespace electrobun {

// Rasterize a rounded rectangle at the destination scale. Merge consecutive
// equal spans so a tall pill costs only its curved ends plus one rectangle.
// Clip after computing the arc (a scrolled corner must not move inwards).
template<typename Emit>
inline void overlayRows(double x, double y, double width, double height, double radius,
                        int clientWidth, int clientHeight, Emit emit) {
    if (!(width > 0 && height > 0 && clientWidth > 0 && clientHeight > 0) ||
        !std::isfinite(x) || !std::isfinite(y) ||
        !std::isfinite(width) || !std::isfinite(height)) return;
    const auto edge = [](double value, int limit) {
        return static_cast<int>(std::clamp(value, 0.0, static_cast<double>(limit)));
    };
    const int top = edge(std::floor(y), clientHeight);
    const int bottom = edge(std::ceil(y + height), clientHeight);
    if (bottom <= top) return;
    if (!(radius > 0)) {
        int left = edge(std::floor(x), clientWidth);
        int right = edge(std::ceil(x + width), clientWidth);
        if (right > left) emit(left, top, right, bottom);
        return;
    }
    const double r = std::min({radius, width / 2, height / 2});
    // A rounded band contains precisely the rows whose pixel centers
    // fall inside its vertical extent.
    int start = edge(std::round(y), clientHeight);
    const int end = edge(std::round(y + height), clientHeight);
    int left = 0, right = 0;
    for (int row = start; row < end; ++row) {
        const double dy = std::max({0.0, y + r - (row + 0.5), (row + 0.5) - (y + height - r)});
        const double inset = r - std::sqrt(std::max(0.0, (r - dy) * (r + dy)));
        const int nextLeft = edge(std::round(x + inset), clientWidth);
        const int nextRight = edge(std::round(x + width - inset), clientWidth);
        if (nextLeft != left || nextRight != right) {
            if (right > left) emit(left, start, right, row);
            start = row;
            left = nextLeft;
            right = nextRight;
        }
    }
    if (right > left) emit(left, start, right, end);
}

} // namespace electrobun
