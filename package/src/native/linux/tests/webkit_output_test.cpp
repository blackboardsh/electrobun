#include "../webkit_output.h"
#include <atomic>
#include <cassert>
#include <cstring>
#include <thread>

using Output = electrobun::WebKitOutput;

static const auto ui = std::this_thread::get_id();
static std::atomic_uint deliveries{0};
static uint64_t lastToken;
static uint32_t lastStatus;
static unsigned loads;
static bool rendererGone;

static void done(uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t length) {
    if (!status) {
        assert(std::this_thread::get_id() != ui && bytes && length);
        struct Span { const uint8_t* p; uint32_t n; } span{bytes, length};
        auto* image = cairo_image_surface_create_from_png_stream(
            [](void* data, unsigned char* dst, unsigned int n) -> cairo_status_t {
                auto& src = *static_cast<Span*>(data);
                if (src.n < n) return CAIRO_STATUS_READ_ERROR;
                std::memcpy(dst, src.p, n);
                src.p += n;
                src.n -= n;
                return CAIRO_STATUS_SUCCESS;
            }, &span);
        assert(cairo_surface_status(image) == CAIRO_STATUS_SUCCESS);
        assert(cairo_image_surface_get_width(image) == 240);
        assert(cairo_image_surface_get_height(image) == 160);
        const auto* pixels = cairo_image_surface_get_data(image);
        uint32_t center;
        std::memcpy(&center, pixels + 80 * cairo_image_surface_get_stride(image) + 120 * 4, 4);
        assert((center & 0xffffff) == 0x98231e);
        cairo_surface_destroy(image);
    } else {
        assert(!bytes && !length);
    }
    lastToken = token;
    lastStatus = status;
    ++deliveries;
}

static void loaded(WebKitWebView*, WebKitLoadEvent event, gpointer) {
    if (event == WEBKIT_LOAD_FINISHED) ++loads;
}
template<class F> static void until(F ready) {
    const auto end = g_get_monotonic_time() + 10 * G_USEC_PER_SEC;
    while (!ready()) {
        assert(g_get_monotonic_time() < end);
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(500);
    }
}
static void expect(uint64_t token, uint32_t status) {
    until([&]() { return deliveries.load() >= token; });
    g_printerr("token %lu, status %u\n", (unsigned long)lastToken, lastStatus);
    assert(deliveries.load() == token && lastToken == token && lastStatus == status);
}

// Exercise rejection on a printable, committed document, including requests
// after a successful document check. No job may claim a slot or notify Core.
static void expectUnavailable(Output& output, WebKitWebView* page, uint64_t ticket) {
    const EBPageSettings letter{612, 792, 36, 36, 36, 36};
    constexpr uint32_t unsupported[] = {1, 2, 1 | 4, 2 | 4};
    for (const uint32_t kind : unsupported) {
        assert(output.start(page, kind, nullptr, 9, done, ticket) == 1);
        assert(output.start(page, kind, &letter, 9, done, ticket) == 1);
    }
    assert(output.start(page, 4, &letter, 9, done, ticket) == 1);
    Output::cancel(9);
    assert(deliveries == 0);
}

static void checkRemap(Output& output, WebKitWebView* page, GtkWidget* target, uint64_t ticket) {
    auto* widget = GTK_WIDGET(page);
    gtk_widget_hide(target);
    until([&]() { return !gtk_widget_get_mapped(widget); });
    // Hiding the parent leaves the child's own visible flag set.
    if (target != widget) assert(gtk_widget_get_visible(widget));

    uint32_t flags = Output::capabilities;
    uint64_t current = ticket;
    assert(output.queryCapabilities(page, &flags) == 1 && !flags);
    assert(output.document(page, &current) == 1 && !current);
    assert(output.start(page, 4, nullptr, 9, done) == 1);
    assert(output.start(page, 4, nullptr, 9, done, ticket) == 1);
    Output::cancel(9);
    assert(deliveries == 0);

    gtk_widget_show(target);
    until([&]() { return gtk_widget_get_mapped(widget); });
    assert(output.queryCapabilities(page, &flags) == 0 && flags == 4);
    assert(output.document(page, &current) == 0 && current == ticket);
}

