// Exercise the blocking ABI against the pinned Dawn types without loading a driver.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "wgpu_request.h"
#include "wgpu_cleanup.h"
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <mutex>
#include <thread>

namespace {
using namespace electrobun::wgpu;
using namespace std::chrono_literals;

// Simulate a driver delivering callbacks while still in another API call.
// A call on a separate worker is safe even before the callback returns.
thread_local unsigned callbackDepth = 0;
struct CallbackScope {
    CallbackScope() { ++callbackDepth; }
    ~CallbackScope() { --callbackDepth; }
};

enum class Delivery { Inline, Worker, Late };
constexpr auto deadlineBudget = 150ms;

template<class Handle, class Info, auto success>
struct Reply {
    Info info{};
    Handle handle = reinterpret_cast<Handle>(this);
    decltype(success) status = success;
    Delivery delivery = Delivery::Inline;
    std::thread worker;
    std::atomic<unsigned> releases{0};

    void submit(Info callback) {
        assert(!info.callback && callback.callback);
        assert(callback.mode == WGPUCallbackMode_AllowSpontaneous);
        info = callback;
        if (delivery == Delivery::Inline) complete();
    }

    void complete() {
        assert(info.callback);
        CallbackScope callback;
        info.callback(status, handle, {}, info.userdata1, info.userdata2);
    }

    void release(Handle value) {
        assert(!callbackDepth && value && value == handle);
        const unsigned previous = releases.fetch_add(1);
        assert(previous == 0);
    }

    // On success the caller owns the reference. Any undelivered handle stays
    // with Dawn, e.g. while we deliberately hold a callback past the deadline.
    void check(uint64_t value, bool transferred, bool delivered) {
        assert(value == (transferred ? reinterpret_cast<uintptr_t>(handle) : 0));
        assert(releases == unsigned(delivered && handle && !transferred));
        if (transferred) release(handle);
    }
};

struct Fixture;
Fixture* active = nullptr;
thread_local bool submitting = false;

unsigned featureBit(WGPUFeatureName feature) {
    if (feature == WGPUFeatureName_SharedTextureMemoryDXGISharedHandle) return 1;
    assert(feature == WGPUFeatureName_SharedFenceDXGISharedHandle);
    return 2;
}

// Check the exact Dawn proc type before erasing it as the runtime loader does.
template<class Proc> WGPUProc proc(Proc typed) {
    WGPUProc erased;
    static_assert(sizeof(erased) == sizeof(typed));
    std::memcpy(&erased, &typed, sizeof(erased));
    return erased;
}

struct Fixture {
    Reply<WGPUAdapter, WGPURequestAdapterCallbackInfo, WGPURequestAdapterStatus_Success> adapter;
    Reply<WGPUDevice, WGPURequestDeviceCallbackInfo, WGPURequestDeviceStatus_Success> device;
    uintptr_t borrowed[2]{};
    WGPUInstance instance = reinterpret_cast<WGPUInstance>(&borrowed[0]);
    WGPUSurface surface = reinterpret_cast<WGPUSurface>(&borrowed[1]);
    uint64_t out[2]{11, 22};
    WGPUUncapturedErrorCallbackInfo error{};
    WGPUUncapturedErrorCallback onError = report;
    AdapterMode mode = AdapterMode::Default;
    const char* missing = "";
    unsigned supported = 0, probed = 0, dispatches = 0, skip = 0, expire = 0, errors = 0;

    Fixture() { assert(!active); active = this; }
    ~Fixture() { active = nullptr; }

    static void report(WGPUDevice const* device, WGPUErrorType type, WGPUStringView, void* a, void* b) {
        assert(!a && !b && device && *device == active->device.handle);
        assert(type == WGPUErrorType_Validation);
        ++active->errors;
    }

    static WGPUFuture requestAdapter(WGPUInstance instance, const WGPURequestAdapterOptions* options,
                                     WGPURequestAdapterCallbackInfo info) {
        auto& f = *active;
        assert(!callbackDepth && submitting && instance && instance == f.instance);
        assert(options && options->compatibleSurface == f.surface);
        assert(options->backendType == (f.mode == AdapterMode::D3D12Interop
            ? WGPUBackendType_D3D12 : WGPUBackendType_Undefined));
        f.adapter.submit(info);
        return WGPUFuture{1};
    }

    static WGPUBool hasFeature(WGPUAdapter adapter, WGPUFeatureName feature) {
        auto& f = *active;
        assert(!callbackDepth && adapter && adapter == f.adapter.handle && !f.adapter.releases);
        assert(f.mode == AdapterMode::D3D12Interop);
        const unsigned bit = featureBit(feature);
        assert(!(f.probed & bit));
        f.probed |= bit;
        return f.supported & bit ? WGPU_TRUE : WGPU_FALSE;
    }

