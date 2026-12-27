#pragma once

#include "include/cef_browser.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_task.h"
#include "views_url.h"
#include <atomic>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include <utility>

struct EBResourceHeaders {
    uint64_t total, offset, length;
    uint32_t status;
    char mime[128];
};
using EBResourceReady = void (*)(uint64_t);
using EBResourceOpen = uint32_t (*)(uint32_t, const char*, bool, const char*, const char*,
                                    EBResourceReady, uint64_t*);
using EBResourceRead = uint32_t (*)(uint64_t, EBResourceHeaders*, uint8_t*, uint32_t, uint32_t*);
using EBResourceClose = void (*)(uint64_t);

namespace electrobun {

// CEF browser callbacks run on UI, interception on IO, Open/Read on worker
// sequences. Serialize pending buffers with revocation per document. Invoke
// Core and resume CEF callbacks outside the lock to permit reentry.
class CefWebviewResources {
    class Handler;
    struct Document {
        std::mutex mutex;
        int browser = 0;
        uint32_t view = 0;
        std::string origin, url, frame;
        bool revoked = false;
        EBResourceOpen open = nullptr;
        EBResourceRead read = nullptr;
        EBResourceClose close = nullptr;
    };

    struct Pending {
        CefRefPtr<CefCallback> headers;
        CefRefPtr<CefResourceReadCallback> body;
        void resume(int result) {
            if (headers) {
                if (result < 0) headers->Cancel();
                else headers->Continue();
            }
            if (body) body->Continue(result);
        }
    };

    // Registration lives only between Open and the last byte or cancellation.
    // Posted tasks carry just the ID, never an engine buffer or wrapper address.
    static inline std::mutex registryMutex;
    static inline std::map<uint64_t, CefRefPtr<Handler>> active;

    class Drain : public CefTask {
        uint64_t id;
    public:
        explicit Drain(uint64_t value) : id(value) {}
        void Execute() override;
        IMPLEMENT_REFCOUNTING(Drain);
    };

    static void ready(uint64_t id) {
        CefPostTask(TID_IO, new Drain(id));
    }

    class Handler final : public CefResourceRequestHandler, public CefResourceHandler {
        const std::string url;
        uint64_t id = 0;
        EBResourceHeaders headers{};
        uint64_t remaining = 0;
        Pending pending;
        bool cancelled = false;
        uint8_t* output = nullptr;
        uint32_t capacity = 0;

        uint64_t detachLocked() {
            if (!id) return 0;
            std::lock_guard<std::mutex> lock(registryMutex);
            active.erase(id);
            return std::exchange(id, 0);
        }

    public:
        const std::shared_ptr<Document> doc;
        Handler(std::shared_ptr<Document> document, const std::string& target)
            : url(target), doc(std::move(document)) {}

        CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser>,
                CefRefPtr<CefFrame>, CefRefPtr<CefRequest>) override {
            return this;
        }

        bool Open(CefRefPtr<CefRequest> request, bool& handle, CefRefPtr<CefCallback> callback) override {
            handle = true;
            if (!doc || request->GetURL().ToString() != url || request->GetMethod() != "GET") return false;
            auto range = request->GetHeaderByName("Range").ToString();
            if (range.size() > 64) return false;
            for (unsigned char ch : range) if (ch < 32 || ch > 126) return false;
            std::unique_lock<std::mutex> lock(doc->mutex);
            if (doc->revoked || id) return false;
            lock.unlock();
            uint64_t opened = 0;
            if (doc->open(doc->view, doc->origin.c_str(), true, url.c_str(), range.c_str(), ready, &opened)
                || !opened) return false;
            lock.lock();
            if (doc->revoked || cancelled) {
                lock.unlock();
                doc->close(opened);
                return false;
            }
            id = opened;
            pending.headers = callback;
            {
                std::lock_guard<std::mutex> guard(registryMutex);
                active.emplace(id, this);
            }
            handle = false;
            ready(id); // A producer can signal readiness before open returns.
            return true;
        }

