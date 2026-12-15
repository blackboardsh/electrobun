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

    static unsigned channel(double c) {
        return (unsigned)(fmin(1., fmax(0., c)) * 255 + .5);
    }

    struct Point {
        double x, y, z, inv;
        const float *rgb;
        double edge(double px, double py, const Point &to) const {
            return (to.x - x) * (py - y) - (to.y - y) * (px - x);
        }
    };

    bool render(unsigned w, unsigned h, const float *vertices, unsigned count) {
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
        memset(rgba, 0, size * 4);
        for (size_t i = 0; i < size; ++i)
            depth[i] = 1;
        for (unsigned i = 0; i + 2 < count; i += 3) {
            const float *v = vertices + i * 7;
            // Skip triangles crossing the eye plane before dividing by w.
            if (v[3] <= 0 || v[10] <= 0 || v[17] <= 0)
                continue;
            auto project = [=](const float *p) -> Point {
                double inv = 1. / p[3];
                return {(1 + p[0]*inv)*w*.5, (1 - p[1]*inv)*h*.5, p[2]*inv, inv, p+4};
            };
            Point a = project(v), b = project(v+7), c = project(v+14);
            double area = a.edge(c.x, c.y, b);
            if (!area)
                continue;
            auto bound = [](double x, unsigned limit) {
                return (unsigned)fmin(limit, fmax(0., x));
            };
            unsigned x0 = bound(fmin(a.x, fmin(b.x, c.x)), w);
            unsigned y0 = bound(fmin(a.y, fmin(b.y, c.y)), h);
            unsigned x1 = bound(ceil(fmax(a.x, fmax(b.x, c.x))), w);
            unsigned y1 = bound(ceil(fmax(a.y, fmax(b.y, c.y))), h);
            for (unsigned y = y0; y < y1; ++y) {
                for (unsigned x = x0; x < x1; ++x) {
                    double u = b.edge(x+.5, y+.5, c)/area;
                    double t = c.edge(x+.5, y+.5, a)/area;
                    double s = a.edge(x+.5, y+.5, b)/area;
                    if (u < 0 || t < 0 || s < 0)
                        continue;
                    size_t index = y*w + x;
                    float z = float(u*a.z + t*b.z + s*c.z);
                    if (!(z >= 0 && z < depth[index]))
                        continue;
                    depth[index] = z;
                    u *= a.inv;
                    t *= b.inv;
                    s *= c.inv;
                    auto color = [&](int k) {
                        return channel((u*a.rgb[k] + t*b.rgb[k] + s*c.rgb[k])/(u+t+s));
                    };
                    rgba[index] = 0xff000000u | color(0) | color(1)<<8 | color(2)<<16;
                }
            }
        }
        return true;
    }
};
