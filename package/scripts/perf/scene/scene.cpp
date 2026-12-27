// Drive Spark's actual Linux/Windows overlay and retain its lifecycle, but
// substitute mapped scene data and a presentation sink. No graphics API.
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#ifdef _WIN32
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <time.h>
#endif
#include "indexed.h"
#include "scene_input.h"

static void check(bool ok, const char *message) {
    if (!ok) { fprintf(stderr, "scene benchmark: %s\n", message); exit(1); }
}
static void freeGPUResource(unsigned) { abort(); }
static uint64_t now() {
#ifdef _WIN32
    LARGE_INTEGER stamp;
    check(QueryPerformanceCounter(&stamp), "clock");
    return stamp.QuadPart;
#else
    timespec stamp;
    check(clock_gettime(CLOCK_MONOTONIC, &stamp) == 0, "clock");
    return stamp.tv_sec * 1000000000ull + stamp.tv_nsec;
#endif
}
static uint64_t ns(uint64_t ticks) {
#ifdef _WIN32
    LARGE_INTEGER frequency;
    check(QueryPerformanceFrequency(&frequency), "clock frequency");
    return uint64_t(ticks * 1e9 / frequency.QuadPart);
#else
    return ticks;
#endif
}

struct Sink {
    bool software, reject;
    int gpu;
    unsigned w, h, draws;
    const void *pixels;
    bool draw(unsigned width, unsigned height, const void *data, unsigned) {
        w = width; h = height; pixels = data; ++draws;
        return !reject;
    }
};
static Sink uiSurfaces[sceneSlots];
static const uint32_t *fresh;
static bool drawOnly, presentOnly;
struct Feed {
    struct { const void *mapped; size_t capacity; } readback;
    bool presented;
    unsigned width, height;
    bool init(int = 0) { return true; }
    bool encode(int op, int, const void *, int, float output, float, float, float) {
        if (op == 4 && output < 0) readback = {fresh, size_t(width) * height * 4};
        else if (op == 5) presented = readback.mapped != nullptr;
        else return false;
        return true;
    }
    void close() {}
    void frame(unsigned w, unsigned h) { width = w; height = h; presented = false; }
};
struct Scene {
    Feed passRenderer;
    double lastTime, dx, dy;
    uint8_t *overlayUI, *composite;
    unsigned frames, overlayW, overlayH;
    unsigned dirtyLeft, dirtyTop, dirtyRight, dirtyBottom;
    unsigned sceneW, sceneH;
    bool pressed, overlayActive, hasFrame, overlayDirty, readbackChanged, retrySubmission;
};
static Scene scenes[sceneSlots];
static Scene &target() { return scenes[currentSlot]; }
static unsigned sceneW, sceneH, mappedFrames;
#ifdef THUNDER_SCENE_WAIT
static bool yieldFrame;
static unsigned callbacks[sceneSlots];
#endif
extern "C" bool thunderPass(int, int, const void *, int, float, float, float, float);
static bool thunderFrame(unsigned, float, float, float, float, int32_t) {
    auto &feed = target().passRenderer;
    check(feed.width == sceneW && feed.height == sceneH, "scene dimensions");
    if (fresh) {
        ++mappedFrames;
        check(thunderPass(4,0,nullptr,0,-1,0,0,0), "scene output");
    }
    if ((fresh && !drawOnly) || presentOnly)
        check(thunderPass(5,0,nullptr,0,0,0,0,0), "scene presentation");
#ifdef THUNDER_SCENE_WAIT
    ++callbacks[currentSlot];
    if (yieldFrame) check(thunderWaitForSceneInput(), "wait during frame");
#endif
    return true;
}

// Count only allocations made by the production overlay, excluding fixture
// setup, reference pixels and scene rendering. No per-pixel instrumentation.
static unsigned allocations, live;
static size_t allocated;
static void *trackAlloc(size_t bytes) {
    void *p = malloc(bytes);
    check(p, "overlay allocation");
    ++allocations; ++live; allocated += bytes;
    return p;
}
static void trackFree(void *p) {
    if (p) { check(live != 0, "unbalanced overlay release"); --live; }
    free(p);
}
#define malloc trackAlloc
#define free trackFree
#include "pass_presenter.h"
#undef free
#undef malloc

