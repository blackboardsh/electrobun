#include "../view_asset.h"
#include <cassert>

using electrobun::readContainedFile;
using electrobun::viewAssetStream;
namespace fs = std::filesystem;

static std::string readAll(GInputStream* stream) {
    std::string result;
    char chunk[127];
    for (;;) {
        const auto n = g_input_stream_read(stream, chunk, sizeof(chunk), nullptr, nullptr);
        assert(n >= 0);
        if (!n) return result;
        result.append(chunk, static_cast<size_t>(n));
    }
}

int main() {
    // The test runner provides a fresh, private working directory.
    assert(fs::create_directory("views"));
    const std::string payload = std::string("a\0b", 3) + std::string(65536, 'z');
    std::ofstream("views/file", std::ios::binary) << payload;
    std::ofstream("outside") << "outside";
    std::ofstream("views/empty").close();
    fs::create_symlink("../outside", "views/link");
    const auto root = fs::absolute("views");
    std::string data;
    assert(!readContainedFile(root, "../outside", data));
    assert(!readContainedFile(root, "link", data));
    assert(!readContainedFile(root, "missing", data));
    assert(readContainedFile(root, "empty", data) && data.empty());
    auto* empty = viewAssetStream(std::move(data));
    assert(readAll(empty).empty());
    g_object_unref(empty);

    assert(readContainedFile(root, "file", data));
    auto* stream = viewAssetStream(std::move(data));
    fs::remove("views/file");
    data.assign(payload.size(), 'x');
    assert(readAll(stream) == payload);
    g_object_unref(stream);

    // Replacing the registered HTML cannot change a pending stream. Both
    // normal EOF and early cancellation must release its last reference.
    for (bool cancel : {false, true}) {
        auto html = std::make_shared<const std::string>(payload);
        std::weak_ptr<const std::string> old = html;
        stream = viewAssetStream(html);
        html = std::make_shared<const std::string>("replacement");
        assert(!old.expired());
        if (!cancel) assert(readAll(stream) == payload);
        assert(g_input_stream_close(stream, nullptr, nullptr));
        g_object_unref(stream);
        assert(old.expired());
    }
}
