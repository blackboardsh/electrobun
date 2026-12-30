#pragma once

#include <gtk/gtk.h>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

// Trusted host clipboard only. GTK owns a single immutable snapshot and
// serves each named target lazily, including to other processes.
namespace electrobun::clipboard_formats {
using Emit = uint32_t (*)(void*, const uint8_t*, uint32_t);
constexpr uint32_t text = 1, html = 2, png = 4, files = 8;
constexpr size_t maxText = 4u << 20, maxPng = 32u << 20;
constexpr size_t maxFiles = 64, maxPath = 128u << 10, maxPaths = 1u << 20;
constexpr size_t maxUris = 3 * maxPaths + 32 * maxFiles;

struct Format { const char* mime; uint32_t bit; };
inline constexpr Format formats[] = {
    {"UTF8_STRING", text}, {"text/plain;charset=utf-8", text}, {"text/plain", text},
    {"text/html", html}, {"text/html;charset=utf-8", html},
    {"image/png", png}, {"text/uri-list", files},
};

inline bool valid(const char* value, size_t limit) {
    if (!value) return false;
    const auto length = strnlen(value, limit + 1);
    return length <= limit && g_utf8_validate(value, length, nullptr);
}

struct Payload {
    std::string plain, fragment, image, uris;

    static void provide(GtkClipboard*, GtkSelectionData* data, guint bit, gpointer raw) {
        const auto& payload = *static_cast<Payload*>(raw);
        const auto& value = bit == text ? payload.plain : bit == html ? payload.fragment :
                            bit == png ? payload.image : payload.uris;
        gtk_selection_data_set(data, gtk_selection_data_get_target(data), 8,
            reinterpret_cast<const guchar*>(value.data()), static_cast<gint>(value.size()));
    }

    static void clear(GtkClipboard*, gpointer raw) { delete static_cast<Payload*>(raw); }
};

inline GtkClipboard* selection() {
    auto* display = gdk_display_get_default();
    return display ? gtk_clipboard_get_for_display(display, GDK_SELECTION_CLIPBOARD) : nullptr;
}

// Query only the offered targets, once. Keep GTK's legacy text/image/URI
// detection and report either HTML target accepted by read() as one format.
inline uint32_t availableMask() {
    auto* clipboard = selection();
    if (!clipboard) return {};
    // A cached target list can still describe the previous owner directly
    // after clear. Request TARGETS from the selection itself, without
    // asking the provider for any of its text, image or file contents.
    std::unique_ptr<GtkSelectionData, decltype(&gtk_selection_data_free)> offered(
        gtk_clipboard_wait_for_contents(clipboard, gdk_atom_intern_static_string("TARGETS")),
        gtk_selection_data_free);
    g_autofree GdkAtom* targets = nullptr;
    gint count = 0;
    if (!offered || !gtk_selection_data_get_targets(offered.get(), &targets, &count) || count <= 0)
        return {};

    uint32_t result = 0;
    if (gtk_targets_include_text(targets, count)) result |= text;
    if (gtk_targets_include_image(targets, count, FALSE)) result |= png;
    if (gtk_targets_include_uri(targets, count)) result |= files;
    for (auto format : formats) {
        if (format.bit != html) continue;
        const auto atom = gdk_atom_intern_static_string(format.mime);
        if (std::find(targets, targets + count, atom) != targets + count) {
            result |= html;
            break;
        }
    }
    return result;
}

inline std::string availableFormats() {
    const auto mask = availableMask();
    std::string result;
    auto append = [&](const char* name) {
        if (!result.empty()) result += ',';
        result += name;
    };
    if (mask & text) append("text");
    if (mask & png) append("image");
    if (mask & files) append("files");
    if (mask & html) append("html");
    return result;
}

// Called on GTK's UI thread. snapshot = [sequence, format mask, baseline].
inline bool watch(uint32_t* snapshot) {
    static gulong listener = 0;
    static uint32_t sequence = 0;
    auto* clipboard = selection();
    if (!clipboard) return false;
    if (!snapshot) {
        if (listener) g_signal_handler_disconnect(clipboard, listener);
        listener = 0;
        return true;
    }
    if (!listener) {
        listener = g_signal_connect(clipboard, "owner-change", G_CALLBACK(+[](
            GtkClipboard*, GdkEventOwnerChange*, gpointer) { ++sequence; }), nullptr);
        if (!listener) return false;
    }
    const auto current = sequence;
    if (!snapshot[2] && snapshot[0] != current) snapshot[1] = availableMask();
    snapshot[0] = current;
    return true;
}

// Core validates PNG structure and dimensions on both sides. Preserve the
// encoded data without expanding it to a pixbuf or re-encoding it.
inline uint32_t write(const char* plain, const char* fragment, const uint8_t* image,
                      uint32_t length, const char* const* paths, uint32_t count) {
    if ((!plain && !image && !paths) || (fragment && !plain) ||
        (plain && !valid(plain, maxText)) || (fragment && !valid(fragment, maxText)) ||
        (!!image != !!length) || length > maxPng || (!!paths != !!count) || count > maxFiles) return 5;
    auto* clipboard = selection();
    if (!clipboard) return 1;
    auto payload = std::make_unique<Payload>();
    if (plain) payload->plain = plain;
    if (fragment) payload->fragment = fragment;
    if (image) payload->image.assign(reinterpret_cast<const char*>(image), length);
    size_t total = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const char* path = paths[i];
        if (!valid(path, maxPath) || path[0] != '/' || (total += std::strlen(path)) > maxPaths) return 5;
        std::unique_ptr<gchar, decltype(&g_free)> uri(g_filename_to_uri(path, nullptr, nullptr), g_free);
        if (!uri) return 5;
        payload->uris += uri.get();
        payload->uris += "\r\n";
    }

