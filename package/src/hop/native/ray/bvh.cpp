// Shared by the Spark runner and native clients. Portable compute uses a
// stackless preorder BVH. CPU traversal doubles as a device failure fallback.
#include "bvh.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <d3d12.h>
#ifdef THUNDER_TEST_WARP
#include <dxgi1_4.h>
#endif
#include <d3dcompiler.h>
#include <windows.h>
#elif defined(__linux__) && __has_include(<vulkan/vulkan_core.h>)
#ifndef VK_NO_PROTOTYPES
#define VK_NO_PROTOTYPES
#endif
#include <dlfcn.h>
#include <vulkan/vulkan_core.h>
#endif
namespace {
struct Vec {
    float x, y, z;
    Vec operator-(Vec b) const { return {x - b.x, y - b.y, z - b.z}; }
    Vec cross(Vec b) const { return {y * b.z - z * b.y, z * b.x - x * b.z, x * b.y - y * b.x}; }
    float dot(Vec b) const { return x * b.x + y * b.y + z * b.z; }
    float at(int k) const { return k == 0 ? x : k == 1 ? y : z; }
};
struct Node {
    float lo[3], exit, hi[3], leaf;
    Vec a;
    float primitive;
    Vec e;
    float instance;
    Vec f;
    float pad;
};
static_assert(sizeof(Node) == 80);
struct Batch {
    uint32_t count, end, pad[2];
    float rays[16384 * 8];
};
static constexpr uint32_t maxTriangles = 1048576;
static int compare(const void *p, const void *q, int axis) {
    auto &a = *(const Node *)p, &b = *(const Node *)q;
    double x = (double)a.lo[axis] + a.hi[axis], y = (double)b.lo[axis] + b.hi[axis];
    return (x > y) - (x < y);
}
static uint32_t buildTree(Node *out, Node *leaves, uint32_t n, uint32_t index) {
    Node &root = out[index++];
    if (n == 1) {
        root = *leaves;
        return index;
    }
    root = {};
    for (int k = 0; k < 3; k++) {
        root.lo[k] = leaves->lo[k];
        root.hi[k] = leaves->hi[k];
    }
    for (uint32_t i = 1; i < n; i++)
        for (int k = 0; k < 3; k++) {
            root.lo[k] = fminf(root.lo[k], leaves[i].lo[k]);
            root.hi[k] = fmaxf(root.hi[k], leaves[i].hi[k]);
        }
    int axis = 0;
    for (int k = 1; k < 3; k++)
        if (root.hi[k] - root.lo[k] > root.hi[axis] - root.lo[axis])
            axis = k;
    using Cmp = int (*)(const void *, const void *);
    static const Cmp cmp[] = {[](const void *p, const void *q) { return compare(p, q, 0); },
                              [](const void *p, const void *q) { return compare(p, q, 1); },
                              [](const void *p, const void *q) { return compare(p, q, 2); }};
    qsort(leaves, n, sizeof(Node), cmp[axis]);
    index = buildTree(out, leaves, n / 2, index);
    index = buildTree(out, leaves + n / 2, n - n / 2, index);
    root.exit = (float)index;
    return index;
}
static void cpuTrace(const Node *nodes, uint32_t end, float *r) {
    Vec a = {r[0], r[1], r[2]}, b = {r[4], r[5], r[6]};
    float nearT = r[3], closest = r[7];
    memset(r, 0, 32);
    for (uint32_t j = 0; j < end;) {
        const Node &n = nodes[j++];
        if (!n.leaf) {
            float low = nearT, high = closest;
            for (int k = 0; k < 3; k++) {
                float d = b.at(k), o = a.at(k);
                if (!d) {
                    if (o < n.lo[k] || o > n.hi[k])
                        high = -1;
                    continue;
                }
                float t = (n.lo[k] - o) / d, s = (n.hi[k] - o) / d;
                low = fmaxf(low, fminf(t, s));
                high = fminf(high, fmaxf(t, s));
            }
            if (low > high)
                j = (uint32_t)n.exit;
            continue;
        }
        Vec p = b.cross(n.f), v = a - n.a, q = v.cross(n.e);
        float det = n.e.dot(p);
        if (det == 0)
            continue;
        float u = v.dot(p) / det, w = b.dot(q) / det, t = n.f.dot(q) / det;
        if (u >= 0 && w >= 0 && u + w <= 1 && t >= nearT && t <= closest) {
            closest = t;
            r[0] = 1;
            r[1] = t;
            r[2] = n.primitive;
            r[3] = n.instance;
            r[4] = u;
            r[5] = w;
        }
    }
}
#if defined(__APPLE__) && !defined(THUNDER_CPU_ONLY)
#include "batch_metal.h"
#elif defined(_WIN32) && !defined(THUNDER_CPU_ONLY)
#include "batch_d3d12.h"
#elif defined(__linux__) && !defined(THUNDER_CPU_ONLY) && __has_include(<vulkan/vulkan_core.h>)
#include "batch_vk.h"
#else
struct Compute {
    void close() {}
    int init(const float *, uint32_t, const uint32_t *, uint32_t) { return 0; }
    bool run(const Node *, Batch *) { return false; }
};
#endif
} // namespace
struct ThunderBVH {
    Compute gpu;
    int backend;
    Vec *mesh;
    uint32_t triangles, end;
    Node *nodes;
    Batch io;
};
void thunderBVHDestroy(ThunderBVH *s) {
    if (s) {
        s->gpu.close();
        free(s->mesh);
        free(s->nodes);
        free(s);
    }
}
int thunderBVHBackend(ThunderBVH *s) { return s ? s->backend : 0; }
ThunderBVH *thunderBVHCreate(const float *v, uint32_t n, const uint32_t *idx, uint32_t m) {
    if (!v || !idx || n < 3 || n > maxTriangles || !m || m % 3 || m > maxTriangles * 3)
        return nullptr;
    for (uint32_t i = 0; i < n * 3; i++)
        if (!isfinite(v[i]))
            return nullptr;
    for (uint32_t i = 0; i < m; i++)
        if (idx[i] >= n)
            return nullptr;
    auto s = (ThunderBVH *)calloc(1, sizeof(ThunderBVH));
    if (!s)
        return nullptr;
    s->mesh = (Vec *)malloc(m * sizeof(Vec));
    if (!s->mesh) {
        free(s);
        return nullptr;
    }
    s->triangles = m / 3;
    for (uint32_t i = 0; i < m; i++)
        memcpy(&s->mesh[i], v + 3 * idx[i], 12);
    s->backend = s->gpu.init(v, n, idx, m);
    if (!s->backend) {
        s->gpu.close();
        s->gpu = {};
        s->backend = THUNDER_CPU;
    }
    return s;
}
static void fallbackCPU(ThunderBVH *s) {
    s->gpu.close();
    s->gpu = {};
    s->backend = THUNDER_CPU;
}
int thunderBVHInstances(ThunderBVH *s, const float *mat, uint32_t count) {
    if (!s || !mat || !count || count > 65536 || count > maxTriangles / s->triangles)
        return 0;
    uint32_t n = count * s->triangles;
    Node *leaves = (Node *)calloc(n, sizeof(Node)), *out = (Node *)malloc((2 * n - 1) * sizeof(Node));
    if (!leaves || !out) {
        free(leaves);
        free(out);
        return 0;
    }
    for (uint32_t i = 0; i < count; i++) {
        const float *p = mat + i * 12;
        for (int k = 0; k < 12; k++)
            if (!isfinite(p[k]))
                goto invalid;
        float det = p[0] * (p[4] * p[8] - p[5] * p[7]) - p[3] * (p[1] * p[8] - p[2] * p[7]) +
                    p[6] * (p[1] * p[5] - p[2] * p[4]);
        if (!isfinite(det) || det == 0)
            goto invalid;
        for (uint32_t j = 0; j < s->triangles; j++) {
            auto &l = leaves[i * s->triangles + j];
            l.leaf = 1;
            l.primitive = (float)j;
            l.instance = (float)i;
            Vec point[3];
            for (int t = 0; t < 3; t++) {
                auto v = s->mesh[3 * j + t];
                float xyz[3];
                for (int k = 0; k < 3; k++) {
                    float x = xyz[k] = p[k] * v.x + p[k + 3] * v.y + p[k + 6] * v.z + p[k + 9];
                    if (!isfinite(x))
                        goto invalid;
                    l.lo[k] = t ? fminf(l.lo[k], x) : x;
                    l.hi[k] = t ? fmaxf(l.hi[k], x) : x;
                }
                point[t] = {xyz[0], xyz[1], xyz[2]};
            }
            l.a = point[0];
            l.e = point[1] - l.a;
            l.f = point[2] - l.a;
        }
    }
    s->end = buildTree(out, leaves, n, 0);
    free(leaves);
    free(s->nodes);
    s->nodes = out;
#if defined(__APPLE__) && !defined(THUNDER_CPU_ONLY)
    if (s->backend != THUNDER_CPU && !thunderRayInstances(s->gpu.scene, mat, count))
        fallbackCPU(s);
#endif
    return 1;
invalid:
    free(leaves);
    free(out);
    return 0;
}
int thunderBVHTrace(ThunderBVH *s, float *r, uint32_t count) {
    if (!s || !s->nodes || !r || !count || count > 1048576)
        return 0;
    for (uint32_t i = 0; i < count; i++) {
        auto a = r + 8 * i;
        for (int k = 0; k < 8; k++)
            if (!isfinite(a[k]))
                return 0;
        if (a[3] < 0 || a[7] <= a[3] || (!a[4] && !a[5] && !a[6]))
            return 0;
    }
    while (count) {
        uint32_t n = count > 16384 ? 16384 : count;
        s->io.count = n;
        s->io.end = s->end;
        if (s->backend != THUNDER_CPU) {
            memcpy(s->io.rays, r, n * 32);
            if (s->gpu.run(s->nodes, &s->io))
                memcpy(r, s->io.rays, n * 32);
            else
                fallbackCPU(s);
        }
        if (s->backend == THUNDER_CPU)
            for (uint32_t i = 0; i < n; i++)
                cpuTrace(s->nodes, s->end, r + i * 8);
        r += 8 * n;
        count -= n;
    }
    return 1;
}
