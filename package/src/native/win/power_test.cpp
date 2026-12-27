#undef NDEBUG
#include "power.h"
#include <cassert>
#include <vector>

namespace electrobun {
struct PowerObserverTest {
    static inline std::vector<uint32_t> events;
    static inline PowerObserver observer;
    static inline bool detach;
    static inline WindowsPower sample;
    static void callback(uint32_t event, uint32_t known, uint32_t flags, uint32_t percent) {
        assert(percent == sample.percent && (known & flags) == flags);
        events.push_back(event | (flags << 8));
        if (detach) observer.subscribe(nullptr, nullptr);
    }

    static void run() {
        SYSTEM_POWER_STATUS status{};
        status.ACLineStatus = status.BatteryFlag = status.BatteryLifePercent = 255;
        sample.parse(status);
        assert(sample.available == 32 && sample.flags == 0 && sample.percent == 0);
        status.ACLineStatus = 1;
        status.BatteryFlag = 128;
        status.BatteryLifePercent = 100;
        sample.parse(status);
        assert(sample.available == 35 && sample.flags == 1 && sample.percent == 0);
        sample = {};
        status.BatteryFlag = 8;
        status.BatteryLifePercent = 49;
        sample.parse(status);
        assert(sample.available == 47 && sample.flags == 7 && sample.percent == 49);
        sample = {};
        status.ACLineStatus = 0;
        status.BatteryFlag = 4;
        status.BatteryLifePercent = 0;
        sample.parse(status);
        assert(sample.available == 47 && sample.flags == 2 && sample.percent == 0);
        sample = {};
        observer.subscribe(callback, [] { return sample; });
        assert(events.size() == 1);
        assert(observer.message(WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK));
        assert(observer.message(WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK));
        assert(!observer.message(WM_WTSSESSION_CHANGE, WTS_SESSION_LOGON));
        assert(observer.message(WM_POWERBROADCAST, PBT_APMPOWERSTATUSCHANGE));
        assert(observer.message(WM_POWERBROADCAST, PBT_APMSUSPEND));
        detach = true;
        assert(observer.message(WM_POWERBROADCAST, PBT_APMRESUMEAUTOMATIC));
        assert(!observer.message(WM_POWERBROADCAST, PBT_APMRESUMESUSPEND));
        assert(events == std::vector<uint32_t>({0, 16 << 8, 0, 0, 1, 2}));
    }
};
} // namespace electrobun

// Fake handles are never passed to a Windows power-management function.
static unsigned created, closed, setSystem, setDisplay, clearSystem, clearDisplay;
static unsigned fail;
static HANDLE WINAPI create(PREASON_CONTEXT context) {
    assert(context->Flags == POWER_REQUEST_CONTEXT_SIMPLE_STRING);
    assert(std::wstring(context->Reason.SimpleReasonString) == L"Mock \x2603");
    if (fail == 1) { SetLastError(ERROR_NOT_SUPPORTED); return INVALID_HANDLE_VALUE; }
    return reinterpret_cast<HANDLE>(static_cast<uintptr_t>(++created));
}
static BOOL WINAPI request(HANDLE, POWER_REQUEST_TYPE type) {
    if (type == PowerRequestDisplayRequired) ++setDisplay;
    else { assert(type == PowerRequestSystemRequired); ++setSystem; }
    if (fail == (type == PowerRequestDisplayRequired ? 3u : 2u)) {
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    return TRUE;
}
static BOOL WINAPI clear(HANDLE, POWER_REQUEST_TYPE type) {
    if (type == PowerRequestDisplayRequired) ++clearDisplay;
    else { assert(type == PowerRequestSystemRequired); ++clearSystem; }
    return fail != 4;
}
static BOOL WINAPI closeMock(HANDLE) { ++closed; return TRUE; }

int main() {
    electrobun::PowerObserverTest::run();
    electrobun::WindowsPowerRequests requests({create, request, clear, closeMock});
    constexpr char reason[] = "Mock \xe2\x98\x83";
    uint64_t a = 0, b = 0;
    assert(requests.acquire(3, reason, &a) == 1);
    assert(requests.acquire(1, "", &a) == 5);
    assert(requests.acquire(1, "\xff", &a) == 5);
    assert(requests.acquire(1, std::string(256, 'x').c_str(), &a) == 5);
    assert(created == 0);
    assert(requests.acquire(1, reason, &a) == 0 && a);
    assert(requests.acquire(2, reason, &b) == 0 && b && a != b);
    assert(setSystem == 2 && setDisplay == 1);
    assert(requests.release(a) == 0 && requests.release(a) == 6);
    assert(clearSystem == 1 && clearDisplay == 0);
    assert(requests.release(b) == 0 && clearSystem == 2 && clearDisplay == 1);
    for (fail = 1; fail <= 3; ++fail) {
        assert(requests.acquire(2, reason, &a) == (fail == 1 ? 1 : 2) && !a);
        assert(closed == created);
    }
    assert(clearSystem == 3);
    assert(requests.acquire(2, reason, &a) == 0);
    assert(requests.release(a) == 4 && requests.release(a) == 6);
    assert(clearSystem == 4 && clearDisplay == 2 && created == closed);
}
