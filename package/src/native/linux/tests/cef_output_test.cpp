// Independent real CEF probe. No OS screenshots, network, scripts or printer.
#include "../../shared/webview_output_cef.h"
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/wrapper/cef_stream_resource_handler.h"
#include "cef_output_fixture.h"
#include <cstdlib>

namespace {
using namespace fixture;
using Output = electrobun::CefWebviewOutput;
Output output;
std::atomic_uint pages{0};
constexpr const char abortedUrl[] = "views://fixture/abort";
bool aborted = false;

class App final : public CefApp {
    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        registrar->AddCustomScheme("views", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE);
    }
    IMPLEMENT_REFCOUNTING(App);
};

class Bundle final : public CefSchemeHandlerFactory {
    CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                        const CefString&, CefRefPtr<CefRequest> request) override {
        if (request->GetURL().ToString() != url) return nullptr;
        auto* html = ++pages == 1 ? red : blue;
        return new CefStreamResourceHandler("text/html", CefStreamReader::CreateForData(html, std::strlen(html)));
    }
    IMPLEMENT_REFCOUNTING(Bundle);
};

class Step final : public CefTask {
    CefRefPtr<CefBrowser> browser;
    uint64_t first = 0, restored = 0;
    unsigned stage = 0;
    void Execute() override {
        uint64_t ticket = 0;
        auto capture = [&](uint64_t token, uint64_t document) {
            return output.start(browser, 4, nullptr, token, done, document, width, height);
        };
        if (stage == 0 && !output.document(browser, &first)) {
            assert(first && pages == 1 && !deliveries);
            assert(output.available(browser) == 0);
            assert(output.start(browser, 2, nullptr, 9, done, first, width, height) == 1);
            assert(output.start(browser, 4, nullptr, 9, done, first, 0, 1) == 4);
            // Other internal host commands can already have consumed ids.
            assert(browser->GetHost()->ExecuteDevToolsMethod(27, "Page.getLayoutMetrics", nullptr) == 27);
            cover();
            assert(capture(1, first) == 0);
            assert(capture(9, first) == 8);
            stage = 1;
        } else if (stage == 1 && deliveries == 1) {
            assert(capture(2, 0) == 0);
            std::thread cancel([] { Output::cancel(2); Output::cancel(2); });
            cancel.join();
            assert(deliveries == 2);
            assert(capture(3, first) == 0);
            // Deliver the real client callback on this UI turn, before a
            // screenshot result can arrive. No explicit cancellation here.
            auto request = CefRequest::Create();
            request->SetURL(abortedUrl);
            auto handler = browser->GetHost()->GetClient()->GetRequestHandler();
            assert(!handler->OnBeforeBrowse(browser, browser->GetMainFrame(), request, false, false));
            assert(deliveries == 3);
            assert(output.document(browser, &ticket) == 8 && !ticket);
            assert(capture(9, first) == 3);
            // Now exercise a real allowed navigation aborted on the IO thread.
            browser->GetMainFrame()->LoadURL(abortedUrl);
            stage = 2;
        } else if (stage == 2 && aborted && !output.document(browser, &restored)) {
            assert(restored && restored != first && pages == 1 && capture(9, first) == 3);
            output.failed(browser); // Late error after the loading-stopped callback.
            assert(!output.document(browser, &ticket) && ticket == restored);
            browser->ReloadIgnoreCache();
            stage = 3;
        } else if (stage == 3 && !output.document(browser, &ticket) && ticket != restored) {
            assert(ticket && ticket != first && pages == 2);
            assert(capture(9, restored) == 3 && deliveries == 3);
            output.failed(browser); // A late abort cannot poison the replacement.
            assert(capture(4, ticket) == 0);
            stage = 4;
        } else if (stage == 4 && deliveries == 4) {
            auto main = browser->GetMainFrame();
            Output probe;
            probe.attach(browser);
            probe.beginNavigation(browser);
            probe.settled(browser);
            assert(probe.document(browser, &ticket) == 8 && !ticket);
            probe.commit(browser, main);
            probe.failed(browser); // An earlier request aborts after commit.
            assert(probe.document(browser, &ticket) == 8 && !ticket);
            probe.loaded(browser, main, 200);
            assert(!probe.document(browser, &ticket) && ticket);
            probe.beginNavigation(browser);
            probe.invalidate(browser); // Renderer termination discards the candidate.
            probe.failed(browser);
            probe.settled(browser);
            probe.loaded(browser, main, 200);
            assert(probe.document(browser, &ticket) == 8 && !ticket);
            probe.commit(browser, main);
            probe.failed(browser);
            probe.loaded(browser, main, ERR_ABORTED);
            probe.settled(browser);
            assert(probe.document(browser, &ticket) == 8 && !ticket);
            assert(capture(5, 0) == 0);
            std::thread teardown([] { output.retire(); });
            teardown.join();
            assert(deliveries == 5 && output.document(browser, &ticket) == 6 && !ticket);
            assert(capture(9, first) == 6);
            Output::stop();
            browser->GetHost()->CloseBrowser(true);
            return;
        }
        assert(CefPostDelayedTask(TID_UI, this, 20));
    }
public:
    explicit Step(CefRefPtr<CefBrowser> page) : browser(page) {}
    IMPLEMENT_REFCOUNTING(Step);
};

