#pragma once

#include <X11/Xlib.h>
#include <X11/keysym.h>
#include <glib-unix.h>
#include <charconv>
#include <map>
#include <mutex>
#include <string>
#include "../shared/accelerator_parser.h"

namespace electrobun::shortcuts {

// Helper to get X11 keysym from key string
inline KeySym getKeySym(const std::string& lowerKey) {
    // Letters
    if (lowerKey.length() == 1 && lowerKey[0] >= 'a' && lowerKey[0] <= 'z') {
        return XK_a + (lowerKey[0] - 'a');
    }
    // Numbers
    if (lowerKey.length() == 1 && lowerKey[0] >= '0' && lowerKey[0] <= '9') {
        return XK_0 + (lowerKey[0] - '0');
    }
    // Function keys (F1-F24)
    if (lowerKey.length() >= 2 && lowerKey[0] == 'f') {
        int n = 0;
        const char* end = lowerKey.data() + lowerKey.size();
        auto result = std::from_chars(lowerKey.data() + 1, end, n);
        if (result.ec == std::errc{} && result.ptr == end && n >= 1 && n <= 24)
            return XK_F1 + (n - 1);
    }
    // Special keys
    if (lowerKey == "space" || lowerKey == " ") return XK_space;
    if (lowerKey == "return" || lowerKey == "enter") return XK_Return;
    if (lowerKey == "tab") return XK_Tab;
    if (lowerKey == "escape" || lowerKey == "esc") return XK_Escape;
    if (lowerKey == "backspace") return XK_BackSpace;
    if (lowerKey == "delete") return XK_Delete;
    if (lowerKey == "insert") return XK_Insert;
    if (lowerKey == "up") return XK_Up;
    if (lowerKey == "down") return XK_Down;
    if (lowerKey == "left") return XK_Left;
    if (lowerKey == "right") return XK_Right;
    if (lowerKey == "home") return XK_Home;
    if (lowerKey == "end") return XK_End;
    if (lowerKey == "pageup") return XK_Page_Up;
    if (lowerKey == "pagedown") return XK_Page_Down;
    if (lowerKey == "print") return XK_Print;
    // Additional special keys
    if (lowerKey == "scrolllock") return XK_Scroll_Lock;
    if (lowerKey == "pause") return XK_Pause;
    if (lowerKey == "break") return XK_Break;
    if (lowerKey == "sysreq") return XK_Sys_Req;
    if (lowerKey == "numlock") return XK_Num_Lock;
    if (lowerKey == "capslock") return XK_Caps_Lock;
    if (lowerKey == "menu") return XK_Menu;
    if (lowerKey == "apps") return XK_Menu;  // Same as Menu
    if (lowerKey == "printscreen") return XK_Print;
    if (lowerKey == "cancel") return XK_Cancel;
    // Media keys (may not be available on all systems)
    if (lowerKey == "mediaselect") return XK_Select;  // Closest equivalent
    if (lowerKey == "calculator") return 0x1008ff1d;  // XF86Calculator
    if (lowerKey == "sleep") return 0x1008ff2f;  // XF86Sleep
    // Symbols
    if (lowerKey == "-") return XK_minus;
    if (lowerKey == "=") return XK_equal;
    if (lowerKey == "[") return XK_bracketleft;
    if (lowerKey == "]") return XK_bracketright;
    if (lowerKey == "\\") return XK_backslash;
    if (lowerKey == ";") return XK_semicolon;
    if (lowerKey == "'") return XK_apostrophe;
    if (lowerKey == ",") return XK_comma;
    if (lowerKey == ".") return XK_period;
    if (lowerKey == "/") return XK_slash;
    if (lowerKey == "`") return XK_grave;

    return NoSymbol;
}

// Parse modifiers from accelerator string for X11 shortcuts using the
// shared cross-platform parser. Returns X11 modifier mask.
inline unsigned int parseX11Modifiers(const std::string& accelerator, std::string& outKey) {
    auto parts = electrobun::parseAccelerator(accelerator);
    outKey = parts.key;

    unsigned int modifiers = 0;
    if (parts.commandOrControl || parts.command || parts.control) modifiers |= ControlMask;
    if (parts.alt)                                                modifiers |= Mod1Mask;
    if (parts.shift)                                              modifiers |= ShiftMask;
    if (parts.super)                                              modifiers |= Mod4Mask;
    return modifiers;
}

// Registrations may arrive on SDK threads before the GTK or CEF event loop
// starts. Own a separate X connection, attach it to the shared GLib context,
// and never wait for a synchronous main-thread dispatch during teardown.
class Controller {
public:
    using Callback = void (*)(const char*);
    using OpenDisplay = Display* (*)(const char*);
    explicit Controller(OpenDisplay openDisplay = XOpenDisplay) : open_(openDisplay) {}

