#pragma once

#include <Windows.h>
#include <WebView2.h>
#include <wrl.h>
#include <cwchar>
#include <cstdint>
#include <filesystem>
#include <map>
#include <memory>
#include <string>
#include "windows_utf.h"

namespace electrobun {

using DownloadObserver = uint32_t (*)(uint32_t, uint32_t, uint32_t, uint32_t, int64_t, int64_t,
                                      const char*, const char*, const char*, const char*);

inline HRESULT cancelWebView2Download(ICoreWebView2DownloadStartingEventArgs* args) {
    // Handled hides the UI but doesn't cancel the file write.
    HRESULT result = args->put_Cancel(TRUE);
    if (FAILED(result)) {
        Microsoft::WRL::ComPtr<ICoreWebView2DownloadOperation> op;
        if (SUCCEEDED(args->get_DownloadOperation(&op)) && op) result = op->Cancel();
    }
    const HRESULT hidden = args->put_Handled(TRUE);
    return FAILED(result) ? result : hidden;
}

// All operations and callbacks run on the controller's STA. WebView2 owns
// event handlers; they only retain a weak reference back to this view.
class WebView2Downloads : public std::enable_shared_from_this<WebView2Downloads> {
    template<class T> using ComPtr = Microsoft::WRL::ComPtr<T>;
    using Path = std::filesystem::path;
    enum Phase : uint32_t { requested, started, progress, completed, cancelled, failed, paused };
    struct Request {
        uint32_t id;
        ComPtr<ICoreWebView2DownloadStartingEventArgs> args;
        ComPtr<ICoreWebView2Deferral> deferral;
        ComPtr<ICoreWebView2DownloadOperation> op;
        EventRegistrationToken state{}, bytes{};
        bool watchingState = false, watchingBytes = false, suspended = false;
        UINT_PTR timer = 0;
        std::string url, filename, destination;
        Path target, staging, directory;
    };
    using Item = std::shared_ptr<Request>;
    struct Deadline {
        std::weak_ptr<WebView2Downloads> owner;
        uint32_t id;
        ULONGLONG due;
    };
    inline static std::map<UINT_PTR, Deadline> timers;
    struct Cleanup {
        Path directory, staging;
        unsigned remaining = 5;

        bool remove() const {
            if (!staging.empty()) DeleteFileW(staging.c_str());
            return RemoveDirectoryW(directory.c_str()) || GetLastError() == ERROR_PATH_NOT_FOUND ||
                GetLastError() == ERROR_FILE_NOT_FOUND;
        }
    };
    inline static std::map<UINT_PTR, Cleanup> pendingCleanup;
    static void CALLBACK retryCleanup(HWND, UINT, UINT_PTR key, DWORD) {
        auto it = pendingCleanup.find(key);
        if (it == pendingCleanup.end()) return;
        if (it->second.remove() || --it->second.remaining == 0) {
            KillTimer(nullptr, key);
            pendingCleanup.erase(it);
        }
    }
    const uint32_t viewId;
    const DownloadObserver observer;
    const UINT timeout;
    uint32_t next = 1;
    bool closed = false;
    std::map<uint32_t, Item> live;

    static void CALLBACK expire(HWND, UINT, UINT_PTR key, DWORD) {
        auto it = timers.find(key);
        // A stale WM_TIMER can arrive after its numeric ID was reused.
        if (it == timers.end() || GetTickCount64() < it->second.due) return;
        if (auto owner = it->second.owner.lock()) owner->control(it->second.id, 2, nullptr);
        else {
            KillTimer(nullptr, key);
            timers.erase(it);
        }
    }

    static void disarm(Request& r) {
        if (r.timer) {
            KillTimer(nullptr, r.timer);
            timers.erase(r.timer);
            r.timer = 0;
        }
    }

    uint32_t notify(const Item& r, Phase phase, const char* error = nullptr) {
        int64_t received = 0, total = -1;
        if (FAILED(r->op->get_BytesReceived(&received)) || received < 0) received = 0;
        if (FAILED(r->op->get_TotalBytesToReceive(&total)) || total < 0) total = -1;
        BOOL resume = FALSE;
        if (phase == paused) r->op->get_CanResume(&resume);
        COREWEBVIEW2_DOWNLOAD_STATE state;
        const bool canPause = (phase == started || phase == progress) &&
            SUCCEEDED(r->op->get_State(&state)) && state == COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS;
        const uint32_t caps = canPause ? 1 : resume ? 2 : 0;
        return observer(viewId, r->id, phase, caps, received, total, r->url.c_str(),
            r->filename.c_str(), r->destination.c_str(), error);
    }

