// Standalone private CEF engine probe. Run with run_cef_resources.sh.
#include "../../shared/webview_resources_cef.h"
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/wrapper/cef_stream_resource_handler.h"

#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <cstdlib>

namespace {
std::atomic<unsigned> opened{0}, closed{0}, fallback{0};
bool passed = false;
EBResourceReady wake;
unsigned bytesSent = 0;
bool awaitingHeaders = true;

uint32_t openResource(uint32_t view, const char* origin, bool trusted, const char* url,
                      const char* range, EBResourceReady ready, uint64_t* id) {
    assert(view == 42 && trusted && !strcmp(origin, "views://fixture"));
    if (!strcmp(url, "views://fixture/__electrobun_resource/file")) {
        assert(!strcmp(range, "bytes=2-5"));
        assert(++opened == 1);
        *id = 123;
    } else {
        assert(!strcmp(url, "views://fixture/__electrobun_resource/pending"));
        assert(++opened == 2);
        *id = 124;
    }
    wake = ready;
    ready(*id); // Exercise readiness before Open returns.
    return 0;
}

uint32_t readResource(uint64_t id, EBResourceHeaders* headers, uint8_t* dst, uint32_t cap, uint32_t* n) {
    if (id == 124) {
        assert(closed == 1);
        if (headers) *headers = {65536, 0, 65536, 200, "application/octet-stream"};
        else {
            static bool sent = false;
            if (sent) return 8;
            assert(cap);
            *n = cap > 1024 ? 1024 : cap;
            memset(dst, 'x', *n);
            sent = true;
        }
        return 0;
    }
    assert(id == 123 && !closed);
    if (headers) {
        if (awaitingHeaders) {
            awaitingHeaders = false;
            wake(id);
            return 8;
        }
        *headers = {8, 2, 4, 206, "text/plain"};
    } else {
        assert(cap && cap <= 65536 && bytesSent < 4);
        dst[0] = "CDEF"[bytesSent++];
        *n = 1;
    }
    return 0;
}

void closeResource(uint64_t id) {
    const auto ordinal = ++closed;
    assert(id == 122 + ordinal);
    wake(id); // Late notifications must not access retired engine buffers.
}

class App final : public CefApp {
    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        registrar->AddCustomScheme("views", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CORS_ENABLED | CEF_SCHEME_OPTION_FETCH_ENABLED);
    }
    IMPLEMENT_REFCOUNTING(App);
};

class Bundle final : public CefSchemeHandlerFactory {
    CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                        const CefString&, CefRefPtr<CefRequest> request) override {
        static char page[] = R"html(<script>
          const path = "/__electrobun_resource/file";
          const get = () => fetch(path, {headers: {Range: "bytes=2-5"}});
          async function denied() {
            try { await get(); return false; } catch { return true; }
          }
          window.onload = () => setTimeout(async () => {
            try {
              if (self !== top) return parent.postMessage(await denied(), "*");
              if (location.search) return console.log(await denied() ? "probe-pass" : "probe-fail-reload");
              const r = await get();
              if (r.status !== 206 || r.headers.get("Content-Range") !== "bytes 2-5/8" ||
                  r.headers.get("Cache-Control") !== "no-store" ||
                  r.headers.has("Access-Control-Allow-Origin") || await r.text() !== "CDEF")
                return console.log("probe-fail-response");
              const controller = new AbortController();
              const pending = await fetch("/__electrobun_resource/pending", {signal: controller.signal});
              const chunk = await pending.body.getReader().read();
              if (chunk.done || !chunk.value.length) return console.log("probe-fail-read");
              controller.abort();
              onmessage = e => {
                if (!e.data) return console.log("probe-fail-child");
                location.href = "/index.html?next";
              };
              const child = document.createElement("iframe");
              child.src = "/child.html";
              document.body.append(child);
            } catch (err) { console.log("probe-fail-" + err); }
          }, 100);
        </script><body></body>)html";
        if (request->GetURL().ToString().find("__electrobun_resource") != std::string::npos) {
            ++fallback;
            return nullptr;
        }
        return new CefStreamResourceHandler("text/html", CefStreamReader::CreateForData(page, sizeof(page)-1));
    }
    IMPLEMENT_REFCOUNTING(Bundle);
};

class Client final : public CefClient, public CefRequestHandler, public CefLoadHandler,
                     public CefDisplayHandler, public CefLifeSpanHandler {
    electrobun::CefWebviewResources resources;
public:
    Client() {
        assert(resources.install(42, "views://fixture", openResource, readResource, closeResource) == 0);
        assert(resources.install(42, "views://fixture", openResource, readResource, closeResource) == 2);
    }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override { resources.attach(browser); }
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest> request, bool, bool) override {
        if (frame->IsMain()) resources.begin(browser, request->GetURL().ToString());
        return false;
    }
    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType) override {
        if (frame->IsMain()) resources.commit(browser, frame);
    }
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
        bool navigation, bool download, const CefString& initiator, bool& disable) override {
        return resources.intercept(browser, frame, request, navigation, download, initiator, disable);
    }
    bool OnConsoleMessage(CefRefPtr<CefBrowser> browser, cef_log_severity_t, const CefString& message,
                          const CefString&, int) override {
        if (message.ToString().find("probe-") != 0) return false;
        fprintf(stderr, "%s\n", message.ToString().c_str());
        passed = message == "probe-pass";
        browser->GetHost()->CloseBrowser(true);
        return true;
    }
    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        resources.revoke();
        CefQuitMessageLoop();
    }
    IMPLEMENT_REFCOUNTING(Client);
};
}

int main(int argc, char** argv) {
    CefMainArgs args(argc, argv);
    CefRefPtr<App> app = new App;
    const auto result = CefExecuteProcess(args, app, nullptr);
    if (result >= 0) {
        // Mirror the shipped helper's exit path for forked CEF children.
        app = nullptr;
        std::exit(result);
    }
    CefSettings settings;
    settings.no_sandbox = true;
    CefString(&settings.root_cache_path) = std::string(getenv("HOME")) + "/profile";
    assert(CefInitialize(args, settings, app, nullptr));
    assert(CefRegisterSchemeHandlerFactory("views", "", new Bundle));
    CefWindowInfo info;
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    info.bounds = CefRect(0, 0, 320, 240);
    assert(CefBrowserHost::CreateBrowser(info, new Client, "views://fixture/index.html",
                                        CefBrowserSettings(), nullptr, nullptr));
    CefRunMessageLoop();
    CefShutdown();
    assert(passed && opened == 2 && closed == 2 && !fallback);
    puts("PASS CEF resource streaming, cancellation and document isolation");
}
