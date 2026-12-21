// Native presenters consume the same validated separable kernel as WebGPU.
// The UI engine supplies device pixels and pairs of IEEE-754 float words.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

struct UIBackdrop {
    static constexpr unsigned maxPairs = 12;
    unsigned x, y, right, bottom, pairs;
    // Matches BackdropU in render/ui.wgsl (vec4 alignment for each pair).
    float parameters[8 + 4 * maxPairs];

    bool decode(const uint32_t (*ops)[2], size_t remaining, unsigned w, unsigned h) {
        if (remaining < 4 || ops[0][1] != 2) return false;
        x = ops[1][0];
        y = ops[1][1];
        right = ops[2][0];
        bottom = ops[2][1];
        pairs = ops[3][1];
        if (x >= right || y >= bottom || right > w || bottom > h ||
            !pairs || pairs > maxPairs || pairs > remaining - 4) return false;
        parameters[0] = (x + 0.5f) / w;
        parameters[1] = (y + 0.5f) / h;
        parameters[2] = (right - 0.5f) / w;
        parameters[3] = (bottom - 0.5f) / h;
        memcpy(parameters + 6, ops[3], sizeof(float));
        parameters[7] = float(pairs);
        float sum = parameters[6];
        if (!(sum >= 0 && sum <= 1)) return false;
        for (unsigned j = 0; j < pairs; ++j) {
            float *pair = parameters + 8 + 4*j;
            memcpy(pair, ops[4+j], 2*sizeof(float));
            if (!(pair[0] >= 1 && pair[0] <= 2*maxPairs && pair[1] >= 0 && pair[1] <= 0.5f))
                return false;
            sum += 2*pair[1];
        }
        // The frame builder quantizes to multiples of 1/256.
        return sum == 1;
    }

    void axis(unsigned w, unsigned h, bool vertical) {
        parameters[4] = vertical ? 0 : 1.f / w;
        parameters[5] = vertical ? 1.f / h : 0;
    }
};
