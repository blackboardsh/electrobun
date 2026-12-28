#pragma once

#include <X11/Xlib.h>
#include <X11/keysym.h>

namespace electrobun {

// Linux reports the modifiers from just before the key transition. Collapse
// both physical Shift keys into the single DOM key held by a scene.
struct UIShiftInput {
    unsigned held = 0;

    template<class Send>
    bool route(XKeyEvent& key, unsigned mods, bool composing, Send send) {
        if (!key.keycode) return false; // XIM commit
        const KeySym symbol = XLookupKeysym(&key, 0);
        const unsigned side = symbol == XK_Shift_L ? 1u : symbol == XK_Shift_R ? 2u : 0u;
        if (!side) return false;
        const bool down = key.type == KeyPress;
        if (down && (composing || (mods & 14u))) return true;
        const bool wasDown = held != 0;
        if (down) held |= side;
        else held &= ~side;
        if (wasDown != (held != 0)) send(down ? mods | 1u : mods & ~1u, down);
        return true;
    }
};

} // namespace electrobun
