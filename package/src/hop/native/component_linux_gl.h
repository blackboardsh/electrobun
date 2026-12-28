#pragma once
#include "component_linux_shader.inc"
#include "component_backdrop.h"

// Load the X11 and EGL entry points at run time. Neither a Vulkan/Dawn SDK
// nor GL development headers are required by the Linux cross build.
#define THUNDER_X11(F) \
    F(XOpenDisplay, Display *, const char *) \
    F(XCloseDisplay, int, Display *) \
    F(XDisplayString, char *, Display *) \
    F(XDefaultScreen, int, Display *) \
    F(XDefaultDepth, int, Display *, int) \
    F(XDefaultVisual, void *, Display *, int) \
    F(XVisualIDFromVisual, unsigned long, void *) \
    F(XCreatePixmap, Window, Display *, Window, unsigned, unsigned, unsigned) \
    F(XFreePixmap, int, Display *, Window) \
    F(XSetWindowBackgroundPixmap, int, Display *, Window, Window) \
    F(XClearWindow, int, Display *, Window) \
    F(XFlush, int, Display *) \
    F(XSync, int, Display *, int)
#define THUNDER_EGL(F) \
    F(eglGetPlatformDisplay, void *, unsigned, void *, const intptr_t *) \
    F(eglInitialize, unsigned, void *, int *, int *) \
    F(eglTerminate, unsigned, void *) \
    F(eglQueryAPI, unsigned) \
    F(eglBindAPI, unsigned, unsigned) \
    F(eglChooseConfig, unsigned, void *, const int *, void **, int, int *) \
    F(eglGetConfigAttrib, unsigned, void *, void *, int, int *) \
    F(eglCreateContext, void *, void *, void *, void *, const int *) \
    F(eglDestroyContext, unsigned, void *, void *) \
    F(eglCreatePixmapSurface, void *, void *, void *, Window, const int *) \
    F(eglDestroySurface, unsigned, void *, void *) \
    F(eglGetCurrentContext, void *) \
    F(eglGetCurrentDisplay, void *) \
    F(eglGetCurrentSurface, void *, int) \
    F(eglMakeCurrent, unsigned, void *, void *, void *, void *) \
    F(eglWaitClient, unsigned) \
    F(eglGetProcAddress, Proc, const char *)
#define THUNDER_GL(F) \
    F(glCreateShader, unsigned, unsigned) \
    F(glShaderSource, void, unsigned, int, const char *const *, const int *) \
    F(glCompileShader, void, unsigned) \
    F(glGetShaderiv, void, unsigned, unsigned, int *) \
    F(glCreateProgram, unsigned) \
    F(glAttachShader, void, unsigned, unsigned) \
    F(glLinkProgram, void, unsigned) \
    F(glGetProgramiv, void, unsigned, unsigned, int *) \
    F(glUseProgram, void, unsigned) \
    F(glGetUniformLocation, int, unsigned, const char *) \
    F(glUniform1ui, void, int, unsigned) \
    F(glGenBuffers, void, int, unsigned *) \
    F(glBindBuffer, void, unsigned, unsigned) \
    F(glBindBufferBase, void, unsigned, unsigned, unsigned) \
    F(glBufferData, void, unsigned, ptrdiff_t, const void *, unsigned) \
    F(glGenVertexArrays, void, int, unsigned *) \
    F(glBindVertexArray, void, unsigned) \
    F(glActiveTexture, void, unsigned) \
    F(glGenTextures, void, int, unsigned *) \
    F(glDeleteTextures, void, int, const unsigned *) \
    F(glBindTexture, void, unsigned, unsigned) \
    F(glPixelStorei, void, unsigned, int) \
    F(glTexParameteri, void, unsigned, unsigned, int) \
    F(glTexImage2D, void, unsigned, int, int, int, int, int, unsigned, unsigned, const void *) \
    F(glTexSubImage2D, void, unsigned, int, int, int, int, int, unsigned, unsigned, const void *) \
    F(glGenFramebuffers, void, int, unsigned *) \
    F(glBindFramebuffer, void, unsigned, unsigned) \
    F(glFramebufferTexture2D, void, unsigned, unsigned, unsigned, unsigned, int) \
    F(glCheckFramebufferStatus, unsigned, unsigned) \
    F(glBlitFramebuffer, void, int, int, int, int, int, int, int, int, unsigned, unsigned) \
    F(glDisable, void, unsigned) \
    F(glScissor, void, int, int, int, int) \
    F(glEnable, void, unsigned) \
    F(glBlendFunc, void, unsigned, unsigned) \
    F(glViewport, void, int, int, int, int) \
    F(glClear, void, unsigned) \
    F(glDrawArraysInstanced, void, unsigned, int, int, int) \
    F(glGetString, const unsigned char *, unsigned) \
    F(glGetError, unsigned)

