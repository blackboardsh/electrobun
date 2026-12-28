// Composite the native CPU UI over the most recent programmable scene.
// Retain the scene while paused: edits to controls still need to repaint.
extern "C" bool thunderPass(int op, int slot, const void *data, int len, float x, float y, float z,
                            float w) {
    auto &state = target();
    if (!state.overlayActive) return false;
    const bool output = op == 4 && x < 0;
    if (!state.passRenderer.encode(op, slot, data, len, x, y, z, w)) {
        if (output) {
            state.sceneW = state.sceneH = 0;
            state.hasFrame = false;
            state.overlayDirty = true;
        }
        fprintf(stderr, "Thunder rejected op %d slot %d\n", op, slot);
        return false;
    }
    // Both backends write the mapped buffer on an output draw. A later
    // present command is optional, so keep this across silent guest frames.
    if (output) {
        state.sceneW = state.passRenderer.width;
        state.sceneH = state.passRenderer.height;
        state.readbackChanged = true;
    }
    return true;
}
static bool overlayInit() {
    if (forceSoftware()) {
        fprintf(stderr, "Thunder programmable passes disabled by HOP_FORCE_CPU. GPU UI remains available.\n");
        return false;
    }
    auto &state = target();
#ifdef _WIN32
    if (!uiSurfaces[currentSlot].software && state.passRenderer.init(uiSurfaces[currentSlot].gpu))
        return true;
    fprintf(stderr, "Thunder requires Direct3D 12 and D3D11On12 for programmable passes\n");
#else
    if (state.passRenderer.init())
        return true;
    fprintf(stderr, "Thunder requires Vulkan 1.1 for programmable passes on this device\n");
#endif
    state.passRenderer.close();
    state.passRenderer = {};
    return false;
}
static void overlayClose() {
    auto &state = target();
    sceneInput().waiting = false;
    state.passRenderer.close();
    state.passRenderer = {};
    free(state.overlayUI);
    free(state.composite);
    state.overlayUI = state.composite = nullptr;
    state.overlayW = state.overlayH = 0;
    state.sceneW = state.sceneH = 0;
    state.readbackChanged = state.retrySubmission = false;
    state.overlayActive = state.hasFrame = state.overlayDirty = false;
}
static bool overlayUpdate(unsigned w, unsigned h, const void *data) {
    if (!data || !w || !h || w > 16384 || h > 16384)
        return false;
    const size_t bytes = size_t(w) * h * 4;
    auto &state = target();
    if (w != state.overlayW || h != state.overlayH) {
        state.retrySubmission = false;
        sceneInput().waiting = false;
        free(state.overlayUI);
        free(state.composite);
        state.overlayUI = (uint8_t *)malloc(bytes);
        state.composite = (uint8_t *)malloc(bytes);
        if (!state.overlayUI || !state.composite) {
            free(state.overlayUI);
            free(state.composite);
            state.overlayUI = state.composite = nullptr;
            state.overlayW = state.overlayH = 0;
            state.hasFrame = state.overlayDirty = false;
            return false;
        }
        state.overlayW = w;
        state.overlayH = h;
        state.hasFrame = false;
    }
    memcpy(state.overlayUI, data, bytes);
    state.dirtyLeft = state.dirtyTop = 0;
    state.dirtyRight = w;
    state.dirtyBottom = h;
    state.overlayDirty = true;
    return true;
}

// Keep the previous complete UI around for the next scene frame. A paused
// scene can also retain its composite. Union pending damage across updates
// because the presenter can receive multiple UI writes before it draws.
#define THUNDER_OVERLAY_REGIONS 1
static size_t overlayUpdateRegions(unsigned w, unsigned h, const void *data,
                                   const uint32_t (*regions)[4], size_t count) {
    if (!w || !h || w > 16384 || h > 16384 || !data || !regions || !count) return 0;
    auto &state = target();
    size_t copied = 0;
    for (size_t i = 0; i < count; ++i) {
        const auto r = regions[i];
        if (r[0] >= w || r[1] >= h || !r[2] || !r[3] || r[2] > w-r[0] || r[3] > h-r[1])
            return 0;
    }
    if (state.overlayW != w || state.overlayH != h ||
        (count == 1 && regions[0][2] == w && regions[0][3] == h))
        return overlayUpdate(w, h, data) ? size_t(w)*h*4 : 0;
    if (!state.overlayDirty) {
        state.dirtyLeft = w;
        state.dirtyTop = h;
        state.dirtyRight = state.dirtyBottom = 0;
    }
    for (size_t i = 0; i < count; ++i) {
        const auto r = regions[i];
        if (r[0] < state.dirtyLeft) state.dirtyLeft = r[0];
        if (r[1] < state.dirtyTop) state.dirtyTop = r[1];
        if (r[0]+r[2] > state.dirtyRight) state.dirtyRight = r[0]+r[2];
        if (r[1]+r[3] > state.dirtyBottom) state.dirtyBottom = r[1]+r[3];
        for (unsigned y = r[1]; y < r[1]+r[3]; ++y) {
            const size_t offset = (size_t(y)*w+r[0])*4;
            memcpy(state.overlayUI + offset, (const uint8_t *)data + offset, r[2]*4);
        }
        copied += size_t(r[2])*r[3]*4;
    }
    state.overlayDirty = true;
    return copied;
}
template<bool scaled>
static void compositeOverlayRow(uint8_t *dst, const uint8_t *ui, const uint8_t *scene,
                                unsigned left, unsigned right, unsigned width, unsigned sceneWidth) {
    for (unsigned x = left; x < right; ++x) {
        const auto *front = ui + 4*x;
        auto *out = dst + 4*x;
        if (front[3] == 255) {
            memcpy(out, front, 4);
            continue;
        }
        const auto *back = scene + 4*(scaled ? x*sceneWidth/width : x);
        if (front[3] == 0) {
            memcpy(out, back, 4);
            continue;
        }
        for (unsigned c = 0; c < 3; ++c)
            out[c] = uint8_t(front[c] + (back[c] * (255 - front[3]) + 127) / 255);
        out[3] = 255;
    }
}

