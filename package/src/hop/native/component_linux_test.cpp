// Headless presenter ABI test. Run with either output of component_linux_shader.py:
// c++ -std=c++17 -I<shader-dir> component_linux_test.cpp -o <test> && <test>
// No DISPLAY, GPU or running GLib loop is used by the fake dynamic loader.
// Also run staged GLSL on a real offscreen Mesa context (no X server):
// LIBGL_ALWAYS_SOFTWARE=1 HOP_TEST_GL=1 <test>
#include <assert.h>
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>
#include "component_opacity_test.h"

static void *load(const char *, int);
static void *lookup(void *, const char *);
static int unload(void *) { return 0; }
#define dlopen load
#define dlclose unload
#define dlsym lookup
#include "component_linux.cpp"
#undef dlopen
#undef dlclose
#undef dlsym
#ifdef HOP_SPARK_RUNNER
static int webkitFallbacks;
extern "C" void thunderPrepareSoftwareUI() { ++webkitFallbacks; }
#endif

static void *offscreenEGL;
static int handles[16];
static Display *host = (Display *)&handles[0], *connection = (Display *)&handles[1];
static const char *renderer = "hardware";
static bool eglAvailable, failWait, failLink;
static unsigned eglLoads;
static Window nextPixmap = 10, background;
static unsigned pixmaps, presented, uploadedImages, uploadedRows, nextName, offset, drawn, restores, blits;
static int liveConnections;
// Model only picture allocation and the first pixel sampled for each draw.
static bool trackPictures;
static unsigned bound, uploads;
static size_t textureBytes[1024], resident;
static uint32_t colors[1024], samples[257];
static unsigned blurDraws, blurUploads;
static bool clipped;
static bool regionTest;
static unsigned cleared;
static uint32_t server[5][8];
static uint64_t delivered;
static pthread_t eventThread;
static int (*timer)(void *);
static void *timerData;
static void (*disposeTimer)(void *);

static void *load(const char *name, int) {
    if (!strcmp(name, "libNativeWrapper.so")) return nullptr; // exercise CEF lookup
    if (!strcmp(name, "libEGL.so.1")) {
        ++eglLoads;
        if (!eglAvailable) return nullptr;
    }
    return handles;
}

template<typename R, typename... Args> static auto noop(R (*)(Args...)) {
    return +[](Args...) -> R { return R(); };
}