struct LinuxGL {
    using Proc = void (*)();
#define ENTRY(name, result, ...) result (*name)(__VA_ARGS__);
    THUNDER_X11(ENTRY)
    THUNDER_EGL(ENTRY)
    THUNDER_GL(ENTRY)
#undef ENTRY

    static constexpr unsigned texture = 0x0de1, texture0 = 0x84c0, rgba = 0x1908, red = 0x1903;
    static constexpr unsigned byte = 0x1401, framebuffer = 0x8d40, colorBuffer = 0x4000;
    static constexpr unsigned uniformBuffer = 0x8a11, storageBuffer = 0x90d2, streamDraw = 0x88e0;
    static constexpr unsigned openGL = 0x30a2;

    void *xlib, *egl;
    Display *host, *connection;
    Window window, pixmap;
    void *display, *config, *context, *surface;
    unsigned width, height, depth;
    unsigned viewportBuffer, primitives, emptyTexture;
    int firstInstance;
    unsigned program, blurProgram;

    // A browserFrame may produce hundreds of short-lived glyph bitmaps.
    // Copy now and flush dirty rows on the next GPU draw, with just one
    // make-current/restore pair. Keep updates across transient CPU frames.
    struct Atlas {
        unsigned id, width, height, channels, top, bottom;
        unsigned char *data;
    } maps[3];
    struct Picture {
        Picture *next;
        uintptr_t key, version;
        unsigned id, width, height;
    } *pictures;
    struct Target {
        unsigned id, width, height;
    } targets[9]; // base and up to eight transparent child layers
    unsigned fbo;

    // GLib can dispatch our frame while GTK has an EGL context current.
    // Restore both surfaces and the client API, including on error exits.
    struct Current {
        LinuxGL &gl;
        unsigned api;
        void *dpy, *draw, *read, *ctx;
        bool bound;
        explicit Current(LinuxGL &g) : gl(g), api(g.eglQueryAPI()),
            dpy(g.eglGetCurrentDisplay()), draw(g.eglGetCurrentSurface(0x3059)),
            read(g.eglGetCurrentSurface(0x305a)), ctx(g.eglGetCurrentContext()), bound(false) {}
        bool bind() {
            bound = gl.eglMakeCurrent(gl.display, gl.surface, gl.surface, gl.context);
            return bound;
        }
        ~Current() {
            if (bound) gl.eglMakeCurrent(gl.display, nullptr, nullptr, nullptr);
            gl.eglBindAPI(api);
            if (bound && ctx) gl.eglMakeCurrent(dpy, draw, read, ctx);
        }
    };

    void close() {
        // All GL objects live in one non-shared context.
        if (surface) eglDestroySurface(display, surface);
        if (context) eglDestroyContext(display, context);
        if (display) eglTerminate(display);
        if (pixmap) XFreePixmap(host, pixmap);
        if (connection) XCloseDisplay(connection);
        if (egl) dlclose(egl);
        if (xlib) dlclose(xlib);
        for (auto &a : maps) free(a.data);
        while (pictures) {
            auto *p = pictures;
            pictures = p->next;
            free(p);
        }
        *this = {};
    }

    bool resize(unsigned w, unsigned h) {
        if (surface && w == width && h == height) return true;
        if (surface) eglDestroySurface(display, surface);
        if (pixmap) XFreePixmap(host, pixmap);
        surface = nullptr;
        pixmap = XCreatePixmap(host, window, w, h, depth);
        if (!pixmap) return false;
        XSync(host, 0); // publish the XID before EGL imports it on its connection
        surface = eglCreatePixmapSurface(display, config, pixmap, nullptr);
        width = w;
        height = h;
        return surface != nullptr;
    }