static void frame(const uint32_t *scene, unsigned w, unsigned h, bool expectDraw, double scale = 1, bool reject = false) {
    auto &sink = uiSurfaces[0];
    sink = {};
    sink.reject = reject;
    fresh = scene;
    mappedFrames = 0;
    check(thunderOverlayFrame(0, target().lastTime + 1./60, w, h, scale), "frame rejected");
    check(sink.draws == unsigned(expectDraw), "missing or redundant submission");
    if (expectDraw) check(sink.pixels && sink.w == w && sink.h == h, "UI dimensions");
}

#ifdef THUNDER_SCENE_WAIT
static void schedulingPreflight() {
    uint32_t ui[] = {0, 0, 0};
    const uint32_t pixels[] = {0xff111111, 0xff222222, 0xff333333};
    sceneW = 3; sceneH = 1;
    for (unsigned i = 0; i < 2; ++i) {
        SceneScope scope(i);
        target().overlayActive = true;
        check(!thunderOverlayFrame(i, 0, 3, 1, 1), "missing surface spun");
        check(overlayUpdate(3, 1, ui), "scene scheduling seed");
    }
    auto &sink = uiSurfaces[0];
    fresh = nullptr;
    // Startup can require multiple silent guest ticks before the first draw.
    check(thunderOverlayFrame(0, 1, 3, 1, 1), "silent startup stopped");
    check(thunderOverlayFrame(0, 2, 3, 1, 1), "silent startup stalled");
    yieldFrame = true;
    fresh = pixels;
    sink.reject = true;
    check(thunderOverlayFrame(0, 3, 3, 1, 1), "yield suppressed retry");
    check(!thunderOverlayFrame(0, 4, 3, 1, 1), "persistent rejection spun");
    check(callbacks[0] == 3 && sink.draws == 3, "retry re-entered guest");
    sink.reject = false;
    ui[1] = 0xffabcdef;
    check(overlayUpdate(3, 1, ui), "waiting UI change");
    check(!thunderOverlayFrame(0, 5, 3, 1, 1), "UI update resumed animation");
    const uint32_t expected[] = {pixels[0], ui[1], pixels[2]};
    check(sink.draws == 4 && !memcmp(sink.pixels, expected, sizeof(expected)), "waiting composite");
    check(!thunderOverlayFrame(0, 6, 3, 1, 1) && sink.draws == 4 && callbacks[0] == 3,
          "waiting tick replayed present");
    fresh = nullptr;
    check(!thunderOverlayFrame(1, 1, 3, 1, 1) && callbacks[1] == 1, "silent child yield");
    check(thunderOverlayRequestFrame(1), "child request rejected");
    yieldFrame = false;
    check(thunderOverlayFrame(1, 2, 3, 1, 1) && callbacks[1] == 2, "child failed to resume");
    check(!thunderOverlayFrame(0, 7, 3, 1, 1) && callbacks[0] == 3, "child woke sibling");
    yieldFrame = true;
#ifdef THUNDER_SCENE_BLUR
    check(!thunderOverlayKey(0, 13, 0, 0, "w"), "editor release intercepted");
    check(!thunderOverlayFrame(0, 7.5, 3, 1, 1) && callbacks[0] == 3, "unmatched key-up woke scene");
#endif
    check(thunderOverlayKey(0, 123, 0, 1, "ArrowLeft"), "key press");
    check(!thunderOverlayFrame(0, 8, 3, 1, 1) && callbacks[0] == 4 && thunderInput(2) == 1, "key wake");
    check(thunderOverlayKey(0, 123, 8, 0, "ArrowLeft"), "key release");
    check(!thunderOverlayFrame(0, 9, 3, 1, 1) && callbacks[0] == 5 && !thunderInput(2), "release wake");
    sceneW = 2;
    check(!thunderOverlayFrame(0, 10, 2, 1, 1) && callbacks[0] == 6, "logical resize did not wake");
#ifdef THUNDER_SCENE_BLUR
    check(!thunderSceneBlur(sceneSlots) && !thunderSceneBlur(0), "empty blur woke scene");
    check(thunderOverlayKey(0, 13, 0, 1, "w"), "movement key");
    check(!thunderOverlayFrame(0, 10.1, 2, 1, 1) && callbacks[0] == 7, "held-key yield");
    target().pressed = true;
    target().dx = 4;
    target().dy = -2;
    sceneInput().secondary = true;
    sceneInput().wheel = 1;
    check(!thunderSceneBlur(1) && thunderInput(2) && target().pressed, "sibling blur reset root");
    check(thunderSceneBlur(0) && !thunderSceneBlur(0), "missing or repeated blur wake");
    check(!thunderInput(2) && !thunderInput(8) && !thunderInput(9) &&
          !target().pressed && !target().dx && !target().dy, "stuck controls after blur");
    check(thunderOverlayRequestFrame(0), "release tick rejected");
    check(!thunderOverlayFrame(0, 10.2, 2, 1, 1) && callbacks[0] == 8, "missed release tick");
    check(!thunderOverlayKey(0, 13, 0, 0, "w"), "late release consumed");
    check(!thunderOverlayFrame(0, 10.3, 2, 1, 1) && callbacks[0] == 8, "blur spun");
#endif
    overlayClose();
    check(!thunderOverlayRequestFrame(0) && !thunderOverlayRequestFrame(sceneSlots), "stale wake");
    target().overlayActive = true;
    yieldFrame = false;
    check(overlayUpdate(2, 1, ui) && thunderOverlayFrame(0, 11, 2, 1, 1), "reused slot stayed asleep");
    overlayClose();
    {
        SceneScope scope(1);
        overlayClose();
    }
    check(!live, "scene scheduling leak");
}
#endif