static void *lookup(void *library, const char *symbol) {
    assert(library == handles);
#define FAKE(name, ...) if (!strcmp(symbol, #name)) return (void *)(+__VA_ARGS__)
#define API(name, ...) if (!strcmp(symbol, #name)) { decltype(LinuxGL::name) f = __VA_ARGS__; return (void *)f; }
#define EMPTY(name) if (!strcmp(symbol, #name)) return (void *)noop((decltype(LinuxGL::name))nullptr)
    // Keep the existing X11 stubs, substituting a real pbuffer for the
    // window's pixmap. EGL calls and all GL entry points use the driver.
    if (offscreenEGL && !strncmp(symbol, "egl", 3)) {
        API(eglGetPlatformDisplay, [](unsigned, void *, const intptr_t *) {
            auto get = (decltype(LinuxGL::eglGetPlatformDisplay))dlsym(offscreenEGL, "eglGetPlatformDisplay");
            assert(get);
            return get(0x31dd /* EGL_PLATFORM_SURFACELESS_MESA */, nullptr, nullptr);
        });
        API(eglChooseConfig, [](void *d, const int *, void **configs, int size, int *count) {
            auto choose = (decltype(LinuxGL::eglChooseConfig))dlsym(offscreenEGL, "eglChooseConfig");
            assert(choose);
            const int attrs[] = {0x3033, 1, 0x3040, 8, // PBUFFER_BIT, OPENGL_BIT
                                 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3038};
            return choose(d, attrs, configs, size, count);
        });
        API(eglCreatePixmapSurface, [](void *d, void *config, Window, const int *) {
            using Create = void *(*)(void *, void *, const int *);
            auto create = (Create)dlsym(offscreenEGL, "eglCreatePbufferSurface");
            assert(create);
            const int size[] = {0x3057, 64, 0x3056, 64, 0x3038}; // EGL_WIDTH, EGL_HEIGHT
            return create(d, config, size);
        });
        API(eglGetConfigAttrib, [](void *d, void *cfg, int attr, int *value) {
            // Match the fake X11 visual. A surfaceless config has no X visual.
            if (attr == 0x302e) { *value = 11; return 1u; }
            auto get = (decltype(LinuxGL::eglGetConfigAttrib))dlsym(offscreenEGL, "eglGetConfigAttrib");
            assert(get);
            return get(d, cfg, attr, value);
        });
        return dlsym(offscreenEGL, symbol);
    }

    FAKE(wgpuViewGetNativeHandle, [](void *) -> void * { return (void *)5; });
    FAKE(wgpuViewGetNativeDisplay, [](void *) -> void * { return host; });
    FAKE(g_timeout_add_full, [](int priority, unsigned ms, int (*fn)(void *), void *ctx, void (*freeJob)(void *)) {
        assert(priority == 0 && ms == 17 && !timer);
        timer = fn;
        timerData = ctx;
        disposeTimer = freeJob;
        return 7u;
    });

    API(XDefaultScreen, [](Display *) { return 0; });
    API(XDefaultVisual, [](Display *, int) -> void * { return &handles[2]; });
    API(XDefaultDepth, [](Display *, int) { return 24; });
    API(XVisualIDFromVisual, [](void *) { return 11ul; });
    API(XCreatePixmap, [](Display *d, Window win, unsigned w, unsigned h, unsigned depth) {
        assert(d == host && win == 5 && depth == 24 && w && h);
        ++pixmaps;
        return ++nextPixmap;
    });
    API(XFreePixmap, [](Display *d, Window) { assert(d == host && pixmaps); --pixmaps; return 1; });
    API(XSetWindowBackgroundPixmap, [](Display *d, Window win, Window p) {
        assert(d == host && win == 5 && p); background = p; return 1;
    });
    API(XClearWindow, [](Display *, Window) { assert(background); ++presented; return 1; });
    FAKE(XClearArea, [](Display *d, Window win, int x, int y, unsigned w, unsigned h, int exposures) {
        assert(d == host && win == 5 && background && !exposures);
        assert((!x && !y && w == 1 && h == 1) || (x == 6 && y == 3 && w == 2 && h == 2));
        ++cleared;
        return 1;
    });
    EMPTY(XFlush); EMPTY(XSync); EMPTY(XDisplayString);
    API(XOpenDisplay, [](const char *) { ++liveConnections; return connection; });
    API(XCloseDisplay, [](Display *d) { assert(d == connection); --liveConnections; return 0; });
    FAKE(XCreateImage, [](Display *, void *, unsigned, int, int, char *data, unsigned, unsigned, int, int) -> void * {
        return data;
    });
    FAKE(XDestroyImage, [](void *p) { free(p); return 1; });
    FAKE(XCreateGC, [](Display *, Window, unsigned long, void *) -> void * { return handles; });
    FAKE(XFreeGC, [](Display *, void *) { return 1; });
    FAKE(XPutImage, [](Display *, Window p, void *, void *data, int, int, int x, int y, unsigned w, unsigned h) {
        if (regionTest) {
            assert(p == nextPixmap && x+w <= 8 && y+h <= 5);
            for (unsigned row=0; row<h; ++row)
                memcpy(&server[y+row][x], (uint32_t *)data + row*w, w*4);
        } else assert(w == 1 && h == 1 && *(uint32_t *)data == 0xf0042301);
        return 1;
    });

    API(eglGetPlatformDisplay, [](unsigned platform, void *d, const intptr_t *) -> void * {
        assert(platform == 0x31d5 && d == connection); return &handles[3];
    });
    API(eglInitialize, [](void *, int *, int *) { return 1u; });
    API(eglChooseConfig, [](void *, const int *, void **configs, int, int *count) {
        *configs = &handles[4]; *count = 1; return 1u;
    });
    API(eglGetConfigAttrib, [](void *, void *, int attr, int *value) {
        *value = attr == 0x302e ? 11 : 0; return 1u;
    });
    API(eglCreatePixmapSurface, [](void *, void *, Window p, const int *) -> void * {
        assert(p == nextPixmap); return &handles[5];
    });
    API(eglCreateContext, [](void *, void *, void *, const int *) -> void * { return &handles[6]; });
    API(eglQueryAPI, [] { return 0x30a0u; });
    API(eglBindAPI, [](unsigned) { return 1u; });
    API(eglGetCurrentContext, []() -> void * { return &handles[7]; });
    API(eglGetCurrentDisplay, []() -> void * { return &handles[8]; });
    API(eglGetCurrentSurface, [](int type) -> void * { return &handles[type == 0x3059 ? 9 : 10]; });
    API(eglMakeCurrent, [](void *d, void *draw, void *read, void *context) {
        if (context == &handles[7]) {
            assert(d == &handles[8] && draw == &handles[9] && read == &handles[10]);
            ++restores;
        }
        return 1u;
    });
    API(eglGetProcAddress, [](const char *name) { return (LinuxGL::Proc)lookup(handles, name); });
    API(eglWaitClient, [] { return failWait ? 0u : 1u; });
    EMPTY(eglTerminate); EMPTY(eglDestroySurface); EMPTY(eglDestroyContext);

    auto generate = [](int n, unsigned *id) { assert(n == 1); *id = ++nextName; };
    API(glGenBuffers, generate); API(glGenVertexArrays, generate);
    API(glGenTextures, generate); API(glGenFramebuffers, generate);
    API(glCreateShader, [](unsigned) { return ++nextName; });
    API(glCreateProgram, [] { return ++nextName; });
    API(glGetShaderiv, [](unsigned, unsigned, int *ok) { *ok = 1; });
    API(glGetProgramiv, [](unsigned, unsigned, int *ok) { *ok = !failLink; });
    API(glCheckFramebufferStatus, [](unsigned) { return 0x8cd5u; });
    API(glUniform1ui, [](int, unsigned first) { offset = first; });
    API(glDrawArraysInstanced, [](unsigned type, int start, int vertices, int count) {
        if (type == 4) {
            assert(clipped && !start && vertices == 3 && count == 1 && drawn == 6);
            ++blurDraws;
            return;
        }
        assert(!clipped && type == 5 && !start && vertices == 4 && count > 0 && offset == drawn);
        if (trackPictures) samples[drawn] = colors[bound];
        drawn += count;
    });
    API(glTexImage2D, [](unsigned, int, int, int w, int h, int, unsigned, unsigned, const void *bytes) {
        if (trackPictures && bytes) {
            ++uploads;
            colors[bound] = *(const uint32_t *)bytes;
            textureBytes[bound] = size_t(w)*h*4;
            resident += textureBytes[bound];
            assert(resident <= 128*1024*1024);
        }
        if (w == 2 && bytes) ++uploadedImages;
    });
    API(glTexSubImage2D, [](unsigned, int, int, int y, int w, int h, unsigned fmt, unsigned, const void *bytes) {
        const auto *row = (const unsigned char *)bytes;
        assert(y == 3 && w == 1024 && h == 1 && fmt == LinuxGL::red && row[1] == 41 && row[2] == 82);
        ++uploadedRows;
    });
    API(glBlitFramebuffer, [](int, int, int w, int h, int, int y0, int w1, int y1, unsigned, unsigned) {
        assert(y0 == h && w1 == w && y1 == 0); ++blits;
    });
    EMPTY(glShaderSource); EMPTY(glCompileShader); EMPTY(glAttachShader); EMPTY(glLinkProgram);
    API(glGetString, [](unsigned key) { assert(key == 0x1f01); return (const unsigned char *)renderer; });
    EMPTY(glUseProgram); EMPTY(glGetUniformLocation); EMPTY(glGetError); EMPTY(glBindBuffer);
    API(glScissor, [](int x,int y,int w,int h) {
        assert(clipped && x == 2 && y == 1 && w == 5 && h == 4);
    });
    API(glEnable, [](unsigned flag) { if (flag == 0x0c11) clipped = true; });
    API(glDisable, [](unsigned flag) { assert(flag == 0x0c11 && clipped); clipped = false; });
    API(glBufferData, [](unsigned kind, ptrdiff_t n, const void *data, unsigned) {
        if (kind != LinuxGL::uniformBuffer || n == 16) return;
        const float *u = (const float *)data;
        assert(n == 224 && u[6] == 0.5f && u[7] == 1 && u[8] == 1 && u[9] == 0.25f);
        assert((blurUploads % 2) ? (!u[4] && u[5] > 0) : (u[4] > 0 && !u[5]));
        ++blurUploads;
    });
    EMPTY(glBindBufferBase); EMPTY(glBindVertexArray); EMPTY(glViewport);
    EMPTY(glActiveTexture); EMPTY(glPixelStorei);
    API(glBindTexture, [](unsigned, unsigned id) { assert(id < 1024); bound = id; });
    API(glDeleteTextures, [](int n, const unsigned *ids) {
        for (int i = 0; i < n; ++i) {
            resident -= textureBytes[ids[i]];
            textureBytes[ids[i]] = 0;
            colors[ids[i]] = 0;
        }
    });
    EMPTY(glTexParameteri); EMPTY(glBindFramebuffer); EMPTY(glFramebufferTexture2D);
    EMPTY(glBlendFunc); EMPTY(glClear);
    assert(false && "Unexpected dynamic symbol");
    return nullptr;
#undef FAKE
#undef API
#undef EMPTY
}

