// Single-window Thunder presentation for the Windows and Linux compact hosts.
// Keep indexed.h in this translation unit: the upload functions and both
// renderers must see the very same retained scene and resource table.
#include "platform.h"
#include "../indexed.h"
#include <stdio.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include "../d3d12_backend.h"
#else
#include <dlfcn.h>
#include "../vulkan_backend.h"
#endif

namespace {
Surface gpu;
SoftwareScene cpu;
compact::Bitmap bitmap;
unsigned width, height;
bool accelerated, reported;
}

static void freeGPUResource(unsigned slot) {
    if (accelerated)
        gpu.releaseResource(slot);
}

namespace compact {
void mount(void *handle, void *display, Bitmap presentBitmap) {
    bitmap = presentBitmap;
    // A layered HWND / composited GTK window needs premultiplied alpha.
    // The regular native swapchains are opaque, even when cleared to zero.
    if (handle && !window.transparent && !forceSoftware()) {
        accelerated = gpu.init(handle, display, true);
        if (!accelerated)
            gpu.close(); // Initialization can leave partially allocated resources.
    }
}

void resize(unsigned w, unsigned h) {
    width = w;
    height = h;
}

static void report(const char *backend) {
    if (smoke && !reported) {
        fprintf(stderr, "Thunder %s\n", backend);
        reported = true;
    }
}

bool present(const void *vertices, unsigned count) {
    // A minimized window has no drawable. Resume on the next positive resize.
    if (!width || !height)
        return true;
    if (width > 16384 || height > 16384)
        return false;
    if (accelerated) {
        if (gpu.draw(width, height, vertices, count)) {
#ifdef _WIN32
            report("D3D12");
#else
            report("Vulkan");
#endif
            return true;
        }
#ifndef _WIN32
        // Vulkan will recreate its swapchain on the next frame after resize.
        if (gpu.transient)
            return true;
#endif
        gpu.close();
        accelerated = false;
        reported = false;
    }

    auto &scene = retainedScene();
    const bool ok = scene.active ? scene.render(cpu, width, height)
                                 : cpu.render(width, height, (const float *)vertices, count);
    if (!ok || !bitmap || !bitmap(cpu.rgba, width, height))
        return false;
    report("CPU");
    return true;
}

void unmount() {
    if (accelerated)
        gpu.close();
    accelerated = false;
    cpu.close();
    auto &scene = retainedScene();
    for (unsigned i = 1; i <= maxResources; ++i)
        if (RetainedScene::slots[i].data)
            scene.release(i);
    scene.close();
    bitmap = nullptr;
    width = height = 0;
    reported = false;
}
}