    void finish(Item r, Phase phase, const char* error = nullptr) {
        // Retire before COM calls and notification, both of which can reenter.
        if (!live.erase(r->id)) return;
        disarm(*r);
        if (r->watchingState) r->op->remove_StateChanged(r->state);
        if (r->watchingBytes) r->op->remove_BytesReceivedChanged(r->bytes);
        if (r->deferral) {
            cancelWebView2Download(r->args.Get());
            r->deferral->Complete();
        } else if (phase != completed) {
            r->op->Cancel();
        }
        if (!r->staging.empty()) {
            // Publish only once, without MOVEFILE_REPLACE_EXISTING. Even a
            // new file created during a transfer must win the race.
            if (phase == completed && !MoveFileW(r->staging.c_str(), r->target.c_str())) {
                phase = failed;
                error = "Cannot publish download without overwriting";
            }
            // Chromium releases its partial file asynchronously on cancel.
            // Retry only our exact paths, never recurse through the directory
            // or keep the view, operation or observer alive during cleanup.
            Cleanup cleanup{std::move(r->directory), phase == completed ? Path{} : std::move(r->staging)};
            // Even a successful immediate removal may race the browser
            // creating its partial file, which recreates the parent folder.
            if (!cleanup.remove() || (phase == cancelled && !r->deferral)) {
                if (auto timer = SetTimer(nullptr, 0, 500, retryCleanup)) {
                    try { pendingCleanup.emplace(timer, std::move(cleanup)); }
                    catch (...) { KillTimer(nullptr, timer); }
                }
            }
        }
        notify(r, phase, error);
    }

    void changed(uint32_t id, bool bytes) {
        auto it = live.find(id);
        if (it == live.end()) return;
        Item r = it->second;
        if (r->deferral) return;
        COREWEBVIEW2_DOWNLOAD_STATE state;
        if (FAILED(r->op->get_State(&state))) return finish(r, failed, "Download state unavailable");
        if (state == COREWEBVIEW2_DOWNLOAD_STATE_COMPLETED) return finish(r, completed);
        if (state == COREWEBVIEW2_DOWNLOAD_STATE_INTERRUPTED) {
            COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON why{};
            r->op->get_InterruptReason(&why);
            if (why == COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_CANCELED)
                return finish(r, cancelled);
            BOOL resume = FALSE;
            if (FAILED(r->op->get_CanResume(&resume)) || !resume)
                return finish(r, failed, "Download interrupted");
            if (r->suspended) return;
            r->suspended = true;
            if (notify(r, paused)) finish(r, cancelled);
        } else if (bytes || r->suspended) {
            r->suspended = false;
            if (notify(r, progress)) finish(r, cancelled);
        }
    }

