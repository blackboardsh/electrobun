// Composite the native CPU UI over the most recent programmable scene.
// Retain the scene while paused: edits to controls still need to repaint.
extern "C" bool thunderPass(int op, int slot, const void *data, int len, float x, float y, float z,
                            float w) {
    auto &state = target();
    if (!state.overlayActive || !state.passRenderer.encode(op, slot, data, len, x, y, z, w)) {
        fprintf(stderr, "Thunder rejected op %d slot %d\n", op, slot);
        return false;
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
    state.passRenderer.close();
    state.passRenderer = {};
    free(state.overlayUI);
    free(state.composite);
    state.overlayUI = state.composite = nullptr;
    state.overlayW = state.overlayH = 0;
    state.overlayActive = state.hasFrame = state.overlayDirty = false;
}
static bool overlayUpdate(unsigned w, unsigned h, const void *data) {
    if (w > 16384 || h > 16384)
        return false;
    const size_t bytes = size_t(w) * h * 4;
    auto &state = target();
    if (w != state.overlayW || h != state.overlayH) {
        free(state.overlayUI);
        free(state.composite);
        state.overlayUI = (uint8_t *)malloc(bytes);
        state.composite = (uint8_t *)malloc(bytes);
        if (!state.overlayUI || !state.composite) {
            state.overlayW = state.overlayH = 0;
            return false;
        }
        state.overlayW = w;
        state.overlayH = h;
        state.hasFrame = false;
    }
    memcpy(state.overlayUI, data, bytes);
    state.overlayDirty = true;
    return true;
}
extern "C" bool thunderOverlayFrame(unsigned slot, double time, double width, double height, double scale) {
    SceneScope scope(slot);
    auto &state = target();
    if (!state.overlayActive) return false;
    if (!state.overlayW || !state.overlayH || scale <= 0)
        return true;
    const double ratio = fmin(scale, fmin(2., 2048. / fmax(width, height)));
    const unsigned w = fmax(1, round(width * ratio)), h = fmax(1, round(height * ratio));
    sceneInput().width = width;
    sceneInput().height = height;
    sceneInput().pixelWidth = w;
    sceneInput().pixelHeight = h;
    state.passRenderer.frame(w, h);
    FrameScope frameScope;
    if (!thunderFrame(currentSlot,fmin(.05, fmax(0., time - state.lastTime)), width / height, state.dx, state.dy, state.pressed))
        return false;
    state.dx = state.dy = 0;
    sceneInput().wheel = 0;
    state.lastTime = time;
    if (state.passRenderer.presented)
        state.hasFrame = true;
    if (!state.overlayDirty && !state.passRenderer.presented)
        return true;
    state.overlayDirty = false;
    auto src = (const uint8_t *)state.passRenderer.readback.mapped;
    if (!state.hasFrame || !src || state.passRenderer.readback.capacity < size_t(w) * h * 4)
        return uiSurfaces[currentSlot].draw(state.overlayW, state.overlayH, state.overlayUI, 0);
    for (unsigned y = 0; y < state.overlayH; y++) {
        const auto row = src + 4 * w * (y * h / state.overlayH);
        auto dst = state.composite + 4 * y * state.overlayW;
        auto ui = state.overlayUI + 4 * y * state.overlayW;
        for (unsigned x = 0; x < state.overlayW; x++, dst += 4, ui += 4) {
            auto pixel = row + 4 * (x * w / state.overlayW);
            if (!ui[3])
                memcpy(dst, pixel, 4);
            else {
                for (unsigned c = 0; c < 3; c++)
                    dst[c] = uint8_t(ui[c] + (pixel[c] * (255 - ui[3]) + 127) / 255);
                dst[3] = 255;
            }
        }
    }
    if (uiSurfaces[currentSlot].draw(state.overlayW, state.overlayH, state.composite, 0))
        state.frames++;
    return true;
}
