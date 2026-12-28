#pragma once

#include <windows.h>
#include <process.h>

#include <chrono>
#include <condition_variable>
#include <list>
#include <map>
#include <mutex>
#include <string>

namespace electrobun {

// RegisterHotKey(NULL, ...) delivers WM_HOTKEY to the registering thread.
// Keep that thread independent of the UI loop: SDKs can register before the
// first window opens. The wake event also works before a message queue exists.
class WindowsHotkeys {
public:
    using Callback = void (*)(const char*);

    void setCallback(Callback callback) {
        std::lock_guard guard(mutex_);
        if (!stopping_) callback_ = callback;
    }

    bool add(const std::string& name, UINT mods, UINT key) {
        return submit({Action::add, name, mods, key});
    }
    bool remove(const std::string& name) { return submit({Action::remove, name}); }
    void clear() { submit({Action::clear, {}}); }

    bool contains(const std::string& name) {
        std::lock_guard guard(mutex_);
        return !stopping_ && ids_.contains(name);
    }

    // Signal shutdown before the desktop loop drains. Never join from a
    // callback, while holding the registry mutex, or under DllMain's loader lock.
    void stop() {
        std::lock_guard guard(mutex_);
        if (stopping_) return;
        stopping_ = true;
        callback_ = nullptr;
        if (wake_) SetEvent(wake_);
        completed_.notify_all();
    }

    // Called once, by the desktop loop owner, before reporting shutdown.
    void join() {
        stop();
        if (worker_) {
            WaitForSingleObject(worker_, INFINITE);
            CloseHandle(worker_);
            CloseHandle(wake_);
            worker_ = wake_ = nullptr;
        }
    }

private:
    friend struct WindowsHotkeysTest;
    enum class Action { add, remove, clear };
    struct Request {
        Action action;
        std::string name;
        UINT mods = 0, key = 0;
        bool done = false, result = false;
    };
    std::mutex mutex_;
    std::condition_variable completed_;
    std::list<Request> requests_;
    std::map<std::string, int> ids_;
    std::map<int, std::string> names_;
    int nextId_ = 1;
    Callback callback_ = nullptr;
    HANDLE worker_ = nullptr, wake_ = nullptr;
    unsigned owner_ = 0;
    bool stopping_ = false;

    bool startLocked() {
        if (worker_) return true;
        wake_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!wake_) return false;
        worker_ = reinterpret_cast<HANDLE>(_beginthreadex(nullptr, 0, run, this, 0, &owner_));
        if (!worker_) {
            CloseHandle(wake_);
            wake_ = nullptr;
            return false;
        }
        return true;
    }

    bool submit(Request request, std::chrono::milliseconds timeout = std::chrono::seconds(5)) {
        std::unique_lock lock(mutex_);
        if (stopping_ || (!worker_ && request.action != Action::add)) return false;
        if (!startLocked()) return false;
        if (GetCurrentThreadId() == owner_) return applyLocked(request);

        // Only the event crosses threads. The owner executes and marks each
        // request under this same lock, so erasing a timed-out request cancels
        // it completely. Neither a stack pointer nor a borrowed handle escapes.
        auto pending = requests_.insert(requests_.end(), std::move(request));
        if (SetEvent(wake_)) {
            completed_.wait_for(lock, timeout, [&] { return pending->done || stopping_; });
        }
        const bool success = pending->done && pending->result;
        requests_.erase(pending);
        return success;
    }

    bool applyLocked(const Request& request) {
        if (request.action == Action::clear) {
            clearLocked();
            return true;
        }
        auto found = ids_.find(request.name);
        if (request.action == Action::remove) {
            if (found == ids_.end() || !UnregisterHotKey(nullptr, found->second)) return false;
            names_.erase(found->second);
            ids_.erase(found);
            return true;
        }
        if (found != ids_.end() || names_.size() >= 0xbfff) return false;
        // Stay in the application-defined ID range. Avoid immediately reusing
        // an ID whose WM_HOTKEY might still be queued.
        int id;
        do {
            id = nextId_;
            nextId_ = id == 0xbfff ? 1 : id + 1;
        } while (names_.contains(id));
        if (!RegisterHotKey(nullptr, id, request.mods | MOD_NOREPEAT, request.key)) return false;
        ids_.emplace(request.name, id);
        names_.emplace(id, request.name);
        return true;
    }

    void clearLocked() {
        for (const auto& [id, name] : names_) UnregisterHotKey(nullptr, id);
        names_.clear();
        ids_.clear();
    }

    void deliver(int id) {
        Callback callback;
        std::string name;
        {
            std::lock_guard guard(mutex_);
            const auto found = names_.find(id);
            if (!callback_ || found == names_.end()) return;
            callback = callback_;
            name = found->second;
        }
        callback(name.c_str()); // May unregister itself or register another shortcut.
    }

    static unsigned __stdcall run(void* self) {
        static_cast<WindowsHotkeys*>(self)->pump();
        return 0;
    }

    void pump() {
        for (;;) {
            const DWORD ready = MsgWaitForMultipleObjectsEx(
                1, &wake_, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            {
                std::lock_guard guard(mutex_);
                if (ready == WAIT_FAILED || stopping_) break;
                for (auto& request : requests_) {
                    if (request.done) continue;
                    request.result = applyLocked(request);
                    request.done = true;
                }
                if (!requests_.empty()) completed_.notify_all();
            }
            MSG msg{};
            if (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
                if (msg.message == WM_QUIT) break;
                if (msg.message == WM_HOTKEY) deliver(static_cast<int>(msg.wParam));
                else DispatchMessageW(&msg);
            }
        }
        std::lock_guard guard(mutex_);
        stopping_ = true;
        clearLocked();
        completed_.notify_all();
    }
};

} // namespace electrobun
