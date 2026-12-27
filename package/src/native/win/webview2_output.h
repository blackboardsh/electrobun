#pragma once

#include "../shared/webview_output.h"
#include <WebView2.h>
#include <wrl.h>
#include <atomic>
#include <map>
#include <memory>
#include <mutex>
#include <utility>

namespace electrobun::wvoutput {
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;

constexpr uint32_t dialog = 1, pdf = 2, png = 4, pdfSettings = 16, dialogLaunchOnly = 32;

inline ComPtr<ICoreWebView2Environment6> printEnvironment(ICoreWebView2* view) {
    ComPtr<ICoreWebView2_2> v2;
    ComPtr<ICoreWebView2Environment> env;
    ComPtr<ICoreWebView2Environment6> result;
    if (SUCCEEDED(view->QueryInterface(IID_PPV_ARGS(&v2))) &&
        SUCCEEDED(v2->get_Environment(&env)) && env) env.As(&result);
    return result;
}

inline uint32_t capabilities(ICoreWebView2* view) {
    if (!view) return 0;
    ComPtr<ICoreWebView2_16> v16;
    if (FAILED(view->QueryInterface(IID_PPV_ARGS(&v16)))) return png;
    return png | pdf | dialog | dialogLaunchOnly | (printEnvironment(view) ? pdfSettings : 0);
}

// Completion and cancellation race across the UI, Bun and output worker.
// No COM interfaces cross these threads. Only the winner calls Core.
struct Operation {
    uint64_t token;
    EBWebviewOutputDone done;
    static inline std::mutex mutex;
    static inline std::map<uint64_t, std::shared_ptr<Operation>> live;
    std::atomic<bool> finished{false};

    Operation(uint64_t id, EBWebviewOutputDone callback) : token(id), done(callback) {}

    void finish(uint32_t status, const uint8_t* bytes = nullptr, uint32_t size = 0) {
        if (finished.exchange(true)) return;
        {
            std::lock_guard<std::mutex> lock(mutex);
            live.erase(token);
        }
        done(token, status, bytes, size);
    }

    static void cancel(uint64_t token) {
        std::shared_ptr<Operation> op;
        {
            std::lock_guard<std::mutex> lock(mutex);
            auto found = live.find(token);
            if (found == live.end()) return;
            op = found->second;
        }
        op->finish(3);
    }
};

struct Delivery {
    std::shared_ptr<Operation> op;
    std::unique_ptr<uint8_t[]> bytes;
    ULONG size;

    static void CALLBACK run(PTP_CALLBACK_INSTANCE, void* raw) {
        std::unique_ptr<Delivery> delivery(static_cast<Delivery*>(raw));
        delivery->op->finish(0, delivery->bytes.get(), delivery->size);
    }
};

// WebView2 supplies the stream on its STA. Copy only the encoded bytes,
// retaining no COM objects on the worker that validates and publishes them.
inline void deliver(const std::shared_ptr<Operation>& op, HRESULT result, IStream* stream, ULONG limit) {
    if (op->finished.load()) return;
    STATSTG info{};
    if (FAILED(result) || !stream || FAILED(stream->Stat(&info, STATFLAG_NONAME)) ||
        !info.cbSize.QuadPart || info.cbSize.QuadPart > limit ||
        FAILED(stream->Seek({}, STREAM_SEEK_SET, nullptr))) return op->finish(4);
    const ULONG size = info.cbSize.LowPart;
    auto data = std::unique_ptr<uint8_t[]>(new (std::nothrow) uint8_t[size]);
    ULONG count = 0;
    if (!data || FAILED(stream->Read(data.get(), size, &count)) || count != size)
        return op->finish(4);
    auto* delivery = new (std::nothrow) Delivery{op, std::move(data), size};
    if (!delivery || !TrySubmitThreadpoolCallback(Delivery::run, delivery, nullptr)) {
        delete delivery;
        op->finish(4);
    }
}

inline bool configure(ICoreWebView2PrintSettings* target, const EBPageSettings& s) {
    return SUCCEEDED(target->put_PageWidth(s.width / 72.0)) &&
           SUCCEEDED(target->put_PageHeight(s.height / 72.0)) &&
           SUCCEEDED(target->put_MarginTop(s.marginTop / 72.0)) &&
           SUCCEEDED(target->put_MarginRight(s.marginRight / 72.0)) &&
           SUCCEEDED(target->put_MarginBottom(s.marginBottom / 72.0)) &&
           SUCCEEDED(target->put_MarginLeft(s.marginLeft / 72.0));
}

// One per WebView2Navigation, used on the controller's STA. A navigation
// invalidates the ticket even for a reload of exactly the same URL.
struct Document {
    UINT64 committed = 0;
    uint64_t ticket = 0;
    bool observing = false;
    std::shared_ptr<Operation> current;

