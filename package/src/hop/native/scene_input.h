#pragma once
#include <stdint.h>
#include <string.h>

// The native wrapper supplies top-left logical coordinates and either a
// macOS virtual key or a DOM-style key name on Windows and Linux.
using SceneKey = uint32_t (*)(void *, uint32_t, uint32_t, uint32_t, uint32_t, const char *, const char *);
struct SceneInput {
    bool moved;
    double x, y, width, height;
    uint32_t keys;
};
static SceneInput sceneInput;

extern "C" float thunderInput(int32_t channel) {
    if (channel == 2) return float(sceneInput.keys);
    if (channel == 3) return float(sceneInput.width);
    if (channel == 4) return float(sceneInput.height);
    if (!sceneInput.moved || sceneInput.width <= 0 || sceneInput.height <= 0) return 0;
    if (channel == 0) return float(2 * sceneInput.x / sceneInput.width - 1);
    if (channel == 1) return float(1 - 2 * sceneInput.y / sceneInput.height);
    return 0;
}

static uint32_t sceneKey(void *, uint32_t code, uint32_t, uint32_t down, uint32_t,
                         const char *, const char *key) {
    uint32_t bit;
    if (code == 123 || !strcmp(key, "ArrowLeft")) bit = 1;
    else if (code == 124 || !strcmp(key, "ArrowRight")) bit = 2;
    else if (code == 126 || !strcmp(key, "ArrowUp")) bit = 4;
    else if (code == 125 || !strcmp(key, "ArrowDown")) bit = 8;
    else if (code == 49 || !strcmp(key, " ")) bit = 16;
    else return 0;
    if (down) sceneInput.keys |= bit;
    else sceneInput.keys &= ~bit;
    return 1;
}
