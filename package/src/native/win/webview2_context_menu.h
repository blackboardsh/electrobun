#pragma once

#include "native_image.h"
#include <WebView2.h>
#include <shlwapi.h>
#include <wincrypt.h>
#include <winrt/Windows.Data.Json.h>
#include <memory>
#include <string>

#pragma comment(lib, "crypt32.lib")
#pragma comment(lib, "shlwapi.lib")

namespace electrobun::webview2_menu {

using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Callback;

// Keep commands and payloads in the originating document. Native code only
// receives display metadata, a one-use nonce and numeric item positions.
inline constexpr wchar_t script[] = LR"MENU(
(() => {
    if (window !== window.top) return;
    let pending;
    window.addEventListener("contextmenu", event => {
        if (!event.isTrusted) return;
        pending = undefined;
        const row = event.composedPath().find(node => node?.hasAttribute?.("data-electrobun-context-menu"));
        const json = row?.getAttribute("data-electrobun-context-menu");
        if (!json || json.length > 65536) return;
        try {
            const items = JSON.parse(json);
            if (!Array.isArray(items) || !items.length || items.length > 16) return;
            if (!items.every(item => item && typeof item.command === "string" &&
                item.command.length && item.command.length <= 128 &&
                typeof item.label === "string" && item.label.trim() && item.label.length <= 128 &&
                !/[\x00-\x1f\x7f]/.test(item.label) &&
                (item.enabled === undefined || typeof item.enabled === "boolean"))) return;
            const token = Array.from(crypto.getRandomValues(new Uint8Array(16)),
                byte => byte.toString(16).padStart(2, "0")).join("");
            pending = { token, items, row, event, singleFrame: window.length === 0, time: performance.now(), taken: false };
        } catch {}
    }, true);
    Object.defineProperty(window, "__electrobunContextMenu", { value: Object.freeze({
        take(requireSingleFrame = false) {
            if (!pending || pending.taken || pending.event.defaultPrevented ||
                performance.now() - pending.time > 2000) return null;
            pending.taken = true;
            if (requireSingleFrame && (!pending.singleFrame || window.length !== 0)) return null;
            return { token: pending.token, items: pending.items.map(({ label, enabled, icon }) =>
                ({ label, enabled: enabled !== false, icon })) };
        },
        select(token, index) {
            if (!pending?.taken || pending.token !== token) return;
            const { row, items } = pending;
            pending = undefined;
            const item = items[index];
            if (!row.isConnected || !item || item.enabled === false) return;
            row.dispatchEvent(new CustomEvent("electrobun-context-menu-select", {
                bubbles: true, composed: true, detail: { command: item.command, payload: item.payload }
            }));
        }
    }) });
})();
)MENU";

inline ComPtr<IStream> icon(const winrt::Windows::Data::Json::JsonObject& item) {
    using namespace winrt::Windows::Data::Json;
    if (!item.HasKey(L"icon") || item.GetNamedValue(L"icon").ValueType() != JsonValueType::Object) return {};
    const auto variants = item.GetNamedObject(L"icon");
    const COLORREF text = GetSysColor(COLOR_MENUTEXT);
    const bool dark = GetRValue(text) + GetGValue(text) + GetBValue(text) > 382;
    const auto base64 = variants.GetNamedString(dark ? L"dark" : L"light", L"");
    if (base64.empty() || base64.size() > 8192) return {};
    BYTE png[6144];
    DWORD size = sizeof(png);
    if (!CryptStringToBinaryW(base64.c_str(), base64.size(), CRYPT_STRING_BASE64 | CRYPT_STRING_STRICT,
            png, &size, nullptr, nullptr) || size < 24 ||
        memcmp(png, "\x89PNG\r\n\x1a\n\0\0\0\015IHDR\0\0\0\020\0\0\0\020", 24)) return {};
    if (native_image::decode(png, size, 0, nullptr,
        [](void*, const uint8_t*, uint32_t, uint32_t w, uint32_t h) -> uint32_t {
            return w == 16 && h == 16 ? 0 : 4;
        })) return {};
    ComPtr<IStream> stream;
    stream.Attach(SHCreateMemStream(png, size));
    return stream;
}

struct Deferral {
    ComPtr<ICoreWebView2Deferral> value;
    void complete() {
        auto held = std::move(value);
        if (held) held->Complete();
    }
    ~Deferral() { complete(); }
};