#ifdef THUNDER_RETAINED_SUBMISSION
static void submissionPreflight() {
    auto &state = target();
    state.overlayActive = true;
    sceneW = 3; sceneH = 1;
    uint32_t ui[3] = {};
    uint32_t pixels[] = {0xff111111, 0xff222222, 0xff333333};
    const uint32_t middle[][4] = {{1,0,1,1}};
    const auto &sink = uiSurfaces[0];
    const auto before = state.frames;
    check(overlayUpdate(3,1,ui), "retry seed");
    frame(nullptr,3,1,true,1,true);
    frame(nullptr,3,1,true);
    check(!memcmp(sink.pixels,ui,sizeof(ui)) && state.frames == before, "UI-only retry");
    frame(nullptr,3,1,false);

    frame(pixels,3,1,true,1,true);
    check(state.frames == before, "failed frame counted");
    // A newer unpresented draw changes the mapping during the retry.
    uint32_t next[] = {0xff444444, 0xff555555, 0xff666666};
    drawOnly = true;
    frame(next,3,1,true);
    drawOnly = false;
    check(!memcmp(sink.pixels,pixels,sizeof(pixels)) && state.frames == before+1, "retained retry");
    frame(nullptr,3,1,false);
    presentOnly = true;
    frame(nullptr,3,1,true);
    check(!memcmp(sink.pixels,next,sizeof(next)), "delayed presentation after retry");

    // A sentinel outside the requested patch exposes any redundant blend.
    const auto saved = next[0];
    next[0] = 0xffff0000;
    frame(nullptr,3,1,true);
    check(((const uint32_t *)sink.pixels)[0] == saved, "unchanged present reused composite");
    ui[1] = 0xffabcdef;
    check(overlayUpdateRegions(3,1,ui,middle,1) == 4, "present-only UI patch");
    frame(nullptr,3,1,true,1,true);
    presentOnly = false;
    next[0] = saved;
    frame(nullptr,3,1,true,1,true);
    const uint32_t expected[] = {saved, ui[1], next[2]};
    check(!memcmp(sink.pixels,expected,sizeof(expected)), "patched retained retry");
    frame(nullptr,3,1,false);
    frame(nullptr,3,1,false);

    // New content supersedes a pending retry and gets its own retry budget.
    frame(pixels,3,1,true,1,true);
    frame(next,3,1,true,1,true);
    frame(nullptr,3,1,true);
    check(!memcmp(sink.pixels,expected,sizeof(expected)), "newer frame supersedes retry");
    frame(nullptr,3,1,false);
    frame(pixels,3,1,true,1,true);
    sceneW = 2;
    check(overlayUpdate(2,1,ui), "resize during retry");
    frame(nullptr,2,1,true);
    check(!memcmp(sink.pixels,ui,2*sizeof(*ui)), "resized UI supersedes retry");
    frame(nullptr,2,1,false);
    frame(next,2,1,true,1,true);
    overlayClose();
    check(!state.retrySubmission && !live, "pending retry survived teardown");
}
#endif

