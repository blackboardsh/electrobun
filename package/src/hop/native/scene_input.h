#pragma once
#include <stdint.h>
#include <string.h>

// The native wrapper supplies top-left logical coordinates and either a
// macOS virtual key or a DOM-style key name on Windows and Linux.
using SceneKey = uint32_t (*)(void *, uint32_t, uint32_t, uint32_t, uint32_t, const char *, const char *);
static constexpr uint32_t sceneShift = 2048;
struct SceneInput {
    bool moved;
    double x, y, width, height;
    uint32_t keys;
    float pixelWidth, pixelHeight, wheel;
    bool secondary, waiting;

    // An independent scene can receive both edges between display ticks.
    // Keep taps separate from held controls until the next guest frame.
    uint32_t pressedKeys = 0, pressShift = 0;
    bool primaryPress = false, usePressPosition = false;
    double pressX = 0, pressY = 0;
    void press(double px, double py, uint32_t mods) {
        primaryPress = true;
        // Shift may already be down when the click gives this view focus.
        pressShift = (mods & 1u) ? sceneShift : 0;
        pressX = px;
        pressY = py;
    }
    uint32_t sampleKeys() const {
        const auto bits = keys | pressedKeys;
        // The first sample belongs to the click, even if Shift changed since.
        return primaryPress ? (bits & ~sceneShift) | pressShift : bits;
    }
    bool sampleButton(bool held) {
        usePressPosition = primaryPress && !held;
        return held || primaryPress;
    }
    void clearPresses() {
        pressedKeys = pressShift = 0;
        primaryPress = usePressPosition = false;
    }
};
#include "scene_slot.h"
static SceneInput inputs[sceneSlots];
static SceneInput &sceneInput() { return inputs[currentSlot]; }

// A release may go to another window. Clear only transient controls, keeping
// the cursor, dimensions and retained scene intact. A sleeping guest needs
// one ordinary input wake to notice a release, not a wake for every blur.
static bool releaseSceneControls(bool &pressed, double &dx, double &dy) {
    auto &input = sceneInput();
    const bool held = input.keys || pressed || input.secondary;
    input.keys = 0;
    input.clearPresses();
    input.secondary = pressed = false;
    input.wheel = 0;
    dx = dy = 0;
    return held && input.waiting;
}

// Only the synchronous programmable frame may yield its own next tick.
// A guest cannot select a slot, and present() may close the pass encoder
// before the guest decides to wait. A missing hint preserves animation.
#define THUNDER_SCENE_WAIT 1
static unsigned activeOverlay = sceneSlots;
struct OverlayTick {
    unsigned previous = activeOverlay;
    explicit OverlayTick(bool overlay) {
        activeOverlay = overlay ? currentSlot : sceneSlots;
        if (activeOverlay < sceneSlots) sceneInput().waiting = false;
    }
    ~OverlayTick() { activeOverlay = previous; }
    OverlayTick(const OverlayTick&) = delete;
};
extern "C" bool thunderWaitForSceneInput() {
    if (currentSlot >= sceneSlots || activeOverlay != currentSlot) return false;
    sceneInput().waiting = true;
    return true;
}

extern "C" float thunderInput(int32_t channel) {
#ifdef _WIN32
    if (channel == 10) return 2; // Packaged HLSL
#elif !defined(__APPLE__)
    if (channel == 10) return 1; // Packaged SPIR-V
#endif
    if (channel == 2) return float(sceneInput().sampleKeys());
    if (channel == 3) return float(sceneInput().width);
    if (channel == 4) return float(sceneInput().height);
    // Channel 5 is served by the shared system appearance observer in gpuInput.
    if (channel == 6) return sceneInput().pixelWidth;
    if (channel == 7) return sceneInput().pixelHeight;
    if (channel == 8) return sceneInput().wheel;
    if (channel == 9) return sceneInput().secondary;
    const auto &input = sceneInput();
    if (!input.moved || input.width <= 0 || input.height <= 0) return 0;
    if (channel == 0) return float(2 * (input.usePressPosition ? input.pressX : input.x) / input.width - 1);
    if (channel == 1) return float(1 - 2 * (input.usePressPosition ? input.pressY : input.y) / input.height);
    return 0;
}

static uint32_t sceneKey(void *view, uint32_t code, uint32_t mods, uint32_t down, uint32_t repeat,
                         const char *, const char *key) {
    SceneScope scope(view ? slotForView(view) : currentSlot);
    if (currentSlot >= sceneSlots || (down && (mods & 14))) return 0;
    if (!key) key = "";
    uint32_t bit;
    if (code == 123 || !strcmp(key, "ArrowLeft")) bit = 1;
    else if (code == 124 || !strcmp(key, "ArrowRight")) bit = 2;
    else if (code == 126 || !strcmp(key, "ArrowUp")) bit = 4;
    else if (code == 125 || !strcmp(key, "ArrowDown")) bit = 8;
    else if (code == 49 || !strcmp(key, " ")) bit = 16;
    else {
        [[maybe_unused]] static const char letters[] = "wasdqe olgrn";
        [[maybe_unused]] static const uint32_t macCodes[] = {13,0,1,2,12,14,56,31,37,5,15,45};
        if (key && !strcmp(key,"Shift")) bit=sceneShift;
        else {
            unsigned i=0;
            for (;i<12;i++) {
#ifdef __APPLE__
                if (macCodes[i]==code || (i==6 && code==60)) break;
#else
                if (key && key[0] && !key[1] && (key[0]|32)==letters[i]) break;
#endif
            }
            if (i==12) return 0;
            bit=32U<<i;
        }
    }
    // A focused editor or modified shortcut may have owned the press.
    // Only consume and wake for releases of keys held by this scene.
    auto &input = sceneInput();
    if (down) {
        if (repeat && !(input.keys & bit)) return 0;
        // Overlay callbacks pass a null view. Their wait-for-input path
        // must observe the live release before deciding to sleep again.
        if (view && !(input.keys & bit)) input.pressedKeys |= bit;
        input.keys |= bit;
    } else {
        if (!(input.keys & bit)) return 0;
        input.keys &= ~bit;
    }
    return 1;
}
