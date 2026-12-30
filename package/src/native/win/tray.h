#pragma once
#include <Windows.h>
#include <shellapi.h>
#include <roapi.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <map>
#include <string>
#include <string_view>
#include <vector>
#include "native_image.h"
#include "../shared/menu_callbacks.h"
#include "../shared/windows_dpi.h"
#include "../shared/windows_utf.h"

struct SimpleJsonValue {
    enum Type { STRING, BOOL, ARRAY, OBJECT, UNKNOWN };
    Type type = UNKNOWN;
    std::string stringValue;
    bool boolValue = false;
    std::vector<SimpleJsonValue> arrayValue;
    std::map<std::string, SimpleJsonValue> objectValue;
};

namespace electrobun {

struct WindowsTray {
    using Notify = decltype(&Shell_NotifyIconW);
    using GetRect = decltype(&Shell_NotifyIconGetRect);
    using KeyState = decltype(&GetKeyState);

    StatusItemHandler click = nullptr;
    uint32_t trigger = 0;
    bool explicitTip = false;
    bool queued = false;
    bool tracking = false;
    POINT point{};
    UINT alignment = TPM_BOTTOMALIGN;

    bool busy() const { return queued || tracking; }

    UINT iconWidth = 0, iconHeight = 0;
    UINT targetWidth() const { return iconWidth ? iconWidth : GetSystemMetrics(SM_CXSMICON); }
    UINT targetHeight() const { return iconHeight ? iconHeight : GetSystemMetrics(SM_CYSMICON); }

    HICON loadPng(const std::wstring& path) const try {
        std::ifstream file(path.c_str(), std::ios::binary | std::ios::ate);
        const std::streamoff size = file.tellg();
        if (size <= 0 || size > native_image::maxBytes) return nullptr;
        std::vector<uint8_t> bytes(static_cast<size_t>(size));
        if (!file.seekg(0).read(reinterpret_cast<char*>(bytes.data()), size)) return nullptr;
        struct Target { UINT width, height; HICON icon; } target{targetWidth(), targetHeight(), nullptr};
        native_image::decode(bytes.data(), static_cast<UINT>(size), (std::max)(target.width, target.height),
            &target, [](void* context, const uint8_t* rgba, uint32_t, uint32_t w, uint32_t h) -> uint32_t {
                auto& out = *static_cast<Target*>(context);
                out.icon = native_image::trayIcon(rgba, w, h, out.width, out.height);
                return out.icon ? 0 : 4;
            });
        return target.icon;
    } catch (...) { return nullptr; }

    // Use the same requested dimensions on creation and replacement. Keep
    // LoadImage's native ICO frame selection when no size was specified.
    HICON loadIconFile(std::string_view path) const {
        std::wstring wide;
        if (!path.empty() && utf8ToWide(path, wide)) {
            if (wide.size() >= 4 && !_wcsicmp(wide.c_str() + wide.size() - 4, L".png")) {
                if (auto icon = loadPng(wide)) return icon;
            } else if (auto image = LoadImageW(nullptr, wide.c_str(), IMAGE_ICON, iconWidth, iconHeight, LR_LOADFROMFILE)) {
                return static_cast<HICON>(image);
            }
        }
        return LoadIcon(nullptr, IDI_APPLICATION);
    }

    uint32_t replaceIconFile(NOTIFYICONDATAW& current, std::string_view path, Notify notify = Shell_NotifyIconW) const {
        native_image::PendingIcon icon{loadIconFile(path)};
        return icon.publish(current, notify);
    }

    uint32_t tooltip(NOTIFYICONDATAW& icon, const char* text, Notify notify) {
        std::wstring wide;
        if (!text || !utf8ToWide(text, wide) || wide.size() >= std::size(icon.szTip)) return 5;
        auto update = icon;
        update.uFlags = NIF_TIP;
        copyWideToBuffer(wide, update.szTip);
        if (!notify(NIM_MODIFY, &update)) return 4;
        copyWideToBuffer(wide, icon.szTip);
        explicitTip = true;
        return 0;
    }

    static uint32_t button(UINT message) {
        switch (message) {
            case WM_LBUTTONUP: return 1;
            case WM_RBUTTONUP: return 2;
            case WM_MBUTTONUP: return 3;
            default: return 0;
        }
    }

    bool automatic(uint32_t button) const {
        return (button == 1 || button == 2) && (trigger == 0 || trigger == 3 || trigger == button);
    }

