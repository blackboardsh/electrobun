// WinRT includes the experimental coroutine header under the C++17 harness.
#define _SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS
#undef NDEBUG
#include "tray.h"
#include <cassert>

#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "gdi32.lib")
using namespace electrobun;

static unsigned modifications = 0, clicks = 0;
static BOOL mockSuccess = TRUE;
static BOOL WINAPI notify(DWORD action, PNOTIFYICONDATAW data) {
    assert(action == NIM_MODIFY && data->uID == 42 && data->uFlags == NIF_TIP);
    ++modifications;
    return mockSuccess;
}
static HRESULT WINAPI bounds(const NOTIFYICONIDENTIFIER* id, RECT* rect) {
    assert(id->uID == 42 && id->cbSize == sizeof(*id));
    *rect = {-240, 75, -210, 105};
    return mockSuccess ? S_OK : S_FALSE;
}
static SHORT WINAPI key(int code) {
    return code == VK_SHIFT || code == VK_MENU || code == VK_RWIN ? SHORT(0x8000) : 0;
}
static void click(uint32_t, const char*) { assert(false && "should use dispatcher"); }
static void dispatch(StatusItemHandler fn, uint32_t id, const char* payload) {
    assert(fn == click && id == 42);
    assert(std::string(payload) == R"({"button":2,"modifiers":13})");
    ++clicks;
}

static BOOL WINAPI updateIcon(DWORD action, PNOTIFYICONDATAW data) {
    assert(action == NIM_MODIFY && data->uFlags == NIF_ICON && data->uID == 42);
    assert(data->hIcon && data->hIcon != LoadIcon(nullptr, IDI_APPLICATION));
    ICONINFO info{};
    assert(GetIconInfo(data->hIcon, &info));
    BITMAP bitmap{};
    assert(GetObjectW(info.hbmColor, sizeof(bitmap), &bitmap));
    assert(bitmap.bmWidth == 24 && bitmap.bmHeight == 16);
    DeleteObject(info.hbmColor);
    DeleteObject(info.hbmMask);
    return mockSuccess;
}

static void testFileReplacement() {
    // The harness runs in a private temporary directory. Build both a PNG
    // and an ICO with one PNG-compressed frame at a different source size.
    std::vector<uint8_t> pixels(32 * 32 * 4, 255);
    assert(native_image::encode(pixels.data(), 32, 32, 2, 0, nullptr,
        [](void*, const uint8_t* bytes, uint32_t length, uint32_t, uint32_t) -> uint32_t {
            const uint8_t header[] = {0,0,1,0,1,0, 32,32,0,0,1,0,32,0};
            const uint32_t entry[] = {length, 22};
            std::ofstream ico("icon.ico", std::ios::binary), png("icon.PNG", std::ios::binary);
            ico.write(reinterpret_cast<const char*>(header), sizeof(header));
            ico.write(reinterpret_cast<const char*>(entry), sizeof(entry));
            ico.write(reinterpret_cast<const char*>(bytes), length);
            png.write(reinterpret_cast<const char*>(bytes), length);
            return ico && png ? 0 : 4;
        }) == 0);
    WindowsTray tray;
    tray.iconWidth = 24;
    tray.iconHeight = 16;
    NOTIFYICONDATAW current{};
    current.uID = 42;
    current.uFlags = NIF_ICON;
    current.hIcon = tray.loadIconFile("icon.PNG");
    assert(updateIcon(NIM_MODIFY, &current));
    for (const auto* path : {"icon.ico", "icon.PNG"}) {
        const auto old = current.hIcon;
        mockSuccess = FALSE;
        assert(tray.replaceIconFile(current, path, updateIcon) == 4 && current.hIcon == old);
        mockSuccess = TRUE;
        assert(updateIcon(NIM_MODIFY, &current));
        assert(tray.replaceIconFile(current, path, updateIcon) == 0 && current.hIcon != old);
    }
    DestroyIcon(current.hIcon);
}

int main() {
    // Missing icon paths can exceed a fixed-size log line on installed apps.
    const auto fallback = LoadIcon(nullptr, IDI_APPLICATION);
    assert(fallback);
    const auto missing = std::string(320, 'x') + "/icon.ico";
    testFileReplacement();
    assert(WindowsTray{}.loadIconFile(missing) == fallback);
    assert(WindowsTray{}.loadIconFile("") == fallback);
    assert(WindowsTray{}.loadIconFile("\xff") == fallback);
    WindowsTrayParser parser;
    WindowsTray tray;
    NOTIFYICONDATAW icon{};
    icon.uID = 42;
    const std::string maximum(127, 't');
    assert(tray.tooltip(icon, maximum.c_str(), notify) == 0 && tray.explicitTip);
    assert(tray.tooltip(icon, (maximum + "x").c_str(), notify) == 5);
    assert(tray.tooltip(icon, "\xff", notify) == 5 && modifications == 1);
    mockSuccess = FALSE;
    assert(tray.tooltip(icon, "ignored", notify) == 4);
    assert(std::wstring(icon.szTip) == std::wstring(127, L't'));
    mockSuccess = TRUE;
    assert(tray.tooltip(icon, "", notify) == 0 && icon.szTip[0] == 0);

    assert(tray.button(WM_LBUTTONDOWN) == 0 && tray.button(WM_LBUTTONUP) == 1);
    assert(tray.button(WM_RBUTTONUP) == 2 && tray.button(WM_MBUTTONUP) == 3);
    configureMenuCallbackDispatcher(dispatch);
    tray.click = click;
    tray.report(42, 2, key);
    tray.click = nullptr;
    tray.report(42, 2, key);
    assert(clicks == 1);
    configureMenuCallbackDispatcher(nullptr);
    for (tray.trigger = 0; tray.trigger <= 4; ++tray.trigger) {
        assert(tray.automatic(1) == (tray.trigger != 2 && tray.trigger != 4));
        assert(tray.automatic(2) == (tray.trigger != 1 && tray.trigger != 4));
        assert(!tray.automatic(3));
    }

    RECT rect{};
    assert(tray.bounds(icon, rect, bounds));
    WindowsLogicalMonitor monitor;
    monitor.dpi = 144;
    monitor.physicalBounds.left = -1920;
    monitor.logicalBounds.left = -1280;
    double coords[4]{};
    tray.logicalBounds(rect, monitor, coords);
    assert(coords[0] == -160 && coords[1] == 50 && coords[2] == 20 && coords[3] == 20);
    mockSuccess = FALSE;
    assert(!tray.bounds(icon, rect, bounds));

    SimpleJsonValue parsed;
    assert(parser.parse(R"([{"label":"\u2603","enabled":false,"submenu":[{"action":"A"}]}])", parsed));
    const auto& item = parsed.arrayValue.at(0).objectValue;
    assert(item.at("label").stringValue == "\xe2\x98\x83");
    assert(!item.at("enabled").boolValue);
    assert(item.at("submenu").arrayValue.at(0).objectValue.at("action").stringValue == "A");
    for (auto invalid : {"[}", "{}", "[1]", R"([{"action":"a\u0000b"}])", R"([{"enabled":"true"}])",
            R"([{"submenu":[false]}])", "[]garbage"}) {
        SimpleJsonValue rejected;
        assert(!parser.parse(invalid, rejected));
    }
    parser.shutdown();
    SimpleJsonValue next;
    assert(parser.parse("[]", next));
    parser.shutdown();
    assert(!tray.busy());
    tray.queued = true;
    assert(tray.busy());
    tray.queued = false;
    tray.tracking = true;
    assert(tray.busy());
}
