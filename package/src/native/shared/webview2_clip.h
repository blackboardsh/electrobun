#pragma once

#include "webview2_window.h"
#include <vector>

namespace electrobun {

// Applying a region to Chromium's internal D3D windows does not clip the
// controller reliably. Parent just this controller inside a window we own.
// Its client origin stays at (0,0) in the shared container, so controller
// bounds, DPI and pointer coordinates retain their normal meaning.
class WebView2Clip {
    static constexpr const wchar_t* owner = L"Electrobun.WebView2.Clip";
    HWND host_ = nullptr;

public:
    WebView2Clip() = default;
    WebView2Clip(const WebView2Clip&) = delete;
    WebView2Clip& operator=(const WebView2Clip&) = delete;
    ~WebView2Clip() { reset(); }

    HWND host() const {
        return host_ && IsWindow(host_) && GetPropW(host_, owner) == this ? host_ : nullptr;
    }

    void reset() {
        if (HWND owned = host()) {
            RemovePropW(owned, owner);
            DestroyWindow(owned);
        }
        host_ = nullptr;
    }

    bool attach(ICoreWebView2Controller* controller, HWND container, const WebView2Window& window) {
        if (host()) return window.get(host()) != nullptr;
        const HWND child = window.get(container);
        if (!controller || !child) return false;
        const HWND previous = GetWindow(child, GW_HWNDPREV);
        HWND clip = CreateWindowExW(0, L"STATIC", L"",
            WS_CHILD | WS_CLIPCHILDREN | WS_CLIPSIBLINGS | SS_NOTIFY,
            0, 0, 0, 0, container, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!clip) return false;
        if (!SetPropW(clip, owner, this)) {
            DestroyWindow(clip);
            return false;
        }
        host_ = clip;
        if (FAILED(controller->put_ParentWindow(clip)) || !window.get(clip)) {
            // Do not destroy a parent that still owns the controller.
            if (FAILED(controller->put_ParentWindow(container))) controller->Close();
            reset();
            return false;
        }
        SetWindowPos(clip, previous ? previous : HWND_TOP, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        return true;
    }

    // All coordinates are physical pixels. Region subtraction naturally
    // clips out-of-bounds rectangles and unions overlapping cutouts.
    bool update(RECT bounds, const std::vector<RECT>& holes) {
        const HWND clip = host();
        if (!clip) return false;
        HRGN visible = CreateRectRgnIndirect(&bounds);
        if (!visible) return false;
        for (const RECT& rect : holes) {
            HRGN hole = CreateRectRgnIndirect(&rect);
            if (!hole || CombineRgn(visible, visible, hole, RGN_DIFF) == 0) {
                if (hole) DeleteObject(hole);
                DeleteObject(visible);
                return false;
            }
            DeleteObject(hole);
        }
        // Keep the host large enough even when a fixed view extends beyond
        // the current client area. Its parent clips the outer edges.
        if (!SetWindowPos(clip, nullptr, 0, 0, bounds.right > 0 ? bounds.right : 1,
                          bounds.bottom > 0 ? bounds.bottom : 1, SWP_NOZORDER | SWP_NOACTIVATE) ||
            !SetWindowRgn(clip, visible, TRUE)) {
            DeleteObject(visible);
            return false;
        }
        return true; // The compositor owns visible after SetWindowRgn.
    }

    void passthrough(bool enabled) {
        if (HWND clip = host()) {
            LONG_PTR style = GetWindowLongPtrW(clip, GWL_EXSTYLE);
            SetWindowLongPtrW(clip, GWL_EXSTYLE,
                enabled ? style | WS_EX_TRANSPARENT : style & ~WS_EX_TRANSPARENT);
        }
    }
};
} // namespace electrobun
