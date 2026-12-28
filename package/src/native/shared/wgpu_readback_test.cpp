// Pin the native Dawn signatures, without a driver or a graphics device.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include "wgpu_readback.h"
#include "wgpu_cleanup.h"
#include <array>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <future>
#include <initializer_list>
#include <thread>

namespace {
using namespace electrobun::wgpu;
using namespace std::chrono_literals;
constexpr size_t offset = 16;
constexpr std::array<uint8_t, 8> bytes{17, 0, 13, 255, 41, 93, 21, 6};
constexpr uint64_t timeoutNS = 12345678901ull;
constexpr uint64_t futureID = 0x100000002ull;
using Destination = std::array<uint8_t, bytes.size() + 2>;

// Dawn may deliver an unrelated callback from the middle of a driver call.
// A separate cleanup thread may make progress, but the delivering stack must
// never reenter Dawn, and one buffer must not see overlapping driver calls.
thread_local bool inCallback = false;
thread_local bool inDriver = false;
struct DriverCall {
    std::atomic<bool>& active;
    explicit DriverCall(std::atomic<bool>& active) : active(active) {
        assert(!inCallback && !inDriver && !active.exchange(true));
        inDriver = true;
    }
    ~DriverCall() {
        inDriver = false;
        active.store(false);
    }
};

// Deterministic rendezvous with a driver call. A timeout here means deadlock.
struct Pause {
    std::promise<void> entered, resume;
    void stop() {
        entered.set_value();
        assert(resume.get_future().wait_for(10s) == std::future_status::ready);
    }
    void wait() { assert(entered.get_future().wait_for(10s) == std::future_status::ready); }
};

template<class Proc> WGPUProc proc(Proc typed) {
    WGPUProc erased;
    static_assert(sizeof(erased) == sizeof(typed));
    std::memcpy(&erased, &typed, sizeof(erased));
    return erased;
}

struct Buffer {
    WGPUBuffer handle = reinterpret_cast<WGPUBuffer>(this);
    struct Instance { Buffer& owner; } instanceToken{*this};
    WGPUInstance instance = reinterpret_cast<WGPUInstance>(&instanceToken);
    WGPUBufferMapCallbackInfo info{};
    WGPUMapAsyncStatus result = WGPUMapAsyncStatus_Success;
    WGPUWaitStatus waitResult = WGPUWaitStatus_Success;
    bool inlineCompletion = false, completeInWait = true, reportCompletion = true;
    bool constRange = true, mutableRange = true;
    Buffer* nested = nullptr;
    Pause* inGetter = nullptr;
    Pause* inUnmap = nullptr;
    std::atomic<unsigned> retained{0}, released{0}, unmapped{0};
    unsigned reads = 0, fallbacks = 0, waits = 0;
    std::atomic<bool> delivered{false};
    std::atomic<bool> active{false};
    std::array<uint8_t, bytes.size()> mapped = bytes;
    Destination destination{};

    uint8_t* dst() { return destination.data() + 1; }
    bool copied() {
        return !destination.front() && !destination.back() && !std::memcmp(dst(), bytes.data(), bytes.size());
    }
    void balanced() {
        assert(waitForCleanup());
        assert(!active && info.callback && delivered && retained == 1 && released == 1);
        assert(unmapped == unsigned(result == WGPUMapAsyncStatus_Success));
        if (!unmapped) assert(reads == 0 && fallbacks == 0);
    }
    void complete() {
        assert(!inCallback && info.callback && !delivered && retained == 1 && !released);
        delivered = true;
        inCallback = true;
        info.callback(result, {}, info.userdata1, info.userdata2);
        inCallback = false;
    }
    static Buffer& live(WGPUBuffer handle) {
        auto& b = *reinterpret_cast<Buffer*>(handle);
        assert(b.retained == 1 && !b.released);
        return b;
    }
    static void retain(WGPUBuffer handle) {
        auto& b = *reinterpret_cast<Buffer*>(handle);
        DriverCall call(b.active);
        assert(!b.retained && !b.info.callback);
        ++b.retained;
    }
    static void release(WGPUBuffer handle) {
        auto& b = live(handle);
        DriverCall call(b.active);
        assert(b.delivered && b.unmapped == unsigned(b.result == WGPUMapAsyncStatus_Success));
        ++b.released;
    }
    static WGPUFuture map(WGPUBuffer handle, WGPUMapMode mode, size_t start, size_t count,
                          WGPUBufferMapCallbackInfo info) {
        auto& b = live(handle);
        DriverCall call(b.active);
        assert(mode == WGPUMapMode_Read && start == offset && count == bytes.size());
        assert(!b.info.callback && info.callback && info.mode == WGPUCallbackMode_AllowSpontaneous);
        b.info = info;
        if (b.nested) b.nested->complete();
        if (b.inlineCompletion) b.complete();
        return WGPUFuture{futureID};
    }
    static WGPUWaitStatus wait(WGPUInstance instance, size_t count, WGPUFutureWaitInfo* futures,
                               uint64_t timeout) {
        auto& b = reinterpret_cast<Instance*>(instance)->owner;
        DriverCall call(b.active);
        assert(instance == b.instance);
        assert(!b.waits && !b.inlineCompletion && timeout == timeoutNS);
        assert(count == 1 && futures && futures->future.id == futureID && !futures->completed);
        ++b.waits;
        if (b.completeInWait) std::thread([&] { b.complete(); }).join();
        futures->completed = b.reportCompletion ? WGPU_TRUE : WGPU_FALSE;
        return b.waitResult;
    }
    static void* range(WGPUBuffer handle, size_t start, size_t count, bool readOnly) {
        auto& b = live(handle);
        DriverCall call(b.active);
        assert(b.delivered && b.result == WGPUMapAsyncStatus_Success && !b.unmapped);
        assert(start == offset && count == bytes.size());
        if (b.inGetter) b.inGetter->stop();
        if (readOnly) {
            assert(!b.reads && !b.fallbacks);
            ++b.reads;
            return b.constRange ? b.mapped.data() : nullptr;
        }
        assert(!b.fallbacks && (!b.reads || !b.constRange));
        ++b.fallbacks;
        return b.mutableRange ? b.mapped.data() : nullptr;
    }
    static void unmap(WGPUBuffer handle) {
        auto& b = live(handle);
        DriverCall call(b.active);
        assert(b.delivered && b.result == WGPUMapAsyncStatus_Success && !b.unmapped);
        if (b.inUnmap) b.inUnmap->stop();
        b.mapped.fill(0xee); // invalid immediately after unmap
        ++b.unmapped;
    }

