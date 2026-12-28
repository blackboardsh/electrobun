#pragma once
#include <windows.h>
#include <wtsapi32.h>
#include <array>
#include <cstdint>
#include <mutex>
#include "../shared/windows_utf.h"

#pragma comment(lib, "wtsapi32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "uuid.lib")

namespace electrobun {

struct WindowsPower {
    static constexpr uint32_t external = 1, battery = 2, charging = 4,
        capacity = 8, locked = 16, suspend = 32;
    uint32_t available = suspend; // Desktop top-level windows receive WM_POWERBROADCAST.
    uint32_t flags = 0;
    uint32_t percent = 0;

    void parse(const SYSTEM_POWER_STATUS& state) {
        if (state.ACLineStatus <= 1) {
            available |= external;
            if (state.ACLineStatus) flags |= external;
        }
        if (state.BatteryFlag != 255) {
            available |= battery;
            if (state.BatteryFlag & 128) return; // No system battery.
            flags |= battery;
            available |= charging;
            if (state.BatteryFlag & 8) flags |= charging;
        }
        if (state.BatteryLifePercent <= 100) {
            available |= capacity;
            percent = state.BatteryLifePercent;
        }
    }

    void session(LONG state) {
        if (state != WTS_SESSIONSTATE_LOCK && state != WTS_SESSIONSTATE_UNLOCK) return;
        available |= locked;
        if (state == WTS_SESSIONSTATE_LOCK) flags |= locked;
        else flags &= ~locked;
    }

    static WindowsPower read() {
        WindowsPower sample;
        SYSTEM_POWER_STATUS status{};
        if (GetSystemPowerStatus(&status)) sample.parse(status);
        LPWSTR buffer = nullptr;
        DWORD length = 0;
        if (WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION,
                WTSSessionInfoEx, &buffer, &length)) {
            auto* info = reinterpret_cast<WTSINFOEXW*>(buffer);
            if (info && length >= sizeof(*info) && info->Level == 1)
                sample.session(info->Data.WTSInfoExLevel1.SessionFlags);
            WTSFreeMemory(buffer);
        }
        return sample;
    }
};

// Only subscribed applications need a broadcast window. Message-only HWNDs
// do not receive power broadcasts. All accesses run on the UI thread.
class PowerObserver {
public:
    using Handler = void (*)(uint32_t, uint32_t, uint32_t, uint32_t);
    using Reader = WindowsPower (*)();

    uint32_t set(HINSTANCE module, Handler next) {
        if (!next) {
            handler = nullptr;
            if (window) {
                if (battery) UnregisterPowerSettingNotification(battery);
                if (source) UnregisterPowerSettingNotification(source);
                if (session) WTSUnRegisterSessionNotification(window);
                DestroyWindow(window);
                window = nullptr;
            }
            return 0;
        }
        if (!window) {
            WNDCLASSW wc{};
            wc.hInstance = module;
            wc.lpszClassName = L"ElectrobunPowerObserver";
            wc.lpfnWndProc = proc;
            if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return 4;
            window = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, wc.lpszClassName,
                L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, module, nullptr);
            if (!window) return 4;
            SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
            // Setting-specific signals supplement PBT_APMPOWERSTATUSCHANGE.
            battery = RegisterPowerSettingNotification(window, &GUID_BATTERY_PERCENTAGE_REMAINING, DEVICE_NOTIFY_WINDOW_HANDLE);
            source = RegisterPowerSettingNotification(window, &GUID_ACDC_POWER_SOURCE, DEVICE_NOTIFY_WINDOW_HANDLE);
            session = WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION);
        }
        subscribe(next, WindowsPower::read);
        return 0;
    }