// Retiring or resizing cannot reuse stale readback. Also exercise the first
// frame before any scene has arrived and a second attachment to the same slot.
static void preflight() {
    for (int i = 0; i < 2; ++i) {
        target().overlayActive = true;
        uint32_t ui[7*5] = {}, pixels[7*5];
        for (auto &p : pixels) p = 0xff563412;
        ui[0] = 0xff654321;
        sceneW = 7; sceneH = 5;
        check(overlayUpdate(7, 5, ui), "initial UI");
        frame(nullptr, 7, 5, true);
        check(!memcmp(uiSurfaces[0].pixels, ui, sizeof(ui)), "UI without scene");
        frame(pixels, 7, 5, true);
        check(((const uint32_t *)uiSurfaces[0].pixels)[1] == pixels[1], "scene invalidation");
        frame(nullptr, 7, 5, false);
#ifdef THUNDER_OVERLAY_REGIONS
        // A rejected second rectangle must not mutate even the first pixel.
        const uint32_t bad[][4] = {{0,0,1,1},{6,4,UINT32_MAX,1}};
        ui[0] = 0xff012345;
        check(!overlayUpdateRegions(7,5,ui,bad,2) && !target().overlayDirty, "invalid rectangle");
        check(((const uint32_t *)target().overlayUI)[0] == 0xff654321, "partial bad write");
        const uint32_t corners[][4] = {{0,0,1,1},{6,4,1,1}};
        check(overlayUpdateRegions(7,5,ui,corners,1) == 4, "first corner");
        ui[34] = 0xff123456;
        check(overlayUpdateRegions(7,5,ui,corners+1,1) == 4, "second corner");
        frame(nullptr,7,5,true);
        const auto *shown = (const uint32_t *)uiSurfaces[0].pixels;
        check(shown[0] == ui[0] && shown[34] == ui[34] && shown[1] == pixels[1], "pending union");
        ui[0] = 0;
        ui[34] = 0;
        check(overlayUpdateRegions(7,5,ui,corners,2) == 8, "two rectangles");
        frame(nullptr,7,5,true);
        const uint32_t center[][4] = {{3,2,1,1}};
        check(overlayUpdateRegions(7,5,ui,center,1) == 4, "interior damage");
        pixels[4] = 0xff667788;
        frame(pixels,7,5,true);
        check(!memcmp(uiSurfaces[0].pixels,pixels,sizeof(pixels)), "fresh scene outside damage");
        drawOnly = true;
        pixels[4] = 0xff887766;
        check(overlayUpdateRegions(7,5,ui,center,1) == 4, "damage with draw only");
        frame(pixels,7,5,true);
        check(!memcmp(uiSurfaces[0].pixels,pixels,sizeof(pixels)), "unpresented scene during UI update");
        pixels[8] = 0xff222233;
        frame(pixels,7,5,false);
        drawOnly = false;
        frame(nullptr,7,5,false);
        check(overlayUpdateRegions(7,5,ui,center,1) == 4, "damage after draw only");
        frame(nullptr,7,5,true);
        check(!memcmp(uiSurfaces[0].pixels,pixels,sizeof(pixels)), "unpresented scene before UI update");
        sceneW = 4; sceneH = 3;
        presentOnly = true;
        frame(nullptr,7,5,true,.5);
        presentOnly = false;
        check(!memcmp(uiSurfaces[0].pixels,ui,sizeof(ui)), "stale scene after scale change");
        for (unsigned j = 0; j < 12; ++j) pixels[j] = 0xff000000 + j;
        frame(pixels,7,5,true,.5);
        ui[17] = 0xffbbccdd;
        check(overlayUpdateRegions(7,5,ui,center,1) == 4, "scaled partial update");
        frame(nullptr,7,5,true,.5);
        for (unsigned j = 0; j < 35; ++j)
            check(((const uint32_t *)uiSurfaces[0].pixels)[j] == (j == 17 ? ui[j] :
                pixels[(j/7*3/5)*4 + (j%7*4/7)]), "scaled paused composite");
#endif
        sceneW = 3; sceneH = 4;
#ifdef THUNDER_OVERLAY_REGIONS
        ui[11] = 0xff444400;
        check(overlayUpdateRegions(3,4,ui,corners,1) == 3*4*4, "partial after resize");
#else
        check(overlayUpdate(3, 4, ui), "resize");
#endif
        frame(nullptr, 3, 4, true);
        check(!memcmp(uiSurfaces[0].pixels, ui, 3*4*4), "stale resized scene");
        overlayClose();
        check(!live, "teardown leak");
    }
}

