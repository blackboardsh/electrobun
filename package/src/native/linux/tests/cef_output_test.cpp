// Independent real CEF probe. No OS screenshots, network, scripts or printer.
#include "../../shared/webview_output_cef.h"
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_stream_resource_handler.h"
#include <chrono>
#include <cstdlib>
#include <string_view>
#include "cef_output_fixture.h"

namespace {
using namespace fixture;
using Output = electrobun::CefWebviewOutput;
Output output;
std::atomic_uint pages{0};
constexpr const char abortedUrl[] = "views://fixture/abort";
bool aborted = false;

// The second load stays blue on screen. Only the print layout contains
// text, with a different font and local link on each side of the page break.
char printableBlue[] = R"html(<!doctype html><title>CEF PDF fixture</title>
    <style>
      @media screen { html{background:#1e2398} body{height:2000px} section{display:none} }
      @media print {
        section { font: 18pt "DejaVu Sans" }
        section + section { break-before:page; font-family:"DejaVu Serif" }
      }
    </style>
    <section><a href="views://fixture/first-sheet">First sheet</a></section>
    <section><a href="views://fixture/second-sheet">Second sheet</a></section>)html";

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
        auto* html = ++pages == 1 ? red : printableBlue;
        return new CefStreamResourceHandler("text/html", CefStreamReader::CreateForData(html, std::strlen(html)));
    }
    IMPLEMENT_REFCOUNTING(Bundle);
};

// Diagnostic only. The production output path must still reject kind 2.
constexpr int pdfId = 101, abandonedId = 102;
bool pdfRejected = false;

void requestPdf(CefRefPtr<CefBrowser> browser, uint64_t document, int id) {
    auto host = browser->GetHost();
    auto params = CefDictionaryValue::Create();
    assert(params->SetDouble("paperWidth", 6) && params->SetDouble("paperHeight", 8));
    uint64_t current = 0;
    assert(!output.document(browser, &current) && current == document);
    assert(browser->GetMainFrame()->GetURL() == url && pages == 2);
    std::fprintf(stderr, "CEF fixture submitting Page.printToPDF id=%d\n", id);
    assert(host->ExecuteDevToolsMethod(id, "Page.printToPDF", params) == id);
}

void checkPdf(const void* result, size_t length) {
    constexpr size_t limit = 1u << 20;
    assert(result && length && length <= ((limit + 2) / 3) * 4 + 128);
    auto value = CefParseJSON(result, length, JSON_PARSER_RFC);
    assert(value && value->GetType() == VTYPE_DICTIONARY);
    auto bytes = CefBase64Decode(value->GetDictionary()->GetString("data"));
    assert(bytes && bytes->GetSize() && bytes->GetSize() <= limit && bytes->GetRawData());
    std::string_view pdf(static_cast<const char*>(bytes->GetRawData()), bytes->GetSize());
    // Check the pinned Skia writer's page dictionaries and print-only
    // content in memory. These checks are specific to this synthetic PDF.
    auto contains = [&](std::string_view text) { return pdf.find(text) != pdf.npos; };
    size_t boxes = 0;
    for (size_t at = 0; (at = pdf.find("/MediaBox [0 0 432 576]", at)) != pdf.npos; ++at) ++boxes;
    const bool links = contains("views://fixture/first-sheet") && contains("views://fixture/second-sheet");
    const bool fonts = contains("DejaVuSans") && contains("DejaVuSerif");
    std::fprintf(stderr, "CEF fixture PDF bytes=%zu matching boxes=%zu links=%d fonts=%d\n",
                 pdf.size(), boxes, links, fonts);
    const auto eof = pdf.rfind("%%EOF");
    assert(pdf.starts_with("%PDF-") && eof != pdf.npos && pdf.size() - eof <= 8);
    const auto media = pdf.find("/MediaBox");
    if (boxes != 2 && media != pdf.npos) {
        const auto field = pdf.substr(media, 48);
        std::fprintf(stderr, "CEF first media box %.*s\n", int(field.size()), field.data());
    }
    assert(boxes == 2 && contains("/Type /Pages") && contains("/Count 2"));
    assert(links || fonts);
}

class PdfObserver final : public CefDevToolsMessageObserver {
    const int expected;
    const uint64_t document;
public:
    bool received = false;
    PdfObserver(int id, uint64_t ticket) : expected(id), document(ticket) {}
    void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int id, bool success,
                                const void* result, size_t length) override {
        if (id != pdfId && id != abandonedId) return;
        assert(CefCurrentlyOn(TID_UI) && id == expected && !received);
        uint64_t current = 0;
        assert(!output.document(browser, &current) && current == document);
        if (!success) {
            // Preserve the protocol error and still exercise normal shutdown.
            pdfRejected = true;
            if (result && length <= 1024)
                std::fprintf(stderr, "CEF Page.printToPDF error %.*s\n",
                             int(length), static_cast<const char*>(result));
        } else {
            checkPdf(result, length);
        }
        received = true;
    }
    IMPLEMENT_REFCOUNTING(PdfObserver);
};

class Step final : public CefTask {
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<PdfObserver> consumer, witness;
    CefRefPtr<CefRegistration> registration, witnessRegistration;
    std::chrono::steady_clock::time_point deadline;
    uint64_t pdfDocument = 0;
    uint64_t first = 0, restored = 0;
    unsigned stage = 0;
    void Execute() override {
        if (stage >= 5) assert(std::chrono::steady_clock::now() < deadline);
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
            assert(!output.document(browser, &pdfDocument) && pdfDocument);
            consumer = new PdfObserver(pdfId, pdfDocument);
            registration = browser->GetHost()->AddDevToolsMessageObserver(consumer);
            assert(registration);
            deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
            requestPdf(browser, pdfDocument, pdfId);
            stage = 5;
        } else if (stage == 5 && consumer->received && !pdfRejected) {
            // Revoke the consumer on this UI turn. The second observer
            // proves the renderer really completed the abandoned request.
            witness = new PdfObserver(abandonedId, pdfDocument);
            witnessRegistration = browser->GetHost()->AddDevToolsMessageObserver(witness);
            assert(witnessRegistration);
            deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
            requestPdf(browser, pdfDocument, abandonedId);
            assert(!witness->received);
            registration = nullptr;
            stage = 6;
        } else if (pdfRejected || (stage == 6 && witness->received)) {
            registration = nullptr;
            witnessRegistration = nullptr;
            assert(consumer->received && deliveries == 4);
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
    if (pdfRejected) {
        std::fputs("FAIL CEF rejected Page.printToPDF\n", stderr);
        return EXIT_FAILURE;
    }
    std::puts("PASS CEF Page.printToPDF two-page fixture and late reply after observer removal");
}