    bool open(Display *dpy, Window win, bool &driverless) {
        if (!vs_main_glsl || !fs_main_glsl) return false;
        xlib = dlopen("libX11.so.6", RTLD_NOW);
        egl = dlopen("libEGL.so.1", RTLD_NOW);
        if (!egl) driverless = true;
        if (!xlib || !egl) return false;
#define LOAD_X(name, ...) if (!(name = (decltype(name))dlsym(xlib, #name))) return false;
#define LOAD_E(name, ...) if (!(name = (decltype(name))dlsym(egl, #name))) return false;
        THUNDER_X11(LOAD_X)
        THUNDER_EGL(LOAD_E)
#undef LOAD_X
#undef LOAD_E
        host = dpy;
        window = win;
        int screen = XDefaultScreen(host);
        depth = XDefaultDepth(host, screen);
        if (depth != 24 && depth != 32) return false;
        unsigned long visual = XVisualIDFromVisual(XDefaultVisual(host, screen));
        // A dedicated connection keeps eglTerminate from invalidating GTK's
        // own display. NativeWrapper uses an X11 default-visual child.
        connection = XOpenDisplay(XDisplayString(host));
        if (!connection) return false;
        display = eglGetPlatformDisplay(0x31d5 /* EGL_PLATFORM_X11 */, connection, nullptr);
        if (!display || !eglInitialize(display, nullptr, nullptr)) {
            driverless = true;
            return false;
        }
        const int attrs[] = {0x3033, 2, // EGL_SURFACE_TYPE, EGL_PIXMAP_BIT
                             0x3040, 8, // EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT
                             0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3038}; // RGB8, EGL_NONE
        int count = 0;
        void *configs[256];
        if (!eglChooseConfig(display, attrs, configs, 256, &count)) return false;
        for (int i = 0; i < count; ++i) {
            int id, samples;
            if (eglGetConfigAttrib(display, configs[i], 0x302e, &id) && unsigned(id) == visual &&
                eglGetConfigAttrib(display, configs[i], 0x3031, &samples) && !samples) {
                config = configs[i];
                break;
            }
        }
        if (!config || !resize(1, 1)) return false;
        Current current(*this);
        if (!eglBindAPI(openGL)) return false;
        const int version[] = {0x3098, 4, 0x30fb, 3, 0x30fd, 1, 0x3038}; // 4.3 core
        context = eglCreateContext(display, config, nullptr, version);
        if (!context || !current.bind()) return false;
#define LOAD_GL(name, ...) if (!(name = (decltype(name))eglGetProcAddress(#name))) return false;
        THUNDER_GL(LOAD_GL)
#undef LOAD_GL
        // Software Mesa can report a successful EGL pixmap blit while the
        // XWayland child stays black. Use our direct bitmap path instead.
        const char *renderer = (const char *)glGetString(0x1f01 /* GL_RENDERER */);
        if (!renderer || !strncmp(renderer, "llvmpipe", 8) ||
            !strncmp(renderer, "softpipe", 8) || !strncmp(renderer, "Software Rasterizer", 19)) {
            driverless = true;
            return false;
        }
        return setup();
    }

    unsigned makeTexture(unsigned w, unsigned h, const void *bytes, bool mono = false) {
        unsigned id = 0;
        glGenTextures(1, &id);
        glBindTexture(texture, id);
        glTexParameteri(texture, 0x2801, 0x2601); // min/mag linear
        glTexParameteri(texture, 0x2800, 0x2601);
        glTexParameteri(texture, 0x2802, 0x812f); // clamp to edge
        glTexParameteri(texture, 0x2803, 0x812f);
        glTexImage2D(texture, 0, mono ? 0x8229 : 0x8058, w, h, 0, mono ? red : rgba, byte, bytes);
        return id;
    }

    unsigned link(const char *vertex, const char *fragment) {
        if (!vertex || !fragment) return 0;
        unsigned program = glCreateProgram();
        auto compile = [&](unsigned type, const char *text) {
            unsigned shader = glCreateShader(type);
            glShaderSource(shader, 1, &text, nullptr);
            glCompileShader(shader);
            int ok = 0;
            glGetShaderiv(shader, 0x8b81, &ok);
            if (ok) glAttachShader(program, shader);
            return ok != 0;
        };
        if (!compile(0x8b31, vertex) || !compile(0x8b30, fragment)) return 0;
        glLinkProgram(program);
        int ok = 0;
        glGetProgramiv(program, 0x8b82, &ok);
        return ok ? program : 0;
    }

    bool setup() {
        program = link(vs_main_glsl, fs_main_glsl);
        if (!program) return false;
        blurProgram = link(vs_fullscreen_glsl, fs_backdrop_glsl);
        glUseProgram(program);
        firstInstance = glGetUniformLocation(program, "naga_vs_first_instance");
        if (firstInstance < 0) return false;
        unsigned vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glGenBuffers(1, &viewportBuffer);
        glGenBuffers(1, &primitives);
        glGenFramebuffers(1, &fbo);
        glEnable(0x0be2); // premultiplied alpha
        glBlendFunc(1, 0x0303);
        glPixelStorei(0x0cf5, 1); // unpack alignment
        for (unsigned i = 0; i < 3; ++i) {
            Atlas &a = maps[i];
            a.width = i == 2 ? 256 : 1024;
            a.height = i == 2 ? 512 : 1024;
            a.top = a.height;
            a.channels = i ? 4 : 1;
            a.data = (unsigned char *)calloc(a.width * a.height, a.channels);
            if (!a.data) return false;
            glActiveTexture(texture0 + i);
            a.id = makeTexture(a.width, a.height, a.data, !i);
        }
        glActiveTexture(texture0 + 3);
        const uint32_t pixel = 0;
        emptyTexture = makeTexture(1, 1, &pixel);
        return !glGetError();
    }