    void listen(Callback callback) {
        std::lock_guard lock(mutex_);
        if (state_ == State::stopped) return;
        // The first listener enables registration. Clearing it later only
        // suspends delivery. Existing grabs remain valid until removed.
        if (callback) state_ = State::initialized;
        callback_ = callback;
    }

    bool add(const char* accelerator) {
        if (!accelerator || !*accelerator) return false;
        std::string key;
        const auto modifiers = parseX11Modifiers(accelerator, key);
        const auto sym = getKeySym(key);
        if (sym == NoSymbol) return false;

        std::lock_guard lock(mutex_);
        if (state_ != State::initialized || shortcuts_.count(accelerator)) return false;
        if (!display_) display_ = open_(nullptr);
        if (!display_) return false;
        const KeyCode code = XKeysymToKeycode(display_, sym);
        if (!code) {
            if (shortcuts_.empty()) closeLocked();
            else armLocked();
            return false;
        }

        const Binding binding{code, modifiers};
        grabLocked(binding, true);
        shortcuts_.emplace(accelerator, binding);
        if (!source_) {
            source_ = g_unix_fd_source_new(ConnectionNumber(display_), G_IO_IN);
            g_source_set_name(source_, "Electrobun global shortcuts");
            g_source_set_callback(source_, G_SOURCE_FUNC(onReadable), this, nullptr);
            g_source_attach(source_, nullptr);
        }
        armLocked();
        return true;
    }

    bool remove(const char* accelerator) {
        if (!accelerator) return false;
        std::lock_guard lock(mutex_);
        auto it = shortcuts_.find(accelerator);
        if (it == shortcuts_.end()) return false;
        if (shortcuts_.size() == 1) {
            closeLocked();
        } else {
            grabLocked(it->second, false);
            shortcuts_.erase(it);
            armLocked();
        }
        return true;
    }

    bool contains(const char* accelerator) {
        std::lock_guard lock(mutex_);
        return accelerator && shortcuts_.count(accelerator);
    }

    void clear() {
        std::lock_guard lock(mutex_);
        closeLocked();
    }

    void stop() {
        std::lock_guard lock(mutex_);
        state_ = State::stopped;
        callback_ = nullptr;
        closeLocked();
    }

private:
    struct Binding {
        KeyCode code;
        unsigned int modifiers;
    };
    std::mutex mutex_;
    OpenDisplay open_;
    Callback callback_ = nullptr;
    enum class State { waiting, initialized, stopped };
    State state_ = State::waiting;
    Display* display_ = nullptr;
    GSource* source_ = nullptr;
    std::map<std::string, Binding> shortcuts_;

    void grabLocked(Binding binding, bool grab) {
        const Window root = DefaultRootWindow(display_);
        for (unsigned int locks : {0, Mod2Mask, LockMask, Mod2Mask | LockMask}) {
            const unsigned int mods = binding.modifiers | locks;
            if (grab)
                XGrabKey(display_, binding.code, mods, root, True, GrabModeAsync, GrabModeAsync);
            else
                XUngrabKey(display_, binding.code, mods, root);
        }
        XFlush(display_);
    }

    void closeLocked() {
        if (source_) {
            g_source_destroy(source_);
            g_source_unref(source_);
            source_ = nullptr;
        }
        if (display_) {
            XCloseDisplay(display_); // Releases every passive grab on this connection.
            display_ = nullptr;
        }
        shortcuts_.clear();
    }

    void armLocked() {
        // Xlib may have read several events at once, including during a
        // registration. Do not wait for another fd edge to deliver them.
        g_source_set_ready_time(source_, XEventsQueued(display_, QueuedAlready) ? 0 : -1);
    }

    static gboolean onReadable(gint, GIOCondition condition, gpointer data) {
        auto& self = *static_cast<Controller*>(data);
        Callback callback = nullptr;
        std::string accelerator;
        {
            std::lock_guard lock(self.mutex_);
            // An older dispatch may outlive unregisterAll and re-registration,
            // even when Xlib reuses the same file descriptor.
            if (g_main_current_source() != self.source_) return G_SOURCE_REMOVE;
            if (condition & (G_IO_ERR | G_IO_HUP | G_IO_NVAL)) {
                self.closeLocked();
                return G_SOURCE_REMOVE;
            }
            if (XPending(self.display_)) {
                XEvent event;
                XNextEvent(self.display_, &event);
                if (event.type == KeyPress) {
                    const auto mods = event.xkey.state & (ControlMask | ShiftMask | Mod1Mask | Mod4Mask);
                    for (const auto& [name, binding] : self.shortcuts_) {
                        if (binding.code == event.xkey.keycode && binding.modifiers == mods) {
                            accelerator = name;
                            callback = self.callback_;
                            break;
                        }
                    }
                }
            }
            self.armLocked();
        }
        // The SDK may unregister this accelerator, stop, or re-enter registration.
        if (callback) callback(accelerator.c_str());
        return G_SOURCE_CONTINUE;
    }
};

} // namespace electrobun::shortcuts
