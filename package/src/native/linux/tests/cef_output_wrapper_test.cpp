// Exercise the staged native ABI without loading the SDK or subscribing to
// view events. Both renderer callbacks and worker-side cancellation are real.
#include "../../shared/callbacks.h"
#include "../../shared/webview_output.h"
#include "cef_output_fixture.h"
#include <glib.h>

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
void closeWindow(void*);
AbstractView* initWebview(uint32_t, void*, const char*, const char*, double, double, double, double,
    bool, const char*, DecideNavigationCallback, WebviewEventHandler, HandlePostMessage,
    HandlePostMessage, HandlePostMessage, const char*, const char*, const char*, bool, bool);
void webviewReload(AbstractView*);
void webviewRemove(AbstractView*);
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
uint64_t first = 0;
unsigned stage = 0;

void replacePage(const char* html) {
    assert(g_file_set_contents("../Resources/app/views/fixture/output.html", html, -1, nullptr));
}

uint32_t capture(uint64_t token, uint64_t ticket = 0) {
    if (ticket) return electrobunNativeStartWebviewOutputForDocument(viewId, ticket, 4, nullptr, token, done);
    return electrobunNativeStartWebviewOutput(viewId, 4, nullptr, token, done);
}

gboolean step(gpointer) {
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
        assert(!electrobunNativeWebviewOutputCapabilities(viewId, &flags) && flags == 4);
        EBPageSettings settings{612,792,36,36,36,36};
        assert(electrobunNativeStartWebviewOutput(viewId, 1, nullptr, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutput(viewId, 2, nullptr, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutput(viewId, 4, &settings, 9, done) == 1);
        assert(electrobunNativeStartWebviewOutputForDocument(viewId, 0, 4, nullptr, 9, done) == 5);
        cover();
        assert(!capture(1, first) && capture(9) == 8);
        stage = 2;
    } else if (stage == 2 && deliveries == 1) {
        assert(!capture(2));
        std::thread cancel([] { electrobunNativeCancelWebviewOutput(2); });
        cancel.join();
        assert(deliveries == 2);
        replacePage(blue);
        assert(!capture(3, first));
        webviewReload(page);
        electrobunNativeCancelWebviewOutput(3);
        assert(deliveries == 3);
        stage = 3;
    } else if (stage == 3 && !electrobunNativeGetWebviewOutputDocument(viewId, &ticket) &&
               ticket != first) {
        assert(ticket && capture(9, first) == 3);
        assert(!capture(4, ticket));
        stage = 4;
    } else if (stage == 4 && deliveries == 4) {
        assert(!capture(5));
        std::thread remove([] { webviewRemove(page); });
        remove.join();
        assert(deliveries == 5);
        assert(electrobunNativeGetWebviewOutputDocument(viewId, &ticket) == 6 && !ticket);
        assert(capture(9, first) == 6);
        stage = 5;
    } else if (stage == 5) {
        closeWindow(window);
        stopEventLoop();
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}
} // namespace

int main() {
    std::thread bootstrap([] {
        waitForGTKInit();
        g_timeout_add(50, step, nullptr);
    });
    startEventLoop("dev.electrobun.output", "Output", "test");
    bootstrap.join();
    assert(stage == 5 && fixture::deliveries == 5);
    XCloseDisplay(fixture::display);
    std::puts("PASS Linux CEF wrapper output, occlusion, same-URL replacement and teardown");
}