        void drain() {
            std::unique_lock<std::mutex> lock(doc->mutex);
            if (doc->revoked || !id || (!pending.headers && !pending.body)) return;
            const bool opening = !!pending.headers;
            const auto current = id;
            const auto size = capacity;
            lock.unlock();

            // Cancellation can release CEF's pending output buffer during
            // Core callbacks. Stage only a single downstream read on IO.
            uint8_t bytes[65536];
            EBResourceHeaders response{};
            uint32_t n = 0;
            const auto status = opening
                ? doc->read(current, &response, nullptr, 0, &n)
                : doc->read(current, nullptr, bytes, size, &n);
            lock.lock();
            if (doc->revoked || !id || status == 8) return;
            int result = 0;
            if (status) result = -2;
            else if (opening) {
                headers = response;
                remaining = headers.length;
            } else if (!n || n > remaining || n > size) result = -2;
            else {
                std::memcpy(output, bytes, n);
                result = static_cast<int>(n);
                remaining -= n;
            }
            output = nullptr;
            auto notify = std::move(pending);
            const auto closing = (result < 0 || !remaining) ? detachLocked() : 0;
            lock.unlock();
            if (closing) doc->close(closing);
            notify.resume(result);
        }

        void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& length, CefString&) override {
            std::lock_guard<std::mutex> lock(doc->mutex);
            if (doc->revoked) {
                response->SetError(ERR_ABORTED);
                return;
            }
            length = static_cast<int64_t>(headers.length);
            response->SetStatus(headers.status);
            response->SetMimeType(headers.mime);
            response->SetHeaderByName("Cache-Control", "no-store", true);
            response->SetHeaderByName("Accept-Ranges", "bytes", true);
            response->SetHeaderByName("Content-Length", std::to_string(length), true);
            if (headers.status == 206 || headers.status == 416) {
                const auto span = headers.status == 416 ? "*" : std::to_string(headers.offset) +
                    "-" + std::to_string(headers.offset + headers.length - 1);
                response->SetHeaderByName("Content-Range", "bytes " + span + "/" +
                    std::to_string(headers.total), true);
            }
        }

        bool Skip(int64_t count, int64_t& skipped, CefRefPtr<CefResourceSkipCallback>) override {
            // The host already started the stream at this exact range offset.
            std::lock_guard<std::mutex> lock(doc->mutex);
            if (id && headers.status == 206 && count > 0 && uint64_t(count) == headers.offset &&
                remaining == headers.length) {
                skipped = count;
                return true;
            }
            skipped = -2;
            return false;
        }

        bool Read(void* data, int size, int& count, CefRefPtr<CefResourceReadCallback> callback) override {
            std::lock_guard<std::mutex> lock(doc->mutex);
            count = 0;
            if (!remaining) return false;
            if (!id || doc->revoked || size <= 0) {
                count = -2;
                return false;
            }
            capacity = size > 65536 ? 65536 : size;
            output = static_cast<uint8_t*>(data);
            pending.body = callback;
            ready(id);
            return true;
        }

        void Cancel() override {
            if (!doc) return;
            std::unique_lock<std::mutex> lock(doc->mutex);
            cancelled = true;
            const auto closing = detachLocked();
            auto release = std::move(pending);
            output = nullptr;
            lock.unlock();
            if (closing) doc->close(closing);
        }

        void abort() {
            std::unique_lock<std::mutex> lock(doc->mutex);
            const auto closing = detachLocked();
            auto notify = std::move(pending);
            output = nullptr;
            lock.unlock();
            if (closing) doc->close(closing);
            notify.resume(-2);
        }

        IMPLEMENT_REFCOUNTING(Handler);
    };

    std::shared_ptr<Document> doc = std::make_shared<Document>();
    std::atomic<bool> installed{false};

    void revokeLocked(std::unique_lock<std::mutex>& lock) {
        if (doc->revoked) return;
        doc->revoked = true;
        std::vector<CefRefPtr<Handler>> streams;
        {
            std::lock_guard<std::mutex> guard(registryMutex);
            for (const auto& item : active)
                if (item.second->doc == doc) streams.push_back(item.second);
        }
        lock.unlock();
        for (auto& stream : streams) stream->abort();
    }

    static bool reserved(const std::string& url, const std::string& origin) {
        if (url.find("views://") != 0) return false;
        if (url.find(origin + "/__electrobun_resource/") == 0) return true;
        std::string path;
        if (!normalizeViewsRelativePath(url, path)) return false;
        auto split = path.find('/');
        if (split == std::string::npos) return false;
        auto host = path.substr(0, split);
        auto segment = path.substr(split + 1, path.find('/', split + 1) - split - 1);
#if defined(_WIN32) || defined(__APPLE__)
        for (auto* part : {&host, &segment}) {
            while (!part->empty() && (part->back() == ' ' || part->back() == '.')) part->pop_back();
            for (char& c : *part) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        }
#endif
        return host == origin.substr(8) && segment == "__electrobun_resource";
    }

