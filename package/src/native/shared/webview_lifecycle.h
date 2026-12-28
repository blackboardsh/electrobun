#pragma once

#include <atomic>
#include <cstdint>
#include <string>

namespace electrobun::lifecycle {

// Wrapper -> Core ABI. The URL and reason are borrowed for the duration of
// the call. Unlike the legacy event bridge, only native code can emit here.
using Handler = void (*)(uint32_t, uint32_t, const char*, int32_t, const char*);
enum Phase : uint32_t {
    started = 1, redirected = 2, committed = 3, finished = 4,
    failed = 5, blocked = 6, rendererGone = 7, cancelled = 8,
};

inline std::atomic<Handler> handler{nullptr};
inline void setHandler(Handler next) { handler.store(next); }
inline bool hasHandler() { return handler.load() != nullptr; }

inline void emit(uint32_t id, Phase phase, const char* url,
                 int32_t code = 0, const char* reason = nullptr) {
    if (auto sink = handler.load()) sink(id, phase, url, code, reason);
}

// One instance per CEF browser. All methods run on the CEF UI thread for
// main-frame callbacks only. CefLoadHandler supplies no navigation ID, so
// correlate errors and completions with the current URL and commit state.
class CefNavigation {
public:
    void before(uint32_t id, const std::string& url, bool allowed, bool redirect) {
        auto sink = handler.load();
        if (!sink) return;
        if (!allowed) {
            sink(id, blocked, url.c_str(), 0, "policy");
            return;
        }
        bool continuing = redirect && state_ == State::provisional;
        if (!continuing) {
            superseded_.clear();
            if (active()) superseded_.swap(url_);
        }
        state_ = State::provisional;
        url_ = url;
        sink(id, continuing ? redirected : started, url.c_str(), 0, nullptr);
    }

    void commit(uint32_t id, const std::string& url) {
        auto sink = handler.load();
        if (!sink) return;
        if ((state_ == State::terminal || state_ == State::committed) && url_ == url) return;
        if (state_ == State::provisional && url != url_ && !url.empty() && url == superseded_) return;
        const bool needsStart = state_ != State::provisional;
        const bool changed = url != url_;
        url_ = url;
        state_ = State::committed;
        // Browser-internal loads may omit OnBeforeBrowse. Server redirects
        // may first be visible when OnLoadStart reports the committed URL.
        if (needsStart || changed) sink(id, needsStart ? started : redirected, url.c_str(), 0, nullptr);
        emit(id, committed, url.c_str());
    }

    void finish(uint32_t id, const std::string& url, int32_t httpStatus) {
        if (state_ != State::committed || url_ != url) return;
        state_ = State::terminal;
        emit(id, finished, url.c_str(), httpStatus);
    }

    void fail(uint32_t id, const std::string& url, int32_t code, bool wasCancelled) {
        if (!active() || (!url.empty() && url != url_)) return;
        state_ = State::terminal;
        emit(id, wasCancelled ? cancelled : failed, url.c_str(), code,
             wasCancelled ? "cancelled" : "network");
    }

    void rendererGone(uint32_t id, int32_t code, const char* reason = "crashed") {
        state_ = State::terminal;
        emit(id, lifecycle::rendererGone, nullptr, code, reason);
    }

private:
    enum class State { idle, provisional, committed, terminal };
    bool active() const { return state_ == State::provisional || state_ == State::committed; }
    State state_ = State::idle;
    std::string url_;
    std::string superseded_;
};

} // namespace electrobun::lifecycle