static void opacityPixels() {
    offscreenEGL = dlopen("libEGL.so.1", RTLD_NOW);
    assert(offscreenEGL);
    LinuxUI ui{};
    ui.window = (void *)5;
    ui.display = host;
    auto &gl = ui.gpu;
    bool driverless = false;
    if (!gl.open(host, 5, driverless)) {
        // The production presenter rejects llvmpipe for X11 presentation.
        // Exercise its actual shader path on that context without changing
        // the fallback decision or relying on pixels in the X11 window.
        assert(driverless && gl.context && gl.glGetString && gl.glGetError);
        LinuxGL::Current current(gl);
        assert(gl.eglBindAPI(LinuxGL::openGL) && current.bind());
        assert(gl.setup());
    }
    using ReadPixels = void (*)(int, int, int, int, unsigned, unsigned, void *);
    auto readPixels = (ReadPixels)gl.eglGetProcAddress("glReadPixels");
    assert(readPixels);
    compareRectOpacityRGBA([&](const RectOpacityScene &scene, uint8_t *pixels) {
        assert(componentNativeRender(&ui, 64, 64, 1, scene.prim, scene.bytes, false, nullptr, 0,
                                     scene.layerCount ? scene.ops : nullptr, scene.layerCount));
        assert(bool(gl.targets[1].id) == bool(scene.layerCount));
        LinuxGL::Current current(gl);
        assert(gl.eglBindAPI(LinuxGL::openGL) && current.bind());
        // The RGBA8 source holds the unflipped image from the final blit.
        gl.glBindFramebuffer(LinuxGL::framebuffer, gl.fbo);
        readPixels(0, 0, 64, 64, LinuxGL::rgba, LinuxGL::byte, pixels);
        assert(!gl.glGetError());
    });
    gl.close();
    assert(!liveConnections && !pixmaps);
    dlclose(offscreenEGL);
    offscreenEGL = nullptr;
    puts("Linux Thunder OpenGL opacity pixels passed");
}

