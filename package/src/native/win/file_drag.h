#pragma once

#include <windows.h>
#include <cstdint>
#include <ole2.h>
#include <shlobj.h>
#include <wrl.h>
#include <filesystem>
#include <string>
#include <vector>
#include "../shared/windows_dpi.h"
#include "../shared/windows_utf.h"

#pragma comment(lib, "uuid.lib")

namespace electrobun::file_drag {
using Microsoft::WRL::ComPtr;
using Deliver = uint32_t (*)(uint32_t, uint64_t, double, double, uint32_t, const char*);
using Done = void (*)(uint64_t, uint32_t, uint32_t);
constexpr uint32_t copy = 1, link = 2;
constexpr uint32_t maxFiles = 64, maxPath = 128 * 1024, maxTotal = 1024 * 1024;

inline uint32_t actions(DWORD effects) {
    return (effects & DROPEFFECT_COPY ? copy : 0) | (effects & DROPEFFECT_LINK ? link : 0);
}
inline DWORD effects(uint32_t mask) {
    return (mask & copy ? DROPEFFECT_COPY : 0) | (mask & link ? DROPEFFECT_LINK : 0);
}

inline FORMATETC format() {
    return {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
}

// Do not ask the source to render any data until an accepted Drop. Validate
// the whole list before handing the first borrowed UTF-8 path to Core.
inline bool readFiles(IDataObject* data, std::vector<std::string>& paths) {
    auto fmt = format();
    STGMEDIUM medium{};
    if (FAILED(data->GetData(&fmt, &medium))) return false;
    struct Release { STGMEDIUM* m; ~Release() { ReleaseStgMedium(m); } } release{&medium};
    if (medium.tymed != TYMED_HGLOBAL || !medium.hGlobal) return false;
    HDROP files = reinterpret_cast<HDROP>(medium.hGlobal);
    const UINT n = DragQueryFileW(files, 0xffffffff, nullptr, 0);
    if (!n || n > maxFiles) return false;
    size_t total = 0;
    for (UINT i = 0; i < n; ++i) {
        UINT len = DragQueryFileW(files, i, nullptr, 0);
        if (!len || len > 32767) return false;
        std::wstring path(len + 1, L'\0');
        if (DragQueryFileW(files, i, path.data(), len + 1) != len) return false;
        path.resize(len);
        if (!std::filesystem::path(path).is_absolute()) return false;
        auto& utf8 = paths.emplace_back();
        if (!wideToUtf8(path, utf8) || utf8.size() > maxPath || (total += utf8.size()) > maxTotal)
            return false;
    }
    return true;
}

class Target : public Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, IDropTarget> {
    HWND hwnd;
    uint32_t id;
    uint64_t generation;
    Deliver deliver;
    bool hasFiles = false;

    HRESULT negotiate(POINTL pt, DWORD* effect, IDataObject* data) noexcept {
        const uint64_t original = generation;
        const uint32_t offered = actions(*effect);
        *effect = DROPEFFECT_NONE;
        if (!offered || !deliver || !hasFiles) return S_OK;
        try {
            POINT local{pt.x, pt.y};
            if (!ScreenToClient(hwnd, &local)) return S_OK;
            const UINT dpi = windowsDpiForWindow(hwnd);
            const double x = physicalToLogicalCoordinate(local.x, dpi);
            const double y = physicalToLogicalCoordinate(local.y, dpi);
            uint32_t accepted = deliver(id, generation, x, y, offered, nullptr) & offered;
            if (!accepted || !deliver || original != generation) return S_OK;
            const uint32_t action = (accepted & copy) ? copy : link;
            if (data) {
                std::vector<std::string> paths;
                if (!readFiles(data, paths)) return S_OK;
                // GetData and the callbacks may reenter the event loop and detach.
                bool any = false;
                for (const auto& path : paths) {
                    if (!deliver || original != generation) break;
                    any |= (deliver(id, generation, x, y, action, path.c_str()) & action) != 0;
                }
                if (!any) return S_OK;
            }
            *effect = effects(action);
            return S_OK;
        } catch (...) { return E_FAIL; }
    }
public:
    Target(HWND window, uint32_t viewId, uint64_t gen, Deliver fn) :
        hwnd(window), id(viewId), generation(gen), deliver(fn) {}
    void replace(uint64_t gen, Deliver fn) { generation = gen; deliver = fn; hasFiles = false; }
    void retire() { deliver = nullptr; }
    HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
        ComPtr<Target> keepAlive(this);
        const auto original = generation;
        auto fmt = format();
        hasFiles = data && data->QueryGetData(&fmt) == S_OK && original == generation;
        return negotiate(pt, effect, nullptr);
    }
    HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL pt, DWORD* effect) override {
        ComPtr<Target> keepAlive(this);
        return negotiate(pt, effect, nullptr);
    }
    HRESULT STDMETHODCALLTYPE DragLeave() override { hasFiles = false; return S_OK; }
    HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
        ComPtr<Target> keepAlive(this);
        if (!data) hasFiles = false;
        const auto result = negotiate(pt, effect, data);
        hasFiles = false;
        return result;
    }
};

