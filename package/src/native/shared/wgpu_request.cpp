#include "wgpu_request.h"
#include "wgpu_cleanup.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <iterator>
#include <mutex>
#include <new>
#include <utility>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#elif defined(__APPLE__)
#include <dispatch/dispatch.h>
#else
#include <pthread.h>
#endif

#if !defined(_WIN32)
#pragma GCC visibility push(hidden)
#endif
namespace electrobun::wgpu {

using Clock = std::chrono::steady_clock;

namespace {
// Spontaneous callbacks can be nested inside a driver API call. Never call
// WebGPU on that stack, even to release an orphaned object (WebGPU C API,
// Asynchronous Operations, Callback Reentrancy). Serialize only
// the queue links, never worker creation, driver calls or object destruction.
struct CleanupQueue {
    std::mutex mutex;
    std::condition_variable idle;
    DeferredCleanup* head = nullptr;
    DeferredCleanup** tail = &head;
    bool running = false;
};

CleanupQueue& cleanupQueue() {
    // Core retains both nativeWrapper and Dawn for the life of the process.
    // A cancellation may still arrive during static destruction. Leave this
    // small synchronization state in place without a destructor or a join.
    alignas(CleanupQueue) static unsigned char storage[sizeof(CleanupQueue)];
    static auto* const queue = ::new (storage) CleanupQueue;
    return *queue;
}

void drainCleanup(void* context) noexcept {
    auto& queue = *static_cast<CleanupQueue*>(context);
    for (;;) {
        DeferredCleanup* item;
        {
            std::lock_guard<std::mutex> lock(queue.mutex);
            item = queue.head;
            if (!item) {
                queue.running = false;
                queue.idle.notify_all();
                return;
            }
            queue.head = item->next;
            if (!queue.head) queue.tail = &queue.head;
        }
        item->run(item->context); // May delete item or enqueue another task.
    }
}

bool startWorker(CleanupQueue& queue) noexcept {
#if defined(_WIN32)
    return TrySubmitThreadpoolCallback([](PTP_CALLBACK_INSTANCE, void* p) {
        drainCleanup(p);
    }, &queue, nullptr) != FALSE;
#elif defined(__APPLE__)
    dispatch_async_f(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), &queue, drainCleanup);
    return true;
#else
    // No dependency on a live GTK event loop. A single detached worker
    // handles the entire burst and exits as soon as the queue drains.
    pthread_t worker;
    return pthread_create(&worker, nullptr, [](void* p) -> void* {
        pthread_detach(pthread_self());
        drainCleanup(p);
        return nullptr;
    }, &queue) == 0;
#endif
}

// The caller owns the mutex on entry and return. If the OS cannot schedule
// work, retain the links for the next enqueue or explicit drain attempt.
// Calling the driver inline as a fallback would risk self-deadlock.
void ensureWorker(CleanupQueue& queue, std::unique_lock<std::mutex>& lock) noexcept {
    if (queue.running || !queue.head) return;
    queue.running = true;
    lock.unlock();
    const bool started = startWorker(queue);
    lock.lock();
    if (!started) {
        queue.running = false;
        queue.idle.notify_all();
    }
}
} // namespace

void deferCleanup(DeferredCleanup& item, void (*run)(void*), void* context) noexcept {
    item = {nullptr, run, context};
    auto& queue = cleanupQueue();
    std::unique_lock<std::mutex> lock(queue.mutex);
    *queue.tail = &item;
    queue.tail = &item.next;
    ensureWorker(queue, lock);
}

bool waitForCleanup(std::chrono::milliseconds timeout) noexcept {
    auto& queue = cleanupQueue();
    std::unique_lock<std::mutex> lock(queue.mutex);
    ensureWorker(queue, lock);
    return queue.idle.wait_for(lock, timeout, [&] { return !queue.running; }) && !queue.head;
}

// One reference belongs to the caller, the other to Dawn's callback. A
// completion can arrive inline, on another thread or after the caller exits.
// The last reference releases an unclaimed handle, even on a failed request.
template<typename Handle>
struct Request {
    using Release = void (*)(Handle);
    explicit Request(Release fn) : release(fn) {}