static void pictureBudget() {
    auto *ui = (LinuxUI *)componentNativeCreate(1, handles);
    assert(ui && !componentNativeSoftware(ui));
    trackPictures = true;
    const uint32_t red = 0xff0000ff, blue = 0xffff0000, green = 0xff00ff00;
    // The two keys collide. Two 64 MiB pictures and a repeat fit exactly.
    uintptr_t images[257][6] = {{0,1,1,4096,4096,(uintptr_t)&red},
        {1,513,1,4096,4096,(uintptr_t)&blue}, {2,1,1,4096,4096,(uintptr_t)&red}};
    const unsigned char primitives[257*224] = {};
    auto render = [&](size_t n) {
        drawn = 0;
        return componentNativeRender(ui, 8, 6, 1, primitives, n*224, false, images, n, nullptr, 0);
    };
    assert(render(3) && uploads == 2 && drawn == 3);
    assert(samples[0] == red && samples[1] == blue && samples[2] == red);
    const auto before = restores;
    images[2][3] = 0;
    assert(!render(3) && !drawn && !componentNativeSoftware(ui));
    images[2][1] = 3;
    images[2][3] = images[2][4] = 1;
    assert(!render(3) && !drawn && uploads == 2 && restores == before && !componentNativeSoftware(ui));
    const uint32_t pixel = 0xf0012304;
    assert(componentNativeRender(ui, 1, 1, 1, &pixel, 4, true, nullptr, 0, nullptr, 0));
    assert(render(2) && uploads == 2 && samples[0] == red && samples[1] == blue);
    // Replacing a revision must release the old texture before uploading.
    images[0][2]++;
    images[0][5] = (uintptr_t)&green;
    assert(render(2) && uploads == 3 && samples[0] == green && samples[1] == blue);
    images[0][3] = 8;
    assert(render(1) && uploads == 4 && resident == 8*4096*4 && samples[0] == green);
    assert(render(0) && resident == 0);

    for (unsigned i=0; i<257; ++i) {
        auto &r = images[i];
        r[0] = i;
        r[1] = i*512;
        r[2] = r[3] = r[4] = 1;
        r[5] = (uintptr_t)&blue;
    }
    assert(!render(257) && !drawn && !resident && !componentNativeSoftware(ui));
    assert(render(256) && drawn == 256 && resident == 256*4 && uploads == 260);
    assert(render(0) && !resident);
    trackPictures = false;
    componentNativeDestroy(ui);
    assert(!liveConnections && !pixmaps);
}

