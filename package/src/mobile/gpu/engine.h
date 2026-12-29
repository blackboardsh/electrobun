#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// An app links these callbacks into the same image as its AOT component.
// All calls are on the main thread. Coordinates are local to the safe area,
// in logical points. The application owns its state until ebgpu_destroy.
typedef struct EBGPUHost EBGPUHost;
EBGPUHost *ebgpu_create(void *metalLayer, const char *resourceDirectory);
void ebgpu_destroy(EBGPUHost *host);
void ebgpu_resize(EBGPUHost *host, double width, double height, double scale);
// Milliseconds to the next frame. -1 means idle, -2 means fatal error.
int32_t ebgpu_frame(EBGPUHost *host);
int32_t ebgpu_backend(EBGPUHost *host);
// Read after a committed layout. A changed packet (ui-core/a11y.zig)
// is borrowed until the next read or discard. Zero means unchanged.
size_t ebgpu_accessibility_read(EBGPUHost *host, const uint8_t **packet);
void ebgpu_accessibility_discard(EBGPUHost *host);
enum { EBGPU_AX_PRESS, EBGPU_AX_FOCUS, EBGPU_AX_INCREMENT, EBGPU_AX_DECREMENT };
bool ebgpu_accessibility_action(EBGPUHost *host, uint32_t node, uint8_t action);
bool ebgpu_reduce_motion(EBGPUHost *host, bool reduced);
enum { EBGPU_DOWN, EBGPU_MOVE, EBGPU_UP, EBGPU_CANCEL, EBGPU_SCROLL };
// dx/dy are scroll deltas (positive dy scrolls down). A drag ending in
// CANCEL never activates the target. Send scroll in place of a tap.
void ebgpu_pointer(EBGPUHost *host, int32_t kind, double x, double y, double dx, double dy);
// True only when the default scroller moved, for native momentum.
bool ebgpu_scroll(EBGPUHost *host, double x, double y, double dx, double dy);
bool ebgpu_continue_scroll(EBGPUHost *host, double x, double y, double dx, double dy);
void ebgpu_keyboard_inset(EBGPUHost *host, double points);
bool ebgpu_dragging(EBGPUHost *host);
// Named keys use DOM key values. Text commits carry UTF-8 in text and empty key.
// Modifiers 1=shift, 2=ctrl, 4=alt, 8=meta.
void ebgpu_key(EBGPUHost *host, const char *key, const char *text, uint32_t modifiers);
// 0: none, 1: text, 2: password, 3: email, 4: terminal.
int32_t ebgpu_keyboard(EBGPUHost *host);
// Lowercase HTML keyboard hints, NUL-terminated. These are field metadata,
// never the field value. Returned mode is the same as ebgpu_keyboard.
typedef struct {
    char inputmode[16], enterkeyhint[16], autocomplete[32];
    char autocapitalize[16], autocorrect[8], spellcheck[8];
} EBGPUKeyboardTraits;
int32_t ebgpu_keyboard_traits(EBGPUHost *host, EBGPUKeyboardTraits *traits);
#ifdef __cplusplus
}
#endif