// Fixed 3x5 bitmap numerals. Simulate the UI raster delivered to the overlay,
// not the cost or quality of font shaping, layout, raster or scrolling.
static void panel(uint32_t *out, unsigned w, unsigned h, int scroll, bool caret, uint32_t fill) {
    static const uint16_t digits[] = {075557, 026222, 071747, 071717, 055711,
                                       074717, 074757, 071111, 075757, 075717};
    for (unsigned y = 0; y < h; ++y) {
        unsigned row = (y + scroll) / 20, dy = ((y + scroll) % 20) / 3;
        for (unsigned x = 0; x < w; ++x) {
            uint32_t pixel = fill;
            if (x < 300) {
                pixel = fill ? fill : 0xb0281810;
                unsigned dx = (x % 14) / 3;
                if (dx < 3 && dy < 5 && (digits[(row + x/14) % 10] & (1u << (14 - 3*dy - dx))))
                    pixel = fill == 0x80402010 ? 0xffddffff : 0xffffffff;
            }
            if (caret && x >= 290 && x < 292 && y >= 80 && y < 98) pixel = 0xff1199ff;
            out[y*w + x] = pixel;
        }
    }
}

// Independent scalar reference for premultiplied UI over the opaque scene.
// Use rounded floating point channels, not the integer compositor expression.
static void reference(uint32_t *out, unsigned w, unsigned h, const uint32_t *ui, const uint32_t *scene) {
    for (unsigned y = 0; y < h; ++y) for (unsigned x = 0; x < w; ++x) {
        const unsigned index = y*w + x;
        const uint32_t back = scene[(y*sceneH/h)*sceneW + x*sceneW/w];
        const uint32_t front = ui[index];
        uint32_t result = 0xff000000;
        const double opacity = 1. - (front >> 24)/255.;
        for (unsigned shift = 0; shift < 24; shift += 8) {
            const double src = (front >> shift) & 255, dst = (back >> shift) & 255;
            result |= uint32_t(src + opacity * dst + .5) << shift;
        }
        out[index] = result;
    }
}