// Owned by the WGPU view, independently of UI handler installation.
// The receiver must be retired before its HWND is destroyed.
inline void detach(HWND hwnd, ComPtr<Target>& slot) {
    if (!slot) return;
    slot->retire();
    slot.Reset();
    RevokeDragDrop(hwnd);
    OleUninitialize();
}
inline uint32_t attach(HWND hwnd, ComPtr<Target>& slot, uint32_t id, uint64_t generation, Deliver deliver) {
    if (!deliver) { detach(hwnd, slot); return 0; }
    if (slot) { slot->replace(generation, deliver); return 0; }
    if (FAILED(OleInitialize(nullptr))) return 1;
    auto target = Microsoft::WRL::Make<Target>(hwnd, id, generation, deliver);
    if (target && SUCCEEDED(RegisterDragDrop(hwnd, target.Get()))) {
        slot = std::move(target);
        return 0;
    }
    OleUninitialize();
    return 4;
}

// The shell supplies CF_HDROP and the native shell item formats required by
// Explorer for link operations, including selections spanning directories.
inline ComPtr<IDataObject> shellData(const std::vector<std::wstring>& paths) {
    struct Items {
        PIDLIST_ABSOLUTE ids[maxFiles]{};
        ~Items() { for (auto id : ids) CoTaskMemFree(id); }
    } items;
    if (paths.empty() || paths.size() > maxFiles) return {};
    PCIDLIST_ABSOLUTE ids[maxFiles]{};
    for (size_t i = 0; i < paths.size(); ++i) {
        if (FAILED(SHParseDisplayName(paths[i].c_str(), nullptr, &items.ids[i], 0, nullptr))) return {};
        ids[i] = items.ids[i];
    }
    ComPtr<IShellItemArray> array;
    ComPtr<IDataObject> data;
    if (FAILED(SHCreateShellItemArrayFromIDLists(static_cast<UINT>(paths.size()), ids, &array)) ||
        FAILED(array->BindToHandler(nullptr, BHID_DataObject, IID_PPV_ARGS(&data)))) return {};
    return data;
}

inline bool ownsGesture(HWND hwnd) {
    // uiViewWndProc captures on button down. Hovering over a second surface
    // with a button pressed cannot authorize it to export files.
    return GetCapture() == hwnd && (GetKeyState(VK_LBUTTON) & 0x8000);
}

// Browser input may be captured on a renderer thread. Require a capture
// belonging to the exact native child at authorization and again on launch.
inline HWND browserCapture(HWND child) {
    GUITHREADINFO info{sizeof(GUITHREADINFO)};
    if (!(GetAsyncKeyState(VK_LBUTTON) & 0x8000) ||
        GetForegroundWindow() != GetAncestor(child, GA_ROOT) || !GetGUIThreadInfo(0, &info)) return nullptr;
    return info.hwndCapture == child || IsChild(child, info.hwndCapture) ? info.hwndCapture : nullptr;
}

inline uint32_t start(HWND hwnd, const std::vector<std::wstring>& paths, uint32_t mask, uint32_t& action,
                      HWND browserOwner = nullptr) {
    auto active = [&] { return browserOwner ? browserCapture(hwnd) == browserOwner : ownsGesture(hwnd); };
    if (!active()) return 3;
    if (FAILED(OleInitialize(nullptr))) return 1;
    struct Cleanup { ~Cleanup() { OleUninitialize(); } } cleanup;
    auto data = shellData(paths);
    if (!data) return 4;
    if (!active()) return 3;
    if (!browserOwner || GetCapture() == browserOwner) ReleaseCapture();
    DWORD result = 0;
    HRESULT hr = SHDoDragDrop(hwnd, data.Get(), nullptr, effects(mask), &result);
    if (FAILED(hr)) return 4;
    if (hr != DRAGDROP_S_DROP || !(mask & actions(result))) return 3;
    action = (mask & actions(result) & copy) ? copy : link;
    return 0;
}
} // namespace electrobun::file_drag
