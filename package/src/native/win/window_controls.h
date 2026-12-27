#pragma once
#include "../shared/windows_dpi.h"
#include <cstdint>

namespace electrobun {

struct ContentLimits {
    double minWidth, minHeight, maxWidth, maxHeight;

    bool valid() const {
        for (double d : {minWidth, minHeight, maxWidth, maxHeight}) {
            if (!std::isfinite(d) || d < 0 || d > 1000000) return false;
        }
        return (!maxWidth || maxWidth >= minWidth) && (!maxHeight || maxHeight >= minHeight);
    }

    bool active() const { return minWidth || minHeight || maxWidth || maxHeight; }

    void apply(MINMAXINFO& info, UINT dpi, LONG borderX, LONG borderY) const {
        auto axis = [dpi](LONG& minimum, LONG& maximum, LONG& zoom,
                          double lo, double hi, LONG border) {
            if (lo) minimum = border + logicalToPhysicalSize(lo, dpi);
            if (hi) {
                maximum = border + logicalToPhysicalSize(hi, dpi);
                if (zoom > maximum) zoom = maximum;
                if (!lo) minimum = (std::min)(minimum, maximum);
            }
            if (lo && maximum < minimum) maximum = minimum;
        };
        axis(info.ptMinTrackSize.x, info.ptMaxTrackSize.x, info.ptMaxSize.x, minWidth, maxWidth, borderX);
        axis(info.ptMinTrackSize.y, info.ptMaxTrackSize.y, info.ptMaxSize.y, minHeight, maxHeight, borderY);
    }

    // Use the actual non-client insets. AdjustWindowRectExForDpi cannot
    // account for hidden-inset chrome or a menu wrapping onto another line.
    bool applyToWindow(HWND window, MINMAXINFO& info) const {
        RECT frame{}, client{};
        if (!GetWindowRect(window, &frame) || !GetClientRect(window, &client)) return false;
        apply(info, windowsDpiForWindow(window),
            frame.right - frame.left - (client.right - client.left),
            frame.bottom - frame.top - (client.bottom - client.top));
        return true;
    }
};

struct WindowControls {
    ContentLimits limits;
    HWND owner;
    uint32_t ownerId;
    bool modal;
    bool disabledOwner;
    bool fullscreen;
    LONG restoreStyle;
    WINDOWPLACEMENT placement;
};

} // namespace electrobun
