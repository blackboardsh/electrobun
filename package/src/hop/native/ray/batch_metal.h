struct Compute {
    ThunderRayScene *scene;
    int init(const float *v, uint32_t n, const uint32_t *idx, uint32_t m) {
        static const char code[] =
#include "batch.metal.inc"
            ;
        scene = thunderRayCreate(v, n, idx, m, code, sizeof(code) - 1);
        if (!scene)
            return 0;
        return [scene->device supportsFamily:MTLGPUFamilyApple9] ? THUNDER_APPLE9 : THUNDER_METAL;
    }
    bool run(const Node *, Batch *io) {
        return thunderRayTransfer(scene, io->rays, sizeof(io->rays), 1) &&
               thunderRayDispatch(scene, io->count) &&
               thunderRayTransfer(scene, io->rays, sizeof(io->rays), 0);
    }
    void close() { thunderRayDestroy(scene); }
};
