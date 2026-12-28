// Dawn passes WGPUStringView by value. Keep its platform-dependent ABI on
// the C++ side and forward only the two scalars the Bun adapter consumes.
#include "dawn/webgpu.h"
#include <cstdint>
#include <cstring>

#ifdef _WIN32
#define EB_STATUS_EXPORT extern "C" __declspec(dllexport)
#else
#define EB_STATUS_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace {
using Notify = void (*)(uint32_t, void*);
static_assert(sizeof(Notify) == sizeof(void*));
static_assert(WGPUMapAsyncStatus_Success == 1 && WGPUQueueWorkDoneStatus_Success == 1);

template<class Status>
void notify(Status status, WGPUStringView, void* token, void* callback) {
    if (!callback || !token) return;
    Notify send;
    std::memcpy(&send, &callback, sizeof(send));
    send(static_cast<uint32_t>(status), token);
}
} // namespace

// Return typed functions for the existing raw callback-info shims. Neither
// the stack descriptor nor the driver-owned message escapes this callback.
EB_STATUS_EXPORT WGPUBufferMapCallback wgpuBufferMapStatusCallbackShim() {
    return notify<WGPUMapAsyncStatus>;
}

EB_STATUS_EXPORT WGPUQueueWorkDoneCallback wgpuQueueWorkDoneStatusCallbackShim() {
    return notify<WGPUQueueWorkDoneStatus>;
}
