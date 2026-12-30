#pragma once
#include <stdint.h>
#include <stddef.h>

// Trusted native plugins only. Every callback is synchronous and may run on
// the host render thread under the UI lock. Never reenter JS or Electrobun.
typedef struct { const uint8_t *data; size_t len; } EbuiFamily;
typedef struct {
    float ascent, descent, line_gap, x_height, cap_height;
    float underline_pos, underline_thickness;
} EbuiMetrics;
typedef struct {
    uint32_t id, font;
    float advance, x_offset, y_offset;
    uint32_t cluster; // UTF-8 byte offset
} EbuiGlyph;
typedef struct {
    uint32_t width, height;
    int32_t left, top; // device pixels right of pen, above baseline
    uint32_t channels; // 1 = A8 or 4 = premultiplied BGRA, tightly packed
    const uint8_t *pixels;
} EbuiBitmap;

// Keep the table, context, and code alive until the mount's dispose callback.
// Return stable font/glyph IDs. Shape and bitmap memory belongs to the plugin
// and must remain valid until its next callback. Input memory is borrowed.
typedef struct {
    uint32_t version; // 1
    void *context;
    uint32_t (*resolve)(void *, const EbuiFamily *, size_t, float size, float weight, uint32_t italic);
    void (*metrics)(void *, uint32_t font, EbuiMetrics *);
    size_t (*shape)(void *, uint32_t font, const uint8_t *utf8, size_t len, const EbuiGlyph **out);
    void (*rasterize)(void *, uint32_t font, uint32_t glyph, float scale, float subpixel, EbuiBitmap *);
} EbuiTextRenderer;
