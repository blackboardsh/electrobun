#pragma once

#include "cef_output_bytes.h"
#include "webview_output.h"
#include "include/cef_browser.h"
#include "include/cef_task.h"
#include <atomic>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <string>

namespace electrobun {

// Only Core can request a viewport or a page PDF. Neither operation accepts
// a command name, script or path. Share the document ticket, single pending
// slot and in-place decode. Install an observer only while awaiting a reply.
class CefWebviewOutput {
    using Format = cef_output_bytes::Format;
    struct Job {
        const uint64_t token;
        const EBWebviewOutputDone done;
        const int browser;
        const std::string frame;
        const Format format;
        int message = 0, early = 0;
        uint32_t earlyStatus = 4;
        CefRefPtr<CefRegistration> registration;
        std::unique_ptr<uint8_t[]> reply;
        size_t size = 0;
        Job(uint64_t t, EBWebviewOutputDone cb, int id, const std::string& f, Format output)
            : token(t), done(cb), browser(id), frame(f), format(output) {}
    };

    // Cancellation, timeout, teardown and worker completion compete for
    // exactly one callback. Never call Core or CEF under the registry lock.
    inline static std::mutex mutex_;
    inline static std::map<uint64_t, std::shared_ptr<Job>> active_;
    static std::shared_ptr<Job> take(uint64_t token, const Job* expected = nullptr) {
        if (!token) return {};
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = active_.find(token);
        if (it == active_.end() || (expected && it->second.get() != expected)) return {};
        auto job = std::move(it->second);
        active_.erase(it);
        return job;
    }
    static void finish(const Job& job, uint32_t status, uint32_t size = 0) {
        if (take(job.token, &job))
            job.done(job.token, status, size ? job.reply.get() : nullptr, size);
    }

    // Only the active registry owns pending jobs. Retiring a view drops even
    // a large queued response immediately, without waiting for the worker.
    class Decode final : public CefTask {
        std::weak_ptr<Job> job_;
    public:
        explicit Decode(const std::shared_ptr<Job>& job) : job_(job) {}
        void Execute() override {
            if (auto job = job_.lock()) {
                const uint32_t size = cef_output_bytes::decode(job->reply.get(), job->size, job->format);
                finish(*job, size ? 0 : 4, size);
            }
        }
        IMPLEMENT_REFCOUNTING(Decode);
    };
    class Deadline final : public CefTask {
        std::weak_ptr<Job> job_;
    public:
        explicit Deadline(const std::shared_ptr<Job>& job) : job_(job) {}
        void Execute() override {
            if (auto job = job_.lock()) finish(*job, 4);
        }
        IMPLEMENT_REFCOUNTING(Deadline);
    };

    static bool stable(CefRefPtr<CefBrowser> browser, const std::string& frame) {
        if (!browser || !browser->IsValid() || browser->IsLoading() ||
            !browser->HasDocument() || frame.empty()) return false;
        auto main = browser->GetMainFrame();
        return main && main->IsValid() && main->IsMain() && main->GetIdentifier() == frame;
    }

    static void dispatch(const std::shared_ptr<Job>& job, uint32_t status) {
        if (status) return finish(*job, status);
        job->registration = nullptr;
        CefRefPtr<Decode> task = new (std::nothrow) Decode(job);
        if (!task || !CefPostTask(TID_FILE_USER_VISIBLE, task)) finish(*job, 4);
    }