    bool atlas(unsigned i, unsigned x, unsigned y, unsigned w, unsigned h, const void *bytes) {
        if (!w || !h) return true;
        if (i >= 3 || !bytes) return false;
        Atlas &a = maps[i];
        if (w > a.width || x > a.width - w || h > a.height || y > a.height - h) return false;
        for (unsigned row = 0; row < h; ++row)
            memcpy(a.data + ((y + row)*a.width + x)*a.channels,
                   (const unsigned char *)bytes + row*w*a.channels, w*a.channels);
        if (y < a.top) a.top = y;
        if (y + h > a.bottom) a.bottom = y + h;
        return true;
    }

    void flushAtlases() {
        for (unsigned i = 0; i < 3; ++i) {
            Atlas &a = maps[i];
            if (a.bottom <= a.top) continue;
            glActiveTexture(texture0 + i);
            glTexSubImage2D(texture, 0, 0, a.top, a.width, a.bottom - a.top,
                            i ? rgba : red, byte, a.data + a.top*a.width*a.channels);
            a.top = a.height;
            a.bottom = 0;
        }
        glActiveTexture(texture0 + 3);
    }

    // Borrow image records only for this submission. Charge each distinct
    // RGBA8 texture once. Like D3D12, reject oversize frames before touching
    // the device, so a temporary bitmap fallback preserves the last GPU cache.
    struct FramePictures {
        static constexpr unsigned limit = 256;
        static constexpr size_t budget = 128 * 1024 * 1024;
        struct Entry {
            const uintptr_t *record;
            unsigned texture;
        } entries[limit * 2];

        Entry &lookup(uintptr_t key, uintptr_t version) {
            // At most half full, including when checking a 257th picture.
            size_t i = key * 31 + version * 2;
            for (;;) {
                Entry &e = entries[i++ % (limit * 2)];
                if (!e.record || (e.record[1] == key && e.record[2] == version)) return e;
            }
        }

        bool prepare(const uintptr_t (*images)[6], size_t count) {
            memset(entries, 0, sizeof(entries));
            unsigned unique = 0;
            size_t remaining = budget;
            for (size_t i = 0; i < count; ++i) {
                const auto *r = images[i];
                if (!r[3] || !r[4] || r[3] > 8192 || r[4] > 8192 || !r[5]) return false;
                auto &e = lookup(r[1], r[2]);
                if (e.record) {
                    if (e.record[3] != r[3] || e.record[4] != r[4] || e.record[5] != r[5]) return false;
                    continue;
                }
                size_t bytes = r[3] * r[4] * 4;
                if (++unique > limit || bytes > remaining) return false;
                remaining -= bytes;
                e.record = r;
            }
            return true;
        }
    };

    // Release obsolete revisions before any new texture uploads. Otherwise
    // replacing a full set of pictures would temporarily double the budget.
    void retainPictures(FramePictures &frame) {
        for (Picture **link = &pictures; *link;) {
            Picture *p = *link;
            auto &e = frame.lookup(p->key, p->version);
            if (e.record && e.record[3] == p->width && e.record[4] == p->height) {
                e.texture = p->id;
                link = &p->next;
            } else {
                *link = p->next;
                glDeleteTextures(1, &p->id);
                free(p);
            }
        }
    }

    unsigned picture(FramePictures &frame, const uintptr_t *r) {
        auto &e = frame.lookup(r[1], r[2]);
        if (e.texture) return e.texture;
        auto *p = (Picture *)malloc(sizeof(Picture));
        if (!p) return 0;
        e.texture = makeTexture(r[3], r[4], (const void *)r[5]);
        *p = {pictures, r[1], r[2], e.texture, unsigned(r[3]), unsigned(r[4])};
        pictures = p;
        return p->id;
    }

    bool target(unsigned level, bool clear) {
        Target &t = targets[level];
        if (!t.id || t.width != width || t.height != height) {
            if (t.id) glDeleteTextures(1, &t.id);
            t = {makeTexture(width, height, nullptr), width, height};
        }
        glFramebufferTexture2D(framebuffer, 0x8ce0, texture, t.id, 0);
        if (glCheckFramebufferStatus(framebuffer) != 0x8cd5) return false;
        if (clear) glClear(colorBuffer);
        return true;
    }

