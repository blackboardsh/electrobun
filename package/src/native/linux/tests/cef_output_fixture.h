#pragma once

// Both CEF probes run on a private 800x600 display with a 320x240 view.
// All content, including the occluding window, belongs to this test.
#include <cairo/cairo.h>
#include <X11/Xlib.h>
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <thread>

namespace fixture {
constexpr unsigned width = 320, height = 240;
constexpr const char url[] = "views://fixture/output.html";
inline char red[] = "<!doctype html><style>html{background:#98231e}body{height:2000px}</style>";
inline char blue[] = "<!doctype html><style>html{background:#1e2398}body{height:2000px}</style>";
inline const auto ui = std::this_thread::get_id();
inline std::atomic_uint deliveries{0};
inline Display* display = nullptr;

inline void cover() {
    display = XOpenDisplay(nullptr);
    assert(display);
    auto window = XCreateSimpleWindow(display, DefaultRootWindow(display), 0, 0, 800, 600,
                                      0, 0, 0x00ff00);
    XMapRaised(display, window);
    XSync(display, False);
}

inline void checkResult(uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t length,
                        uint32_t expectedPixel) {
    std::fprintf(stderr, "CEF output token %llu, status %u\n", (unsigned long long)token, status);
    assert(token == deliveries + 1 && token <= 5);
    if (expectedPixel) {
        assert(status == 0 && bytes && length && std::this_thread::get_id() != ui);
        struct Span { const uint8_t* p; uint32_t n; } source{bytes, length};
        auto* image = cairo_image_surface_create_from_png_stream(
            [](void* context, unsigned char* out, unsigned int size) -> cairo_status_t {
                auto& span = *static_cast<Span*>(context);
                if (span.n < size) return CAIRO_STATUS_READ_ERROR;
                std::memcpy(out, span.p, size);
                span.p += size;
                span.n -= size;
                return CAIRO_STATUS_SUCCESS;
            }, &source);
        assert(cairo_surface_status(image) == CAIRO_STATUS_SUCCESS);
        assert(cairo_image_surface_get_width(image) == int(width));
        assert(cairo_image_surface_get_height(image) == int(height));
        const auto* data = cairo_image_surface_get_data(image);
        const auto stride = cairo_image_surface_get_stride(image);
        for (unsigned y = height / 4; y <= 3 * height / 4; y += height / 4) {
            uint32_t pixel;
            std::memcpy(&pixel, data + y * stride + width * 2, sizeof(pixel));
            assert((pixel & 0xffffff) == expectedPixel);
        }
        cairo_surface_destroy(image);
    } else {
        assert(status == 3 && !bytes && !length);
    }
    ++deliveries;
}

inline void done(uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t length) {
    checkResult(token, status, bytes, length, token == 1 ? 0x98231eu : token == 4 ? 0x1e2398u : 0);
}
} // namespace fixture
