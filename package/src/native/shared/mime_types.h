#pragma once

#include <string>
#include <string_view>

namespace electrobun {

// The scheme handlers already removed URL queries and fragments before
// decoding. A literal '?' or '#' can now be part of the file name.
inline const char* mimeTypeForPath(std::string_view path) {
    constexpr auto unknown = "application/octet-stream";
    const auto dot = path.rfind('.');
    if (dot == std::string_view::npos) return unknown;
    const auto suffix = path.substr(dot + 1);
    // Exact suffix matching also rejects dots in parent directories, since
    // neither slash nor backslash occurs in any supported extension.
    struct Entry {
        std::string_view extension;
        const char* type;
    };
    static constexpr Entry types[] = {
        {"html", "text/html"},
        {"htm", "text/html"},
        {"js", "text/javascript"},
        {"mjs", "text/javascript"},
        {"cjs", "text/javascript"},
        {"ts", "text/typescript"},
        {"mts", "text/typescript"},
        {"cts", "text/typescript"},
        {"jsx", "text/jsx"},
        {"tsx", "text/tsx"},
        {"css", "text/css"},
        {"json", "application/json"},
        {"xml", "application/xml"},
        {"md", "text/markdown"},
        {"txt", "text/plain"},
        {"toml", "application/toml"},
        {"yaml", "application/x-yaml"},
        {"yml", "application/x-yaml"},
        {"png", "image/png"},
        {"jpg", "image/jpeg"},
        {"jpeg", "image/jpeg"},
        {"gif", "image/gif"},
        {"webp", "image/webp"},
        {"svg", "image/svg+xml"},
        {"ico", "image/x-icon"},
        {"avif", "image/avif"},
        {"woff", "font/woff"},
        {"woff2", "font/woff2"},
        {"ttf", "font/ttf"},
        {"otf", "font/otf"},
        {"mp3", "audio/mpeg"},
        {"mp4", "video/mp4"},
        {"webm", "video/webm"},
        {"ogg", "audio/ogg"},
        {"wav", "audio/wav"},
        {"pdf", "application/pdf"},
        {"wasm", "application/wasm"},
        {"zip", "application/zip"},
        {"gz", "application/gzip"},
    };

    // Fold ASCII only, independently of the process locale.
    for (const auto& entry : types) {
        if (suffix.size() != entry.extension.size()) continue;
        size_t i = 0;
        for (; i < suffix.size(); ++i) {
            char c = suffix[i];
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            if (c != entry.extension[i]) break;
        }
        if (i == suffix.size()) return entry.type;
    }
    return unknown;
}

// For callers passing a raw URL instead of a normalized file path.
inline std::string getMimeTypeFromUrl(const std::string& url) {
    return mimeTypeForPath(std::string_view(url).substr(0, url.find_first_of("?#")));
}

} // namespace electrobun
