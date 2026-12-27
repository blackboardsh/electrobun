#pragma once

#include <filesystem>

namespace electrobun {

// Resolve on demand. The executable can be moved by the updater.
inline std::filesystem::path linuxProcessExecutable() {
    std::error_code error;
    auto path = std::filesystem::read_symlink("/proc/self/exe", error);
    if (error || !path.is_absolute() || !path.has_filename()) return {};
    return path;
}

} // namespace electrobun