int main(int argc, char** argv) {
    gtk_init(&argc, &argv);
    auto* top = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(top), 240, 160);
    auto* page = WEBKIT_WEB_VIEW(webkit_web_view_new());
    gtk_container_add(GTK_CONTAINER(top), GTK_WIDGET(page));
    gtk_widget_show_all(top);
    Output output;
    output.watch(page);
    g_signal_connect(page, "load-changed", G_CALLBACK(loaded), nullptr);
    static_assert(Output::capabilities == 4);
    // A mapped viewport supports PNG even before its first document is ready.
    until([&]() { return gtk_widget_get_mapped(GTK_WIDGET(page)); });
    uint32_t flags = 0;
    assert(output.queryCapabilities(page, &flags) == 0 && flags == 4);
    EBPageSettings settings{};
    uint64_t first = 42;
    assert(output.document(page, &first) == 8 && first == 0);
    assert(output.start(page, 4, nullptr, 1, done) == 8);
    assert(output.start(page, 4, &settings, 1, done) == 1);
    assert(output.start(page, 2, nullptr, 1, done) == 1);
    assert(output.start(page, 1, nullptr, 1, done) == 1);

    // The document is taller than its visible viewport. Cover it with
    // another native window before capturing, without reading screen pixels.
    webkit_web_view_load_html(page,
        "<style>html{background:#98231e}body{height:2000px}</style>", "https://local.invalid/");
    until([]() { return loads == 1; });
    assert(output.document(page, &first) == 0 && first);
    checkRemap(output, page, GTK_WIDGET(page), first);
    checkRemap(output, page, top, first);

    auto* cover = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(cover), 320, 320);
    gtk_window_move(GTK_WINDOW(cover), 0, 0);
    gtk_widget_show_all(cover);
    gdk_display_sync(gdk_display_get_default());
    assert(output.queryCapabilities(page, &flags) == 0 && flags == 4);
    uint64_t covered = 0;
    assert(output.document(page, &covered) == 0 && covered == first);
    expectUnavailable(output, page, 0);
    expectUnavailable(output, page, first);
    assert(output.start(page, 4, nullptr, 1, done, first) == 0);
    // An unsupported request cannot cancel or replace the pending snapshot.
    expectUnavailable(output, page, first);
    assert(output.start(page, 4, nullptr, 9, done) == 8);
    expect(1, 0);
    assert(output.start(page, 4, nullptr, 2, done) == 0);
    std::thread cancel([] { Output::cancel(2); Output::cancel(2); });
    cancel.join();
    expect(2, 3);

    assert(output.start(page, 4, nullptr, 3, done) == 0);
    webkit_web_view_load_html(page, "<p>different document</p>", "https://local.invalid/");
    expect(3, 3);
    until([]() { return loads == 2; });

    // Same URL, different main document while a Save As panel was open.
    uint64_t replacement = 0;
    assert(output.document(page, &replacement) == 0 && replacement && replacement != first);
    assert(output.start(page, 4, nullptr, 4, done, first) == 3);
    assert(deliveries == 3);
    assert(output.start(page, 4, nullptr, 4, done, replacement) == 0);
    gtk_widget_destroy(top);
    expect(4, 3);
    gtk_widget_destroy(cover);

    // Terminate only the WebProcess owned by this isolated test process.
    // Its old main resource cannot be used even if WebKit still exposes it.
    auto* next = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* other = WEBKIT_WEB_VIEW(webkit_web_view_new());
    gtk_container_add(GTK_CONTAINER(next), GTK_WIDGET(other));
    gtk_widget_show_all(next);
    Output second;
    second.watch(other);
    g_signal_connect(other, "load-changed", G_CALLBACK(loaded), nullptr);
    g_signal_connect(other, "web-process-terminated",
                     G_CALLBACK(+[](WebKitWebView*, WebKitWebProcessTerminationReason, gpointer) {
                         rendererGone = true;
                     }), nullptr);
    webkit_web_view_load_html(other, "<p>second</p>", nullptr);
    until([]() { return loads == 3; });
    uint64_t beforeCrash = 0;
    assert(second.document(other, &beforeCrash) == 0 && beforeCrash);
    assert(second.start(other, 4, nullptr, 5, done, first) == 3);
    webkit_web_view_terminate_web_process(other);
    until([]() { return rendererGone; });
    assert(second.start(other, 4, nullptr, 5, done) == 8);
    uint64_t restored = beforeCrash;
    assert(second.document(other, &restored) == 8 && restored == 0);
    assert(second.start(other, 4, nullptr, 5, done, beforeCrash) == 3);
    webkit_web_view_load_html(other, "<p>restored</p>", nullptr);
    until([]() { return loads == 4; });
    assert(second.start(other, 4, nullptr, 5, done, beforeCrash) == 3);
    assert(second.document(other, &restored) == 0 && restored && restored != beforeCrash);
    assert(second.start(other, 4, nullptr, 5, done, restored) == 0);
    std::thread retire([&]() { second.retire(); });
    retire.join();
    expect(5, 3);
    assert(second.queryCapabilities(other, &flags) == 6 && !flags);
    assert(second.start(other, 4, nullptr, 6, done) == 6);
    assert(second.document(other, &restored) == 6 && restored == 0);
    second.detach(other);
    gtk_widget_destroy(next);
    Output::stop();
    const auto untilTime = g_get_monotonic_time() + 250000;
    until([&]() { return g_get_monotonic_time() >= untilTime; });
    assert(deliveries == 5);
}
