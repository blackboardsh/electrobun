// Composite the native CPU UI over the most recent programmable scene.
// Retain the scene while paused: edits to controls still need to repaint.
static passgpu::Renderer passRenderer;
static uint8_t *overlayUI, *composite;
static unsigned overlayW, overlayH;
static bool overlayActive, overlayDirty, hasFrame;
extern "C" bool thunderOverlayEnabled();
extern "C" bool thunderPass(int op, int slot, const void *data, int len, float x, float y, float z,
                            float w) {
    if (!overlayActive || !passRenderer.encode(op, slot, data, len, x, y, z, w)) {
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
#ifdef _WIN32
    if (!root.software && passRenderer.init(root.gpu))
        return true;
    fprintf(stderr, "Thunder requires Direct3D 12 and D3D11On12 for programmable passes\n");
#else
    if (passRenderer.init())
        return true;
    fprintf(stderr, "Thunder requires Vulkan 1.1 for programmable passes on this device\n");
#endif
    passRenderer.close();
    passRenderer = {};
    return false;
}
static void overlayClose() {
    passRenderer.close();
    passRenderer = {};
    free(overlayUI);
    free(composite);
    overlayUI = composite = nullptr;
    overlayW = overlayH = 0;
    overlayActive = hasFrame = overlayDirty = false;
}
static bool overlayUpdate(unsigned w, unsigned h, const void *data) {
    if (w > 16384 || h > 16384)
        return false;
    const size_t bytes = size_t(w) * h * 4;
    if (w != overlayW || h != overlayH) {
        free(overlayUI);
        free(composite);
        overlayUI = (uint8_t *)malloc(bytes);
        composite = (uint8_t *)malloc(bytes);
        if (!overlayUI || !composite) {
            overlayW = overlayH = 0;
            return false;
        }
        overlayW = w;
        overlayH = h;
        hasFrame = false;
    }
    memcpy(overlayUI, data, bytes);
    overlayDirty = true;
    return true;
}
extern "C" bool thunderOverlayFrame(double time, double width, double height, double scale) {
    if (!overlayActive) return false;
    if (!overlayW || !overlayH || scale <= 0)
        return true;
    const double ratio = fmin(scale, fmin(2., 2048. / fmax(width, height)));
    const unsigned w = fmax(1, round(width * ratio)), h = fmax(1, round(height * ratio));
    sceneInput.width = width;
    sceneInput.height = height;
    sceneInput.pixelWidth = w;
    sceneInput.pixelHeight = h;
    passRenderer.frame(w, h);
    FrameScope frameScope;
    if (!thunderFrame(fmin(.05, fmax(0., time - lastTime)), width / height, dx, dy, pressed))
        return false;
    dx = dy = 0;
    sceneInput.wheel = 0;
    lastTime = time;
    if (passRenderer.presented)
        hasFrame = true;
    if (!overlayDirty && !passRenderer.presented)
        return true;
    overlayDirty = false;
    auto src = (const uint8_t *)passRenderer.readback.mapped;
    if (!hasFrame || !src || passRenderer.readback.capacity < size_t(w) * h * 4)
        return root.draw(overlayW, overlayH, overlayUI, 0);
    for (unsigned y = 0; y < overlayH; y++) {
        const auto row = src + 4 * w * (y * h / overlayH);
        auto dst = composite + 4 * y * overlayW;
        auto ui = overlayUI + 4 * y * overlayW;
        for (unsigned x = 0; x < overlayW; x++, dst += 4, ui += 4) {
            auto pixel = row + 4 * (x * w / overlayW);
            if (!ui[3])
                memcpy(dst, pixel, 4);
            else {
                for (unsigned c = 0; c < 3; c++)
                    dst[c] = uint8_t(ui[c] + (pixel[c] * (255 - ui[3]) + 127) / 255);
                dst[3] = 255;
            }
        }
    }
    if (root.draw(overlayW, overlayH, composite, 0))
        frames++;
    return true;
}