    const Release release;
    std::atomic<unsigned> owners{2};
    std::atomic<bool> done{false};
    std::mutex mutex;
    std::condition_variable wake;
    bool success = false;
    Handle handle = nullptr;
    DeferredCleanup cleanup;

    static void dispose(void* context) {
        auto* request = static_cast<Request*>(context);
        if (request->handle) request->release(request->handle);
        delete request;
    }

    void leave(bool fromCallback) {
        if (owners.fetch_sub(1, std::memory_order_acq_rel) != 1) return;
        if (fromCallback && handle) {
            deferCleanup(cleanup, dispose, this);
            return;
        }
        dispose(this);
    }

    void complete(bool ok, Handle result) {
        {
            // Publish under the waiter's mutex to avoid a missed notification
            // between testing the predicate and sleeping. Frame ticks only
            // need the acquire load in ready().
            std::lock_guard<std::mutex> lock(mutex);
            handle = result;
            success = ok;
            done.store(true, std::memory_order_release);
        }
        wake.notify_one();
        leave(true);
    }

    bool waitUntil(Clock::time_point deadline) {
        std::unique_lock<std::mutex> lock(mutex);
        return wake.wait_until(lock, deadline, [this] { return ready(this); }) &&
               Clock::now() < deadline;
    }
};

template<typename Handle>
bool ready(const Request<Handle>* request) {
    return request->done.load(std::memory_order_acquire);
}

template<typename Handle>
void retire(Request<Handle>* request) {
    if (request) request->leave(false);
}

template<typename Handle>
Handle consume(Request<Handle>*& pending) {
    auto* request = std::exchange(pending, nullptr);
    Handle result = request->success ? std::exchange(request->handle, nullptr) : nullptr;
    retire(request);
    return result;
}

template bool ready(const AdapterRequest*);
template bool ready(const DeviceRequest*);
template void retire(AdapterRequest*);
template void retire(DeviceRequest*);
template WGPUAdapter consume(AdapterRequest*&);
template WGPUDevice consume(DeviceRequest*&);

AdapterRequest* requestAdapter(WGPUProcInstanceRequestAdapter submit, WGPUProcAdapterRelease release,
                               WGPUInstance instance, const WGPURequestAdapterOptions& options) {
    auto* request = new (std::nothrow) AdapterRequest(release);
    if (!request) return nullptr;
    WGPURequestAdapterCallbackInfo callback{};
    callback.mode = WGPUCallbackMode_AllowSpontaneous;
    callback.userdata1 = request;
    callback.callback = [](WGPURequestAdapterStatus status, WGPUAdapter result, WGPUStringView,
                           void* context, void*) {
        static_cast<AdapterRequest*>(context)->complete(status == WGPURequestAdapterStatus_Success, result);
    };
    submit(instance, &options, callback);
    return request;
}

DeviceRequest* requestDevice(WGPUProcAdapterRequestDevice submit, WGPUProcDeviceRelease release,
                             WGPUAdapter adapter, const WGPUDeviceDescriptor& descriptor) {
    auto* request = new (std::nothrow) DeviceRequest(release);
    if (!request) return nullptr;
    WGPURequestDeviceCallbackInfo callback{};
    callback.mode = WGPUCallbackMode_AllowSpontaneous;
    callback.userdata1 = request;
    callback.callback = [](WGPURequestDeviceStatus status, WGPUDevice result, WGPUStringView,
                           void* context, void*) {
        static_cast<DeviceRequest*>(context)->complete(status == WGPURequestDeviceStatus_Success, result);
    };
    submit(adapter, &descriptor, callback);
    return request;
}

// Dispatch and the Dawn entry point are synchronous and can't be interrupted.
// Only submission runs on the UI thread. Worker callers wait on their own
// thread, with one absolute deadline across both stages. A caller already on
// the UI thread necessarily blocks while using the synchronous public ABI.
template<typename Submit>
static auto submitAndWait(Dispatch dispatch, Clock::time_point deadline, Submit submit) {
    decltype(submit()) request = nullptr;
    if (Clock::now() >= deadline) return request;
    auto task = [&] {
        if (Clock::now() < deadline) request = submit();
    };
    dispatch([](void* context) { (*static_cast<decltype(task)*>(context))(); }, &task);
    if (request && !request->waitUntil(deadline)) {
        retire(request);
        request = nullptr;
    }
    return request;
}