// Submission may fail transiently (for example, an out-of-date swapchain).
// Give each new image one more attempt on the next otherwise silent tick.
// Do not recompose on a retry: a draw without a present may already have
// overwritten the scene mapping but must not change the pending image.
#define THUNDER_RETAINED_SUBMISSION 1
static void submitOverlay(bool canRetry) {
    auto &state = target();
    const auto *pixels = state.hasFrame ? state.composite : state.overlayUI;
    const bool ok = uiSurfaces[currentSlot].draw(state.overlayW, state.overlayH, pixels, 0);
    state.retrySubmission = !ok && canRetry;
    if (ok && state.hasFrame) state.frames++;
}

#define THUNDER_SCENE_BLUR 1
extern "C" bool thunderSceneBlur(unsigned slot) {
    if (slot >= sceneSlots) return false;
    SceneScope scope(slot);
    auto &state = target();
    return releaseSceneControls(state.pressed, state.dx, state.dy);
}
// The presenter requests the paced callback on the shared UI view.
extern "C" bool thunderOverlayRequestFrame(unsigned slot) {
    if (slot >= sceneSlots) return false;
    SceneScope scope(slot);
    if (!target().overlayActive) return false;
    sceneInput().waiting = false;
    return true;
}
extern "C" bool thunderOverlayKey(unsigned slot,uint32_t code,uint32_t mods,uint32_t down,const char *key) {
    SceneScope scope(slot);
    const bool handled = sceneKey(nullptr,code,mods,down,0,"",key);
    if (handled) sceneInput().waiting = false;
    return handled;
}

extern "C" bool thunderOverlayFrame(unsigned slot, double time, double width, double height, double scale) {
    if (slot >= sceneSlots) return false;
    SceneScope scope(slot);
    auto &state = target();
    if (!state.overlayActive) return false;
    // UI setup failures already have a bounded retry in the host. A scene
    // without a target cannot make progress by requesting another tick.
    if (!state.overlayW || !state.overlayH || scale <= 0 || width < 1 || height < 1)
        return false;
    const double ratio = fmin(scale, fmin(2., 2048. / fmax(width, height)));
    const unsigned w = fmax(1, round(width * ratio)), h = fmax(1, round(height * ratio));
    auto &input = sceneInput();
    if (input.width != width || input.height != height || input.pixelWidth != w || input.pixelHeight != h)
        input.waiting = false;
    input.width = width;
    input.height = height;
    input.pixelWidth = w;
    input.pixelHeight = h;
    // Changing scale can reallocate the mapping before the next output
    // draw. A present command alone cannot establish its contents or pitch.
    if (state.sceneW != w || state.sceneH != h) {
        if (state.hasFrame) state.overlayDirty = true;
        state.hasFrame = false;
        state.sceneW = state.sceneH = 0;
    }
    // A waiting scene still owns its last output. UI damage and the one
    // retained retry must neither call the guest nor replay a prior present.
    FrameScope frameScope;
    bool presented = false;
    if (!input.waiting) {
        state.passRenderer.frame(w, h);
        OverlayTick tick(true);
        if (!thunderFrame(currentSlot,fmin(.05, fmax(0., time - state.lastTime)), width / height, state.dx, state.dy, state.pressed))
            return false;
        state.dx = state.dy = 0;
        input.wheel = 0;
        state.lastTime = time;
        presented = state.passRenderer.presented;
    }
    if (!state.overlayDirty && !presented) {
        if (state.retrySubmission) submitOverlay(false);
        return !input.waiting;
    }
    const bool hadComposite = state.hasFrame;
    if (presented)
        state.hasFrame = state.sceneW == w && state.sceneH == h;
    const bool dirty = state.overlayDirty;
    state.overlayDirty = false;
    auto src = (const uint8_t *)state.passRenderer.readback.mapped;
    if (!state.hasFrame || !src || state.passRenderer.readback.capacity < size_t(w) * h * 4) {
        state.hasFrame = false;
        submitOverlay(true);
        return !input.waiting || state.retrySubmission;
    }
    // A present may reuse an earlier output draw. Only a changed readback
    // or an unseeded composite requires blending every pixel again.
    const bool full = !hadComposite || state.readbackChanged;
    if (!full && !dirty) {
        submitOverlay(true);
        return !input.waiting || state.retrySubmission;
    }
    state.readbackChanged = false;
    const unsigned left = full ? 0 : state.dirtyLeft, right = full ? state.overlayW : state.dirtyRight;
    const unsigned top = full ? 0 : state.dirtyTop, bottom = full ? state.overlayH : state.dirtyBottom;
    for (unsigned y = top; y < bottom; ++y) {
        const auto row = src + 4 * w * (y * h / state.overlayH);
        auto dst = state.composite + 4 * y * state.overlayW;
        auto ui = state.overlayUI + 4 * y * state.overlayW;
        if (w == state.overlayW)
            compositeOverlayRow<false>(dst, ui, row, left, right, state.overlayW, w);
        else
            compositeOverlayRow<true>(dst, ui, row, left, right, state.overlayW, w);
    }
    submitOverlay(true);
    return !input.waiting || state.retrySubmission;
}
