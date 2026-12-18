#pragma once
#include "software.h"

// A retained resource has a CPU copy for software presentation, and a lazy
// backend allocation. The guest can never address a native pointer.
struct Resource {
    void *data;
    unsigned bytes, indexCount, width, height;
    bool pending;
    unsigned size() const { return bytes + 4 * indexCount; }
    const uint32_t *indices() const { return (const uint32_t *)((char *)data + bytes); }
};

struct DrawRecord {
    float value[48];
    unsigned geometry() const { return (unsigned)value[44]; }
    bool transparent() const { return value[35] != 0; }
    unsigned texture() const { return (unsigned)value[45]; }
};
static_assert(sizeof(DrawRecord) == 192, "Thunder draw layout");

static constexpr unsigned maxResources = 1024;
static constexpr unsigned maxDraws = 1024;
static void freeGPUResource(unsigned slot);

struct RetainedScene {
    // One guest caches one handle for each immutable geometry/texture.
    // CPU data and its quota belong to the app. GPU copies and draw lists
    // belong to each target, and can disappear when a window closes.
    inline static Resource slots[maxResources + 1];
    inline static unsigned bytes;
    DrawRecord *draws;
    unsigned count, capacity;
    bool active, releasing;
    float clear[4];

    // Preserve painter order. Only adjacent draws with the same bindings
    // can share an indexed, instanced draw call.
    unsigned instances(unsigned start) const {
        const DrawRecord &first = draws[start];
        unsigned end = start + 1;
        while (end < count && draws[end].geometry() == first.geometry() &&
               draws[end].texture() == first.texture() &&
               draws[end].transparent() == first.transparent() &&
               draws[end].value[46] == first.value[46])
            ++end;
        return end - start;
    }

    void release(unsigned i) {
        Resource &s = slots[i];
        bytes -= s.size();
        freeGPUResource(i);
        free(s.data);
        s = {};
    }

    void close() {
        free(draws);
        *this = {};
    }

    bool render(SoftwareScene &out, unsigned w, unsigned h) {
        if (!out.begin(w, h, clear))
            return false;
        for (unsigned i = 0; i < count; ++i) {
            const DrawRecord &draw = draws[i];
            const Resource &geo = slots[draw.geometry()];
            const Resource &tex = slots[draw.texture()];
            const float *d = draw.value;
            for (unsigned j = 0; j < geo.indexCount; j += 3) {
                float triangle[27];
                for (unsigned k = 0; k < 3; ++k) {
                    const float *v = (const float *)geo.data + 11 * geo.indices()[j + k];
                    float *p = triangle + 9 * k;
                    for (unsigned l = 0; l < 4; ++l)
                        p[l] = d[l] * v[0] + d[l + 4] * v[1] + d[l + 8] * v[2] + d[l + 12];
                    float dot = 0, length2 = 0, normals[3];
                    for (unsigned l = 0; l < 3; ++l) {
                        float n = d[l + 16] * v[6] + d[l + 20] * v[7] + d[l + 24] * v[8];
                        normals[l] = n;
                        dot += n * d[l + 28];
                        length2 += n * n;
                    }
                    float scale = 1.f / sqrtf(fmaxf(1e-12f, length2));
                    float diffuse = fmaxf(0, dot) * scale;
                    for (unsigned l = 0; l < 3; ++l)
                        p[l + 4] = d[19] ? .5f + .5f * normals[l] * scale
                                         : v[l + 3] * d[l + 40] * (d[l + 32] + diffuse * d[l + 36]);
                    p[7] = v[9];
                    p[8] = v[10];
                }
                out.triangles(w, h, triangle, 3, 9, d[46] != 0, (const uint8_t *)tex.data, tex.width,
                              tex.height, draw.transparent(), d[31]);
            }
        }
        return true;
    }
};
#include "scene_slot.h"
static RetainedScene meshes[sceneSlots];
static RetainedScene &retainedScene() { return meshes[currentSlot]; }

extern "C" int thunderCreate(const void *data, unsigned bytes, const uint32_t *indices, unsigned n,
                             unsigned width, unsigned height) {
    // Zig checks every guest memory range, float and index before this call.
    if (bytes + n * 4 > 32 * 1024 * 1024 - RetainedScene::bytes)
        return 0;
    for (unsigned i = 1; i <= maxResources; ++i) {
        Resource &r = RetainedScene::slots[i];
        if (r.data)
            continue;
        void *block = malloc(bytes + n * 4);
        if (!block)
            return 0;
        memcpy(block, data, bytes);
        if (n)
            memcpy((char *)block + bytes, indices, n * 4);
        r = {block, bytes, n, width, height, false};
        RetainedScene::bytes += r.size();
        return (int)i;
    }
    return 0;
}

extern "C" bool thunderRelease(int handle) {
    if (handle < 1 || handle > (int)maxResources)
        return false;
    Resource &r = RetainedScene::slots[handle];
    if (!r.data || r.pending)
        return false;
    // A guest may dispose immediately after present. Wait for the frame
    // callback to return and the presenter to finish recording its draw.
    if (retainedScene().active)
        r.pending = retainedScene().releasing = true;
    else
        retainedScene().release(handle);
    return true;
}

extern "C" void thunderBegin() {
    retainedScene().active = false;
    if (retainedScene().releasing) {
        for (unsigned i = 1; i <= maxResources; ++i)
            if (RetainedScene::slots[i].pending)
                retainedScene().release(i);
        retainedScene().releasing = false;
    }
}

// The frame is synchronously encoded on the native callback thread. Metal
// retains its resources on commit, D3D12 and Vulkan wait for completion.
struct FrameScope {
    ~FrameScope() { thunderBegin(); }
};

extern "C" bool thunderIndexed(const float *data, unsigned count, int32_t bg) {
    if (count > maxDraws)
        return false;
    if (count > retainedScene().capacity) {
        void *p = realloc(retainedScene().draws, count * sizeof(DrawRecord));
        if (!p)
            return false;
        retainedScene().draws = (DrawRecord *)p;
        retainedScene().capacity = count;
    }
    unsigned indices = 0;
    for (unsigned i = 0; i < count; ++i) {
        DrawRecord &record = retainedScene().draws[i];
        float *d = record.value;
        memcpy(d, data + 48 * i, 192);
        if (!(d[44] >= 1 && d[44] <= maxResources && d[45] >= 0 && d[45] <= maxResources) ||
            d[44] != (float)record.geometry() || d[45] != (float)record.texture())
            return false;
        const Resource &geo = RetainedScene::slots[record.geometry()];
        const Resource &tex = RetainedScene::slots[record.texture()];
        if (!geo.indexCount || (record.texture() && !tex.width))
            return false;
        indices += geo.indexCount;
        if (indices > 1048576)
            return false;
        // Never trust texture dimensions or offsets sent by a guest.
        d[31] = fmaxf(0.f, fminf(1.f, d[31]));
        d[35] = d[35] ? 1 : 0;
        d[39] = tex.width ? float(tex.width) : 1;
        d[43] = tex.height ? float(tex.height) : 1;
        d[47] = d[46] ? 1 : 0;
    }
    for (int i = 0; i < 3; ++i)
        retainedScene().clear[i] = bg < 0 ? 0 : float((bg >> (16 - 8 * i)) & 255) / 255;
    retainedScene().clear[3] = bg < 0 ? 0 : 1;
    retainedScene().active = true;
    retainedScene().count = count;
    return true;
}