    // Navigation IDs are only unique within one controller. A delayed
    // Save As response must also fail after view destruction and ID reuse.
    void commit(UINT64 navigationId) {
        static std::atomic<uint64_t> sequence{1};
        auto next = sequence.load(std::memory_order_relaxed);
        while (next && !sequence.compare_exchange_weak(next, next + 1, std::memory_order_relaxed)) {}
        committed = navigationId;
        ticket = next;
    }

    uint32_t capture(uint64_t* out) const {
        *out = ticket;
        return ticket ? 0 : 8;
    }

    void invalidate() {
        ticket = 0;
        committed = 0;
        if (auto op = std::exchange(current, {})) op->finish(3);
    }

    ~Document() { invalidate(); }

    uint32_t start(ICoreWebView2* view, uint32_t kind, const EBPageSettings* settings,
                   uint64_t token, EBWebviewOutputDone done, uint64_t expected = 0) try {
        if (expected && expected != ticket) return 3;
        if (!done || !token || (kind != dialog && kind != png && kind != pdf)) return 5;
        if (!view || !observing || (settings && kind != pdf)) return 1;
        if (!committed || (current && !current->finished.load())) return 8;
        const auto document = committed;
        ComPtr<ICoreWebView2_16> v16;
        if (kind != png && FAILED(view->QueryInterface(IID_PPV_ARGS(&v16)))) return 1;
        ComPtr<ICoreWebView2PrintSettings> page;
        if (settings) {
            auto env = printEnvironment(view);
            if (!env || FAILED(env->CreatePrintSettings(&page)) || !page ||
                !configure(page.Get(), *settings)) return 1;
        }
        ComPtr<IStream> stream;
        if (kind == png && FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream))) return 4;
        auto op = std::make_shared<Operation>(token, done);
        // COM setup above can reenter the STA. Check before publishing any
        // operation, so a stale ticket never receives a completion callback.
        if (expected && expected != ticket) return 3;
        if (committed != document || (current && !current->finished.load())) return 8;
        {
            std::lock_guard<std::mutex> lock(Operation::mutex);
            if (!Operation::live.emplace(token, op).second) return 8;
        }
        current = op;
        if (kind == dialog) {
            // Success means the dialog was launched, never that a document printed.
            op->finish(SUCCEEDED(v16->ShowPrintUI(COREWEBVIEW2_PRINT_DIALOG_KIND_BROWSER)) ? 0 : 4);
        } else if (kind == pdf) {
            auto callback = Callback<ICoreWebView2PrintToPdfStreamCompletedHandler>(
                [op](HRESULT hr, IStream* data) -> HRESULT {
                    deliver(op, hr, data, 64u << 20);
                    return S_OK;
                });
            if (!callback || FAILED(v16->PrintToPdfStream(page.Get(), callback.Get()))) op->finish(4);
        } else {
            auto callback = Callback<ICoreWebView2CapturePreviewCompletedHandler>(
                [op, stream](HRESULT hr) -> HRESULT {
                    deliver(op, hr, stream.Get(), 32u << 20);
                    return S_OK;
                });
            if (!callback || FAILED(view->CapturePreview(COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG,
                                                        stream.Get(), callback.Get()))) op->finish(4);
        }
        return 0;
    } catch (...) { return 4; }
};

} // namespace electrobun::wvoutput
