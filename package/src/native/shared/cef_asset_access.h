#pragma once

#include "webview_html.h"
#include <atomic>
#include <map>
#include <mutex>
#include <utility>

namespace electrobun {

// One immutable policy per native view, never recovered by numeric view ID.
// Retire this generation before publishing replacement HTML or custom roots.
struct CefAssetOwner {
    const uint32_t view;
    const bool views, appData;

    CefAssetOwner(uint32_t id, bool allowViews, bool allowAppData)
        : view(id), views(allowViews), appData(allowAppData) {}

    bool live() const { return state_.load() == State::active; }
    void activate() {
        State expected = State::pending;
        state_.compare_exchange_strong(expected, State::active);
    }
    void retire() { state_.store(State::retired); }

private:
    enum class State { pending, active, retired };
    std::atomic<State> state_{State::pending};
};

// Linux can have multiple browsers for one client. Browser close terminates
// just its own requests, while view retirement covers every such browser.
class CefAssetRegistry {
    struct Browser {
        const std::shared_ptr<CefAssetOwner> owner;
        std::atomic<bool> open{true};
        explicit Browser(std::shared_ptr<CefAssetOwner> value) : owner(std::move(value)) {}
        bool live() const { return open.load() && owner->live(); }
    };

public:
    using Grant = std::shared_ptr<Browser>;

    bool publish(int browser, const std::shared_ptr<CefAssetOwner>& owner) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!owner || !owner->live()) return false;
        auto& entry = browsers_[browser];
        if (entry) entry->open.store(false);
        entry = std::make_shared<Browser>(owner);
        return true;
    }

    Grant find(int browser) {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = browsers_.find(browser);
        if (it == browsers_.end() || !it->second->live()) return nullptr;
        return it->second;
    }

    void close(int browser) {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = browsers_.find(browser);
        if (it == browsers_.end()) return;
        it->second->open.store(false);
        browsers_.erase(it);
    }

private:
    std::mutex mutex_;
    std::map<int, Grant> browsers_;
};

// Open and Read run in sequence on CEF workers. Cancel and owner teardown
// must not touch response storage or wait for synchronous disk I/O.
class
#ifndef _WIN32
    __attribute__((visibility("hidden")))
#endif
    CefAssetResponse {
public:
    explicit CefAssetResponse(CefAssetRegistry::Grant grant) : grant_(std::move(grant)) {}

    template <typename Load>
    bool open(const std::string& url, Load load) {
        ready_ = false;
        if (!live()) return false;
        const auto& owner = *grant_->owner;
        const bool appData = url.rfind("appdata://", 0) == 0;
        if (appData && !owner.appData) return false;
        if (!appData && (!owner.views || url.rfind("views://", 0) != 0)) return false;
        ready_ = load(owner.view, appData, body_) && live();
        return ready_;
    }

    bool ready() const { return ready_ && live(); }
    size_t size() const { return ready() ? body_.size() : 0; }

    bool read(void* output, int capacity, int& count) {
        count = 0;
        return ready() && body_.read(output, capacity, count);
    }

    void cancel() { cancelled_.store(true); }

private:
    bool live() const { return !cancelled_.load() && grant_ && grant_->live(); }

    const CefAssetRegistry::Grant grant_;
    std::atomic<bool> cancelled_{false};
    bool ready_ = false;
    WebviewResponseBody body_;
};

} // namespace electrobun