    class Observer final : public CefDevToolsMessageObserver {
        std::weak_ptr<Job> job_;
        static uint32_t receive(Job& job, CefRefPtr<CefBrowser> browser, bool success,
                                const void* result, size_t length) {
            if (!stable(browser, job.frame)) return 3;
            if (!success || !result || !length || length > cef_output_bytes::maxReply(job.format)) return 4;
            job.reply.reset(new (std::nothrow) uint8_t[length]);
            if (!job.reply) return 4;
            // The result is borrowed only during this callback. Navigation
            // can still cancel the active job while this buffer is decoding.
            std::memcpy(job.reply.get(), result, length);
            job.size = length;
            return 0;
        }
    public:
        explicit Observer(const std::shared_ptr<Job>& job) : job_(job) {}
        void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
            auto job = job_.lock();
            if (job && !job->reply && browser && browser->GetIdentifier() == job->browser)
                finish(*job, 3);
        }
        void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int message, bool success,
                                    const void* result, size_t length) override {
            CefRefPtr<Observer> keepAlive(this);
            auto job = job_.lock();
            if (!job || !browser || browser->GetIdentifier() != job->browser || message <= 0) return;
            if (!job->message) {
                // A synchronous callback can arrive before ExecuteDevToolsMethod
                // returns the assigned id. Until then it cannot authorize output.
                job->early = message;
                job->earlyStatus = receive(*job, browser, success, result, length);
            } else if (job->message == message && !job->reply) {
                dispatch(job, receive(*job, browser, success, result, length));
            }
        }
        IMPLEMENT_REFCOUNTING(Observer);
    };

    enum class Document { none, committed, loaded, suspended };
    Document state_ = Document::none;
    int browser_ = 0;
    std::string frame_;
    int64_t completion_ = 0;
    uint64_t ticket_ = 0;
    std::atomic<bool> retired_{false};
    std::atomic<uint64_t> token_{0};

    bool owns(CefRefPtr<CefBrowser> browser) const {
        return browser_ && browser && browser->GetIdentifier() == browser_;
    }
    static int64_t completion(CefRefPtr<CefBrowser> browser) {
        auto host = browser->GetHost();
        if (!host) return 0;
        auto entry = host->GetVisibleNavigationEntry();
        return entry && entry->IsValid() ? entry->GetCompletionTime().val : 0;
    }

    // Use the same point limits as Core even for direct native callers.
    // Comparisons also reject non-finite values before constructing the request.
    static bool validPage(const EBPageSettings& page) {
        return page.width >= 36 && page.width <= 14400 && page.height >= 36 && page.height <= 14400 &&
               page.marginLeft >= 0 && page.marginRight >= 0 && page.marginTop >= 0 && page.marginBottom >= 0 &&
               page.marginLeft + page.marginRight <= page.width - 1 &&
               page.marginTop + page.marginBottom <= page.height - 1;
    }
    static bool configurePage(CefDictionaryValue& params, const EBPageSettings* page) {
        // The renderer accepts inches. Let a document specify CSS page size
        // only when the caller has not supplied an explicit paper size.
        if (!params.SetBool("preferCSSPageSize", !page)) return false;
        return !page || (params.SetDouble("paperWidth", page->width / 72.0) &&
                         params.SetDouble("paperHeight", page->height / 72.0) &&
                         params.SetDouble("marginTop", page->marginTop / 72.0) &&
                         params.SetDouble("marginRight", page->marginRight / 72.0) &&
                         params.SetDouble("marginBottom", page->marginBottom / 72.0) &&
                         params.SetDouble("marginLeft", page->marginLeft / 72.0));
    }

