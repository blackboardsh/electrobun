#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string_view>

namespace electrobun::cef_output_bytes {

enum class Format { png, pdf };

namespace detail {
// Count base64 symbols without '=' padding. At either byte limit, a
// differently padded quartet of the same length can decode to extra bytes.
constexpr size_t maxSymbols(Format format) {
    const size_t bytes = format == Format::png ? 32u << 20 :
                         format == Format::pdf ? 64u << 20 : 0;
    return (bytes * 4 + 2) / 3;
}
} // namespace detail

// Bound the borrowed JSON response before copying it. Allow padding and
// a small envelope, then decode in that same allocation on the file worker.
constexpr size_t maxReply(Format format) {
    const size_t symbols = detail::maxSymbols(format);
    return symbols ? ((symbols + 3) / 4) * 4 + 128 : 0;
}

inline bool bounded(uint32_t width, uint32_t height) {
    return width && height && width <= 16384 && height <= 16384 &&
           uint64_t(width) * height <= 64u * 1024 * 1024;
}

// The renderer returns exactly one field containing unescaped base64.
// Reject other shapes. Going through a generic JSON dictionary and a UTF-16
// CefString here would multiply memory use for large images and documents.
inline uint32_t decode(uint8_t* reply, size_t size, Format format) {
    if (!reply || !size || size > maxReply(format)) return 0;
    std::string_view json(reinterpret_cast<const char*>(reply), size);
    auto consume = [&](std::string_view literal) {
        const auto first = json.find_first_not_of(" \r\t\n");
        if (first == json.npos || json.substr(first, literal.size()) != literal) return false;
        json.remove_prefix(first + literal.size());
        return true;
    };
    if (!consume("{") || !consume("\"data\"") || !consume(":") || !consume("\"")) return 0;
    const auto end = json.find('"');
    if (!end || end == json.npos || end % 4) return 0;
    const auto data = json.substr(0, end);
    json.remove_prefix(end + 1);
    if (!consume("}") || json.find_first_not_of(" \r\t\n") != json.npos) return 0;

    size_t n = end;
    if (data[n - 1] == '=') --n;
    if (data[n - 1] == '=') --n;
    if (n > detail::maxSymbols(format)) return 0;
    uint32_t bits = 0, used = 0, written = 0;
    for (size_t i = 0; i < n; ++i) {
        const unsigned c = static_cast<unsigned char>(data[i]);
        const unsigned value = c >= 'A' && c <= 'Z' ? c - 'A' :
                               c >= 'a' && c <= 'z' ? c - 'a' + 26 :
                               c >= '0' && c <= '9' ? c - '0' + 52 :
                               c == '+' ? 62 : c == '/' ? 63 : 64;
        if (value == 64) return 0;
        bits = (bits << 6) | value;
        used += 6;
        if (used >= 8) {
            used -= 8;
            reply[written++] = static_cast<uint8_t>(bits >> used);
        }
    }
    if (bits & ((1u << used) - 1)) return 0;
    if (format == Format::pdf) {
        // Match Core's PDF envelope check. Preserve every byte, including
        // binary data and any whitespace after the last end-of-file marker.
        const std::string_view pdf(reinterpret_cast<const char*>(reply), written);
        if (pdf.substr(0, 5) != "%PDF-") return 0;
        const auto length = pdf.find_last_not_of(" \r\n\t") + 1;
        return length >= 10 && pdf.substr(length - 5, 5) == "%%EOF" ? written : 0;
    }
    constexpr uint8_t header[] = {137,80,78,71,13,10,26,10, 0,0,0,13, 'I','H','D','R'};
    if (written < 33 || std::memcmp(reply, header, sizeof(header))) return 0;
    auto dimension = [](const uint8_t* p) {
        return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | p[3];
    };
    // Core checks all chunks and CRCs before publishing.
    return bounded(dimension(reply + 16), dimension(reply + 20)) ? written : 0;
}
} // namespace electrobun::cef_output_bytes
