// Test DLL only. Link with the wrapper's wgpu_status object. No Dawn
// library, GPU or display is required to exercise real Bun callbacks.
#include "dawn/webgpu.h"
#include <cstdint>
#include <cstring>
#include <thread>

#ifdef _WIN32
#define EB_FIXTURE_EXPORT extern "C" __declspec(dllexport)
#else
#define EB_FIXTURE_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace {
std::thread worker;

template<class Info, class Status>
int32_t deliver(const void* bytes, Status status, bool background) {
    static_assert(sizeof(Info) == 40);
    Info info;
    std::memcpy(&info, bytes, sizeof(info));
    if (info.nextInChain || info.mode != WGPUCallbackMode_AllowSpontaneous ||
        !info.callback || !info.userdata1) return 0;
    const auto run = [info, status] {
        info.callback(status, {"detail", 6}, info.userdata1, info.userdata2);
    };
    if (background) worker = std::thread(run);
    else run();
    return 1;
}
} // namespace

EB_FIXTURE_EXPORT int32_t deliverStatus(const void* bytes, uint32_t queue, uint32_t background) {
    if (!bytes || worker.joinable()) return 0;
    if (queue) return deliver<WGPUQueueWorkDoneCallbackInfo>(
        bytes, background ? WGPUQueueWorkDoneStatus_CallbackCancelled : WGPUQueueWorkDoneStatus_Success,
        background != 0);
    return deliver<WGPUBufferMapCallbackInfo>(
        bytes, background ? WGPUMapAsyncStatus_Success : WGPUMapAsyncStatus_Error,
        background != 0);
}

EB_FIXTURE_EXPORT void joinStatus() {
    if (worker.joinable()) worker.join();
}
