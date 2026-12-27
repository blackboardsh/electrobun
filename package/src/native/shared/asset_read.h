#pragma once

#include <streambuf>
#include <string>

namespace electrobun {

// Consume the same sequence as istreambuf_iterator, including the first EOF.
// Do not seek, trust stat size, or request a full block from a short source:
// the file can change or expose generated data. Using the buffer directly
// also propagates its exceptions instead of converting them to stream flags.
static inline std::string readAssetBytes(std::streambuf& source) {
    using Traits = std::char_traits<char>;
    std::string result;
    char block[8192];
    constexpr std::streamsize capacity = sizeof(block);
    while (!Traits::eq_int_type(source.sgetc(), Traits::eof())) {
        const auto available = source.in_avail();
        if (available > 1) {
            const auto n = source.sgetn(block, available < capacity ? available : capacity);
            if (n > 0) {
                result.append(block, static_cast<std::size_t>(n));
                continue;
            }
        }
        // Unbuffered sources can expose a character without a bulk get area.
        const auto c = source.sbumpc();
        if (Traits::eq_int_type(c, Traits::eof())) break;
        result.push_back(Traits::to_char_type(c));
    }
    return result;
}

} // namespace electrobun