class Client final : public CefClient, public CefRequestHandler, public CefLoadHandler,
                     public CefResourceRequestHandler,
                     public CefLifeSpanHandler {
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        output.attach(browser);
        uint64_t before = 42;
        assert(output.document(browser, &before) == 8 && !before);
        assert(CefPostDelayedTask(TID_UI, new Step(browser), 20));
    }
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest>, bool, bool) override {
        if (frame->IsMain()) output.beginNavigation(browser);
        return false;
    }
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
        bool navigation, bool, const CefString&, bool&) override {
        if (navigation && request->GetURL() == abortedUrl) return this;
        return nullptr;
    }
    CefResourceRequestHandler::ReturnValue OnBeforeResourceLoad(
        CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
        CefRefPtr<CefCallback>) override {
        assert(request->GetURL() == abortedUrl);
        return RV_CANCEL;
    }
    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool, bool) override {
        if (!loading) output.settled(browser);
    }
    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType) override {
        output.commit(browser, frame);
    }
    void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int status) override {
        output.loaded(browser, frame, status);
    }
    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                     ErrorCode code, const CefString&, const CefString& failedUrl) override {
        if (!frame->IsMain()) return;
        assert(code == ERR_ABORTED && failedUrl == abortedUrl);
        aborted = true;
        output.failed(browser);
    }
    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        output.close(browser);
        CefQuitMessageLoop();
    }
    IMPLEMENT_REFCOUNTING(Client);
};
} // namespace

int main(int argc, char** argv) {
    CefMainArgs args(argc, argv);
    CefRefPtr<App> app = new App;
    const auto child = CefExecuteProcess(args, app, nullptr);
    if (child >= 0) {
        app = nullptr;
        std::exit(child);
    }
    CefSettings settings;
    settings.no_sandbox = true;
    CefString(&settings.root_cache_path) = std::string(std::getenv("HOME")) + "/profile";
    assert(CefInitialize(args, settings, app, nullptr));
    assert(CefRegisterSchemeHandlerFactory("views", "", new Bundle));
    CefWindowInfo info;
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    info.bounds = CefRect(0, 0, fixture::width, fixture::height);
    assert(CefBrowserHost::CreateBrowser(info, new Client, fixture::url, CefBrowserSettings(), nullptr, nullptr));
    CefRunMessageLoop();
    CefShutdown();
    assert(aborted && fixture::deliveries == 5 && pages == 2);
    XCloseDisplay(fixture::display);
    std::puts("PASS CEF compositor PNG, cancellation, reload and retirement");
}
