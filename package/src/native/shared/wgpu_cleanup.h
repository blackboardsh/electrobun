#pragma once

#include <chrono>

#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::wgpu {

// Embed this link in storage already owned by a pending callback. Only the
// exceptional path where that callback inherits cleanup needs a worker.
struct DeferredCleanup {
    DeferredCleanup* next;
    void (*run)(void*);
    void* context;
};

// Transfer ownership once. The task may delete the enclosing object on
// another thread even before deferCleanup returns. It must not throw.
void deferCleanup(DeferredCleanup& item, void (*run)(void*), void* context) noexcept;

// For tests after callback producers have stopped. Never wait on a callback
// stack, on the cleanup worker, or under a driver or module loader lock.
bool waitForCleanup(std::chrono::milliseconds timeout = std::chrono::seconds(5)) noexcept;

} // namespace electrobun::wgpu
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
