#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Single owner, synchronous. See thunder_ray.h for geometry and transform layout.
typedef struct ThunderBVH ThunderBVH;
enum ThunderBackend {
    THUNDER_NONE,
    THUNDER_CPU,
    THUNDER_METAL,
    THUNDER_APPLE9,
    THUNDER_VULKAN,
    THUNDER_D3D12
};
ThunderBVH *thunderBVHCreate(const float *xyz, uint32_t vertices, const uint32_t *indices,
                             uint32_t count);
int thunderBVHInstances(ThunderBVH *, const float *transforms, uint32_t count);
// In place 8 floats per ray: origin.xyz, min, direction.xyz, max.
// Returns kind, t, triangle, instance, u, v, 0, 0. Misses are all zero.
int thunderBVHTrace(ThunderBVH *, float *rays, uint32_t count);
int thunderBVHBackend(ThunderBVH *);
void thunderBVHDestroy(ThunderBVH *);
#ifdef __cplusplus
}
#endif
