#pragma once

#include <X11/Xlib.h>
#include <glib.h>
#include <map>
#include <mutex>
#include <string>

namespace electrobun::shortcuts {

// Registrations may arrive on SDK threads before the GTK or CEF event loop
// starts. Own a separate X connection, attach it to the shared GLib context,
// and never wait for a synchronous main-thread dispatch during teardown.
class __attribute__((visibility("hidden"))) Controller {
public:
    using Callback = void (*)(const char*);
    using OpenDisplay = Display* (*)(const char*);
    explicit Controller(OpenDisplay openDisplay = XOpenDisplay) : open_(openDisplay) {}

    void listen(Callback callback);
    bool add(const char* accelerator);
    bool remove(const char* accelerator);
    bool contains(const char* accelerator);
    void clear();
    void stop();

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

    void grabLocked(Binding binding, bool grab);
    void closeLocked();
    void armLocked();
    static gboolean onReadable(gint, GIOCondition condition, gpointer data);
};

} // namespace electrobun::shortcuts