    const uint32_t offered = (plain ? text : 0) | (fragment ? html : 0) |
                             (image ? png : 0) | (paths ? files : 0);
    GtkTargetEntry targets[G_N_ELEMENTS(formats)];
    guint n = 0;
    for (auto format : formats) {
        if (format.bit & offered)
            targets[n++] = {const_cast<gchar*>(format.mime), 0, format.bit};
    }
    if (!gtk_clipboard_set_with_data(clipboard, targets, n, Payload::provide, Payload::clear,
                                     payload.get())) return 4;
    payload.release();
    return 0;
}

inline uint32_t emitFiles(std::string_view list, void* ctx, Emit emit) {
    if (list.size() > maxUris || list.find('\0') != std::string_view::npos) return 4;
    std::vector<std::string> staged;
    size_t total = 0;
    while (!list.empty()) {
        const auto end = list.find('\n');
        auto line = list.substr(0, end);
        list.remove_prefix(end == list.npos ? list.size() : end + 1);
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        if (line.empty() || line.front() == '#') continue;
        if (staged.size() == maxFiles || line.size() > 3 * maxPath + 32) return 4;
        char* host = nullptr;
        std::unique_ptr<gchar, decltype(&g_free)> path(
            g_filename_from_uri(std::string(line).c_str(), &host, nullptr), g_free);
        const bool local = !host || !*host || !g_ascii_strcasecmp(host, "localhost");
        g_free(host);
        if (!local || !valid(path.get(), maxPath) || *path.get() != '/' ||
            (total += std::strlen(path.get())) > maxPaths) return 4;
        staged.emplace_back(path.get());
    }
    if (staged.empty()) return 1;
    for (const auto& path : staged) {
        if (auto status = emit(ctx, reinterpret_cast<const uint8_t*>(path.data()), path.size())) return status;
    }
    return 0;
}

inline uint32_t deliver(uint32_t bit, const uint8_t* data, size_t n, void* ctx, Emit emit) {
    if (!data && n) return 4;
    if (bit == png) return !n || n > maxPng ? 4 : emit(ctx, data, n);
    const auto* raw = data ? reinterpret_cast<const char*>(data) : "";
    if (bit == files) return emitFiles({raw, n}, ctx, emit);
    if (n > maxText || !g_utf8_validate(raw, n, nullptr)) return 4;
    return emit(ctx, reinterpret_cast<const uint8_t*>(raw), n);
}

inline uint32_t read(uint32_t bit, void* ctx, Emit emit) {
    if (!emit || (bit != text && bit != html && bit != png && bit != files)) return 5;
    auto* clipboard = selection();
    if (!clipboard) return 1;
    // GTK may dispatch nested events while waiting on a foreign owner.
    static thread_local bool reading = false;
    if (reading) return 8;
    struct Guard {
        Guard() { reading = true; }
        ~Guard() { reading = false; }
    } guard;
    for (auto format : formats) {
        if (format.bit != bit) continue;
        const auto atom = gdk_atom_intern_static_string(format.mime);
        std::unique_ptr<GtkSelectionData, decltype(&gtk_selection_data_free)> data(
            gtk_clipboard_wait_for_contents(clipboard, atom), gtk_selection_data_free);
        if (!data) continue;
        const int length = gtk_selection_data_get_length(data.get());
        if (length < 0 || gtk_selection_data_get_format(data.get()) != 8) return 4;
        return deliver(bit, gtk_selection_data_get_data(data.get()), length, ctx, emit);
    }
    return 1;
}
} // namespace electrobun::clipboard_formats
