#include "../glx_errors.h"
#include <cassert>

int main() {
    int gtk, other;
    for (int base = 156; base <= 158; base += 2) {
        electrobun::GlxErrors glx{&gtk, 150, base};
        assert(glx.isWindowTeardown(&gtk, 150, 32, base + 12));
        assert(glx.isWindowTeardown(&gtk, 150, 32, base + 2));
        assert(!glx.isWindowTeardown(&gtk, 150, 32, base + 1));
        assert(!glx.isWindowTeardown(&gtk, 150, 31, base + 12));
        assert(!glx.isWindowTeardown(&gtk, 151, 32, base + 12));
        assert(!glx.isWindowTeardown(&other, 150, 32, base + 12));
    }
    assert(!electrobun::GlxErrors{}.isWindowTeardown(&gtk, 0, 32, 12));
}
