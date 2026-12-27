#include "wgpu_readback.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>

namespace electrobun::wgpu {

ReadbackApi ReadbackApi::resolve(WGPUProc (*lookup)(const char*)) {
    if (!lookup) return {};
    return {
        reinterpret_cast<WGPUProcBufferAddRef>(lookup("wgpuBufferAddRef")),
        reinterpret_cast<WGPUProcBufferRelease>(lookup("wgpuBufferRelease")),
        reinterpret_cast<WGPUProcBufferMapAsync>(lookup("wgpuBufferMapAsync")),
        reinterpret_cast<WGPUProcBufferGetConstMappedRange>(lookup("wgpuBufferGetConstMappedRange")),
        reinterpret_cast<WGPUProcBufferGetMappedRange>(lookup("wgpuBufferGetMappedRange")),
        reinterpret_cast<WGPUProcBufferUnmap>(lookup("wgpuBufferUnmap")),
        reinterpret_cast<WGPUProcInstanceWaitAny>(lookup("wgpuInstanceWaitAny")),
    };
}

namespace {
enum Status : int32_t { Pending, Success, MapFailed, NoRange, Invalid };

// The caller and the callback each release one reference. Only the
// destination copy holds the mutex. Free can race a driver call (including a
// reentrant callback) without waiting for the driver to make progress.
struct Job {
    ReadbackApi api;
    WGPUBuffer buffer;
    size_t offset;
    size_t size;
    const bool copyOnCompletion;
    std::mutex copyMutex;
    void* dst;
    std::atomic<unsigned> owners{2};
    std::atomic<int32_t> status{Pending};
    std::atomic<bool> ownsMap{false};

    Job(const ReadbackApi& api, WGPUBuffer buffer, size_t offset, size_t size, void* dst)
        : api(api), buffer(buffer), offset(offset), size(size), copyOnCompletion(dst != nullptr), dst(dst) {
        api.retain(buffer);
    }

    void leave() {
        if (owners.fetch_sub(1, std::memory_order_acq_rel) != 1) return;
        // Discarding a deferred job or timing out a synchronous map can leave
        // the callback as the only owner of a successful mapping.
        if (ownsMap.load(std::memory_order_relaxed)) api.unmap(buffer);
        api.release(buffer);
        delete this;
    }

    const void* mappedRange() const {
        if (api.constRange) {
            if (const void* data = api.constRange(buffer, offset, size)) return data;
        }
        return api.range ? api.range(buffer, offset, size) : nullptr;
    }

    // Called only by the owner that claimed the deferred mapping.
    uint8_t* copyMapped(void* destination) {
        uint8_t* out = nullptr;
        if (const void* data = mappedRange()) {
            out = static_cast<uint8_t*>(destination ? destination : std::malloc(size));
            if (out) std::memcpy(out, data, size);
        }
        api.unmap(buffer);
        return out;
    }

    Status copyAsync() {
        {
            std::lock_guard lock(copyMutex);
            if (!dst) return MapFailed;
        }
        const void* data = mappedRange();
        if (!data) return NoRange;
        std::lock_guard lock(copyMutex);
        if (!dst) return MapFailed;
        std::memcpy(dst, data, size);
        return Success;
    }

    void complete(WGPUMapAsyncStatus result) {
        Status finalStatus = MapFailed;
        if (result == WGPUMapAsyncStatus_Success) {
            if (copyOnCompletion) {
                finalStatus = copyAsync();
                api.unmap(buffer);
            } else {
                ownsMap.store(true, std::memory_order_relaxed);
                finalStatus = Success;
            }
        }
        status.store(finalStatus, std::memory_order_release);
        leave();
    }

