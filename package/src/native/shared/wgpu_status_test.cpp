#ifdef NDEBUG
#undef NDEBUG
#endif
#include "dawn/webgpu.h"
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <thread>

extern "C" WGPUBufferMapCallback wgpuBufferMapStatusCallbackShim();
extern "C" WGPUQueueWorkDoneCallback wgpuQueueWorkDoneStatusCallbackShim();

namespace {
uint32_t calls = 0, lastStatus = 0;
void* lastToken = nullptr;
void receive(uint32_t status, void* token) {
    ++calls;
    lastStatus = status;
    lastToken = token;
}
} // namespace

int main() {
    auto notify = &receive;
    void* encoded;
    static_assert(sizeof(encoded) == sizeof(notify));
    std::memcpy(&encoded, &notify, sizeof(encoded));
    int first = 0, second = 0;
    WGPUBufferMapCallbackInfo map{};
    map.callback = wgpuBufferMapStatusCallbackShim();
    map.userdata1 = &first;
    map.userdata2 = encoded;
    WGPUQueueWorkDoneCallbackInfo queue{};
    queue.callback = wgpuQueueWorkDoneStatusCallbackShim();
    queue.userdata1 = &second;
    queue.userdata2 = encoded;
    assert(map.callback && queue.callback);
    // A mismatched aggregate signature would substitute message.length for
    // the token on several ABIs, even when an empty success message works.
    map.callback(WGPUMapAsyncStatus_Error, {"detail", 6}, map.userdata1, map.userdata2);
    assert(calls == 1 && lastStatus == WGPUMapAsyncStatus_Error && lastToken == &first);
    std::thread([queue] {
        queue.callback(WGPUQueueWorkDoneStatus_Success, {}, queue.userdata1, queue.userdata2);
    }).join();
    assert(calls == 2 && lastStatus == WGPUQueueWorkDoneStatus_Success && lastToken == &second);
    queue.callback(WGPUQueueWorkDoneStatus_CallbackCancelled, {"late", 4}, &first, encoded);
    assert(calls == 3 && lastStatus == WGPUQueueWorkDoneStatus_CallbackCancelled && lastToken == &first);
    map.callback(WGPUMapAsyncStatus_Success, {}, &first, nullptr);
    queue.callback(WGPUQueueWorkDoneStatus_Success, {}, nullptr, encoded);
    assert(calls == 3);
    std::puts("PASS typed WebGPU status callbacks and opaque request tokens");
}
