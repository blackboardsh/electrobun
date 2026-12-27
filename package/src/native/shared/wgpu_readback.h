#pragma once

#include "dawn/webgpu.h"
#include <stdint.h>

#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::wgpu {

// The wrapper resolves these once after the library loads. A job takes its
// own copy so a spontaneous callback never borrows the caller's table.
struct ReadbackApi {
    WGPUProcBufferAddRef retain = nullptr;
    WGPUProcBufferRelease release = nullptr;
    WGPUProcBufferMapAsync mapAsync = nullptr;
    WGPUProcBufferGetConstMappedRange constRange = nullptr;
    WGPUProcBufferGetMappedRange range = nullptr;
    WGPUProcBufferUnmap unmap = nullptr;
    WGPUProcInstanceWaitAny waitAny = nullptr;

    static ReadbackApi resolve(WGPUProc (*lookup)(const char*));
};

// The caller owns one job and may free a pending job. Do not poll or copy
// concurrently with free. For beginReadback, keep dst valid until free returns.
// Read only after polling returns 1. A ready legacy copy finishes at submit
// return, status poll or free, outside the driver's spontaneous callback.
void* beginReadback(const ReadbackApi&, void* buffer, uint64_t offset, uint64_t size, void* dst);
int32_t readbackStatus(void* job); // 0 pending, 1 ready/copied, 2 map failed, 3 no range
void freeReadback(void* job);

// Deferred jobs never retain a destination. Copy once on the owning thread
// when ready, or discard by freeing. Copy returns the same codes as status,
// plus 4 for an invalid or consumed job or insufficient destination capacity.
void* beginReadbackCopy(const ReadbackApi&, void* buffer, uint64_t offset, uint64_t size);
int32_t copyReadback(void* job, void* dst, uint64_t capacity);

// Synchronous destinations are never exposed to the completion callback.
int32_t readSyncInto(const ReadbackApi&, void* instance, void* buffer, uint64_t offset,
                     uint64_t size, uint64_t timeoutNS, void* dst);
uint8_t* readSync(const ReadbackApi&, void* instance, void* buffer, uint64_t offset,
                  uint64_t size, uint64_t timeoutNS, uint64_t* outSize);

} // namespace electrobun::wgpu
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
