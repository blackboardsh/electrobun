#include "../image_codec.h"
#include <cassert>
#include <thread>
#include <string>
#include <iterator>
#ifdef TEST_TRAY
#include "../tray_image.h"
#include <sys/stat.h>
#endif

namespace img = electrobun::images;
using Bytes = std::vector<uint8_t>;
struct Result {
    std::thread::id caller = std::this_thread::get_id();
    uint32_t w = 0, h = 0, calls = 0, status = 0;
    Bytes bytes;
    static uint32_t accept(void* raw, const uint8_t* data, uint32_t n, uint32_t w, uint32_t h) {
        auto& result = *static_cast<Result*>(raw);
        assert(data && n && std::this_thread::get_id() == result.caller);
        ++result.calls;
        result.w = w;
        result.h = h;
        result.bytes.assign(data, data + n);
        return result.status;
    }
};

static Result decode(const Bytes& data, uint32_t edge, uint32_t w, uint32_t h) {
    Result out;
    assert(img::decode(data.data(), data.size(), edge, &out, Result::accept) == 0);
    assert(out.w == w && out.h == h && out.calls == 1 && out.bytes.size() == w * h * 4);
    return out;
}

static void codecs() {
    Bytes pixels(5 * 3 * 4);
    for (size_t i = 0; i < pixels.size(); ++i) pixels[i] = uint8_t(17 * i);
    Result png;
    assert(img::encode(pixels.data(), 5, 3, 2, 0, &png, Result::accept) == 0);
    assert(png.calls == 1 && png.w == 5 && png.h == 3);
    assert(decode(png.bytes, 0, 5, 3).bytes == pixels);
    assert(decode(png.bytes, 64, 5, 3).bytes == pixels);
    decode(png.bytes, 3, 3, 2);
    decode(png.bytes, 1, 1, 1);

    std::fill(pixels.begin(), pixels.end(), 255);
    Result jpeg;
    assert(img::encode(pixels.data(), 5, 3, 3, 100, &jpeg, Result::accept) == 0);
    assert(jpeg.w == 5 && jpeg.h == 3 && jpeg.calls == 1);
    assert(decode(jpeg.bytes, 0, 5, 3).bytes == pixels);
    const uint8_t rotateRight[] = {0xff, 0xe1, 0, 34, 'E','x','i','f',0,0,
        'M','M',0,42,0,0,0,8,0,1,1,18,0,3,0,0,0,1,0,6,0,0,0,0,0,0};
    jpeg.bytes.insert(jpeg.bytes.begin() + 2, std::begin(rotateRight), std::end(rotateRight));
    decode(jpeg.bytes, 0, 3, 5);
    decode(jpeg.bytes, 3, 2, 3);

    Result refused;
    refused.status = 7;
    assert(img::encode(pixels.data(), 5, 3, 2, 0, &refused, Result::accept) == 7);
    assert(img::decode(png.bytes.data(), png.bytes.size(), 0, &refused, Result::accept) == 7);
    assert(refused.calls == 2);

    Bytes limited;
    GError* error = nullptr;
    assert(!img::append("x", img::maxEncoded + 1, &error, &limited));
    assert(error && limited.empty());
    g_error_free(error);
    Result bad;
    assert(img::encode(pixels.data(), 8193, 1, 2, 0, &bad, Result::accept) == 4);
    assert(img::encode(pixels.data(), 8192, 2049, 3, 90, &bad, Result::accept) == 4);
    assert(img::encode(pixels.data(), 5, 3, 3, 0, &bad, Result::accept) == 5);
    assert(img::encode(pixels.data(), 5, 3, 3, 101, &bad, Result::accept) == 5);
    assert(img::decode(png.bytes.data(), img::maxEncoded + 1, 0, &bad, Result::accept) == 4);
    auto reject = [&](const Bytes& data) {
        assert(img::decode(data.data(), data.size(), 1, &bad, Result::accept) == 4);
    };
    // Original dimensions are limited even when the target is one pixel.
    png.bytes[18] = 0x20;
    reject(png.bytes);
    reject({0xff,0xd8,0xff,0xc0,0,8,8,0x20,0,0x20,0,3,0xff,0xd9});
    reject({0xff,0xd8,0xff,0xe1,0xff,0xff,0xff,0xd9});
    reject({'G','I','F','8','9','a'});
    assert(bad.calls == 0);
}

