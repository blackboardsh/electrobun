#pragma once

#include "../shared/windows_utf.h"
#include <shobjidl.h>
#include <wrl/client.h>
#include <cstdint>
#include <memory>
#include <mutex>

namespace electrobun {

// Show pumps messages, including cancellation, in a nested STA loop. Only
// one dialog may enter it at a time, even for different owners.
class WindowsSaveAs {
public:
    using Done = void (*)(uint64_t, uint32_t, const char*);
    static constexpr UINT message = WM_APP + 0x327;

    void initialize(HWND target) {
        std::lock_guard<std::mutex> lock(mutex);
        dispatcher = target;
    }

    uint32_t start(HWND owner, uint32_t id, const char* folder, const char* filename,
                   const char* extensions, uint64_t token, Done done) {
        if (!owner || !folder || !filename || !extensions || !done) return 5;
        try {
            auto next = std::make_unique<Request>();
            next->owner = owner;
            next->id = id;
            next->token = token;
            next->done = done;
            if (!utf8ToWide(folder, next->folder) || !utf8ToWide(filename, next->filename) ||
                !next->filters(extensions)) return 5;
            std::lock_guard<std::mutex> lock(mutex);
            if (!dispatcher) return 1;
            if (request) return 8;
            if (!PostMessageW(dispatcher, message, token, 0)) return 4;
            request = std::move(next);
            return 0;
        } catch (...) {
            return 4;
        }
    }

    void cancel(uint64_t token) {
        std::lock_guard<std::mutex> lock(mutex);
        if (!request || request->token != token) return;
        request->cancelled = true;
        if (request->running) PostMessageW(dispatcher, message, token, 0);
    }

    // All methods below run on the UI thread. Never hold the lock across
    // COM calls or the completion callback, both of which can re-enter.
    void dispatch(uint64_t token, bool (*valid)(HWND, uint32_t)) {
        Request* current;
        {
            std::lock_guard<std::mutex> lock(mutex);
            current = request.get();
            if (!current || current->token != token) return;
            if (current->running) {
                if (!current->cancelled) return;
                current = nullptr;
            } else {
                current->running = true;
            }
        }
        if (!current) return closeActive();
        std::string path;
        uint32_t status = 4;
        try {
            if (!cancelled()) {
                status = valid(current->owner, current->id) ? show(*current, valid, path) : 6;
            }
        } catch (...) {
            status = 4;
        }
        complete(status, path);
    }

    void closeOwner(HWND owner, uint32_t id) {
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (!request || request->owner != owner || request->id != id) return;
            request->cancelled = true;
        }
        closeActive();
    }

    void shutdown() {
        bool running;
        {
            std::lock_guard<std::mutex> lock(mutex);
            dispatcher = nullptr;
            if (!request) return;
            running = request->running;
            request->cancelled = true;
        }
        if (running) closeActive();
        else complete(3, {});
    }

private:
    friend struct WindowsSaveAsTest;
    struct Request {
        HWND owner;
        uint32_t id;
        uint64_t token;
        Done done;
        std::wstring folder, filename, pattern, defaultExtension;
        bool cancelled = false;
        bool running = false;

        bool filters(std::string_view extensions) {
            if (extensions.empty()) return true;
            for (;;) {
                const auto comma = extensions.find(',');
                const auto ext = extensions.substr(0, comma);
                if (ext.empty() || ext.front() == '.' || ext.back() == '.' ||
                    ext.find("..") != std::string_view::npos ||
                    ext.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+-.") != std::string_view::npos)
                    return false;
                if (pattern.empty()) defaultExtension.assign(ext.begin(), ext.end());
                else pattern += L";";
                pattern += L"*.";
                pattern.append(ext.begin(), ext.end());
                if (comma == std::string_view::npos) return true;
                extensions.remove_prefix(comma + 1);
            }
        }

        HRESULT configure(IFileSaveDialog* dialog) const {
            FILEOPENDIALOGOPTIONS flags;
            HRESULT hr = dialog->GetOptions(&flags);
            if (FAILED(hr)) return hr;
            hr = dialog->SetOptions(flags | FOS_FORCEFILESYSTEM | FOS_OVERWRITEPROMPT |
                                    FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR);
            if (FAILED(hr)) return hr;
            if (!folder.empty()) {
                Microsoft::WRL::ComPtr<IShellItem> item;
                hr = SHCreateItemFromParsingName(folder.c_str(), nullptr, IID_PPV_ARGS(&item));
                if (FAILED(hr)) return hr;
                hr = dialog->SetFolder(item.Get());
                if (FAILED(hr)) return hr;
            }
            if (!pattern.empty()) {
                const COMDLG_FILTERSPEC filter{pattern.c_str(), pattern.c_str()};
                hr = dialog->SetFileTypes(1, &filter);
                if (FAILED(hr)) return hr;
                hr = dialog->SetDefaultExtension(defaultExtension.c_str());
                if (FAILED(hr)) return hr;
            }
            return filename.empty() ? S_OK : dialog->SetFileName(filename.c_str());
        }
    };

    std::mutex mutex;
    HWND dispatcher = nullptr;
    std::unique_ptr<Request> request;
    IFileSaveDialog* active = nullptr; // Borrowed only during Show on UI thread.

    bool cancelled() {
        std::lock_guard<std::mutex> lock(mutex);
        return request->cancelled;
    }

    void closeActive() {
        if (auto* dialog = active) {
            active = nullptr;
            // Close can return S_OK without ending Show during shell setup.
            // Post to the dialog itself so it can finish the current message.
            Microsoft::WRL::ComPtr<IOleWindow> window;
            HWND hwnd = nullptr;
            if (SUCCEEDED(dialog->QueryInterface(IID_PPV_ARGS(&window))) &&
                SUCCEEDED(window->GetWindow(&hwnd)) && hwnd &&
                PostMessageW(hwnd, WM_CLOSE, 0, 0)) return;
            dialog->Close(HRESULT_FROM_WIN32(ERROR_CANCELLED));
        }
    }

    void complete(uint32_t status, const std::string& path) {
        std::unique_ptr<Request> finished;
        {
            std::lock_guard<std::mutex> lock(mutex);
            finished = std::move(request);
        }
        if (finished->cancelled) status = 3;
        finished->done(finished->token, status, status == 0 ? path.c_str() : nullptr);
    }

    uint32_t show(const Request& current, bool (*valid)(HWND, uint32_t), std::string& path) {
        if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE))) return 4;
        struct Apartment { ~Apartment() { CoUninitialize(); } } apartment;
        Microsoft::WRL::ComPtr<IFileSaveDialog> dialog;
        if (FAILED(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(&dialog)))) return 4;
        if (FAILED(current.configure(dialog.Get()))) return 4;
        if (cancelled()) return 3;
        if (!valid(current.owner, current.id)) return 6;
        active = dialog.Get();
        const HRESULT hr = dialog->Show(current.owner);
        active = nullptr;
        if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return 3;
        if (FAILED(hr)) return hr == E_ACCESSDENIED ? 2 : 4;
        Microsoft::WRL::ComPtr<IShellItem> result;
        if (FAILED(dialog->GetResult(&result))) return 4;
        PWSTR raw = nullptr;
        if (FAILED(result->GetDisplayName(SIGDN_FILESYSPATH, &raw))) return 4;
        std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> owned(raw, CoTaskMemFree);
        return raw && wideToUtf8(raw, path) && !path.empty() ? 0 : 4;
    }
};

} // namespace electrobun
