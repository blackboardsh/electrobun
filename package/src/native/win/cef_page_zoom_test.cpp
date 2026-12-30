#include "cef_page_zoom.h"
#include <cassert>
#include <initializer_list>

struct Browser {
    double level = 0;
    int writes = 0;
    Browser* GetHost() { return this; }
    void SetZoomLevel(double value) { level = value; ++writes; }
    double GetZoomLevel() { return level; }
};

int main() {
    electrobun::CefPageZoom zoom;
    Browser created;
    Browser* browser = nullptr;
    assert(zoom.get(browser) == 1);
    zoom.apply(&created);
    assert(created.writes == 0);
    zoom.set(1.25, browser);
    zoom.set(1.5, browser);
    for (double invalid : {0., -1., double(NAN), double(INFINITY)}) zoom.set(invalid, browser);
    assert(zoom.get(browser) == 1.5);
    browser = &created;
    zoom.apply(browser);
    assert(std::abs(zoom.get(browser) - 1.5) < 1e-10);
    for (int commit = 0; commit < 2; ++commit) {
        browser->level = 0;
        zoom.apply(browser);
        assert(std::abs(zoom.get(browser) - 1.5) < 1e-10);
    }
    zoom.set(1, browser);
    assert(browser->level == 0);
}
