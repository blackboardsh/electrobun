#pragma once
#include <stdint.h>
#include "bvh.h"
#ifdef __cplusplus
extern "C" {
#endif
// Synchronous, single-owner scene. All inputs borrowed until return.
// Geometry is xyz float triples with zero-based uint32 triangle indices.
// Instances are column-major packed 4x3 affine transforms.
typedef struct ThunderRayScene ThunderRayScene;
int thunderRaySupported(void);
int thunderRayBackend(void);
ThunderRayScene *thunderRayCreate(const float *xyz, uint32_t vertexCount,
                                 const uint32_t *indices, uint32_t indexCount,
                                 const char *msl, uint32_t length);
int thunderRayInstances(ThunderRayScene *, const float *matrices, uint32_t count);
int thunderRayDispatch(ThunderRayScene *, uint32_t threads);
int thunderRayTransfer(ThunderRayScene *, void *bytes, uint32_t length, int upload);
void thunderRayDestroy(ThunderRayScene *);
#ifdef __cplusplus
}
#endif
