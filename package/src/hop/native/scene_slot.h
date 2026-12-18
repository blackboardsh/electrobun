#pragma once
#include <stdint.h>

// UI and scene callbacks execute synchronously on the native event thread.
// Only the slot is ambient, never a pointer into the guest or renderer.
// Scoped selection keeps nested callbacks from switching the submit target.
static constexpr unsigned sceneSlots = 33;
static unsigned currentSlot;
static void *sceneViews[sceneSlots];
struct SceneScope {
    unsigned previous;
    explicit SceneScope(unsigned slot) : previous(currentSlot) { currentSlot = slot; }
    ~SceneScope() { currentSlot = previous; }
    SceneScope(const SceneScope&) = delete;
};
static inline unsigned slotForView(void *view) {
    for (unsigned i = 0; i < sceneSlots; ++i)
        if (sceneViews[i] == view) return i;
    return sceneSlots;
}