enum Work { idle, caret, scroll, full, animation, scaled };
static void run(const char *name, Work work, unsigned samples) {
    const unsigned w = work == scaled ? 2560 : 1280, h = work == scaled ? 1440 : 720;
    sceneW = work == scaled ? 2048 : w;
    sceneH = work == scaled ? 1152 : h;
    const bool moving = work == animation || work == scaled;
    const bool changing = work == caret || work == scroll || work == full;
    const size_t bytes = size_t(w)*h*4;
    SoftwareScene scenes[2] = {};
    uint32_t *ui[2], *expected[2];
    for (int i = 0; i < 2; ++i) {
        float x = moving && i ? .5f : -.5f;
        float triangles[] = {-1,-1,.9,1, .1,.1,.2,  3,-1,.9,1, .4,.2,.6, -1,3,.9,1, .1,.7,.8,
                             -1,-1,.5,1, 1,0,0,      1,-1,.5,1, 0,1,0,     x,1,.5,1,  0,0,1};
        check(scenes[i].render(sceneW, sceneH, triangles, 6), "software scene");
        ui[i] = (uint32_t *)malloc(bytes);
        expected[i] = (uint32_t *)malloc(bytes);
        check(ui[i] && expected[i], "fixture allocation");
        panel(ui[i], w, h, i && work == scroll ? 7 : 0, i && work == caret,
              work == full ? (i ? 0x80402010 : 0x80102040) : 0);
        reference(expected[i], w, h, ui[i], scenes[i].rgba);
    }
    unsigned changed = 0;
    for (unsigned i = 0; i < w*h; ++i) changed += ui[0][i] != ui[1][i];
    check(changing == (changed != 0) && (work == idle) == !memcmp(expected[0],expected[1],bytes), "fixture change");
    target().overlayActive = true;
    allocated = allocations = 0;
    check(overlayUpdate(w,h,ui[0]), "seed");
    frame(scenes[0].rgba,w,h,true);
    check(!memcmp(uiSurfaces[0].pixels,expected[0],bytes), "seed mismatch");
    const auto initialBytes = allocated;
    const auto initialCount = allocations;
#ifdef THUNDER_OVERLAY_REGIONS
    // The UI supplies damage from its retained raster. Keep the workload
    // fixed when running this same fixture against older full-copy headers.
    uint32_t rect[4] = {0, 0, w, h};
    if (work == caret) { rect[0]=290; rect[1]=80; rect[2]=2; rect[3]=18; }
    if (work == scroll) rect[2]=300;
#endif
    for (unsigned j = 0; j < samples + 4; ++j) {
        const unsigned i = 1 - (j & 1);
        allocated = allocations = 0;
        const auto start = now();
        size_t input = 0;
        if (changing) {
#ifdef THUNDER_OVERLAY_REGIONS
            input = overlayUpdateRegions(w,h,ui[i],&rect,1);
            check(input == size_t(rect[2])*rect[3]*4, "UI region bytes");
#else
            check(overlayUpdate(w,h,ui[i]), "UI update");
            input = bytes;
#endif
        }
        const auto assembled = changing ? now() : start;
        frame(moving ? scenes[i].rgba : nullptr,w,h,work != idle);
        const auto end = now();
        if (work != idle) check(!memcmp(uiSurfaces[0].pixels,expected[i],bytes), "composite mismatch");
        if (j < 4) continue;
        printf("%s,%u,%u,%u,%u,%u,%u,%llu,%llu,%u,%zu,%u,%zu,%zu,%zu,%u,%zu\n",
               name,j-4,w,h,sceneW,sceneH,changed,
               (unsigned long long)ns(assembled-start),(unsigned long long)ns(end-assembled),
               initialCount,initialBytes,allocations,allocated,input,
               bytes*uiSurfaces[0].draws,mappedFrames,size_t(mappedFrames)*sceneW*sceneH*4);
    }
    overlayClose();
    check(!live, "overlay leak");
    for (int i = 0; i < 2; ++i) { free(expected[i]); free(ui[i]); scenes[i].close(); }
}

int main(int argc, char **argv) {
    check(argc == 2, "expected sample count");
    const int count = atoi(argv[1]);
    check(count > 0 && count <= 1000, "invalid sample count");
#ifdef THUNDER_SCENE_WAIT
    schedulingPreflight();
#endif
#ifdef THUNDER_RETAINED_SUBMISSION
    submissionPreflight();
#endif
    preflight();
    run("idle", idle, count);
    run("caret", caret, count);
    run("scroll", scroll, count);
    run("full", full, count);
    run("animation", animation, count);
    run("scaled", scaled, count);
}
