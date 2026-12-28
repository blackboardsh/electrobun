#pragma once
#include "../shared/windows_dpi.h"

namespace electrobun {

// HWND_MESSAGE never receives broadcast messages. Keep one invisible
// top-level window only while an app is subscribed, including tray-only apps.
class DisplayObserver {
public:
    using Handler = void (*)();
    static bool sameLayout(const std::vector<WindowsLogicalMonitor>& a,
                           const std::vector<WindowsLogicalMonitor>& b) {
        if (a.size() != b.size()) return false;
        for (const auto& x : a) {
            const auto it = std::find_if(b.begin(), b.end(),
                [&](const auto& y) { return x.handle == y.handle; });
            if (it == b.end() || x.dpi != it->dpi || x.primary != it->primary ||
                !EqualRect(&x.physicalBounds, &it->physicalBounds) ||
                !EqualRect(&x.physicalWorkArea, &it->physicalWorkArea)) return false;
        }
        return true;
    }

    // All fields and calls are confined to the dispatcher thread.
    bool set(HINSTANCE module, Handler next) {
        if (!next) {
            handler = nullptr;
            if (window) DestroyWindow(window);
            window = nullptr;
            queued = false;
            snapshot.clear();
            return true;
        }
        if (!window) {
            WNDCLASSW wc{};
            wc.lpfnWndProc = proc;
            wc.hInstance = module;
            wc.lpszClassName = L"ElectrobunDisplayObserver";
            if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
            window = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, wc.lpszClassName,
                L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, module, nullptr);
            if (!window) return false;
            SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
            snapshot = windowsLogicalMonitors();
        }
        handler = next;
        return true;
    }

    void schedule() {
        if (handler && !queued) queued = PostMessageW(window, refresh, 0, 0) != FALSE;
    }

private:
    static constexpr UINT refresh = WM_APP + 1;
    HWND window = nullptr;
    Handler handler = nullptr;
    bool queued = false;
    std::vector<WindowsLogicalMonitor> snapshot;

    static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        auto* self = reinterpret_cast<DisplayObserver*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (self && (msg == WM_DISPLAYCHANGE || msg == WM_SETTINGCHANGE || msg == WM_DPICHANGED))
            self->schedule();
        if (self && msg == refresh) {
            self->queued = false;
            auto current = windowsLogicalMonitors();
            if (!sameLayout(self->snapshot, current)) {
                self->snapshot.swap(current);
                // May synchronously unsubscribe and destroy this HWND.
                if (auto wake = self->handler) wake();
            }
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
};

} // namespace electrobun