    static WGPUFuture requestDevice(WGPUAdapter adapter, const WGPUDeviceDescriptor* desc,
                                    WGPURequestDeviceCallbackInfo info) {
        auto& f = *active;
        assert(!callbackDepth && submitting && adapter && adapter == f.adapter.handle && !f.adapter.releases);
        assert(desc && desc->requiredFeatureCount <= 2);
        unsigned requested = 0;
        for (size_t i = 0; i < desc->requiredFeatureCount; ++i) {
            assert(desc->requiredFeatures);
            const unsigned bit = featureBit(desc->requiredFeatures[i]);
            assert(!(requested & bit));
            requested |= bit;
        }
        assert(f.probed == (f.mode == AdapterMode::D3D12Interop ? 3u : 0u));
        assert(requested == (f.probed & f.supported));
        f.error = desc->uncapturedErrorCallbackInfo;
        assert(f.error.callback == f.onError && !f.error.userdata1 && !f.error.userdata2);
        f.device.submit(info);
        return WGPUFuture{2};
    }

    static WGPUProc lookup(const char* name) {
        if (active->mode == AdapterMode::Default) assert(std::strcmp(name, "wgpuAdapterHasFeature"));
        if (!std::strcmp(active->missing, name)) return nullptr;
#define API(fn, value) if (!std::strcmp(name, "wgpu" #fn)) return proc<WGPUProc##fn>(value)
        API(InstanceRequestAdapter, requestAdapter);
        API(AdapterRequestDevice, requestDevice);
        API(AdapterHasFeature, hasFeature);
        API(AdapterRelease, [](WGPUAdapter a) { active->adapter.release(a); });
        API(DeviceRelease, [](WGPUDevice d) { active->device.release(d); });
#undef API
        // In particular, neither borrowed input may be released.
        assert(false && "unexpected Dawn dependency");
        return nullptr;
    }

    static void dispatch(Task task, void* context) {
        auto& f = *active;
        const unsigned stage = ++f.dispatches;
        assert(!callbackDepth && !submitting && stage <= 2);
        if (stage == f.skip) return;
        submitting = true;
        task(context);
        submitting = false;
        if (stage == f.expire) std::this_thread::sleep_for(deadlineBudget);
        // Deliver only after the UI task has returned. A wait inside the task
        // would prevent either worker from ever being scheduled in time.
        if (stage == 1 && f.adapter.delivery == Delivery::Worker)
            f.adapter.worker = std::thread([] { active->adapter.complete(); });
        if (stage == 2 && f.device.delivery == Delivery::Worker)
            f.device.worker = std::thread([] { active->device.complete(); });
    }

    void run(std::chrono::milliseconds timeout = 5s) {
        createAdapterDevice(lookup, dispatch, instance, surface, out, onError, mode, timeout);
        if (adapter.worker.joinable()) adapter.worker.join();
        if (device.worker.joinable()) device.worker.join();
        assert(waitForCleanup());
    }

