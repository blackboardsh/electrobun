#pragma once
#include <cmath>

namespace electrobun {

// UI-thread state shared by one view and its client. Until the application
// requests a factor, leave Chromium's per-origin zoom preferences alone.
class CefPageZoom {
    double requested = 0.0;
public:
    template<class Browser>
    void set(double factor, Browser browser) {
        if (!std::isfinite(factor) || factor <= 0.0) return;
        requested = factor;
        apply(browser);
    }

    template<class Browser>
    void apply(Browser browser) const {
        if (requested && browser)
            browser->GetHost()->SetZoomLevel(std::log(requested) / std::log(1.2));
    }

    template<class Browser>
    double get(Browser browser) const {
        if (browser) return std::pow(1.2, browser->GetHost()->GetZoomLevel());
        return requested ? requested : 1.0;
    }
};

} // namespace electrobun
