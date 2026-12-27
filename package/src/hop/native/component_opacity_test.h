#pragma once
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

// Same primitive payloads on Metal, D3D12 and OpenGL. First render the
// isolated RGBA8 layer, then fold its opacity into the clipped fill.
struct RectOpacityScene {
    static constexpr unsigned cases = 4;
    const unsigned index, width, height;
    float prim[3][56] = {};
    const uint32_t ops[2][2] = {{1,1},{2,0}};
    unsigned layerCount = 2;
    size_t bytes = sizeof(prim);

    RectOpacityScene(unsigned i, unsigned w, unsigned h) : index(i), width(w), height(h) {
        for (auto &r : prim) {
            r[2] = r[6] = r[42] = w;
            r[3] = r[7] = r[43] = h;
            r[32] = r[35] = 1;
        }
        if (i & 1) prim[0][14] = prim[0][15] = 1; // blue behind the fill
        auto &r = prim[1];
        r[0] = 7.25f; r[1] = 9.5f; r[2] = 46; r[3] = 42;
        r[4] = 8.25f; r[5] = 10.5f; r[6] = 44; r[7] = 40;
        if (i) r[8] = r[9] = r[10] = r[11] = 6.25f;
        r[12] = .47f; r[13] = .23f; r[14] = .15f; r[15] = i & 1 ? 1 : .68f;
        if (i >= 2) {
            r[39] = 1;
            r[40] = 13.25f; r[41] = 12; r[42] = 49; r[43] = 47.75f;
            r[44] = 13.25f; r[45] = 12; r[46] = 35.75f; r[47] = 35.75f;
            r[48] = r[49] = r[50] = r[51] = 9;
        }
        prim[2][38] = 7;
        prim[2][28] = i == 3 ? .0625f : .45f;
    }

    void fold() {
        auto &r = prim[1];
        r[31] = prim[2][28];
        for (int j = 0; j < 4; ++j) {
            r[16+j] = r[12+j];
            r[12+j] *= r[31];
        }
        layerCount = 0;
        bytes -= sizeof(*prim);
    }

    bool matches(const uint8_t *expected, const uint8_t *actual, unsigned red) const {
        // Guard against identical blank results. Red is zero outside, and
        // round(0.47 * 255) times the layer opacity inside the solid fill.
        const int center = expected[(30*width+30)*4+red];
        if (expected[red] || abs(center - (index == 3 ? 8 : 54)) > 1) {
            fprintf(stderr, "opacity case %u unexpected reference red %u, center %d\n",
                    index, expected[red], center);
            return false;
        }
        for (size_t j = 0; j < size_t(width)*height*4; ++j) {
            if (abs(actual[j] - expected[j]) <= 1) continue;
            fprintf(stderr, "opacity case %u pixel (%zu,%zu) channel %zu expected %u, got %u\n",
                    index, j/4%width, j/4/width, j%4, expected[j], actual[j]);
            return false;
        }
        return true;
    }
};

template<class Draw> static void compareRectOpacityRGBA(Draw draw) {
    uint8_t reference[64*64*4], actual[64*64*4];
    for (unsigned i = 0; i < RectOpacityScene::cases; ++i) {
        RectOpacityScene scene(i, 64, 64);
        draw(scene, reference);
        scene.fold();
        draw(scene, actual);
        assert(scene.matches(reference, actual, 0));
    }
}
