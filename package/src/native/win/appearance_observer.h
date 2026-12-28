#pragma once

#include <windows.h>
#include <roapi.h>
#include <winrt/Windows.UI.h>
#include <winrt/Windows.UI.ViewManagement.h>
#include <cstdint>
#include <optional>

namespace electrobun {

inline bool readAppsUseDarkTheme(BOOL* dark) {
    DWORD light = 0;
    DWORD size = sizeof(light);
    const auto status = RegGetValueW(HKEY_CURRENT_USER,
        L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
        L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &light, &size);
    if (status != ERROR_SUCCESS || size != sizeof(light) || light > 1) return false;
    *dark = !light;
    return true;
}

// The UI host needs only this preference. Avoid activating WinRT to read
// the accent when attaching a view or receiving a settings broadcast.
inline std::optional<bool> readReducedMotion() {
    BOOL animate;
    if (!SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animate, 0))
        return std::nullopt;
    return !animate;
}

struct UIMotionSubscription {
    using Callback = void (*)(void*, bool);
    Callback callback = nullptr;
    std::optional<bool> last;

    // Claim a change before releasing the handler lock. A callback may
    // reenter the window procedure or replace its own attachment.
    Callback update(std::optional<bool> reduced) {
        if (!callback || !reduced || reduced == last) return nullptr;
        last = reduced;
        return callback;
    }
};

struct WindowsAppearance {
    static constexpr uint32_t scheme = 1, accent = 2, contrast = 4, motion = 8;
    uint32_t available = 0;
    uint32_t flags = 0;
    uint32_t rgba = 0;

    static uint32_t pack(winrt::Windows::UI::Color value) {
        return (uint32_t(value.R) << 24) | (uint32_t(value.G) << 16) |
               (uint32_t(value.B) << 8) | value.A;
    }

    static WindowsAppearance read() {
        WindowsAppearance sample;
        BOOL dark;
        if (readAppsUseDarkTheme(&dark)) {
            sample.available |= scheme;
            if (dark) sample.flags |= scheme;
        }
        HIGHCONTRASTW high{};
        high.cbSize = sizeof(high);
        if (SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(high), &high, 0)) {
            sample.available |= contrast;
            if (high.dwFlags & HCF_HIGHCONTRASTON) sample.flags |= contrast;
        }
        if (auto reduced = readReducedMotion()) {
            sample.available |= motion;
            if (*reduced) sample.flags |= motion;
        }

        // UISettings returns the system accent, unlike DWM frame tint or a
        // particular window's theme. Older hosts may lack this WinRT API.
        struct Apartment {
            HRESULT result = RoInitialize(RO_INIT_SINGLETHREADED);
            ~Apartment() { if (SUCCEEDED(result)) RoUninitialize(); }
        } apartment;
        if (SUCCEEDED(apartment.result) || apartment.result == RPC_E_CHANGED_MODE) {
            try {
                using namespace winrt::Windows::UI::ViewManagement;
                // This apartment can end after each read. The projected default
                // constructor may reuse a cached factory from a prior apartment.
                // Keep activation and every reference local to this sample.
                const winrt::hstring name{winrt::name_of<UISettings>()};
                winrt::com_ptr<::IInspectable> instance;
                winrt::check_hresult(RoActivateInstance(
                    static_cast<HSTRING>(winrt::get_abi(name)), instance.put()));
                sample.rgba = pack(instance.as<UISettings>().GetColorValue(UIColorType::Accent));
                sample.available |= accent;
            } catch (...) {
                // Keep the independent Win32 preferences.
            }
        }
        return sample;
    }
};

// UI-thread only. A message-only window misses broadcasts, and a tray app
// may have no visible windows. Keep one hidden HWND only while subscribed.
class AppearanceObserver {
public:
    using Handler = void (*)(uint32_t, uint32_t, uint32_t);
    using Reader = WindowsAppearance (*)();
    explicit AppearanceObserver(Reader source = WindowsAppearance::read) : read(source) {}

    uint32_t set(HINSTANCE module, Handler next) {
        if (!next) {
            handler = nullptr;
            if (window) DestroyWindow(window);
            window = nullptr;
            queued = false;
            return 0;
        }
        const auto sample = read();
        if (!sample.available) return 1;
        if (!window) {
            WNDCLASSW wc{};
            wc.lpfnWndProc = proc;
            wc.hInstance = module;
            wc.lpszClassName = L"ElectrobunAppearanceObserver";
            if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return 4;
            window = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, wc.lpszClassName,
                L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, module, nullptr);
            if (!window) return 4;
            SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
        }
        handler = next;
        next(sample.available, sample.flags, sample.rgba); // Synchronous Core baseline.
        return 0;
    }

private:
    friend struct AppearanceObserverTest;
    static constexpr UINT refresh = WM_APP + 1;
    bool queued = false;
    Reader read;
    Handler handler = nullptr;
    HWND window = nullptr;

    static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        auto* self = reinterpret_cast<AppearanceObserver*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (self && (msg == WM_SETTINGCHANGE || msg == WM_THEMECHANGED ||
                     msg == WM_SYSCOLORCHANGE || msg == WM_DWMCOLORIZATIONCOLORCHANGED)) {
            // Shell broadcasts often arrive in a burst. Defer WinRT work
            // until after the synchronous broadcast and sample only once.
            if (!self->queued) self->queued = PostMessageW(hwnd, refresh, 0, 0) != FALSE;
            return 0;
        }
        if (self && msg == refresh && self->queued) {
            self->queued = false;
            const auto sample = self->read();
            // WinRT may pump messages, including detach. A callback may
            // itself destroy this window, so never access it afterwards.
            if (sample.available && self->window == hwnd && self->handler)
                self->handler(sample.available, sample.flags, sample.rgba);
            return 0;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
};

} // namespace electrobun
