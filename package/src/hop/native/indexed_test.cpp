// Portable CPU and lifetime checks for the native indexed scene.
#include "indexed.h"
#include "scene_input.h"
#include <assert.h>

static unsigned freed;
static void freeGPUResource(unsigned slot) {
    assert(slot > 0 && slot <= maxResources);
    ++freed;
}

int main() {
    (void)forceSoftware();
    assert(thunderInput(0) == 0 && thunderInput(1) == 0);
    sceneInput() = {true, 75, 25, 100, 100, 0, 0, 0, 0, false, false, false};
    assert(!thunderWaitForSceneInput());
    {
        OverlayTick frame(true);
        {
            SceneScope child(1);
            assert(!thunderWaitForSceneInput());
            OverlayTick regular(false);
            assert(!thunderWaitForSceneInput());
        }
        assert(thunderWaitForSceneInput());
        assert(sceneInput().waiting && !inputs[1].waiting);
    }
    assert(!thunderWaitForSceneInput());
    {
        OverlayTick next(true);
        assert(!sceneInput().waiting);
    }
    assert(thunderInput(0) == .5f && thunderInput(1) == .5f);
    assert(sceneKey(nullptr, 123, 0, 1, 0, "", ""));
    assert(sceneKey(nullptr, 0, 0, 1, 0, " ", " "));
    assert(thunderInput(2) == 17);
    assert(sceneKey(nullptr, 0, 0, 0, 0, "", "ArrowLeft"));
    assert(sceneKey(nullptr, 49, 0, 0, 0, "", ""));
    assert(!thunderInput(2));
    assert(!sceneKey(nullptr, 49, 0, 0, 0, "", " "));
    assert(!sceneKey(nullptr, 13, 0, 0, 0, "", "w"));
    assert(sceneKey(nullptr, 13, 0, 1, 0, "", "w"));
    // Modifiers or editor focus may have changed after the owned press.
    assert(sceneKey(nullptr, 13, 8, 0, 0, "", "W"));
    assert(!thunderInput(2));
    // A held control on a running scene is cleared without another wake.
    bool pressed = true;
    double dx = 1, dy = -2;
    sceneInput().secondary = true;
    sceneInput().wheel = 4;
    assert(!releaseSceneControls(pressed, dx, dy));
    assert(!pressed && !dx && !dy && !thunderInput(8) && !thunderInput(9));
    assert(thunderInput(0) == .5f && thunderInput(1) == .5f);

    // The independent scene (as opposed to a sleeping overlay) samples
    // quick taps once, even if the pointer moved before the display tick.
    int primary;
    sceneViews[0] = &primary;
    const char *names[] = {"w", "A", "s", "D", "q", "e", "Shift", "o", "l", "g", "R", "n"};
    const uint32_t codes[] = {13, 0, 1, 2, 12, 14, 56, 31, 37, 5, 15, 45};
    for (unsigned i = 0; i < 12; ++i) {
        assert(sceneKey(&primary, codes[i], 0, 1, 0, "", names[i]));
        assert(sceneKey(&primary, codes[i], 0, 0, 0, "", names[i]));
        assert(thunderInput(2) == float(32u << i));
        sceneInput().clearPresses();
        assert(!thunderInput(2));
    }
    for (unsigned mod = 2; mod <= 8; mod *= 2)
        assert(!sceneKey(&primary, 15, mod, 1, 0, "", "r"));
    assert(!sceneKey(&primary, 48, 0, 1, 0, "", "Tab"));
    assert(sceneKey(&primary, 13, 0, 1, 0, "", "w"));
    assert(sceneKey(&primary, 15, 0, 1, 0, "", "r"));
    assert(sceneKey(&primary, 15, 0, 0, 0, "", "r"));
    // A Shift-click can focus the view without a preceding Shift key event.
    sceneInput().press(25, 75, 1);
    assert(sceneInput().sampleButton(false));
    assert(thunderInput(0) == -.5f && thunderInput(1) == -.5f);
    assert(thunderInput(2) == (32 | 2048 | 32768));
    sceneInput().clearPresses();
    assert(!sceneInput().sampleButton(false));
    assert(thunderInput(0) == .5f && thunderInput(1) == .5f && thunderInput(2) == 32);
    assert(sceneKey(&primary, 13, 0, 1, 1, "", "w"));
    assert(sceneKey(&primary, 13, 8, 0, 0, "", "W"));
    assert(!thunderInput(2));
    // A later keydown cannot change a pending click. A continuing drag
    // observes the live keyboard again on the next frame.
    sceneInput().press(25, 75, 14);
    assert(sceneKey(&primary, 56, 1, 1, 0, "", "Shift"));
    assert(sceneInput().sampleButton(true) && thunderInput(0) == .5f);
    assert(!thunderInput(2));
    sceneInput().clearPresses();
    assert(sceneInput().sampleButton(true) && thunderInput(2) == 2048);
    assert(sceneKey(&primary, 56, 0, 0, 0, "", "Shift"));
    sceneInput().press(25, 75, 1);
    assert(sceneKey(&primary, 15, 0, 1, 0, "", "r"));
    assert(!releaseSceneControls(pressed, dx, dy));
    assert(!sceneInput().sampleButton(false) && !thunderInput(2));
    assert(!sceneKey(&primary, 15, 0, 1, 1, "", "r"));
    sceneViews[0] = nullptr;

    const float vertices[] = {
        -1, -1, .5, 1, 1, 1, 0, 0, 1, 0, 1, 1,  -1, .5, 1, 1, 1, 0, 0, 1, 1, 1,
        1,  1,  .5, 1, 1, 1, 0, 0, 1, 1, 0, -1, 1,  .5, 1, 1, 1, 0, 0, 1, 0, 0,
    };
    const uint32_t elements[] = {0, 1, 2, 0, 2, 3};
    const uint8_t pixels[] = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255};
    SoftwareScene cpu = {};
    int mesh = thunderCreate(vertices, sizeof(vertices), elements, 6, 0, 0);
    int tex = thunderCreate(pixels, sizeof(pixels), nullptr, 0, 2, 2);
    assert(mesh && tex && mesh != tex);
    float draws[3 * 48] = {};
    for (unsigned i = 0; i < 3; ++i) {
        float *d = draws + i * 48;
        d[0] = .5f;
        d[5] = d[10] = d[15] = 1;
        d[12] = i == 1 ? .5f : -.5f;
        d[16] = d[21] = d[26] = 1;
        d[30] = 1;
        d[31] = i == 2 ? .5f : 1;
        d[35] = i == 2;
        d[36] = d[37] = d[38] = 1;
        d[40] = d[41] = d[42] = 1;
        d[44] = float(mesh);
        d[45] = i == 2 ? 0 : float(tex);
        d[14] = i == 2 ? -.1f : 0;
    }
    // Reuse an app-owned mesh across windows, then release just one target.
    int native;
    sceneViews[2] = &native;
    assert(sceneKey(&native, 123, 0, 1, 0, "", "ArrowLeft"));
    assert(thunderInput(2) == 0);
    {
        SceneScope scope(2);
        assert(thunderInput(2) == 1 && thunderInput(0) == 0);
        assert(thunderIndexed(draws, 3, 0xFFFFFF));
        assert(retainedScene().clear[0] == 1);
        retainedScene().close();
    }
    sceneViews[2] = nullptr;
    assert(!sceneKey(&native, 123, 0, 1, 0, "", "ArrowLeft"));
    assert(currentSlot == 0 && thunderInput(2) == 0 && thunderInput(0) == .5f);
    assert(!retainedScene().draws && !retainedScene().clear[0] && !freed);
    thunderBegin();
    {
        FrameScope frame;
        assert(thunderIndexed(draws, 3, 0));
        assert(retainedScene().instances(0) == 2 && retainedScene().instances(2) == 1);
        assert(thunderRelease(tex));
        assert(!thunderRelease(tex));
        assert(thunderRelease(mesh));
        assert(!freed);
        assert(retainedScene().render(cpu, 16, 8));
        // Each half is its own instance. The white overlay must cover
        // every sample on the shared diagonal exactly once.
        for (unsigned y = 0; y < 8; ++y) {
            for (unsigned x = 0; x < 8; ++x) {
                unsigned t = 4 * ((x >= 4) + 2 * (y >= 4));
                for (unsigned k = 0; k < 3; ++k) {
                    unsigned src = pixels[t + k];
                    assert(((cpu.rgba[y * 16 + x] >> (8 * k)) & 255) == (src ? 255 : 128));
                    assert(((cpu.rgba[y * 16 + x + 8] >> (8 * k)) & 255) == src);
                }
            }
        }
    }
    assert(freed == 2 && !RetainedScene::bytes);
    assert(!thunderIndexed(draws, 3, 0));
    draws[44] = .5f;
    assert(!thunderIndexed(draws, 3, 0));
    assert(!thunderIndexed(draws, maxDraws + 1, 0));
    assert(!thunderRelease(-1) && !thunderRelease(0));
    cpu.close();
    retainedScene().close();
}