    uint32_t approve(Item r, const char* destination) {
        if (!r->deferral) return 5;
        std::wstring path;
        if (!utf8ToWide(destination, path)) return 5;
        Path target(path);
        if (!target.is_absolute() || !target.has_filename() || target.filename() == L"." ||
            target.filename() == L".." || target.filename().native().find_first_of(L":*?\"<>|") != std::wstring::npos)
            return 5;
        if (GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES) return 2;

        GUID guid;
        wchar_t name[40];
        if (FAILED(CoCreateGuid(&guid)) || !StringFromGUID2(guid, name, 40)) return 4;
        Path directory = target.parent_path() / (std::wstring(L".electrobun-") + name);
        auto staging = directory / target.filename();
        if (!CreateDirectoryW(directory.c_str(), nullptr)) return 4;
        r->directory = std::move(directory);
        r->staging = std::move(staging);
        r->target = std::move(target);
        auto state = Microsoft::WRL::Callback<ICoreWebView2StateChangedEventHandler>(
            [owner = weak_from_this(), id = r->id](ICoreWebView2DownloadOperation*, IUnknown*) -> HRESULT {
                if (auto session = owner.lock()) session->changed(id, false);
                return S_OK;
            });
        auto bytes = Microsoft::WRL::Callback<ICoreWebView2BytesReceivedChangedEventHandler>(
            [owner = weak_from_this(), id = r->id](ICoreWebView2DownloadOperation*, IUnknown*) -> HRESULT {
                if (auto session = owner.lock()) session->changed(id, true);
                return S_OK;
            });
        r->watchingState = state && SUCCEEDED(r->op->add_StateChanged(state.Get(), &r->state));
        r->watchingBytes = bytes && SUCCEEDED(r->op->add_BytesReceivedChanged(bytes.Get(), &r->bytes));
        if (!r->watchingState || !r->watchingBytes || FAILED(r->args->put_ResultFilePath(r->staging.c_str()))) {
            finish(r, failed, "Cannot prepare download");
            return 4;
        }
        disarm(*r);
        r->destination = destination;
        const HRESULT result = r->deferral->Complete();
        r->deferral.Reset();
        r->args.Reset();
        if (FAILED(result)) {
            finish(r, failed, "Download approval failed");
            return 4;
        }
        if (!live.contains(r->id)) return 9;
        if (notify(r, started)) finish(r, cancelled);
        // A small transfer may already be terminal before the next event.
        changed(r->id, false);
        return 0;
    }

public:
    WebView2Downloads(uint32_t view, DownloadObserver fn, UINT timeoutMs = 30000)
        : viewId(view), observer(fn), timeout(timeoutMs) {}

    HRESULT request(ICoreWebView2DownloadStartingEventArgs* args) {
        if (closed || !next || live.size() >= 16) return cancelWebView2Download(args);
        Item r;
        try {
            r = std::make_shared<Request>();
            if (FAILED(args->put_Handled(TRUE)) || FAILED(args->get_DownloadOperation(&r->op)) || !r->op)
                return cancelWebView2Download(args);
            struct Text {
                wchar_t* value = nullptr;
                ~Text() { CoTaskMemFree(value); }
            } uri, path;
            // Bound conversion before allocating a second copy of a data URL.
            if (FAILED(r->op->get_Uri(&uri.value)) || !uri.value || wcsnlen(uri.value, 16385) > 16384 ||
                !wideToUtf8(uri.value, r->url) || r->url.empty() || r->url.size() > 16384)
                return cancelWebView2Download(args);
            if (SUCCEEDED(args->get_ResultFilePath(&path.value)) && path.value)
                wideToUtf8(Path(path.value).filename().native(), r->filename);

            r->args = args;
            r->id = next++;
            live.emplace(r->id, r);
            const auto due = GetTickCount64() + timeout;
            r->timer = SetTimer(nullptr, 0, timeout, expire);
            if (r->timer) timers.emplace(r->timer, Deadline{weak_from_this(), r->id, due});
        } catch (...) {
            if (r) {
                disarm(*r);
                live.erase(r->id);
            }
            return cancelWebView2Download(args);
        }
        if (!r->timer || FAILED(args->GetDeferral(&r->deferral)) || !r->deferral) {
            disarm(*r);
            live.erase(r->id);
            return cancelWebView2Download(args);
        }
        if (notify(r, requested)) finish(r, cancelled);
        return S_OK;
    }

    uint32_t control(uint32_t id, uint32_t action, const char* path) {
        auto it = live.find(id);
        if (it == live.end()) return 6;
        Item r = it->second;
        if (action == 1) {
            try { return path ? approve(r, path) : 5; }
            catch (...) { finish(r, failed, "Download preparation failed"); return 4; }
        }
        if (path) return 5;
        if (action == 2) {
            finish(r, cancelled);
            return 0;
        }
        if (r->deferral) return 1;
        if (action == 3) return !r->suspended && SUCCEEDED(r->op->Pause()) ? 0 : 1;
        if (action == 4) return r->suspended && SUCCEEDED(r->op->Resume()) ? 0 : 1;
        return 5;
    }

    void shutdown() {
        closed = true;
        while (!live.empty()) finish(live.begin()->second, cancelled);
    }
};

} // namespace electrobun
