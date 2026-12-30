#pragma once
#include <cstdint>
#include <string>

namespace electrobun {
using CommitViewMove = uint32_t (*)(const void*);

inline std::string windowAssignment(uint32_t window) {
    return "window.__electrobunWindowId = " + std::to_string(window) + ";";
}

// Preserve the original bootstrap order, token and custom preload.
inline void movePreload(std::string& code, uint32_t from, uint32_t to) {
    const auto before = windowAssignment(from);
    auto pos = code.find(before);
    if (pos != std::string::npos) code.replace(pos, before.size(), windowAssignment(to));
}
}