    void check(unsigned submissions, bool gotAdapter = false, bool gotDevice = false) {
        assert(bool(adapter.info.callback) == (submissions >= 1));
        assert(bool(device.info.callback) == (submissions == 2));
        device.check(out[1], gotDevice, submissions == 2 && device.delivery != Delivery::Late);
        adapter.check(out[0], gotAdapter, submissions >= 1 && adapter.delivery != Delivery::Late);
    }
};

void success() {
    for (unsigned features = 0; features < 4; ++features) {
        Fixture f;
        f.mode = AdapterMode::D3D12Interop;
        f.supported = features;
        f.run();
        assert(f.dispatches == 2);
        // Dawn may report errors throughout the device lifetime.
        assert(f.error.callback);
        f.error.callback(&f.device.handle, WGPUErrorType_Validation, {}, f.error.userdata1, f.error.userdata2);
        assert(f.errors == 1);
        f.check(2, true, true);
    }
    Fixture f;
    f.surface = nullptr; // compute only
    f.missing = "wgpuAdapterHasFeature";
    f.onError = nullptr;
    f.adapter.delivery = f.device.delivery = Delivery::Worker;
    f.run();
    assert(f.dispatches == 2 && f.probed == 0);
    f.check(2, true, true);
}

void unavailable() {
    for (const char* missing : {"wgpuInstanceRequestAdapter", "wgpuAdapterRequestDevice", "wgpuAdapterRelease",
                                "wgpuDeviceRelease", "wgpuAdapterHasFeature"}) {
        Fixture f;
        f.mode = AdapterMode::D3D12Interop;
        f.missing = missing;
        f.run();
        f.check(0);
    }
    for (unsigned stage : {1u, 2u}) {
        Fixture f;
        f.skip = stage;
        f.run();
        assert(f.dispatches == stage);
        f.check(stage - 1);
    }
    for (bool missingLookup : {false, true}) {
        Fixture f;
        createAdapterDevice(missingLookup ? nullptr : f.lookup, missingLookup ? f.dispatch : nullptr,
                            f.instance, f.surface, f.out, f.onError);
        f.check(0);
    }
    {
        Fixture f;
        f.instance = nullptr;
        f.run();
        f.check(0);
    }
    {
        Fixture f;
        createAdapterDevice(f.lookup, f.dispatch, f.instance, f.surface, nullptr, f.onError);
        assert(!f.adapter.info.callback && !f.device.info.callback);
    }
    for (auto timeout : {0ms, -1ms}) {
        Fixture f;
        f.run(timeout);
        f.check(0);
    }
}

void failedCompletion() {
    for (auto status : {WGPURequestAdapterStatus_CallbackCancelled, WGPURequestAdapterStatus_Unavailable,
                        WGPURequestAdapterStatus_Error, WGPURequestAdapterStatus_Success}) {
        Fixture f;
        f.adapter.status = status;
        if (status == WGPURequestAdapterStatus_CallbackCancelled) f.adapter.delivery = Delivery::Worker;
        if (status == WGPURequestAdapterStatus_Success) f.adapter.handle = nullptr;
        f.run();
        f.check(1);
    }
    for (auto status : {WGPURequestDeviceStatus_CallbackCancelled, WGPURequestDeviceStatus_Error,
                        WGPURequestDeviceStatus_Success}) {
        Fixture f;
        f.device.status = status;
        if (status == WGPURequestDeviceStatus_CallbackCancelled) f.device.delivery = Delivery::Worker;
        if (status == WGPURequestDeviceStatus_Success) f.device.handle = nullptr;
        f.run();
        // The public ABI transfers the adapter even if device creation failed.
        f.check(2, true, false);
    }
}

void expiredDispatch() {
    // Even inline callbacks do not make a result valid after the deadline.
    for (unsigned stage : {1u, 2u}) {
        Fixture f;
        f.expire = stage;
        f.run(deadlineBudget);
        assert(f.dispatches == stage);
        f.check(stage);
    }
}

void timeoutAndReuse(bool waitingForDevice, bool cancelled) {
    Fixture f;
    if (waitingForDevice) {
        f.device.delivery = Delivery::Late;
        if (cancelled) f.device.status = WGPURequestDeviceStatus_CallbackCancelled;
    } else {
        f.adapter.delivery = Delivery::Late;
        if (cancelled) f.adapter.status = WGPURequestAdapterStatus_CallbackCancelled;
    }
    const auto start = std::chrono::steady_clock::now();
    f.run(deadlineBudget);
    assert(std::chrono::steady_clock::now() - start >= deadlineBudget);
    f.check(waitingForDevice ? 2 : 1);

    // The original output buffer may now belong to a different request.
    f.out[0] = 101;
    f.out[1] = 202;
    std::thread([&] {
        if (waitingForDevice) f.device.complete();
        else f.adapter.complete();
    }).join();
    assert(waitForCleanup());
    assert(f.out[0] == 101 && f.out[1] == 202);
    assert(f.adapter.releases == 1 && f.device.releases == unsigned(waitingForDevice));
    assert(f.dispatches == (waitingForDevice ? 2u : 1u));
}

// Hold the first task while concurrent callbacks enqueue more work. The
// first release itself triggers a nested callback, as can happen at teardown.
void cleanupBurst() {
    struct Item {
        DeferredCleanup link;
        std::mutex* gate = nullptr;
        Item* nested = nullptr;
        std::thread::id worker;
        unsigned count = 0;

        void submit() {
            CallbackScope callback;
            deferCleanup(link, [](void* context) {
                assert(!callbackDepth);
                auto& item = *static_cast<Item*>(context);
                // Block task completion until all producers have returned.
                if (item.gate) {
                    std::lock_guard<std::mutex> held(*item.gate);
                }
                item.worker = std::this_thread::get_id();
                ++item.count;
                if (item.nested) item.nested->submit();
            }, this);
        }
    };
    Item first{}, nested{}, burst[4][8]{};
    std::mutex gate;
    first.gate = &gate;
    first.nested = &nested;
    {
        std::lock_guard<std::mutex> closed(gate);
        first.submit();
        std::thread callers[4];
        for (unsigned i = 0; i < 4; ++i) {
            callers[i] = std::thread([&, i] { for (auto& item : burst[i]) item.submit(); });
        }
        for (auto& caller : callers) caller.join();
        assert(!waitForCleanup(0ms));
    }
    assert(waitForCleanup());
    assert(first.count == 1 && nested.count == 1 && first.worker == nested.worker);
    for (auto& row : burst)
        for (auto& item : row) assert(item.count == 1 && item.worker == first.worker);
}
} // namespace

int main() {
    success();
    unavailable();
    failedCompletion();
    expiredDispatch();
    for (bool cancelled : {false, true}) {
        timeoutAndReuse(false, cancelled);
        timeoutAndReuse(true, cancelled);
    }
    cleanupBurst();
    std::puts("PASS WebGPU adapter and device ownership, late callbacks and D3D12 feature selection");
}
