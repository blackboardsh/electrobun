#pragma once

#include "../shared/windows_utf.h"
#include <shlobj.h>
#include <charconv>
#include <cstdint>
#include <cstdio>
#include <cstring>

namespace electrobun::clipboard {

using Emit = uint32_t (*)(void*, const uint8_t*, uint32_t);

constexpr size_t textLimit = 4 << 20, pngLimit = 32 << 20;
constexpr size_t pathLimit = 128 << 10, filesLimit = 1 << 20;
constexpr uint32_t fileLimit = 64;

struct Block {
    UINT format = 0;
    HGLOBAL memory = nullptr;
    Block() = default;
    Block(const Block&) = delete;
    Block& operator=(const Block&) = delete;
    ~Block() { if (memory) GlobalFree(memory); }

    bool stage(UINT type, const void* bytes, size_t size) {
        format = type;
        if (!format) return false;
        memory = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, size);
        if (!memory) return false;
        void* dest = GlobalLock(memory);
        if (!dest) return false;
        std::memcpy(dest, bytes, size);
        GlobalUnlock(memory);
        return true;
    }
};

struct Close { ~Close() { CloseClipboard(); } };

// CF_HTML offsets count bytes in the entire UTF-8 payload, including CRLFs.
inline std::string encodeHtml(std::string_view fragment) {
    constexpr std::string_view prefix = "<html><body><!--StartFragment-->";
    constexpr std::string_view suffix = "<!--EndFragment--></body></html>";
    constexpr char layout[] = "Version:1.0\r\nStartHTML:%010u\r\nEndHTML:%010u\r\n"
                              "StartFragment:%010u\r\nEndFragment:%010u\r\n";
    char header[128];
    const unsigned start = std::snprintf(header, sizeof(header), layout, 0u, 0u, 0u, 0u);
    const unsigned first = start + static_cast<unsigned>(prefix.size());
    const unsigned last = first + static_cast<unsigned>(fragment.size());
    const unsigned end = last + static_cast<unsigned>(suffix.size());
    std::snprintf(header, sizeof(header), layout, start, end, first, last);
    std::string result;
    result.reserve(end);
    return result.append(header).append(prefix).append(fragment).append(suffix);
}

inline bool decodeHtml(std::string_view data, std::string_view& fragment) {
    auto header = data.substr(0, 4096);
    header = header.substr(0, header.find('<'));
    size_t headerEnd = 0;
    const auto offset = [header, &headerEnd](std::string_view name, size_t& result, bool optional) {
        const auto pos = header.find(name);
        if (pos == header.npos) return optional;
        if (pos && header[pos - 1] != '\r' && header[pos - 1] != '\n') return false;
        auto field = header.substr(pos + name.size());
        const auto eol = field.find_first_of("\r\n");
        if (eol == field.npos) return false;
        size_t next = pos + name.size() + eol + 1;
        if (next < header.size() && header[next - 1] == '\r' && header[next] == '\n') ++next;
        if (next > headerEnd) headerEnd = next;
        field = field.substr(0, eol);
        while (!field.empty() && field.front() == ' ') field.remove_prefix(1);
        if (field.empty()) return false;
        if (optional && field == "-1") return true;
        auto parsed = std::from_chars(field.data(), field.data() + field.size(), result);
        return parsed.ec == std::errc() && parsed.ptr == field.data() + field.size();
    };
    size_t start = std::string_view::npos, end = data.size(), first = 0, last = 0;
    if (!offset("StartHTML:", start, true) || !offset("EndHTML:", end, true) ||
        !offset("StartFragment:", first, false) || !offset("EndFragment:", last, false) ||
        (start != header.npos && (start < headerEnd || start > first)) ||
        first < headerEnd || first > last || last > end || end > data.size() ||
        last - first > textLimit) return false;
    fragment = data.substr(first, last - first);
    return fragment.find('\0') == fragment.npos;
}

// GlobalSize can exceed the requested byte count. Walk chunk boundaries so
// Core receives exactly one encoded image and can validate it without decoding.
inline size_t pngLength(const uint8_t* data, size_t size) {
    if (size < 8 || std::memcmp(data, "\x89PNG\r\n\x1a\n", 8)) return 0;
    size_t pos = 8;
    while (size - pos >= 12) {
        const auto* p = data + pos;
        const uint32_t n = uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 |
                           uint32_t(p[2]) << 8 | p[3];
        if (n > size - pos - 12) return 0;
        pos += n + 12;
        if (!std::memcmp(p + 4, "IEND", 4)) return n == 0 ? pos : 0;
    }
    return 0;
}