    // Split the single-pass primitive stream only at image and opacity
    // boundaries. The image version changes if a document replaces pixels.
    bool draw(FramePictures &frame, unsigned w, unsigned h, float scale, const void *bytes, size_t len,
              const uintptr_t (*images)[6], size_t imageCount, const uint32_t (*ops)[2], size_t opCount) {
        if (!resize(w, h)) return false;
        Current current(*this);
        if (!eglBindAPI(openGL) || !current.bind()) return false;
        retainPictures(frame);
        const float params[] = {float(w), float(h), scale, 0};
        glViewport(0, 0, w, h);
        glBindBuffer(uniformBuffer, viewportBuffer);
        glBufferData(uniformBuffer, sizeof(params), params, streamDraw);
        glBindBufferBase(uniformBuffer, 0, viewportBuffer);
        if (len) {
            glBindBuffer(storageBuffer, primitives);
            glBufferData(storageBuffer, len, bytes, streamDraw);
            glBindBufferBase(storageBuffer, 0, primitives);
        }
        flushAtlases();
        glBindFramebuffer(framebuffer, fbo);
        if (!target(0, true)) return false;
        const size_t count = len / 224;
        size_t first = 0, next = 0;
        unsigned level = 0, peak = 0;
        auto emit = [&](size_t end, unsigned tex) {
            if (first == end) return;
            glBindTexture(texture, tex);
            glUniform1ui(firstInstance, first);
            glDrawArraysInstanced(5 /* GL_TRIANGLE_STRIP */, 0, 4, end - first);
            first = end;
        };
        auto until = [&](size_t end) {
            if (end < first || end > count) return false;
            while (next < imageCount && images[next][0] < end) {
                const auto &r = images[next++];
                if (r[0] < first) return false;
                emit(r[0], emptyTexture);
                unsigned tex = picture(frame, r);
                if (!tex) return false;
                emit(r[0] + 1, tex);
            }
            emit(end, emptyTexture);
            return true;
        };
        for (size_t i = 0; i < opCount; ++i) {
            size_t at = ops[i][0];
            if (!until(at)) return false;
            if (ops[i][1] == 2) {
                UIBackdrop blur{};
                if (level || !blurProgram || !blur.decode(ops+i,opCount-i,w,h) || !target(1,false)) return false;
                i += 3 + blur.pairs;
                if (!peak) peak = 1;
                // Like the primitive stage, y=0 is UI row zero in these
                // offscreen targets. Only the final window blit flips y.
                glUseProgram(blurProgram);
                glEnable(0x0c11); // GL_SCISSOR_TEST
                glScissor(blur.x, blur.y, blur.right-blur.x, blur.bottom-blur.y);
                glBlendFunc(1, 0);
                for (unsigned axis=0; axis<2; ++axis) {
                    if (axis && !target(0, false)) return false;
                    blur.axis(w,h,axis);
                    glBufferData(uniformBuffer, sizeof(blur.parameters), blur.parameters, streamDraw);
                    glBindTexture(texture, targets[axis].id);
                    glDrawArraysInstanced(4 /* GL_TRIANGLES */, 0, 3, 1);
                }
                glBufferData(uniformBuffer, sizeof(params), params, streamDraw);
                glDisable(0x0c11);
                glBlendFunc(1, 0x0303);
                glUseProgram(program);
            } else if (ops[i][1] == 1) {
                if (level == 8 || !target(++level, true)) return false;
                if (level > peak) peak = level;
            } else {
                if (ops[i][1] || !level || at >= count || !target(--level, false)) return false;
                emit(at + 1, targets[level + 1].id);
            }
        }
        if (level || !until(count) || next != imageCount || glGetError()) return false;
        for (unsigned i = peak + 1; i < 9; ++i) {
            if (targets[i].id) glDeleteTextures(1, &targets[i].id);
            targets[i] = {};
        }

        // EGL pixmaps are single buffered. Wait before giving X the pixels
        // and leave the pixmap installed so Expose needs no application tick.
        glBindFramebuffer(0x8ca9 /* GL_DRAW_FRAMEBUFFER */, 0);
        glBlitFramebuffer(0, 0, w, h, 0, h, w, 0, colorBuffer, 0x2600);
        if (glGetError() || !eglWaitClient()) return false;
        XSetWindowBackgroundPixmap(host, window, pixmap);
        XClearWindow(host, window);
        XFlush(host);
        return true;
    }
};

#undef THUNDER_GL
#undef THUNDER_EGL
#undef THUNDER_X11
