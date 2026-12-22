#include "bvh.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    float xyz[] = {0, 0, 0, 1, 0, 0, 0, 1, 0};
    uint32_t idx[] = {0, 1, 2};
    auto scene = thunderBVHCreate(xyz, 3, idx, 3);
    assert(scene);
    float m[] = {1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 4, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 2};
    float r[8] = {.25, .25, 0, .001, 0, 0, 1, 100};
    assert(!thunderBVHTrace(scene, r, 1));
    assert(thunderBVHInstances(scene, m, 2));
    assert(!thunderBVHInstances(scene, m, 0));
    static float rays[16385][8];
    for (auto &a : rays)
        for (int i = 0; i < 8; i++)
            a[i] = r[i];
    assert(thunderBVHTrace(scene, *rays, 16385));
    for (auto &a : rays)
        assert(a[0] == 1 && a[1] == 2 && a[2] == 0 && a[3] == 1 && a[4] == .25 && a[5] == .25);
    m[23] = 6;
    assert(thunderBVHInstances(scene, m, 2));
    m[0] = 0;
    assert(!thunderBVHInstances(scene, m, 2));
    float pair[] = {.25, .25, 0, 0, 0, 0, 1, 10, .25, .25, 0, 0, 0, 0, 1, 3};
    assert(thunderBVHTrace(scene, pair, 2) && pair[1] == 4 && pair[3] == 0 && pair[8] == 0);
    r[4] = NAN;
    assert(!thunderBVHTrace(scene, r, 1));
    int backend = thunderBVHBackend(scene);
    printf("BVH batch passed, backend %d\n", backend);
    thunderBVHDestroy(scene);
    return argc > 1 && backend != atoi(argv[1]) ? 1 : 0;
}