inline uint32_t write(HWND owner, const char* text, const char* html, const uint8_t* png,
                      uint32_t length, const char* const* files, uint32_t count) try {
    if ((!text && !png && !files) || (html && !text) || (!!png != !!length) ||
        (!!files != !!count) || count > fileLimit || length > pngLimit) return 5;
    Block blocks[4];
    if (text) {
        std::wstring wide;
        if (strnlen(text, textLimit + 1) > textLimit || !utf8ToWide(text, wide)) return 5;
        if (!blocks[0].stage(CF_UNICODETEXT, wide.c_str(), (wide.size() + 1) * sizeof(wchar_t))) return 4;
    }
    if (html) {
        if (strnlen(html, textLimit + 1) > textLimit) return 5;
        const auto encoded = encodeHtml(html);
        if (!blocks[1].stage(RegisterClipboardFormatW(L"HTML Format"), encoded.c_str(), encoded.size() + 1)) return 4;
    }
    if (png && !blocks[2].stage(RegisterClipboardFormatW(L"PNG"), png, length)) return 4;
    if (files) {
        DROPFILES header{};
        header.pFiles = sizeof(header);
        header.fWide = TRUE;
        std::wstring list(sizeof(header) / sizeof(wchar_t), L'\0');
        std::memcpy(list.data(), &header, sizeof(header));
        size_t total = 0;
        for (uint32_t i = 0; i < count; ++i) {
            if (!files[i] || !files[i][0]) return 5;
            const auto n = strnlen(files[i], pathLimit + 1);
            std::wstring path;
            if (n > pathLimit || (total += n) > filesLimit || !utf8ToWide(files[i], path)) return 5;
            list.append(path).push_back(L'\0');
        }
        if (!blocks[3].stage(CF_HDROP, list.c_str(), (list.size() + 1) * sizeof(wchar_t))) return 4;
    }

    // Core already checked UTF-8, absolute paths and the PNG structure.
    // Open once, after all allocations, so readers cannot see partial data.
    if (!owner) return 1;
    if (!OpenClipboard(owner)) return 8;
    Close close;
    if (!EmptyClipboard()) return 4;
    for (auto& block : blocks) {
        if (!block.memory) continue;
        if (!SetClipboardData(block.format, block.memory)) {
            EmptyClipboard(); // Do not publish just a subset.
            return 4;
        }
        block.memory = nullptr; // Windows owns it.
    }
    return 0;
} catch (...) { return 4; }

inline uint32_t emitWide(const wchar_t* data, size_t units, bool files, void* context, Emit emit) {
    size_t total = 0;
    for (uint32_t i = 0; i < fileLimit; ++i) {
        const auto* end = std::wmemchr(data, L'\0', units);
        if (!end || (files && end == data)) return 4;
        const auto length = static_cast<size_t>(end - data);
        const auto limit = files ? pathLimit : textLimit;
        std::string utf8;
        if (length > limit || !wideToUtf8({data, length}, utf8) || utf8.size() > limit ||
            (files && (total += utf8.size()) > filesLimit)) return 4;
        const auto status = emit(context, reinterpret_cast<const uint8_t*>(utf8.data()),
                                 static_cast<uint32_t>(utf8.size()));
        if (!files || status) return status;
        data = end + 1;
        units -= length + 1;
        if (!units) return 4;
        if (!*data) return 0;
    }
    return 4;
}

inline uint32_t read(HWND owner, uint32_t format, void* context, Emit emit) try {
    if (!emit) return 5;
    UINT type;
    size_t maxBytes;
    switch (format) {
        case 1: type = CF_UNICODETEXT; maxBytes = textLimit * 2 + 2; break;
        case 2: type = RegisterClipboardFormatW(L"HTML Format"); maxBytes = textLimit + 4096; break;
        case 4: type = RegisterClipboardFormatW(L"PNG"); maxBytes = pngLimit; break;
        case 8: type = CF_HDROP; maxBytes = sizeof(DROPFILES) + (filesLimit + fileLimit + 1) * 2; break;
        default: return 5;
    }
    if (!type || !owner) return 1;
    if (!OpenClipboard(owner)) return 8;
    Close close;
    if (!IsClipboardFormatAvailable(type)) return 1;
    HGLOBAL handle = GetClipboardData(type);
    if (!handle) return 4;
    const size_t size = GlobalSize(handle);
    if (!size || size > maxBytes + 4096) return 4; // Allow allocator rounding.
    auto* data = static_cast<const uint8_t*>(GlobalLock(handle));
    if (!data) return 4;
    struct Unlock { HGLOBAL h; ~Unlock() { GlobalUnlock(h); } } unlock{handle};
    if (format == 2) {
        std::string_view fragment;
        if (!decodeHtml({reinterpret_cast<const char*>(data), size}, fragment)) return 4;
        return emit(context, reinterpret_cast<const uint8_t*>(fragment.data()), static_cast<uint32_t>(fragment.size()));
    }
    if (format == 4) {
        const size_t n = pngLength(data, size);
        if (!n || n > pngLimit) return 4;
        return emit(context, data, static_cast<uint32_t>(n));
    }
    size_t offset = 0;
    if (format == 8) {
        if (size < sizeof(DROPFILES)) return 4;
        const auto* drop = reinterpret_cast<const DROPFILES*>(data);
        offset = drop->pFiles;
        if (offset < sizeof(DROPFILES) || offset >= size) return 4;
        if (!drop->fWide) return 1; // ANSI paths lack a reliable source code page.
        if (offset % sizeof(wchar_t)) return 4;
    }
    return emitWide(reinterpret_cast<const wchar_t*>(data + offset), (size - offset) / sizeof(wchar_t),
                    format == 8, context, emit);
} catch (...) { return 4; }

} // namespace electrobun::clipboard
