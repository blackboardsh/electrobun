// Device independent parts of the Windows component presenter.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include "component_backdrop.h"

namespace component_windows {

constexpr unsigned primitiveBytes = 224;
constexpr unsigned maxLayers = 8;
constexpr unsigned maxTextures = 256;
constexpr size_t maxTextureBytes = 128 * 1024 * 1024;

inline bool validDimensions(uintptr_t w, uintptr_t h) {
    return w && h && w <= 16384 && h <= 16384;
}

inline bool inside(unsigned x, unsigned y, unsigned w, unsigned h, unsigned width, unsigned height) {
    return w && h && w <= width && h <= height && x <= width-w && y <= height-h;
}

// A push forks the render target at a primitive boundary. A pop consumes
// exactly one primitive, blending the child back into the parent's contents.
enum class Texture { blank, image, layer };
struct Frame {
    const uintptr_t (*images)[6];
    size_t imageCount;
    const uint32_t (*layers)[2];
    size_t layerCount;
    unsigned count, peak;
    UIBackdrop backdrop{};

    bool validate(unsigned w, unsigned h, size_t bytes) {
        if (!validDimensions(w, h) || bytes > UINT32_MAX || bytes % primitiveBytes ||
            (imageCount && !images) || (layerCount && !layers)) return false;
        count = unsigned(bytes / primitiveBytes);
        backdrop = {};
        if (imageCount > count || layerCount > 2 * count + 4 + UIBackdrop::maxPairs) return false;
        for (size_t i = 0; i < imageCount; ++i) {
            const auto &r = images[i];
            if (r[0] >= count || (i && images[i-1][0] >= r[0]) ||
                !validDimensions(r[3], r[4]) || !r[5]) return false;
        }
        size_t image = 0;
        unsigned depth = 0, first = 0;
        peak = 0;
        for (size_t i = 0; i < layerCount; ++i) {
            const unsigned at = layers[i][0], push = layers[i][1];
            if (push == 2) {
                if (!at || at < first || at > count || depth || backdrop.pairs ||
                    !backdrop.decode(layers+i,layerCount-i,w,h)) return false;
                i += 3 + backdrop.pairs;
                // Swapchain back buffers may not be shader inputs. Reserve
                // a source copy and a horizontal pass before recording.
                if (peak < 2) peak = 2;
                first = at;
                continue;
            }
            if (at < first || at >= count || push > 1) return false;
            if (push) {
                if (++depth > maxLayers) return false;
                if (depth > peak) peak = depth;
                first = at;
            } else {
                while (image < imageCount && images[image][0] < at) ++image;
                if (!depth || (image < imageCount && images[image][0] == at)) return false;
                --depth;
                first = at + 1;
            }
        }
        return depth == 0 && uint64_t(w) * h * 4 * peak <= maxTextureBytes;
    }

    // Called only after validation and resource allocation. The recording
    // pass can then finish without an allocation or an early exit.
    template<class Draw, class Target, class Blur> void encode(Draw draw, Target target, Blur blur) const {
        unsigned first = 0, depth = 0;
        size_t next = 0;
        auto emit = [&](unsigned end, Texture kind, size_t index) {
            if (first < end) draw(first, end-first, kind, index);
            first = end;
        };
        auto until = [&](unsigned end) {
            while (next < imageCount && images[next][0] < end) {
                unsigned at = unsigned(images[next][0]);
                emit(at, Texture::blank, 0);
                emit(at+1, Texture::image, next++);
            }
            emit(end, Texture::blank, 0);
        };
        for (size_t i = 0; i < layerCount; ++i) {
            unsigned at = layers[i][0];
            until(at);
            if (layers[i][1] == 2) {
                blur();
                i += 3 + backdrop.pairs;
            } else if (layers[i][1]) {
                target(++depth, true);
            } else {
                target(--depth, false);
                emit(at+1, Texture::layer, depth);
            }
        }
        until(count);
    }
};

struct Wake {
    uint64_t due, ticket;
    void (*call)(uint64_t);
};

// The queue is protected by the dispatcher's short-lived SRW lock. A worker
// may post many deadlines at once. Only an earlier minimum needs a message.
struct Deadlines {
    Wake *jobs;
    size_t len, cap;

    bool add(Wake job) {
        if (len == cap) {
            size_t n = cap ? cap * 2 : 16;
            if (n <= cap || n > SIZE_MAX / sizeof(Wake)) return false;
            auto *p = static_cast<Wake *>(realloc(jobs, sizeof(Wake) * n));
            if (!p) return false;
            jobs = p;
            cap = n;
        }
        size_t i = len++;
        while (i && jobs[(i-1)/2].due > job.due) {
            jobs[i] = jobs[(i-1)/2];
            i = (i-1)/2;
        }
        jobs[i] = job;
        return true;
    }

    Wake pop() {
        Wake job = jobs[0], last = jobs[--len];
        size_t i = 0;
        while (2*i + 1 < len) {
            size_t child = 2*i + 1;
            if (child+1 < len && jobs[child+1].due < jobs[child].due) ++child;
            if (jobs[child].due >= last.due) break;
            jobs[i] = jobs[child];
            i = child;
        }
        if (len) jobs[i] = last;
        return job;
    }

    void clear() {
        free(jobs);
        *this = {};
    }
};

} // namespace component_windows