public:
    CefWebviewResources() = default;
    CefWebviewResources(const CefWebviewResources&) = delete;
    ~CefWebviewResources() { revoke(); }

    void attach(CefRefPtr<CefBrowser> browser) {
        std::lock_guard<std::mutex> lock(doc->mutex);
        if (!doc->browser && browser && !browser->IsPopup()) doc->browser = browser->GetIdentifier();
    }

    uint32_t install(uint32_t view, const char* origin, EBResourceOpen open, EBResourceRead read,
                     EBResourceClose close) {
        if (!view || !origin || !open || !read || !close) return 5;
        if (std::strncmp(origin, "views://", 8) != 0 || !origin[8] ||
            !std::strcmp(origin, "views://internal")) return 2;
        std::lock_guard<std::mutex> lock(doc->mutex);
        if (doc->revoked || doc->open || !doc->url.empty()) return 2;
        doc->view = view;
        doc->origin = origin;
        doc->open = open;
        doc->read = read;
        doc->close = close;
        installed.store(true, std::memory_order_release);
        return 0;
    }

    void begin(CefRefPtr<CefBrowser> browser, const std::string& url) {
        std::unique_lock<std::mutex> lock(doc->mutex);
        if (!browser || browser->GetIdentifier() != doc->browser || doc->revoked) return;
        if (doc->url.empty() && (url.empty() || url == "about:blank")) return;
        if (!doc->open || !doc->url.empty() || url.find(doc->origin + "/") != 0 ||
            reserved(url, doc->origin)) return revokeLocked(lock);
        doc->url = url;
    }

    // Do not let V1 mistake a late implicit bootstrap commit for a redirect
    // away from an already-started local navigation.
    bool ignoreBootstrap(const std::string& url) const {
        if (!url.empty() && url != "about:blank") return false;
        std::lock_guard<std::mutex> lock(doc->mutex);
        return doc->open && !doc->revoked && doc->frame.empty();
    }

    void commit(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
        std::unique_lock<std::mutex> lock(doc->mutex);
        if (!browser || browser->GetIdentifier() != doc->browser || doc->revoked) return;
        const auto url = frame->GetURL().ToString();
        // The initial blank document can finish committing after the first
        // bundled navigation has already begun, but never after its commit.
        if (doc->frame.empty() && (url.empty() || url == "about:blank")) return;
        if (!doc->open || !frame->IsValid() || !frame->IsMain() || !doc->frame.empty() ||
            url != doc->url || frame->GetIdentifier().empty()) return revokeLocked(lock);
        doc->frame = frame->GetIdentifier().ToString();
    }

    void revoke() {
        std::unique_lock<std::mutex> lock(doc->mutex);
        revokeLocked(lock);
    }

    CefRefPtr<CefResourceRequestHandler> intercept(CefRefPtr<CefBrowser> browser,
            CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool navigation,
            bool download, const CefString& initiator, bool& disableDefault) {
        // Ordinary CEF requests need neither a mutex nor URL conversion.
        if (!installed.load(std::memory_order_acquire)) return nullptr;
        std::lock_guard<std::mutex> lock(doc->mutex);
        auto url = request->GetURL().ToString();
        if (!reserved(url, doc->origin)) return nullptr;
        disableDefault = true;
        const bool trusted = url.find(doc->origin + "/__electrobun_resource/") == 0 &&
            !doc->revoked && !doc->frame.empty() && !navigation && !download &&
            browser && browser->GetIdentifier() == doc->browser && frame && frame->IsValid() &&
            frame->IsMain() && frame->GetIdentifier().ToString() == doc->frame &&
            frame->GetURL().ToString() == doc->url && initiator.ToString() == doc->origin &&
            request->GetMethod() == "GET";
        return new Handler(trusted ? doc : nullptr, url);
    }
};

inline void CefWebviewResources::Drain::Execute() {
    CefRefPtr<Handler> handler;
    {
        std::lock_guard<std::mutex> lock(registryMutex);
        auto it = active.find(id);
        if (it != active.end()) handler = it->second;
    }
    if (handler) handler->drain();
}

} // namespace electrobun
