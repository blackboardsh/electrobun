#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace electrobun {
namespace ime {

// IMM and AppKit offsets are UTF-16 code units. A split surrogate pair
// cannot be converted to the byte length of a valid UTF-8 prefix.
template <class String>
inline std::size_t cursor(const String& s, std::size_t pos) {
    if (pos >= s.size()) return s.size();
    return pos && (s[pos] & 0xfc00) == 0xdc00 && (s[pos-1] & 0xfc00) == 0xd800 ? pos-1 : pos;
}

// Some IMM providers also queue WM_IME_CHAR or WM_CHAR for a result
// already delivered through GCS_RESULTSTR. Match only the same UTF-16
// units, before a new key, focus change or posted end-of-turn message.
class ResultEcho {
    std::wstring text;
    std::size_t pos = 0;
    std::uintptr_t serial = 0;
public:
    void reset() {
        volatile wchar_t* p = text.empty() ? nullptr : &text[0];
        for (std::size_t i = 0; i < text.size(); ++i) p[i] = 0;
        text.clear();
        pos = 0;
    }
    std::uintptr_t begin(const std::wstring& result) {
        reset();
        text = result;
        return ++serial;
    }
    void expire(std::uintptr_t token) {
        if (token == serial) reset();
    }
    bool consume(wchar_t unit) {
        if (text.empty()) return false;
        const bool match = unit == text[pos];
        if (!match || ++pos == text.size()) reset();
        return match;
    }
};

// XIM may return XLookupBoth for a commit triggered by a named key.
// The printable result belongs to the IME, not the key binding.
inline bool lookupCommit(bool marked, bool noSymbol, bool synthetic, const std::string& text) {
    if (text.empty()) return false;
    if (noSymbol || synthetic) return true;
    if (!marked) return false;
    for (unsigned char c : text) if (c < 0x20 || c == 0x7f) return false;
    return true;
}

} // namespace ime
} // namespace electrobun