public:
    static constexpr uint32_t pdf = 2, snapshot = 4;
    static constexpr uint32_t capabilities = pdf | snapshot | (pdf << 3);
    ~CefWebviewOutput() { retire(); }

    void attach(CefRefPtr<CefBrowser> browser) {
        if (browser_ || !browser || browser->IsPopup() || !browser->IsValid()) return;
        auto host = browser->GetHost();
        if (host && !host->IsWindowRenderingDisabled()) browser_ = browser->GetIdentifier();
    }
    uint32_t available(CefRefPtr<CefBrowser> browser) const {
        if (retired_) return 6;
        if (!owns(browser) || !browser->IsValid() || !CefCurrentlyOn(TID_UI)) return 1;
        return 0;
    }
    void invalidate(CefRefPtr<CefBrowser> browser) {
        if (!owns(browser)) return;
        state_ = Document::none;
        ticket_ = 0;
        completion_ = 0;
        frame_.clear();
        cancel(token_);
    }
    void beginNavigation(CefRefPtr<CefBrowser> browser) {
        if (!owns(browser) || retired_) return;
        // Redirects may repeat this callback. Only a previously completed
        // main document can survive an uncommitted navigation.
        if (state_ != Document::loaded && state_ != Document::suspended)
            return invalidate(browser);
        state_ = Document::suspended;
        ticket_ = 0;
        cancel(token_);
    }
    void commit(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
        if (!owns(browser) || !frame || !frame->IsMain()) return;
        // OnLoadStart replaces the candidate even on a same-URL reload.
        invalidate(browser);
        if (retired_ || !frame->IsValid()) return;
        frame_ = frame->GetIdentifier().ToString();
        if (frame_.empty()) return;
        completion_ = completion(browser);
        state_ = Document::committed;
    }
    void loaded(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int status) {
        if (!owns(browser) || retired_ || state_ != Document::committed || !frame ||
            !frame->IsValid() || !frame->IsMain() || frame->GetIdentifier() != frame_) return;
        // CEF also calls OnLoadEnd with a negative network error on failure
        // after commit. Zero is valid for a restored back/forward entry.
        if (status < 0) return invalidate(browser);
        if (!completion_) completion_ = completion(browser);
        state_ = Document::loaded;
        ticket_ = nextOutputDocument();
    }
    void failed(CefRefPtr<CefBrowser> browser) {
        if (!owns(browser) || retired_) return;
        // An aborted request can report its error after a replacement
        // committed, or even after loading stopped. Never grant on an error.
        // A newly committed error page clears HasDocument before OnLoadError.
        if (state_ != Document::committed && !browser->HasDocument())
            return invalidate(browser);
        if (state_ != Document::suspended && (!completion_ || completion(browser) != completion_))
            invalidate(browser);
    }
    void settled(CefRefPtr<CefBrowser> browser) {
        if (!owns(browser) || retired_ || state_ != Document::suspended || browser->IsLoading()) return;
        // No replacement committed or renderer terminated between callbacks.
        // Prove the original navigation entry and its main frame survived.
        if (!completion_ || !stable(browser, frame_) || completion(browser) != completion_)
            return invalidate(browser);
        state_ = Document::loaded;
        ticket_ = nextOutputDocument();
    }
    void close(CefRefPtr<CefBrowser> browser) {
        if (owns(browser)) retire();
    }
    uint32_t document(CefRefPtr<CefBrowser> browser, uint64_t* out) const {
        if (!out) return 5;
        *out = 0;
        if (auto status = available(browser)) return status;
        if (!ticket_ || state_ != Document::loaded || !stable(browser, frame_)) return 8;
        *out = ticket_;
        return 0;
    }

    uint32_t start(CefRefPtr<CefBrowser> browser, uint32_t kind, const EBPageSettings* settings,
                   uint64_t token, EBWebviewOutputDone done, uint64_t expected,
                   uint32_t width, uint32_t height) {
        if (!token || !done) return 5;
        if (kind != pdf && (kind != snapshot || settings)) return 1;
        if (settings && !validPage(*settings)) return 5;
        const auto format = kind == pdf ? Format::pdf : Format::png;
        uint64_t ticket = 0;
        if (auto status = document(browser, &ticket)) return status == 8 && expected ? 3 : status;
        if (expected && ticket != expected) return 3;
        if (kind == snapshot && !cef_output_bytes::bounded(width, height)) return 4;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (active_.count(token_) || active_.count(token)) return 8;
        }
        auto host = browser->GetHost();
        auto params = CefDictionaryValue::Create();
        if (!host || !params) return 4;
        if (kind == pdf) {
            if (!configurePage(*params, settings)) return 4;
        } else if (!params->SetString("format", "png") || !params->SetBool("fromSurface", true) ||
                   !params->SetBool("captureBeyondViewport", false)) return 4;
        std::shared_ptr<Job> job;
        try {
            job = std::make_shared<Job>(token, done, browser_, frame_, format);
            CefRefPtr<Observer> observer = new (std::nothrow) Observer(job);
            if (!observer) return 4;
            job->registration = host->AddDevToolsMessageObserver(observer);
            if (!job->registration) return 1;
            CefRefPtr<Deadline> timeout = new (std::nothrow) Deadline(job);
            if (!timeout || !CefPostDelayedTask(TID_UI, timeout, 15000)) return 4;
            // Preparing a host or observer can reenter the UI loop. A
            // replacement document never inherits a pending request.
            uint64_t current = 0;
            if (document(browser, &current) || current != ticket) return 3;
            std::lock_guard<std::mutex> lock(mutex_);
            if (retired_) return 6;
            if (active_.count(token_) || !active_.emplace(token, job).second) return 8;
            token_ = token;
        } catch (const std::bad_alloc&) {
            return 4;
        }
        job->message = host->ExecuteDevToolsMethod(0, kind == pdf ? "Page.printToPDF" : "Page.captureScreenshot", params);
        if (job->message <= 0) return take(token, job.get()) ? 4 : 0;
        if (job->early == job->message) dispatch(job, job->earlyStatus);
        else if (job->early) job->reply.reset();
        return 0;
    }

    // These two entry points may also run on the calling SDK thread.
    static void cancel(uint64_t token) {
        if (auto job = take(token)) job->done(token, 3, nullptr, 0);
    }
    void retire() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            retired_ = true;
        }
        cancel(token_);
    }
    static void stop() {
        decltype(active_) jobs;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            jobs.swap(active_);
        }
        for (auto& [token, job] : jobs) job->done(token, 3, nullptr, 0);
    }
};
} // namespace electrobun
