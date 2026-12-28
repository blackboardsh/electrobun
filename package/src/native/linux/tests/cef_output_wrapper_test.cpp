// Exercise the staged native ABI without loading the SDK or subscribing to
// view events. Both renderer callbacks and worker-side cancellation are real.
#include "../../shared/callbacks.h"
#include "../../shared/cef_output_pdf_fixture.h"
#include "../../shared/webview_output.h"
#include "cef_output_fixture.h"
#include <glib.h>
#include <cstdlib>
#include <unistd.h>

using namespace electrobun;
struct AbstractView;
void waitForGTKInit();
extern "C" {
void startEventLoop(const char*, const char*, const char*);
void stopEventLoop();
void* createWindowWithFrameAndStyleFromWorker(uint32_t, double, double, double, double,
    uint32_t, const char*, bool, double, double, WindowCloseHandler, WindowMoveHandler,
    WindowResizeHandler, WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
void showWindow(void*, bool);
void hideWindow(void*);
void closeWindow(void*);
AbstractView* initWebview(uint32_t, void*, const char*, const char*, double, double, double, double,
    bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
    HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
void webviewReload(AbstractView*);
void webviewRemove(AbstractView*);
void setWebviewNavigationRules(AbstractView*, const char*);
void loadURLInWebView(AbstractView*, const char*);
uint32_t electrobunNativeWebviewOutputCapabilities(uint32_t, uint32_t*);
uint32_t electrobunNativeGetWebviewOutputDocument(uint32_t, uint64_t*);
uint32_t electrobunNativeStartWebviewOutput(uint32_t, uint32_t, const EBPageSettings*,
                                           uint64_t, EBWebviewOutputDone);
uint32_t electrobunNativeStartWebviewOutputForDocument(uint32_t, uint64_t, uint32_t,
    const EBPageSettings*, uint64_t, EBWebviewOutputDone);
void electrobunNativeCancelWebviewOutput(uint64_t);
}

namespace {
using namespace fixture;
constexpr uint32_t viewId = 78;
void* window;
AbstractView* page;
uint64_t first = 0, restored = 0, printable = 0;
std::atomic_uint pdfReplies{0};
unsigned stage = 0;

void replacePage(const char* html) {
    assert(g_file_set_contents("../Resources/app/views/fixture/output.html", html, -1, nullptr));
}

uint32_t capture(uint64_t token, uint64_t ticket = 0) {
    if (ticket) return electrobunNativeStartWebviewOutputForDocument(viewId, ticket, 4, nullptr, token, done);
    return electrobunNativeStartWebviewOutput(viewId, 4, nullptr, token, done);
}

uint32_t pdf(uint64_t token, uint64_t ticket) {
    return electrobunNativeStartWebviewOutputForDocument(
        viewId, ticket, 2, &cef_pdf_fixture::paper, token,
        [](uint64_t id, uint32_t status, const uint8_t* bytes, uint32_t length) {
            assert(id == 101 && !status && std::this_thread::get_id() != ui);
            assert(cef_pdf_fixture::check(bytes, length));
            assert(++pdfReplies == 1);
        });
}

// Opt-in retention trial driven by cef_output_retention.py. No changes to the
// staged wrapper, and no allocations for decoding pixels in the browser. The
// normal test independently checks decoded pixels on both pages.
namespace retention {
constexpr unsigned count = 64;
bool enabled = false, capture = false;
unsigned actions = 0;
std::atomic<unsigned> replies{0};
std::atomic<uint64_t> byteCount{0};
gint64 begin = 0, next = 0, last = 0;

void result(uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t size) {
    constexpr uint8_t header[] = {
        137,80,78,71,13,10,26,10, 0,0,0,13, 'I','H','D','R',
        0,0,1,64, 0,0,0,240, // 320 by 240
    };
    assert(std::this_thread::get_id() != ui && !status && token == replies + 1);
    assert(bytes && size >= 33 && size <= 32u * 1024 * 1024 && !std::memcmp(bytes, header, sizeof(header)));
    byteCount += size;
    ++replies;
}

void sample(const char* phase) {
    assert(replies == (capture ? actions : 0));
    const auto now = g_get_monotonic_time();
    std::printf("\nCEF_RETENTION %d %s %u %u %llu %lld %lld\n", int(getpid()), phase, actions,
                replies.load(), (unsigned long long)byteCount.load(), (long long)(now - begin),
                (long long)(last ? now - last : 0));
    std::fflush(stdout);
    // Synchronize only at settled measurement points. The parent samples
    // the app's process tree before allowing the next action to begin.
    assert(std::getchar() == '!');
}

gboolean tick() {
    const auto now = g_get_monotonic_time();
    if (now < next || (capture && replies != actions)) return G_SOURCE_CONTINUE;
    if (stage == 10) {
        sample("baseline");
        stage = 11;
    } else if (stage == 11 && actions == 1) {
        sample("one");
        stage = 12;
    } else if (actions < count) {
        uint64_t current = 0;
        assert(!electrobunNativeGetWebviewOutputDocument(viewId, &current) && current == first);
        ++actions;
        last = now;
        if (capture) {
            assert(!electrobunNativeStartWebviewOutputForDocument(
                viewId, first, 4, nullptr, actions, result));
        }
        next = now + (actions == 1 || actions == count ? 500000 : 100000);
    } else if (stage == 12) {
        sample("many");
        // The final weak deadline is scheduled 15 seconds after submission.
        next = last + 16500000;
        stage = 13;
    } else if (stage == 13) {
        // Every completed token should already be retired. Cancellation
        // must never deliver a second reply or touch a replacement job.
        for (unsigned i = 1; i <= count; ++i) electrobunNativeCancelWebviewOutput(i);
        sample("drained");
        webviewRemove(page);
        next = g_get_monotonic_time() + 1500000;
        stage = 14;
    } else if (stage == 14) {
        uint64_t ticket = 1;
        assert(electrobunNativeGetWebviewOutputDocument(viewId, &ticket) == 6 && !ticket);
        sample("retired");
        closeWindow(window);
        stopEventLoop();
        stage = 15;
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}
} // namespace retention

gboolean step(gpointer) {
    if (stage >= 10) return retention::tick();
    uint64_t ticket = 0;
    uint32_t flags = 0;
    if (!stage) {
        assert(electrobunNativeWebviewOutputCapabilities(viewId, &flags) == 6 && !flags);
        replacePage(red);
        window = createWindowWithFrameAndStyleFromWorker(56, 0, 0, width, height, 0, "default",
            false, 0, 0, [](uint32_t) {}, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
        assert(window);
        showWindow(window, false);
        page = initWebview(viewId, window, "cef", url, 0, 0, width, height, false, "",
            nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
        assert(page);
        stage = 1;
    } else if (stage == 1 && !electrobunNativeGetWebviewOutputDocument(viewId, &first)) {
        assert(first && !deliveries);
        assert(!electrobunNativeWebviewOutputCapabilities(viewId, &flags) && flags == 22);
        EBPageSettings settings{612,792,36,36,36,36};
        assert(electrobunNativeStartWebviewOutput(viewId, 1, nullptr, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutput(viewId, 1, &settings, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutput(viewId, 4, &settings, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutputForDocument(viewId, 0, 4, nullptr, 9, done) == 5);
        if (!retention::enabled) {
            assert(pdf(9, 0) == 5);
            hideWindow(window);
            ticket = first;
            assert(electrobunNativeWebviewOutputCapabilities(viewId, &flags) == 1 && !flags);
            assert(electrobunNativeGetWebviewOutputDocument(viewId, &ticket) == 1 && !ticket);
            assert(capture(9, first) == 1 && !deliveries);
            assert(pdf(9, first) == 1 && !pdfReplies);
            showWindow(window, false);
            assert(!electrobunNativeWebviewOutputCapabilities(viewId, &flags) && flags == 22);
            assert(!electrobunNativeGetWebviewOutputDocument(viewId, &ticket) && ticket == first);
        }
        cover();
        if (retention::enabled) {
            retention::begin = g_get_monotonic_time();
            retention::next = retention::begin + 1500000;
            stage = 10;
            return G_SOURCE_CONTINUE;
        }
        assert(!capture(1, first) && capture(9) == 8);
        assert(pdf(9, first) == 8);
        stage = 2;
    } else if (stage == 2 && deliveries == 1) {
        assert(!capture(2));
        std::thread cancel([] { electrobunNativeCancelWebviewOutput(2); });
        cancel.join();
        assert(deliveries == 2);
        // Exercise an actual ERR_ABORTED without a replacement document.
        setWebviewNavigationRules(page, R"(["^views://fixture/rejected"])");
        loadURLInWebView(page, "views://fixture/rejected");
        stage = 3;
    } else if (stage == 3 && !electrobunNativeGetWebviewOutputDocument(viewId, &ticket) &&
               ticket != first) {
        assert(ticket && capture(9, first) == 3);
        restored = ticket;
        assert(!electrobunNativeStartWebviewOutputForDocument(
            viewId, restored, 4, nullptr, 3,
            [](uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t length) {
                assert(token == 3);
                checkResult(token, status, bytes, length, 0x98231eu);
            }));
        stage = 4;
    } else if (stage == 4 && deliveries == 3) {
        replacePage(cef_pdf_fixture::blue);
        webviewReload(page);
        stage = 5;
    } else if (stage == 5 && !electrobunNativeGetWebviewOutputDocument(viewId, &ticket) &&
               ticket != restored) {
        assert(ticket && ticket != first && capture(9, restored) == 3);
        assert(pdf(9, restored) == 3 && !pdfReplies);
        printable = ticket;
        assert(!capture(4, ticket));
        stage = 6;
    } else if (stage == 6 && deliveries == 4) {
        assert(!pdf(101, printable) && capture(9) == 8);
        stage = 7;
    } else if (stage == 7 && pdfReplies == 1) {
        assert(!electrobunNativeGetWebviewOutputDocument(viewId, &ticket) && ticket == printable);
        assert(!electrobunNativeStartWebviewOutput(
            viewId, 2, nullptr, 102,
            [](uint64_t id, uint32_t status, const uint8_t* bytes, uint32_t length) {
                assert(id == 102 && status == 3 && !bytes && !length);
                assert(++pdfReplies == 2);
            }));
        std::thread cancel([] {
            electrobunNativeCancelWebviewOutput(102);
            electrobunNativeCancelWebviewOutput(102);
        });
        cancel.join();
        assert(pdfReplies == 2);
        assert(!capture(5));
        std::thread remove([] { webviewRemove(page); });
        remove.join();
        assert(deliveries == 5);
        assert(electrobunNativeGetWebviewOutputDocument(viewId, &ticket) == 6 && !ticket);
        assert(capture(9, first) == 6 && pdf(9, printable) == 6);
        stage = 8;
    } else if (stage == 8) {
        closeWindow(window);
        stopEventLoop();
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}
} // namespace

int main() {
    if (auto* trial = std::getenv("ELECTROBUN_TEST_CEF_RETENTION")) {
        retention::enabled = true;
        retention::capture = !std::strcmp(trial, "capture");
        assert(retention::capture || !std::strcmp(trial, "control"));
    }
    std::thread bootstrap([] {
        waitForGTKInit();
        g_timeout_add(retention::enabled ? 20 : 50, step, nullptr);
    });
    startEventLoop("dev.electrobun.output", "Output", "test");
    bootstrap.join();
    if (retention::enabled) {
        assert(stage == 15 && !fixture::deliveries);
        XCloseDisplay(fixture::display);
        retention::sample("shutdown");
        std::puts("PASS CEF retention trial");
        return 0;
    }
    assert(stage == 8 && fixture::deliveries == 5 && pdfReplies == 2);
    XCloseDisplay(fixture::display);
    std::puts("PASS Linux CEF wrapper PNG, two-page PDF, occlusion, abort, same-URL replacement and teardown");
}