int main() {
    constexpr uint64_t ticket = UINT64_C(0x0102030405060708);
    eventThread = pthread_self();
    pthread_t worker;
    auto armTimer = [](void *) -> void * {
        assert(!pthread_equal(eventThread, pthread_self()));
        componentWakeAfter(17, ticket, [](uint64_t t) {
            assert(pthread_equal(eventThread, pthread_self()));
            delivered = t;
        });
        return nullptr;
    };
    assert(!pthread_create(&worker, nullptr, armTimer, nullptr));
    assert(!pthread_join(worker, nullptr));
    assert(!delivered && timer && timer(timerData) == 0 && delivered == ticket);
    disposeTimer(timerData);

    const uint32_t pixel = 0xf0012304;
    auto cpu = [&](LinuxUI *ui) {
        assert(!componentNativeRender(ui, 1, 1, 1, &pixel, 3, true, nullptr, 0, nullptr, 0));
        assert(componentNativeRender(ui, 1, 1, 1, &pixel, 4, true, nullptr, 0, nullptr, 0));
    };
    assert(!componentNativeCreate(33, handles) && !componentNativeCreate(0, nullptr));
    // Keep the software driver requested by the offscreen pixel fixture
    // separate from the fake accelerated host below.
    const char *env = getenv("LIBGL_ALWAYS_SOFTWARE");
    char *savedDriver = env ? strdup(env) : nullptr;
    assert(!env || savedDriver);
    setenv("HOP_FORCE_CPU", "0", 1);
    eglAvailable = true;
    const char *software[] = {"1", "true"};
    for (unsigned slot = 0; slot < 2; ++slot) {
        setenv("LIBGL_ALWAYS_SOFTWARE", software[slot], 1);
        auto *ui = (LinuxUI *)componentNativeCreate(slot, handles);
        assert(ui && componentNativeSoftware(ui) && !eglLoads);
        cpu(ui);
        componentNativeDestroy(ui);
        assert(!liveConnections && !pixmaps);
    }
    assert(presented == 2);
    presented = 0;
#ifdef HOP_SPARK_RUNNER
    assert(webkitFallbacks == (vs_main_glsl && fs_main_glsl ? 1 : 0));
    webkitFallbacks = 0;
#endif
    unsetenv("LIBGL_ALWAYS_SOFTWARE");
    for (unsigned i = 0; i < 2; ++i) {
        eglAvailable = i == 0;
        setenv("HOP_FORCE_CPU", i == 0 ? "1" : "0", 1);
        auto *ui = (LinuxUI *)componentNativeCreate(0, handles);
        assert(ui && !componentNativeCreate(0, handles) && componentNativeSoftware(ui));
        cpu(ui);
        componentNativeDestroy(ui);
        assert(!liveConnections && !pixmaps);
    }
    assert(presented == 2);
    // Retain a single background pixmap across updates. Check that only
    // the islands are sent and that their contents have the correct stride.
    regionTest = true;
    auto *retained = (LinuxUI *)componentNativeCreate(1, handles);
    assert(retained && componentNativeSoftware(retained));
    uint32_t data[40] = {};
    const uint32_t regions[][4] = {{0,0,1,1},{6,3,2,2}};
    auto send = [&](unsigned w) {
        return componentNativeRasterRegions(retained,w,5,data,w*5*4,regions,2);
    };
    assert(send(8) == sizeof(data) && pixmaps == 1);
    const auto saved = background;
    for (unsigned i=0; i<40; ++i) data[i] = 0xff000001+i;
    assert(send(8) == 20 && pixmaps == 1 && background == saved && cleared == 2);
    for (unsigned y=0; y<5; ++y) for (unsigned x=0; x<8; ++x) {
        uint32_t color = (!x && !y) || (x>=6 && y>=3) ? (0xff000000 | ((y*8+x+1)<<16)) : 0;
        assert(server[y][x] == color);
    }
    assert(send(7) == 7*5*4 && background != saved && pixmaps == 1);
    assert(cleared == 2 && presented == 4);
    componentNativeDestroy(retained);
    assert(!pixmaps);
    regionTest = false;
    presented = 0;
    const char *glTest = getenv("HOP_TEST_GL");
    const bool pixels = glTest && !strcmp(glTest, "1");
    if (pixels) assert(vs_main_glsl && fs_main_glsl && "Generate GLSL with Naga for the OpenGL test");
    if (!vs_main_glsl) {
        free(savedDriver);
        return 0;
    }

    eglAvailable = true;
    setenv("LIBGL_ALWAYS_SOFTWARE", "0", 1);
    auto *ui = (LinuxUI *)componentNativeCreate(32, handles);
    assert(ui && !componentNativeSoftware(ui) && restores == 1);
    unsetenv("LIBGL_ALWAYS_SOFTWARE");
    unsigned char glyph[] = {41, 82};
    componentNativeAtlas(ui, 0, 1, 3, 2, 1, glyph);
    memset(glyph, 0, sizeof(glyph));
    cpu(ui); // an unsupported frame before the pending atlas is flushed
    assert(!componentNativeSoftware(ui) && !uploadedRows);
    const uint32_t bitmap[2] = {};
    uintptr_t images[][6] = {{1, 42, 1, 2, 1, (uintptr_t)bitmap}, {3, 42, 1, 2, 1, (uintptr_t)bitmap}};
    const uint32_t layers[][2] = {{0, 1}, {2, 1}, {4, 0}, {5, 0},
        {6,2},{2,1},{7,5},{0x3f000000,1},{0x3f800000,0x3e800000}};
    const unsigned char primitives[7*224] = {};
    auto draw = [&](unsigned width) {
        drawn = 0;
        return componentNativeRender(ui, width, 6, 1, primitives, sizeof(primitives), false,
                                     images, 2, layers, 9);
    };
    assert(draw(8) && drawn == 7 && uploadedRows == 1 && uploadedImages == 1 && blits == 1);
    assert(draw(8) && drawn == 7 && uploadedRows == 1 && uploadedImages == 1);
    images[0][2] = images[1][2] = 2;
    assert(draw(16) && drawn == 7 && uploadedImages == 2 && restores == 4 && presented == 4);
    assert(blurUploads == 6 && blurDraws == 6 && !clipped);
    unsigned program = ui->gpu.blurProgram;
    ui->gpu.blurProgram = 0;
    assert(!draw(16) && !componentNativeSoftware(ui));
    ui->gpu.blurProgram = program;
    failWait = true;
    assert(!draw(16) && componentNativeSoftware(ui) && restores == 5 && presented == 4);
    cpu(ui);
    componentNativeDestroy(ui);
    assert(!liveConnections && !pixmaps && presented == 5);

    failLink = true;
    ui = (LinuxUI *)componentNativeCreate(0, handles);
    assert(ui && componentNativeSoftware(ui) && restores == 6);
    assert(!liveConnections && !pixmaps);
    componentNativeDestroy(ui);
    failLink = false;
    renderer = "llvmpipe (LLVM 20.1.2, 128 bits)";
    ui = (LinuxUI *)componentNativeCreate(32, handles);
    assert(ui && componentNativeSoftware(ui) && restores == 7);
    cpu(ui);
    componentNativeDestroy(ui);
    assert(!liveConnections && !pixmaps && presented == 6);
#ifdef HOP_SPARK_RUNNER
    // Forced CPU and unavailable EGL are root fallbacks. A failed shader
    // link and a software-only child do not disable WebKit acceleration.
    assert(webkitFallbacks == 2);
    ui = (LinuxUI *)componentNativeCreate(0, handles);
    assert(ui && componentNativeSoftware(ui) && webkitFallbacks == 3);
    componentNativeDestroy(ui);
#endif
    failWait = false;
    renderer = "hardware";
    pictureBudget();
    if (savedDriver) {
        setenv("LIBGL_ALWAYS_SOFTWARE", savedDriver, 1);
        free(savedDriver);
    }
    if (pixels) opacityPixels();
}
