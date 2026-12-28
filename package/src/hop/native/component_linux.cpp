// Standalone Thunder UI for NativeWrapper's X11 child. The shared host owns
// pointer/key/IME handlers, frame scheduling and detach. The presenter borrows
// the drawing window only and never consumes or selects X events.
#include <dlfcn.h>
#include <stddef.h>
#include <strings.h>
#include "software.h"
using Display = struct _XDisplay;
using Window = unsigned long;
#include "bitmap.h"
#include "component_linux_gl.h"

struct LinuxUI {
    void *window;
    Display *display;
    LinuxGL gpu;
    ComponentX11Bitmap bitmap;
};

// Mount, paint and release all run on the event thread, like the native
// view's input callbacks. Child documents have independent contexts/atlases.
static LinuxUI presenters[33];
#ifdef HOP_SPARK_RUNNER
extern "C" void thunderPrepareSoftwareUI();
#endif

extern "C" void *componentNativeCreate(unsigned slot, void *view) {
    if (!view || slot >= sizeof(presenters) / sizeof(*presenters)) return nullptr;
    LinuxUI &ui = presenters[slot];
    if (ui.window) return nullptr;
    // NativeWrapper may have been loaded RTLD_LOCAL by the app.
    void *wrapper = dlopen("libNativeWrapper.so", RTLD_LAZY | RTLD_NOLOAD);
    if (!wrapper) wrapper = dlopen("libNativeWrapper_cef.so", RTLD_LAZY | RTLD_NOLOAD);
    using Get = void *(*)(void *);
    auto window = (Get)dlsym(wrapper ? wrapper : RTLD_DEFAULT, "wgpuViewGetNativeHandle");
    auto display = (Get)dlsym(wrapper ? wrapper : RTLD_DEFAULT, "wgpuViewGetNativeDisplay");
    if (window && display) {
        ui.window = window(view);
        ui.display = (Display *)display(view);
    }
    if (wrapper) dlclose(wrapper);
    if (!ui.window || !ui.display) {
        ui = {};
        return nullptr;
    }
    // The X11 presenter rejects Mesa's software rasterizers. If the caller
    // requested one, skip loading EGL and LLVM just to discard the context.
    // Keep this local to UI presentation. A scene can still use Vulkan.
    // Builds without shaders never probe EGL or adjust WebKit for this path.
    const char *softwareGL = vs_main_glsl && fs_main_glsl ? getenv("LIBGL_ALWAYS_SOFTWARE") : nullptr;
    bool driverless = forceSoftware() ||
        (softwareGL && (!strcmp(softwareGL, "1") || !strcasecmp(softwareGL, "true")));
    if (!driverless && !ui.gpu.open(ui.display, (Window)ui.window, driverless)) ui.gpu.close();
#ifdef HOP_SPARK_RUNNER
    // Only the root slot precedes WebKit initialization. A child that cannot
    // use this visual or shader must not change the rest of the application.
    if (!slot && driverless) thunderPrepareSoftwareUI();
#endif
    return &ui;
}

extern "C" void componentNativeDestroy(LinuxUI *ui) {
    if (!ui) return;
    ui->gpu.close();
    ui->bitmap.close(ui->display);
    *ui = {};
}

extern "C" bool componentNativeSoftware(LinuxUI *ui) {
    return !ui || !ui->gpu.context;
}

extern "C" void componentNativeAtlas(LinuxUI *ui, unsigned i, unsigned x, unsigned y,
                                      unsigned w, unsigned h, const void *pixels) {
    if (!componentNativeSoftware(ui) && !ui->gpu.atlas(i, x, y, w, h, pixels)) ui->gpu.close();
}

extern "C" size_t componentNativeRasterRegions(LinuxUI *ui, unsigned w, unsigned h,
                                               const void *bytes, size_t len,
                                               const uint32_t (*regions)[4], size_t count) {
    if (!ui || !ui->window || !componentNativeSoftware(ui) || !bytes ||
        !w || !h || w > 65535 || h > 65535 || len != size_t(w)*h*4) return 0;
    return submitBitmap(ui->window, ui->display, w, h, bytes, ui->bitmap, regions, count);
}

extern "C" bool componentNativeRender(LinuxUI *ui, unsigned w, unsigned h, float scale,
                                       const void *bytes, size_t len, bool raster,
                                       const uintptr_t (*images)[6], size_t imageCount,
                                       const uint32_t (*layers)[2], size_t layerCount) {
    // X11 dimensions are CARD16. Reject invalid input before doing size math.
    if (!ui || !ui->window || !w || !h || w > 65535 || h > 65535 || (len && !bytes)) return false;
    if (raster) {
        // A single unsupported GPU frame doesn't invalidate the atlas.
        if (componentNativeSoftware(ui))
            return componentNativeRasterRegions(ui, w, h, bytes, len, nullptr, 0) != 0;
        return len == size_t(w)*h*4 && presentBitmap(ui->window, ui->display, w, h, bytes);
    }
    if (componentNativeSoftware(ui) || len % 224 || len > INT32_MAX ||
        imageCount > len / 224 || (imageCount && !images) || (layerCount && !layers)) return false;
    // An unavailable optional blur pass falls back for this frame only.
    if (!ui->gpu.blurProgram) for (size_t i=0; i<layerCount; ++i)
        if (layers[i][1] == 2) return false;
    LinuxGL::FramePictures frame;
    if ((imageCount || ui->gpu.pictures) && !frame.prepare(images, imageCount)) return false;
    if (ui->gpu.draw(frame, w, h, scale, bytes, len, images, imageCount, layers, layerCount)) return true;
    // Returning false tells the shared presenter to rasterize this same frame.
    ui->gpu.close();
    return false;
}

// Any thread may arm a timer. GLib invokes it on the default main context,
// where the shared host checks the ticket against the current mount.
struct LinuxWake {
    uint64_t ticket;
    void (*wake)(uint64_t);
};

static int runLinuxWake(void *ctx) {
    auto *job = (LinuxWake *)ctx;
    job->wake(job->ticket);
    return 0; // G_SOURCE_REMOVE
}

extern "C" void componentWakeAfter(uint32_t ms, uint64_t ticket, void (*wake)(uint64_t)) {
    if (!wake) return;
    // No lazy local statics here. This build uses -fno-threadsafe-statics.
    void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW | RTLD_NOLOAD);
    using Add = unsigned (*)(int, unsigned, int (*)(void *), void *, void (*)(void *));
    auto add = (Add)dlsym(glib ? glib : RTLD_DEFAULT, "g_timeout_add_full");
    if (add) {
        auto *job = (LinuxWake *)malloc(sizeof(LinuxWake));
        if (job) {
            *job = {ticket, wake};
            add(0, ms, runLinuxWake, job, free);
        }
    }
    if (glib) dlclose(glib);
}
