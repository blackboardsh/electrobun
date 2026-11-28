#pragma once

#include "callbacks.h"
#include <atomic>

namespace electrobun {

// Native menu generations keep their own handler. Core may copy the borrowed
// action for an asynchronous runtime without replacing that per-owner handler.
using MenuCallbackDispatcher = void (*)(StatusItemHandler, uint32_t, const char *);
inline std::atomic<MenuCallbackDispatcher> menuCallbackDispatcher{nullptr};

inline void configureMenuCallbackDispatcher(MenuCallbackDispatcher dispatcher) {
    menuCallbackDispatcher.store(dispatcher, std::memory_order_release);
}

inline void dispatchMenuCallback(StatusItemHandler handler, uint32_t id, const char *action) {
    if (!handler) return;
    if (const auto dispatcher = menuCallbackDispatcher.load(std::memory_order_acquire)) {
        dispatcher(handler, id, action ? action : "");
    } else {
        // Direct native-wrapper clients retain synchronous callback behavior.
        handler(id, action ? action : "");
    }
}

} // namespace electrobun
