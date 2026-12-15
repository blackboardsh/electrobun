#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static bool forceSoftware() {
    const char *value = getenv("HOP_FORCE_CPU");
    return value && !strcmp(value, "1");
}

// Thunder v1 receives validated homogeneous triangles. Keep the software
// framebuffer independent of the UI engine's premultiplied RGBA image.
struct SoftwareScene {
    uint32_t *rgba;
    size_t capacity;

    void close() {
        free(rgba);
        *this = {};
    }

    static unsigned channel(double c) { return (unsigned)(fmin(1., fmax(0., c)) * 255 + .5); }

    struct Point {
        double x, y, z, inv;
        const float *rgb;
        double edge(double px, double py, const Point &to) const {
            return (to.x - x) * (py - y) - (to.y - y) * (px - x);
        }
    };

    bool render(unsigned w, unsigned h, const float *vertices, unsigned count) {
        if (!begin(w, h, nullptr))
            return false;
        triangles(w, h, vertices, count, 7, true, nullptr, 0, 0);
        return true;
    }

    bool begin(unsigned w, unsigned h, const float *clear) {
        size_t size = size_t(w) * h;
        if (!w || !h || w > 16384 || h > 16384 || size > 32 * 1024 * 1024)
            return false;
        if (size > capacity) {
            auto next = (uint32_t *)realloc(rgba, size * (sizeof(float) + sizeof(uint32_t)));
            if (!next)
                return false;
            rgba = next;
            capacity = size;
        }
        auto depth = (float *)(rgba + capacity);
        uint32_t bg = clear ? channel(clear[0]) | channel(clear[1]) << 8 | channel(clear[2]) << 16 |
                                  channel(clear[3]) << 24
                            : 0;
        for (size_t i = 0; i < size; ++i) {
            rgba[i] = bg;
            depth[i] = 1;
        }
        return true;
    }

    void triangles(unsigned w, unsigned h, const float *vertices, unsigned count, unsigned stride,
                   bool doubleSided, const uint8_t *pixels, unsigned tw, unsigned th,
                   bool transparent = false, float opacity = 1) {
        auto depth = (float *)(rgba + capacity);
        for (unsigned i = 0; i + 2 < count; i += 3) {
            const float *v = vertices + i * stride;
            // Skip triangles crossing the eye plane before dividing by w.
            if (v[3] <= 0 || v[3 + stride] <= 0 || v[3 + stride * 2] <= 0)
                continue;
            auto project = [=](const float *p) -> Point {
                double inv = 1. / p[3];
                return {(1 + p[0] * inv) * w * .5, (1 - p[1] * inv) * h * .5, p[2] * inv, inv, p + 4};
            };
            Point a = project(v), b = project(v + stride), c = project(v + stride * 2);
            double area = a.edge(c.x, c.y, b);
            if (!area || (!doubleSided && area > 0))
                continue;
            auto inclusive = [&](Point from, Point to) {
                bool topLeft = from.y < to.y || (from.y == to.y && from.x > to.x);
                return area < 0 ? topLeft : !topLeft;
            };
            auto bound = [](double x, unsigned limit) { return (unsigned)fmin(limit, fmax(0., x)); };
            unsigned x0 = bound(fmin(a.x, fmin(b.x, c.x)), w);
            unsigned y0 = bound(fmin(a.y, fmin(b.y, c.y)), h);
            unsigned x1 = bound(ceil(fmax(a.x, fmax(b.x, c.x))), w);
            unsigned y1 = bound(ceil(fmax(a.y, fmax(b.y, c.y))), h);
            for (unsigned y = y0; y < y1; ++y) {
                for (unsigned x = x0; x < x1; ++x) {
                    double u = b.edge(x + .5, y + .5, c) / area;
                    double t = c.edge(x + .5, y + .5, a) / area;
                    double s = a.edge(x + .5, y + .5, b) / area;
                    if (u < 0 || t < 0 || s < 0)
                        continue;
                    // Shared edges must blend only once.
                    if (transparent && ((u == 0 && !inclusive(b, c)) || (t == 0 && !inclusive(c, a)) ||
                                        (s == 0 && !inclusive(a, b))))
                        continue;
                    size_t index = y * w + x;
                    float z = float(u * a.z + t * b.z + s * c.z);
                    if (!(z >= 0 && z < depth[index]))
                        continue;
                    if (!transparent)
                        depth[index] = z;
                    u *= a.inv;
                    t *= b.inv;
                    s *= c.inv;
                    auto interpolate = [&](int k) {
                        return (u * a.rgb[k] + t * b.rgb[k] + s * c.rgb[k]) / (u + t + s);
                    };
                    const uint8_t *sample = nullptr;
                    if (pixels) {
                        unsigned tx = (unsigned)fmin(tw - 1, fmax(0., interpolate(3) * tw));
                        unsigned ty = (unsigned)fmin(th - 1, fmax(0., interpolate(4) * th));
                        sample = pixels + (ty * tw + tx) * 4;
                    }
                    double alpha = transparent ? opacity * (sample ? sample[3] / 255. : 1.) : 1.;
                    auto color = [&](int k) {
                        double src = k == 3 ? 1. : interpolate(k) * (sample ? sample[k] / 255. : 1.);
                        double dst = ((rgba[index] >> (8 * k)) & 255) / 255.;
                        return channel(src * alpha + dst * (1. - alpha));
                    };
                    rgba[index] = color(3) << 24 | color(0) | color(1) << 8 | color(2) << 16;
                }
            }
        }
    }
};
