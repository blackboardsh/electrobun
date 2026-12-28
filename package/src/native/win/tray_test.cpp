// WinRT includes the experimental coroutine header under the C++17 harness.
#define _SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS
#undef NDEBUG
#include "tray.h"
#include <cassert>

#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "user32.lib")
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

int main() {
    // Missing icon paths can exceed a fixed-size log line on installed apps.
    const auto fallback = LoadIcon(nullptr, IDI_APPLICATION);
    assert(fallback);
    const auto missing = std::string(320, 'x') + "/icon.ico";
    assert(WindowsTray::loadIconFile(missing, 22, 22, 0) == fallback);
    assert(WindowsTray::loadIconFile("", 0, 0, LR_DEFAULTSIZE) == fallback);
    assert(WindowsTray::loadIconFile("\xff", 0, 0, LR_DEFAULTSIZE) == fallback);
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
