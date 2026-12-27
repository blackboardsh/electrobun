#pragma once

#include "../shared/asset_read.h"
#include "../shared/webview_html.h"
#include <gio/gio.h>
#include <filesystem>
#include <fstream>
#include <utility>

namespace electrobun {

static bool readContainedFile(const std::filesystem::path& rootPath,
                              const std::string& relative,
                              std::string& data) {
    if (relative.empty()) return false;
    std::error_code ec;
    const auto root = std::filesystem::weakly_canonical(rootPath, ec);
    if (ec) return false;
    const auto target = std::filesystem::weakly_canonical(root / relative, ec);
    if (ec) return false;
    auto rootIt = root.begin(), targetIt = target.begin();
    for (; rootIt != root.end(); ++rootIt, ++targetIt) {
        if (targetIt == target.end() || *rootIt != *targetIt) return false;
    }
    if (!std::filesystem::is_regular_file(target, ec) || ec) return false;
    std::ifstream stream(target, std::ios::binary);
    if (!stream) return false;
    data = electrobun::readAssetBytes(*stream.rdbuf());
    return true;
}

// GMemoryInputStream retains GBytes through its last reader. Give it
// ownership of the original string or immutable HTML snapshot, never a
// request-local pointer or an archive buffer with a foreign deallocator.
template <typename Owner>
static GInputStream* retainedAssetStream(Owner* owner, const std::string& bytes) {
    GBytes* blob = g_bytes_new_with_free_func(bytes.data(), bytes.size(),
        [](gpointer p) { delete static_cast<Owner*>(p); }, owner);
    GInputStream* stream = g_memory_input_stream_new_from_bytes(blob);
    g_bytes_unref(blob);
    return stream;
}

static GInputStream* viewAssetStream(std::string data) {
    auto* owner = new std::string(std::move(data));
    return retainedAssetStream(owner, *owner);
}

static GInputStream* viewAssetStream(WebviewHTML::Snapshot html) {
    auto* owner = new WebviewHTML::Snapshot(std::move(html));
    return retainedAssetStream(owner, **owner);
}

} // namespace electrobun