    void report(uint32_t id, uint32_t button, KeyState key) const {
        if (!click) return;
        auto pressed = [key](int code) { return (key(code) & 0x8000) != 0; };
        const unsigned mods = (pressed(VK_SHIFT) ? 1 : 0) | (pressed(VK_CONTROL) ? 2 : 0) |
            (pressed(VK_MENU) ? 4 : 0) | (pressed(VK_LWIN) || pressed(VK_RWIN) ? 8 : 0);
        char payload[48];
        std::snprintf(payload, sizeof(payload), "{\"button\":%u,\"modifiers\":%u}", button, mods);
        dispatchMenuCallback(click, id, payload);
    }

    static bool bounds(const NOTIFYICONDATAW& icon, RECT& rect, GetRect getRect) {
        NOTIFYICONIDENTIFIER identifier{};
        identifier.cbSize = sizeof(identifier);
        identifier.hWnd = icon.hWnd;
        identifier.uID = icon.uID;
        return getRect(&identifier, &rect) == S_OK && rect.right > rect.left && rect.bottom > rect.top;
    }

    static void logicalBounds(const RECT& r, const WindowsLogicalMonitor& m, double* out) {
        out[0] = physicalScreenToLogicalCoordinate(r.left, m.physicalBounds.left, m.logicalBounds.left, m.dpi);
        out[1] = physicalScreenToLogicalCoordinate(r.top, m.physicalBounds.top, m.logicalBounds.top, m.dpi);
        out[2] = physicalToLogicalCoordinate(r.right - r.left, m.dpi);
        out[3] = physicalToLogicalCoordinate(r.bottom - r.top, m.dpi);
    }

    // Strict updates use WinRT's JSON decoder. Build a fresh config before
    // touching the active HMENU, including validation of nested items.
    static bool decode(const winrt::Windows::Data::Json::JsonArray& array, SimpleJsonValue& config,
                       unsigned depth = 0) {
        using namespace winrt::Windows::Data::Json;
        if (depth > 32) return false;
        config.type = SimpleJsonValue::ARRAY;
        for (const auto& entry : array) {
            if (entry.ValueType() != JsonValueType::Object) return false;
            auto& item = config.arrayValue.emplace_back();
            item.type = SimpleJsonValue::OBJECT;
            for (const auto& pair : entry.GetObject()) {
                const auto key = winrt::to_string(pair.Key());
                const auto value = pair.Value();
                if (key == "submenu") {
                    if (value.ValueType() != JsonValueType::Array ||
                        !decode(value.GetArray(), item.objectValue[key], depth + 1)) return false;
                } else if (key == "enabled" || key == "hidden" || key == "checked") {
                    if (value.ValueType() != JsonValueType::Boolean) return false;
                    auto& field = item.objectValue[key];
                    field.type = SimpleJsonValue::BOOL;
                    field.boolValue = value.GetBoolean();
                } else if (key == "type" || key == "label" || key == "action" ||
                           key == "role" || key == "accelerator" || key == "tooltip") {
                    if (value.ValueType() != JsonValueType::String) return false;
                    auto& field = item.objectValue[key];
                    field.type = SimpleJsonValue::STRING;
                    field.stringValue = winrt::to_string(value.GetString());
                    if (field.stringValue.find('\0') != std::string::npos) return false;
                }
            }
        }
        return true;
    }

};

// The WinRT JSON factory can be cached across calls. A tray-only owner may
// have no other apartment. Hold one reference from the first update through
// the UI loop's cleanup instead of tearing down WinRT between updates.
class WindowsTrayParser {
    bool initialized = false;
public:
    void shutdown() {
        if (initialized) {
            initialized = false;
            winrt::clear_factory_cache();
            RoUninitialize();
        }
    }

    bool parse(const char* json, SimpleJsonValue& result) {
        if (!initialized) {
            const HRESULT hr = RoInitialize(RO_INIT_SINGLETHREADED);
            if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return false;
            initialized = SUCCEEDED(hr);
        }
        std::wstring text;
        if (!json || !utf8ToWide(json, text)) return false;
        try {
            using winrt::Windows::Data::Json::JsonArray;
            JsonArray parsed{nullptr};
            return JsonArray::TryParse(text, parsed) && WindowsTray::decode(parsed, result);
        } catch (const winrt::hresult_error&) {
            return false;
        }
    }
};

} // namespace electrobun
