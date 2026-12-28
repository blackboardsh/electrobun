#pragma once

#include <X11/Xlib.h>
#include <algorithm>
#include <cstdlib>
#include <memory>
#include <utility>

namespace electrobun {

// One per private X11 connection. Both attach and dispatch run on the CEF
// UI thread. The view owns its registration, so releasing an older view
// cannot disconnect its replacement, even if a window ID is reused.
template<class Client>
class X11OSRInput {
public:
    struct Target {
        explicit Target(Client client) : client(std::move(client)) {}
        Client client;

        int clickCount(const XButtonEvent& event, bool pressed) {
            if (!pressed) return std::max(1, count);
            const bool repeated =
                button == event.button &&
                time && event.time >= time && event.time - time <= 500 &&
                std::abs(event.x - x) <= 4 && std::abs(event.y - y) <= 4;
            count = repeated ? std::min(count + 1, 3) : 1;
            button = event.button;
            time = event.time;
            x = event.x;
            y = event.y;
            return count;
        }

    private:
        unsigned int button = 0;
        Time time = 0;
        int x = 0, y = 0, count = 0;
    };

    std::shared_ptr<Target> attach(Client client) {
        auto target = std::make_shared<Target>(std::move(client));
        active = target;
        return target;
    }

    std::shared_ptr<Target> current() const { return active.lock(); }

private:
    std::weak_ptr<Target> active;
};

} // namespace electrobun