#ifdef TEST_TRAY
static void tray() {
    assert(g_getenv("EB_PRIVATE_TRAY_TEST"));
    gtk_init(nullptr, nullptr);
    // The wrapper supports Ayatana's GTK3 ABI, which deprecated its
    // constructors in favor of a different library in newer versions.
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    auto* indicator = app_indicator_new("test-private-image", "application-default-icon",
                                        APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
    G_GNUC_END_IGNORE_DEPRECATIONS
    assert(indicator);
    auto first = std::string();
    auto second = std::string();
    {
        img::TrayImage active;
        const uint8_t pixel[] = {1, 2, 3, 128};
        {
            img::TrayImage next;
            assert(next.stage(pixel, 1, 1) == 0);
            assert(active.replace(indicator, next));
            first = app_indicator_get_icon(indicator);
        }
        struct stat st{};
        auto* dir = g_path_get_dirname(first.c_str());
        assert(stat(dir, &st) == 0 && (st.st_mode & 0777) == 0700);
        g_free(dir);
        img::Pixbuf stored(gdk_pixbuf_new_from_file(first.c_str(), nullptr));
        assert(stored && !std::memcmp(gdk_pixbuf_read_pixels(stored.get()), pixel, 4));
        {
            img::TrayImage next;
            assert(next.stage(pixel, 8193, 1) == 4);
            assert(!active.replace(indicator, next));
            assert(first == app_indicator_get_icon(indicator));
            assert(next.stage(pixel, 1, 1) == 0);
            assert(active.replace(indicator, next));
            second = app_indicator_get_icon(indicator);
        }
        assert(first != second && !g_file_test(first.c_str(), G_FILE_TEST_EXISTS));
        assert(g_file_test(second.c_str(), G_FILE_TEST_IS_REGULAR));
        // A direct process exit skips all destructors. Cleanup must work
        // without GTK dispatch and include in-flight, not yet installed PNGs.
        img::TrayImage pending;
        assert(pending.stage(pixel, 1, 1) == 0);
        auto* unrelated = g_dir_make_tmp("electrobun-tray-XXXXXX", nullptr);
        assert(unrelated);
        auto* other = g_build_filename(unrelated, "icon.png", nullptr);
        assert(g_file_set_contents(other, "other", -1, nullptr));
        std::thread exitWorker(img::TrayImage::shutdown);
        exitWorker.join();
        img::TrayImage::shutdown();
        assert(!g_file_test(second.c_str(), G_FILE_TEST_EXISTS));
        auto* parent = g_path_get_dirname(second.c_str());
        assert(!g_file_test(parent, G_FILE_TEST_EXISTS));
        g_free(parent);
        assert(g_file_test(other, G_FILE_TEST_IS_REGULAR));
        assert(!g_unlink(other) && !g_rmdir(unrelated));
        g_free(other);
        g_free(unrelated);
        img::TrayImage late;
        assert(late.stage(pixel, 1, 1) != 0);
        auto* temp = g_dir_open(g_get_tmp_dir(), 0, nullptr);
        assert(temp);
        while (const auto* name = g_dir_read_name(temp)) assert(!g_str_has_prefix(name, "electrobun-tray-"));
        g_dir_close(temp);
        g_object_unref(indicator);
    }
    assert(!g_file_test(second.c_str(), G_FILE_TEST_EXISTS));
}
#endif

int main() {
    std::thread worker(codecs);
    worker.join();
#ifdef TEST_TRAY
    tray();
#endif
}