template<class View>
inline void append(ICoreWebView2ContextMenuItemCollection* menu,
                   ICoreWebView2Environment9* factory, LPCWSTR json,
                   std::weak_ptr<View> owner, UINT64 document) {
    using namespace winrt::Windows::Data::Json;
    const auto request = JsonObject::Parse(json);
    const std::wstring token(request.GetNamedString(L"token"));
    if (token.size() != 32 || token.find_first_not_of(L"0123456789abcdef") != token.npos) return;
    const auto items = request.GetNamedArray(L"items");
    UINT32 position = 0;
    if (!items.Size() || items.Size() > 16 || FAILED(menu->get_Count(&position))) return;
    for (UINT32 i = 0; i < items.Size(); ++i) {
        const auto item = items.GetObjectAt(i);
        const auto label = item.GetNamedString(L"label");
        if (label.empty() || label.size() > 128) continue;
        std::wstring escaped;
        for (const auto c : label) {
            if (c < 32 || c == 127) return;
            if (c == L'&') escaped += c;
            escaped += c;
        }
        const bool enabled = item.GetNamedBoolean(L"enabled");
        auto stream = icon(item);
        ComPtr<ICoreWebView2ContextMenuItem> command;
        if (FAILED(factory->CreateContextMenuItem(escaped.c_str(), stream.Get(),
                COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_COMMAND, &command)) ||
            FAILED(command->put_IsEnabled(enabled ? TRUE : FALSE))) continue;
        if (enabled) {
            const auto selection = L"window.__electrobunContextMenu?.select('" + token + L"'," +
                std::to_wstring(i) + L")";
            EventRegistrationToken registration{};
            const auto handler = Callback<ICoreWebView2CustomItemSelectedEventHandler>(
                [owner, document, selection](ICoreWebView2ContextMenuItem*, IUnknown*) -> HRESULT {
                    const auto view = owner.lock();
                    if (!view || view->isRemoved() || !view->navigation ||
                        view->navigation->output.committed != document) return S_OK;
                    if (const auto browser = view->getWebView())
                        browser->ExecuteScript(selection.c_str(), nullptr);
                    return S_OK;
                });
            if (!handler || FAILED(command->add_CustomItemSelected(handler.Get(), &registration))) continue;
        }
        if (SUCCEEDED(menu->InsertValueAtIndex(position, command.Get()))) ++position;
    }
}

template<class View>
inline void install(ICoreWebView2* browser, ICoreWebView2Environment* environment,
                    std::weak_ptr<View> owner) {
    ComPtr<ICoreWebView2_11> events;
    ComPtr<ICoreWebView2Environment9> factory;
    if (FAILED(browser->QueryInterface(IID_PPV_ARGS(&events))) ||
        FAILED(environment->QueryInterface(IID_PPV_ARGS(&factory)))) return;
    EventRegistrationToken registration{};
    const auto hook = Callback<ICoreWebView2ContextMenuRequestedEventHandler>(
        [owner, factory](ICoreWebView2* sender, ICoreWebView2ContextMenuRequestedEventArgs* args) -> HRESULT {
          try {
            const auto view = owner.lock();
            if (!view || view->isRemoved() || !view->navigation || view->getWebView().Get() != sender) return S_OK;
            const auto document = view->navigation->output.committed;
            ComPtr<ICoreWebView2ContextMenuTarget> target;
            BOOL mainFrame = FALSE;
            if (!document || FAILED(args->get_ContextMenuTarget(&target)) ||
                FAILED(target->get_IsRequestedForMainFrame(&mainFrame))) return S_OK;
            // WebView2 159 can report FALSE for a top-level click even on a
            // page with no frames. Require matching URIs AND a trusted event
            // in a frame-free top document. Same-URL iframes are ambiguous.
            if (!mainFrame) {
                LPWSTR frame = nullptr, page = nullptr;
                const bool matches = SUCCEEDED(target->get_FrameUri(&frame)) && frame && *frame &&
                    SUCCEEDED(target->get_PageUri(&page)) && page && wcscmp(frame, page) == 0;
                CoTaskMemFree(frame);
                CoTaskMemFree(page);
                if (!matches) return S_OK;
            }
            ComPtr<ICoreWebView2ContextMenuItemCollection> menu;
            if (FAILED(args->get_MenuItems(&menu))) return S_OK;
            auto deferred = std::make_shared<Deferral>();
            if (FAILED(args->GetDeferral(&deferred->value))) return S_OK;
            auto result = Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
                [deferred, owner, factory, document, menu](HRESULT hr, LPCWSTR json) -> HRESULT {
                    try {
                        const auto view = owner.lock();
                        if (SUCCEEDED(hr) && json && wcsnlen(json, 65537) <= 65536 &&
                            view && !view->isRemoved() && view->navigation && view->navigation->output.committed == document) {
                            append(menu.Get(), factory.Get(), json, owner, document);
                        }
                    } catch (...) {} // Invalid contributions leave the built-in menu available.
                    deferred->complete();
                    return S_OK;
                });
            const auto take = mainFrame ? L"window.__electrobunContextMenu?.take()" :
                L"window.__electrobunContextMenu?.take(true)";
            if (!result || FAILED(sender->ExecuteScript(take, result.Get())))
                deferred->complete();
            return S_OK;
          } catch (...) { return S_OK; }
        });
    if (!hook || FAILED(events->add_ContextMenuRequested(hook.Get(), &registration))) return;
    if (FAILED(browser->AddScriptToExecuteOnDocumentCreated(script, nullptr)))
        events->remove_ContextMenuRequested(registration);
}

} // namespace electrobun::webview2_menu