    static ReadbackApi api(const char* omit = "", const char* also = "") {
        static thread_local const char *first, *second;
        first = omit;
        second = also;
        return ReadbackApi::resolve([](const char* name) -> WGPUProc {
            if (!std::strcmp(name, first) || !std::strcmp(name, second)) return nullptr;
#define API(fn, value) if (!std::strcmp(name, "wgpu" #fn)) return proc<WGPUProc##fn>(value)
            API(BufferAddRef, retain);
            API(BufferRelease, release);
            API(BufferMapAsync, map);
            API(InstanceWaitAny, wait);
            API(BufferGetConstMappedRange, [](WGPUBuffer h, size_t pos, size_t n) -> const void* {
                return range(h, pos, n, true);
            });
            API(BufferGetMappedRange, [](WGPUBuffer h, size_t pos, size_t n) {
                return range(h, pos, n, false);
            });
            API(BufferUnmap, unmap);
#undef API
            assert(false && "unexpected Dawn dependency");
            return nullptr;
        });
    }

    void* begin(const ReadbackApi& driver = api("", "")) {
        void* job = beginReadback(driver, handle, offset, bytes.size(), dst());
        assert(job && retained == 1 && !released);
        if (!inlineCompletion) assert(readbackStatus(job) == 0);
        return job;
    }
    void* deferred() {
        void* job = beginReadbackCopy(api("wgpuInstanceWaitAny"), handle, offset, bytes.size());
        assert(job && retained == 1 && !released);
        return job;
    }
    int32_t into(const ReadbackApi& driver = api("", "")) {
        return readSyncInto(driver, instance, handle, offset, bytes.size(), timeoutNS, dst());
    }
    uint8_t* allocate(uint64_t* size) {
        return readSync(api(), instance, handle, offset, bytes.size(), timeoutNS, size);
    }
};

void invalid() {
    Buffer b;
    auto api = b.api();
    assert(readbackStatus(nullptr) == 2);
    freeReadback(nullptr);
    assert(!beginReadback(api, nullptr, offset, bytes.size(), b.dst()));
    assert(!beginReadback(api, b.handle, offset, bytes.size(), nullptr));
    assert(!beginReadback(api, b.handle, offset, 0, b.dst()));
    assert(!beginReadback(api, b.handle, UINT64_MAX - 3, bytes.size(), b.dst()));
    assert(!beginReadbackCopy(api, nullptr, offset, bytes.size()));
    assert(!beginReadbackCopy(api, b.handle, offset, 0));
    assert(copyReadback(nullptr, b.dst(), bytes.size()) == 4);
    assert(!readSyncInto(api, nullptr, b.handle, offset, bytes.size(), timeoutNS, b.dst()));
    assert(!readSyncInto(api, b.instance, b.handle, offset, bytes.size(), timeoutNS, nullptr));
    for (const auto& incomplete : {ReadbackApi::resolve(nullptr), b.api("wgpuBufferAddRef"),
        b.api("wgpuBufferRelease"), b.api("wgpuBufferMapAsync"), b.api("wgpuBufferUnmap"),
        b.api("wgpuBufferGetConstMappedRange", "wgpuBufferGetMappedRange")}) {
        assert(!beginReadback(incomplete, b.handle, offset, bytes.size(), b.dst()));
        assert(!beginReadbackCopy(incomplete, b.handle, offset, bytes.size()));
        assert(!b.into(incomplete));
    }
    assert(!b.into(b.api("wgpuInstanceWaitAny")));
    assert(!b.retained && !b.info.callback && !b.released);
}

void completed() {
    for (const char* missing : {"wgpuBufferGetConstMappedRange", "wgpuBufferGetMappedRange",
                                "wgpuInstanceWaitAny"}) {
        Buffer b;
        b.inlineCompletion = true;
        void* job = b.begin(b.api(missing));
        assert(readbackStatus(job) == 1 && b.copied() && b.unmapped == 1);
        assert(b.reads + b.fallbacks == 1 && readbackStatus(job) == 1);
        freeReadback(job);
        b.balanced();
    }
    for (bool fallback : {false, true}) {
        Buffer b;
        b.constRange = false;
        b.mutableRange = fallback;
        void* job = b.begin();
        b.complete();
        assert(!b.reads && !b.fallbacks && !b.unmapped);
        assert(readbackStatus(job) == (fallback ? 1 : 3));
        assert(b.reads == 1 && b.fallbacks == 1 && b.unmapped == 1);
        assert(fallback ? b.copied() : b.destination == Destination{});
        freeReadback(job);
        b.balanced();
    }
    for (auto failure : {WGPUMapAsyncStatus_Error, WGPUMapAsyncStatus_Aborted,
                         WGPUMapAsyncStatus_CallbackCancelled}) {
        Buffer b;
        b.result = failure;
        void* job = b.begin();
        b.complete();
        assert(readbackStatus(job) == 2 && b.destination == Destination{});
        freeReadback(job);
        b.balanced();
    }
}

void nestedCompletion() {
    for (bool cancelled : {false, true}) {
        Buffer earlier;
        void* job = earlier.begin();
        if (cancelled) freeReadback(job);
        Buffer current;
        current.nested = &earlier;
        current.inlineCompletion = true;
        void* other = current.begin();
        assert(earlier.delivered && current.copied() && current.unmapped == 1);
        freeReadback(other);
        current.balanced();
        if (cancelled) {
            assert(earlier.destination == Destination{} && !earlier.reads);
        } else {
            // A legacy caller can free a completed job without polling.
            assert(earlier.destination == Destination{} && !earlier.unmapped);
            freeReadback(job);
            assert(earlier.copied());
        }
        earlier.balanced();
    }
}

void unmapBeforePublication() {
    Buffer b;
    Pause pause;
    b.inUnmap = &pause;
    void* job = b.begin();
    b.complete();
    std::thread reader([&] { assert(readbackStatus(job) == 1); });
    pause.wait();
    assert(readbackStatus(job) == 0);
    pause.resume.set_value();
    reader.join();
    assert(readbackStatus(job) == 1 && b.copied() && !b.released);
    freeReadback(job);
    b.balanced();
}

void freeBeforeCompletion() {
    for (auto result : {WGPUMapAsyncStatus_Success, WGPUMapAsyncStatus_CallbackCancelled}) {
        Buffer b;
        b.result = result;
        freeReadback(b.begin());
        assert(!b.released);
        b.destination.fill(0xa5);
        const auto reused = b.destination;
        std::thread([&] { b.complete(); }).join();
        assert(b.destination == reused);
        b.balanced();
    }
}

void freeDuringDriverCall() {
    Buffer b;
    Pause pause;
    b.inGetter = &pause;
    void* job = b.begin();
    b.complete();
    std::thread reader([&] { assert(readbackStatus(job) == 2); });
    pause.wait();
    // Free must detach the destination without waiting for the driver to
    // return. It must not unmap or drop the reader's buffer reference.
    freeReadback(job);
    assert(!b.released && !b.unmapped);
    b.destination.fill(0x71);
    const auto reused = b.destination;
    pause.resume.set_value();
    reader.join();
    assert(b.destination == reused);
    b.balanced();
}

void raceFreeAndCompletion() {
    for (int i = 0; i < 32; ++i) {
        Buffer b;
        void* job = b.begin();
        Pause start;
        std::thread callback([&] { start.stop(); b.complete(); });
        start.wait();
        start.resume.set_value();
        freeReadback(job);
        callback.join();
        // Either operation may win. A partial copy is never permitted.
        assert(b.copied() || b.destination == Destination{});
        b.balanced();
    }
}

void deferredCopy() {
    for (bool readable : {false, true}) {
        Buffer b;
        b.constRange = b.mutableRange = readable;
        void* job = b.deferred();
        assert(readbackStatus(job) == 0 && copyReadback(job, b.dst(), bytes.size()) == 0);
        std::thread([&] { b.complete(); }).join();
        assert(readbackStatus(job) == 1);

        // A managed caller may need to retry with a larger destination.
        assert(copyReadback(job, nullptr, bytes.size()) == 4);
        assert(copyReadback(job, b.dst(), bytes.size() - 1) == 4);
        assert(!b.reads && !b.fallbacks && !b.unmapped && b.destination == Destination{});
        assert(copyReadback(job, b.dst(), bytes.size()) == (readable ? 1 : 3));
        assert(readable ? b.copied() : b.destination == Destination{});
        assert(b.unmapped == 1 && readbackStatus(job) == (readable ? 1 : 3));

        b.destination.fill(0x4a);
        const auto reused = b.destination;
        assert(copyReadback(job, b.dst(), bytes.size()) == 4 && b.destination == reused);
        freeReadback(job);
        b.balanced();
    }
    {
        Buffer b;
        b.inlineCompletion = true;
        b.result = WGPUMapAsyncStatus_CallbackCancelled;
        void* job = b.deferred();
        assert(readbackStatus(job) == 2 && copyReadback(job, b.dst(), bytes.size()) == 2);
        assert(b.destination == Destination{});
        freeReadback(job);
        b.balanced();
    }
    {
        Buffer b;
        b.inlineCompletion = true;
        void* job = b.begin();
        Destination other{};
        assert(copyReadback(job, other.data(), other.size()) == 4 && other == Destination{});
        assert(b.copied());
        freeReadback(job);
        b.balanced();
    }
}

void abandonDeferredCopy() {
    for (bool completed : {false, true}) {
        Buffer b;
        b.inlineCompletion = completed;
        void* job = b.deferred();
        assert(readbackStatus(job) == (completed ? 1 : 0) && !b.unmapped);
        freeReadback(job);
        if (!completed) {
            assert(!b.released && !b.unmapped);
            std::thread([&] { b.complete(); }).join();
        }
        assert(!b.reads && !b.fallbacks);
        b.balanced();
    }
}

void synchronous() {
    for (bool immediate : {false, true}) {
        Buffer b;
        b.inlineCompletion = immediate;
        assert(b.into() == 1 && b.copied() && b.waits == unsigned(!immediate));
        b.balanced();
    }
    {
        Buffer b;
        b.constRange = false;
        uint64_t size = 0;
        auto* data = b.allocate(&size);
        assert(data && size == bytes.size() && !std::memcmp(data, bytes.data(), size));
        std::free(data);
        b.balanced();
    }
    for (auto result : {WGPUMapAsyncStatus_Success, WGPUMapAsyncStatus_Error}) {
        Buffer b;
        b.constRange = b.mutableRange = false;
        b.result = result;
        uint64_t size = 123;
        assert(!b.allocate(&size) && !size);
        b.balanced();
    }
}

void abandonedWait() {
    for (auto result : {WGPUWaitStatus_TimedOut, WGPUWaitStatus_Error, WGPUWaitStatus_Success}) {
        Buffer b;
        b.waitResult = result;
        b.completeInWait = b.reportCompletion = false; // includes success without a completed future
        assert(!b.into() && b.waits == 1 && !b.released);
        b.destination.fill(0x53);
        const auto reused = b.destination;
        std::thread([&] { b.complete(); }).join();
        assert(!b.reads && !b.fallbacks && b.destination == reused);
        b.balanced();
    }
    {
        // A completed wait alone does not authorize a copy when the
        // spontaneous callback has not yet reported its mapping status.
        Buffer b;
        b.completeInWait = false;
        assert(!b.into() && !b.released);
        b.complete();
        assert(b.destination == Destination{} && !b.reads && !b.fallbacks);
        b.balanced();
    }
    {
        // The driver delivered a successful mapping but the wait itself failed.
        Buffer b;
        b.waitResult = WGPUWaitStatus_Error;
        assert(!b.into() && b.destination == Destination{} && !b.reads && !b.fallbacks);
        b.balanced();
    }
    {
        Buffer b;
        b.waitResult = WGPUWaitStatus_TimedOut;
        b.completeInWait = b.reportCompletion = false;
        uint64_t size = 123;
        assert(!b.allocate(&size) && !size && !b.released);
        b.complete();
        assert(!b.reads && !b.fallbacks);
        b.balanced();
    }
}
} // namespace

int main() {
    invalid();
    completed();
    nestedCompletion();
    unmapBeforePublication();
    freeBeforeCompletion();
    freeDuringDriverCall();
    raceFreeAndCompletion();
    deferredCopy();
    abandonDeferredCopy();
    synchronous();
    abandonedWait();
    std::puts("PASS WebGPU readback lifetime, synchronous waits and concurrent retirement");
}