    WGPUFuture submit() {
        WGPUBufferMapCallbackInfo info{};
        info.mode = WGPUCallbackMode_AllowSpontaneous;
        info.userdata1 = this;
        info.callback = [](WGPUMapAsyncStatus result, WGPUStringView, void* context, void*) {
            static_cast<Job*>(context)->complete(result);
        };
        return api.mapAsync(buffer, WGPUMapMode_Read, offset, size, info);
    }
};

Job* create(const ReadbackApi& api, void* buffer, uint64_t offset, uint64_t size, void* dst) {
    if (!buffer || !size || size > SIZE_MAX || offset > SIZE_MAX - size ||
        !api.retain || !api.release || !api.mapAsync || !api.unmap || (!api.constRange && !api.range)) {
        return nullptr;
    }
    return new (std::nothrow) Job(api, static_cast<WGPUBuffer>(buffer),
                                  static_cast<size_t>(offset), static_cast<size_t>(size), dst);
}

// Copy on the calling thread only after both a completed wait (if needed)
// and a successful callback. A late callback cannot access a caller's stack.
uint8_t* read(const ReadbackApi& api, void* instance, void* buffer, uint64_t offset, uint64_t size,
              uint64_t timeoutNS, void* dst) {
    if (!instance || !api.waitAny) return nullptr;
    Job* job = create(api, buffer, offset, size, nullptr);
    if (!job) return nullptr;
    WGPUFutureWaitInfo wait{};
    wait.future = job->submit();
    if (job->status.load(std::memory_order_acquire) == Pending) {
        auto result = api.waitAny(static_cast<WGPUInstance>(instance), 1, &wait, timeoutNS);
        if (result != WGPUWaitStatus_Success || !wait.completed) {
            job->leave();
            return nullptr;
        }
    }
    uint8_t* out = nullptr;
    if (job->status.load(std::memory_order_acquire) == Success &&
        job->ownsMap.exchange(false, std::memory_order_relaxed)) {
        out = job->copyMapped(dst);
    }
    job->leave();
    return out;
}
} // namespace

void* beginReadback(const ReadbackApi& api, void* buffer, uint64_t offset, uint64_t size, void* dst) {
    if (!dst) return nullptr;
    Job* job = create(api, buffer, offset, size, dst);
    if (job) job->submit();
    return job;
}

void* beginReadbackCopy(const ReadbackApi& api, void* buffer, uint64_t offset, uint64_t size) {
    Job* job = create(api, buffer, offset, size, nullptr);
    if (job) job->submit();
    return job;
}

int32_t copyReadback(void* context, void* dst, uint64_t capacity) {
    auto* job = static_cast<Job*>(context);
    if (!job || job->copyOnCompletion || !dst || capacity < job->size) return Invalid;
    const auto status = job->status.load(std::memory_order_acquire);
    if (status == Pending || status == MapFailed) return status;
    if (!job->ownsMap.exchange(false, std::memory_order_relaxed)) return Invalid;
    if (job->copyMapped(dst)) return Success;
    job->status.store(NoRange, std::memory_order_release);
    return NoRange;
}

int32_t readbackStatus(void* job) {
    return job ? static_cast<Job*>(job)->status.load(std::memory_order_acquire) : MapFailed;
}

void freeReadback(void* context) {
    auto* job = static_cast<Job*>(context);
    if (!job) return;
    if (job->copyOnCompletion && job->status.load(std::memory_order_acquire) == Pending) {
        std::lock_guard lock(job->copyMutex);
        job->dst = nullptr;
    }
    job->leave();
}

int32_t readSyncInto(const ReadbackApi& api, void* instance, void* buffer, uint64_t offset,
                     uint64_t size, uint64_t timeoutNS, void* dst) {
    return dst && read(api, instance, buffer, offset, size, timeoutNS, dst) ? 1 : 0;
}

uint8_t* readSync(const ReadbackApi& api, void* instance, void* buffer, uint64_t offset,
                  uint64_t size, uint64_t timeoutNS, uint64_t* outSize) {
    auto* result = read(api, instance, buffer, offset, size, timeoutNS, nullptr);
    if (outSize) *outSize = result ? size : 0;
    return result;
}

} // namespace electrobun::wgpu
