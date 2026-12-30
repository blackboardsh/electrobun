// Only run through run_clipboard_formats.sh on its private X display.
#include "../clipboard_formats.h"
#include <cassert>
#include <cstdio>

namespace c = electrobun::clipboard_formats;
using Items = std::vector<std::string>;
static constexpr char plain[] = "Café — 東京 🌿";
static constexpr char html[] = "<p>東京 &amp; 🌿</p>";
static const char* files[] = {"/tmp/space #0%+é", "/tmp/東京\nleaf"};

static uint32_t collect(void* ctx, const uint8_t* bytes, uint32_t length) {
    static_cast<Items*>(ctx)->emplace_back(reinterpret_cast<const char*>(bytes), length);
    return 0;
}
static uint32_t refuse(void* ctx, const uint8_t*, uint32_t) {
    ++*static_cast<int*>(ctx);
    return 2;
}

static std::string png() {
    auto* pixels = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 2, 2);
    assert(pixels);
    gdk_pixbuf_fill(pixels, 0x908011ff);
    gchar* data = nullptr;
    gsize length = 0;
    assert(gdk_pixbuf_save_to_buffer(pixels, &data, &length, "png", nullptr, nullptr));
    g_object_unref(pixels);
    std::string encoded(data, length);
    g_free(data);
    return encoded;
}
static void publish() {
    auto image = png();
    auto fallback = std::string(plain);
    auto markup = std::string(html);
    assert(c::write(fallback.c_str(), markup.c_str(), reinterpret_cast<const uint8_t*>(image.data()),
                    image.size(), files, 2) == 0);
    // Source buffers expire before another process requests the selection.
}
static void check(uint32_t format, const Items& expected) {
    Items items;
    assert(c::read(format, &items, collect) == (expected.empty() ? 1u : 0u));
    assert(items == expected);
}
static void checkAll() {
    // Both HTML targets are advertised by publish(), locally and across processes.
    assert(c::availableFormats() == "text,image,files,html");
    check(c::text, {plain});
    check(c::html, {html});
    check(c::png, {png()});
    check(c::files, {files[0], files[1]});
    int calls = 0;
    assert(c::read(c::files, &calls, refuse) == 2 && calls == 1);

    // Interoperability with callers using the standard GTK helpers.
    auto* clipboard = c::selection();
    auto* s = gtk_clipboard_wait_for_text(clipboard);
    assert(s && !std::strcmp(s, plain));
    g_free(s);
    auto* image = gtk_clipboard_wait_for_image(clipboard);
    assert(image && gdk_pixbuf_get_width(image) == 2);
    g_object_unref(image);
    auto** uris = gtk_clipboard_wait_for_uris(clipboard);
    assert(uris && g_strv_length(uris) == 2);
    auto* path = g_filename_from_uri(uris[1], nullptr, nullptr);
    assert(path && !std::strcmp(path, files[1]));
    g_free(path);
    g_strfreev(uris);
}
static void bounds() {
    const char* bad[] = {"/tmp/safe", "relative"};
    std::string huge(c::maxText + 1, 'a');
    assert(c::write(nullptr, html, nullptr, 0, nullptr, 0) == 5);
    assert(c::write(huge.c_str(), nullptr, nullptr, 0, nullptr, 0) == 5);
    assert(c::write(plain, nullptr, nullptr, 0, bad, 2) == 5);
    assert(c::write(plain, nullptr, nullptr, 0, files, 65) == 5);
    assert(c::write("\xff", nullptr, nullptr, 0, nullptr, 0) == 5);
    uint8_t byte = 0;
    assert(c::write(nullptr, nullptr, &byte, c::maxPng + 1, nullptr, 0) == 5);
    Items items;
    assert(c::deliver(c::png, &byte, c::maxPng + 1, &items, collect) == 4);
    assert(c::deliver(c::text, &byte, c::maxText + 1, &items, collect) == 4);
    assert(c::deliver(c::html, &byte, 1, &items, collect) == 4);
    assert(c::emitFiles("file:///tmp/ok\nfile://remote/share\n", &items, collect) == 4);
    assert(c::emitFiles("https://example.com/file\n", &items, collect) == 4);
    assert(c::read(c::files | c::text, &items, collect) == 5);
    assert(items.empty());
}
static void explicitFormatsOnly() {
    struct Requests {
        int total = 0;
        int files = 0;
        static void serve(GtkClipboard*, GtkSelectionData* data, guint bit, gpointer raw) {
            auto& requests = *static_cast<Requests*>(raw);
            ++requests.total;
            if (bit == c::files) ++requests.files;
            const char* bytes = bit == c::text ? "fallback" : bit == c::files ? "file://remote/no" : "\xff";
            gtk_selection_data_set(data, gtk_selection_data_get_target(data), 8,
                                   reinterpret_cast<const guchar*>(bytes), std::strlen(bytes));
        }
    } requests;
    GtkTargetEntry targets[] = {
        {const_cast<char*>("text/plain;charset=utf-8"), 0, c::text},
        {const_cast<char*>("text/html"), 0, c::html},
        {const_cast<char*>("text/uri-list"), 0, c::files},
    };
    uint32_t snapshot[3]{0, 0, 1};
    assert(c::watch(snapshot));
    snapshot[2] = 0;
    for (int attempt = 0; attempt < 2; ++attempt) {
        const auto previous = snapshot[0];
        assert(gtk_clipboard_set_with_data(c::selection(), targets, G_N_ELEMENTS(targets),
                                           Requests::serve, nullptr, &requests));
        const auto until = g_get_monotonic_time() + 2000000;
        while (snapshot[0] == previous && g_get_monotonic_time() < until) {
            g_main_context_iteration(nullptr, FALSE);
            g_usleep(1000);
            assert(c::watch(snapshot));
        }
        assert(snapshot[0] != previous && snapshot[1] == (c::text | c::html | c::files));
        assert(requests.total == 0);
    }
    assert(c::watch(nullptr) && c::watch(nullptr));
    assert(c::availableFormats() == "text,files,html");
    assert(requests.total == 0);
    check(c::text, {"fallback"});
    Items items;
    assert(c::read(c::html, &items, collect) == 4 && items.empty());
    assert(requests.files == 0);
    assert(c::read(c::files, &items, collect) == 4 && items.empty());
    assert(requests.files == 1);
    gtk_clipboard_clear(c::selection());

    // Some owners offer only the UTF-8 alias. Listing it must not fetch markup.
    GtkTargetEntry markup{const_cast<char*>("text/html;charset=utf-8"), 0, c::html};
    assert(gtk_clipboard_set_with_data(c::selection(), &markup, 1, Requests::serve, nullptr, &requests));
    const int before = requests.total;
    assert(c::availableFormats() == "html");
    assert(requests.total == before);
    gtk_clipboard_clear(c::selection());
}
int main(int argc, char** argv) {
    assert(g_getenv("EB_PRIVATE_CLIPBOARD_TEST"));
    gtk_init(&argc, &argv);
    if (argc == 2 && !std::strcmp(argv[1], "serve")) {
        publish();
        gdk_display_sync(gdk_display_get_default());
        assert(g_file_set_contents("ready", "1", 1, nullptr));
        gtk_main();
        return 0;
    }
    bounds();
    checkAll(); // Original foreign selection survived all rejected writes.
    assert(c::write("", nullptr, nullptr, 0, nullptr, 0) == 0);
    assert(c::availableFormats() == "text");
    check(c::text, {""});
    check(c::files, {});
    check(c::html, {});
    check(c::png, {});
    publish();
    checkAll();
    gtk_clipboard_clear(c::selection());
    assert(c::availableFormats().empty());
    check(c::text, {});
    explicitFormatsOnly();
    std::puts("private cross-process and local multi-format clipboard passed");
}
