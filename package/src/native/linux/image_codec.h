#pragma once

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

// No GTK main-loop dependencies. Only load the two explicitly supported
// codecs, never auto-detect arbitrary GdkPixbuf modules from caller bytes.
namespace electrobun::images {
using Emit = uint32_t (*)(void*, const uint8_t*, uint32_t, uint32_t, uint32_t);
constexpr uint32_t maxEncoded = 32 * 1024 * 1024, maxEdge = 8192;
inline bool bounded(uint32_t w, uint32_t h) {
    return w && h && w <= maxEdge && h <= maxEdge && w * h <= 16 * 1024 * 1024;
}
struct Unref {
    void operator()(gpointer obj) const { g_object_unref(obj); }
};
using Pixbuf = std::unique_ptr<GdkPixbuf, Unref>;

inline uint32_t be16(const uint8_t* p) { return uint32_t(p[0]) << 8 | p[1]; }
inline uint32_t be32(const uint8_t* p) { return be16(p) << 16 | be16(p + 2); }

// Read dimensions before the first pixel allocation, even for thumbnails.
inline const char* inspect(const uint8_t* bytes, uint32_t n, uint32_t& w, uint32_t& h) {
    if (n >= 45 && !std::memcmp(bytes, "\x89PNG\r\n\x1a\n\0\0\0\rIHDR", 16) &&
        !std::memcmp(bytes + n - 12, "\0\0\0\0IEND", 8)) {
        w = be32(bytes + 16);
        h = be32(bytes + 20);
        return bounded(w, h) ? "png" : nullptr;
    }
    if (n < 4 || be16(bytes) != 0xffd8 || be16(bytes + n - 2) != 0xffd9) return nullptr;
    // JPEG segment lengths include their two length bytes. Never scan
    // embedded EXIF thumbnails or compressed image data for a frame marker.
    for (uint32_t pos = 2; pos < n;) {
        if (bytes[pos++] != 0xff) break;
        while (pos < n && bytes[pos] == 0xff) ++pos;
        if (n - pos < 3) break;
        const auto marker = bytes[pos++];
        if (marker == 0xda || marker == 0xd9) break;
        const auto length = be16(bytes + pos);
        if (length < 2 || length > n - pos) break;
        if (marker >= 0xc0 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc) {
            if (length < 8) break;
            h = be16(bytes + pos + 3);
            w = be16(bytes + pos + 5);
            return bounded(w, h) ? "jpeg" : nullptr;
        }
        pos += length;
    }
    return nullptr;
}

inline uint32_t decode(const uint8_t* bytes, uint32_t n, uint32_t edge, void* ctx, Emit emit) {
    if (!bytes || !n || !emit || edge > maxEdge) return 5;
    if (n > maxEncoded) return 4;
    uint32_t width, height;
    const auto* type = inspect(bytes, n, width, height);
    if (!type) return 4;
    std::unique_ptr<GdkPixbufLoader, Unref> loader(gdk_pixbuf_loader_new_with_type(type, nullptr));
    if (!loader) return 1;
    const auto longest = std::max(width, height);
    if (edge && edge < longest) {
        width = std::max(1u, (width * edge + longest / 2) / longest);
        height = std::max(1u, (height * edge + longest / 2) / longest);
        gdk_pixbuf_loader_set_size(loader.get(), width, height);
    }
    const bool written = gdk_pixbuf_loader_write(loader.get(), bytes, n, nullptr);
    if (!gdk_pixbuf_loader_close(loader.get(), nullptr) || !written) return 4;
    auto* decoded = gdk_pixbuf_loader_get_pixbuf(loader.get());
    if (!decoded || gdk_pixbuf_get_width(decoded) != int(width) ||
        gdk_pixbuf_get_height(decoded) != int(height)) return 4;
    Pixbuf pixels(gdk_pixbuf_apply_embedded_orientation(decoded));
    loader.reset();
    if (!pixels) return 4;
    if (!gdk_pixbuf_get_has_alpha(pixels.get()))
        pixels.reset(gdk_pixbuf_add_alpha(pixels.get(), FALSE, 0, 0, 0));
    if (!pixels || gdk_pixbuf_get_n_channels(pixels.get()) != 4 ||
        gdk_pixbuf_get_bits_per_sample(pixels.get()) != 8) return 4;
    width = gdk_pixbuf_get_width(pixels.get());
    height = gdk_pixbuf_get_height(pixels.get());
    if (!bounded(width, height)) return 4;
    const uint32_t row = width * 4, length = row * height;
    const auto stride = gdk_pixbuf_get_rowstride(pixels.get());
    const auto* data = gdk_pixbuf_read_pixels(pixels.get());
    if (!data || stride < int(row)) return 4;
    if (stride == int(row)) return emit(ctx, data, length, width, height);
    std::unique_ptr<uint8_t, decltype(&g_free)> tight(static_cast<uint8_t*>(g_try_malloc(length)), g_free);
    if (!tight) return 4;
    for (uint32_t y = 0; y < height; ++y) std::memcpy(tight.get() + y * row, data + y * stride, row);
    return emit(ctx, tight.get(), length, width, height);
}

inline gboolean append(const gchar* data, gsize n, GError** error, gpointer raw) {
    auto& bytes = *static_cast<std::vector<uint8_t>*>(raw);
    if (n <= maxEncoded - bytes.size()) {
        try {
            bytes.insert(bytes.end(), data, data + n);
            return TRUE;
        } catch (const std::bad_alloc&) {}
    }
    g_set_error_literal(error, GDK_PIXBUF_ERROR, GDK_PIXBUF_ERROR_INSUFFICIENT_MEMORY,
                        "Image exceeds the output limit");
    return FALSE;
}

inline uint32_t encode(const uint8_t* rgba, uint32_t w, uint32_t h, uint32_t format,
                       uint32_t quality, void* ctx, Emit emit) {
    if (!rgba || !emit || (format != 2 && format != 3) ||
        (format == 2 ? quality != 0 : quality < 1 || quality > 100)) return 5;
    if (!bounded(w, h)) return 4;
    Pixbuf pixels(gdk_pixbuf_new_from_data(rgba, GDK_COLORSPACE_RGB, TRUE, 8, w, h, w * 4,
                                            nullptr, nullptr));
    if (!pixels) return 4;
    std::vector<uint8_t> bytes;
    char q[4];
    std::snprintf(q, sizeof q, "%u", quality);
    const bool ok = format == 2 ?
        gdk_pixbuf_save_to_callback(pixels.get(), append, &bytes, "png", nullptr, nullptr) :
        gdk_pixbuf_save_to_callback(pixels.get(), append, &bytes, "jpeg", nullptr, "quality", q, nullptr);
    if (!ok || bytes.empty()) return 4;
    return emit(ctx, bytes.data(), bytes.size(), w, h);
}
} // namespace electrobun::images