private:
    friend struct PowerObserverTest;
    HWND window = nullptr;
    HPOWERNOTIFY battery = nullptr, source = nullptr;
    BOOL session = FALSE;
    Handler handler = nullptr;
    Reader read = nullptr;

    void subscribe(Handler next, Reader reader) {
        handler = next;
        read = reader;
        if (next) emit(0);
    }

    void emit(uint32_t event, WPARAM change = 0) {
        auto sample = read();
        if (change == WTS_SESSION_LOCK) sample.session(WTS_SESSIONSTATE_LOCK);
        if (change == WTS_SESSION_UNLOCK) sample.session(WTS_SESSIONSTATE_UNLOCK);
        if (auto callback = handler)
            callback(event, sample.available, sample.flags, sample.percent);
    }

    bool message(UINT msg, WPARAM wp) {
        if (!handler) return false;
        if (msg == WM_WTSSESSION_CHANGE && (wp == WTS_SESSION_LOCK || wp == WTS_SESSION_UNLOCK)) {
            emit(0, wp);
            return true;
        }
        if (msg != WM_POWERBROADCAST) return false;
        switch (wp) {
            case PBT_APMPOWERSTATUSCHANGE:
            case PBT_POWERSETTINGCHANGE: emit(0); break;
            case PBT_APMSUSPEND: emit(1); break;
            case PBT_APMRESUMEAUTOMATIC:
            case PBT_APMRESUMESUSPEND: emit(2); break;
            default: return false;
        }
        return true;
    }

    static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        auto* self = reinterpret_cast<PowerObserver*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (self && self->message(msg, wp)) return TRUE;
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
};

// Power requests are handle-scoped, unlike thread-scoped execution state.
// Keep OS handles private so a stale or unknown token can never close an
// unrelated kernel object. Release works even after the UI loop exits.
class WindowsPowerRequests {
public:
    struct Api {
        decltype(&PowerCreateRequest) create;
        decltype(&PowerSetRequest) set;
        decltype(&PowerClearRequest) clear;
        decltype(&CloseHandle) close;
    };
    explicit WindowsPowerRequests(Api provider) : api(provider) {}

    uint32_t acquire(uint32_t kind, const char* reason, uint64_t* out) {
        if (!out) return 5;
        *out = 0;
        if (kind != 1 && kind != 2) return 1;
        if (!reason || !*reason) return 5;
        const auto size = strnlen(reason, 256);
        std::wstring text;
        if (size > 255 || !utf8ToWide({reason, size}, text)) return 5;
        REASON_CONTEXT context{};
        context.Version = POWER_REQUEST_CONTEXT_VERSION;
        context.Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING;
        context.Reason.SimpleReasonString = text.data();

        std::lock_guard<std::mutex> lock(mutex);
        for (auto& slot : slots) {
            if (slot.handle) continue;
            HANDLE handle = api.create(&context);
            if (!handle || handle == INVALID_HANDLE_VALUE) return failure();
            if (!api.set(handle, PowerRequestSystemRequired)) {
                const auto status = failure();
                api.close(handle);
                return status;
            }
            if (kind == 2 && !api.set(handle, PowerRequestDisplayRequired)) {
                const auto status = failure();
                api.clear(handle, PowerRequestSystemRequired);
                api.close(handle);
                return status;
            }
            if (++serial == 0) ++serial;
            slot = {handle, serial, kind == 2};
            *out = serial;
            return 0;
        }
        return 8;
    }

    uint32_t release(uint64_t token) {
        std::lock_guard<std::mutex> lock(mutex);
        for (auto& slot : slots) {
            if (!slot.handle || slot.token != token) continue;
            bool ok = true;
            if (slot.display && !api.clear(slot.handle, PowerRequestDisplayRequired)) ok = false;
            if (!api.clear(slot.handle, PowerRequestSystemRequired)) ok = false;
            if (!api.close(slot.handle)) ok = false;
            slot = {};
            return ok ? 0 : 4;
        }
        return 6;
    }

private:
    Api api;
    std::mutex mutex;
    struct Request { HANDLE handle; uint64_t token; bool display; };
    std::array<Request, 64> slots{};
    uint64_t serial = 0;
    static uint32_t failure() {
        switch (GetLastError()) {
            case ERROR_ACCESS_DENIED: return 2;
            case ERROR_NOT_SUPPORTED:
            case ERROR_CALL_NOT_IMPLEMENTED: return 1;
            default: return 4;
        }
    }
};

} // namespace electrobun