void createAdapterDevice(Lookup lookup, Dispatch dispatch, void* instance, void* surface,
                         void* outAdapterDevice, WGPUUncapturedErrorCallback onError,
                         AdapterMode mode, std::chrono::milliseconds timeout) {
    if (!outAdapterDevice) return;
    std::uint64_t output[2]{};
    std::memcpy(outAdapterDevice, output, sizeof(output));
    if (!instance || !lookup || !dispatch || timeout.count() <= 0) return;

    const auto start = Clock::now();
    const auto limit = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::time_point::max() - start);
    const auto deadline = timeout >= limit ? Clock::time_point::max() : start + timeout;
    const bool interop = mode == AdapterMode::D3D12Interop;
    if (!interop && mode != AdapterMode::Default) return;
    const auto getAdapter = reinterpret_cast<WGPUProcInstanceRequestAdapter>(
        lookup("wgpuInstanceRequestAdapter"));
    const auto getDevice = reinterpret_cast<WGPUProcAdapterRequestDevice>(lookup("wgpuAdapterRequestDevice"));
    const auto releaseAdapter = reinterpret_cast<WGPUProcAdapterRelease>(lookup("wgpuAdapterRelease"));
    const auto releaseDevice = reinterpret_cast<WGPUProcDeviceRelease>(lookup("wgpuDeviceRelease"));
    const auto hasFeature = interop ? reinterpret_cast<WGPUProcAdapterHasFeature>(lookup("wgpuAdapterHasFeature"))
                                    : nullptr;
    if (!getAdapter || !getDevice || !releaseAdapter || !releaseDevice || (interop && !hasFeature)) return;

    auto* adapterRequest = submitAndWait(dispatch, deadline, [&] {
        WGPURequestAdapterOptions options{};
        options.compatibleSurface = static_cast<WGPUSurface>(surface); // null for compute
        if (interop) options.backendType = WGPUBackendType_D3D12;
        return requestAdapter(getAdapter, releaseAdapter, static_cast<WGPUInstance>(instance), options);
    });
    if (!adapterRequest) return;
    WGPUAdapter adapter = consume(adapterRequest);
    if (!adapter) return;

    auto* deviceRequest = submitAndWait(dispatch, deadline, [&]() -> DeviceRequest* {
        WGPUDeviceDescriptor descriptor{};
        // This callback lives as long as the device. Never borrow request state.
        descriptor.uncapturedErrorCallbackInfo.callback = onError;
        constexpr WGPUFeatureName optional[] = {
            WGPUFeatureName_SharedTextureMemoryDXGISharedHandle,
            WGPUFeatureName_SharedFenceDXGISharedHandle,
        };
        WGPUFeatureName features[std::size(optional)];
        if (interop) {
            // DComp checks for both on the final device before using the bridge.
            // Continue to permit ordinary HWND presentation on other adapters.
            for (auto feature : optional) {
                if (hasFeature(adapter, feature)) features[descriptor.requiredFeatureCount++] = feature;
            }
            if (descriptor.requiredFeatureCount) descriptor.requiredFeatures = features;
        }
        if (Clock::now() >= deadline) return nullptr;
        return requestDevice(getDevice, releaseDevice, adapter, descriptor);
    });
    if (!deviceRequest) {
        releaseAdapter(adapter);
        return;
    }
    // Historical ABI: a completed device error transfers the adapter alone.
    WGPUDevice device = consume(deviceRequest);
    output[0] = reinterpret_cast<std::uintptr_t>(adapter);
    output[1] = reinterpret_cast<std::uintptr_t>(device);
    std::memcpy(outAdapterDevice, output, sizeof(output));
}

} // namespace electrobun::wgpu
#if !defined(_WIN32)
#pragma GCC visibility pop
#endif
