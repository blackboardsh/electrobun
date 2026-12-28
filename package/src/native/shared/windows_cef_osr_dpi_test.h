#pragma once

#include "windows_osr_dpi_probe.h"

// Disposable Windows CI diagnostic. No display reconfiguration, global DPI
// changes, explicit CEF resize or synthetic paint. Both test HWNDs are ours.
namespace osrDpiTest {
constexpr int origin = 40;
constexpr COLORREF matteColor = RGB(32, 64, 96);
static const char* fixtureUrl(uint32_t id) {
    return id == 81 ? "views://resource/osr-dpi-fixed.html" : "views://resource/osr-dpi-auto.html";
}
static std::atomic<int> navigationPhase[2]{};

static void navigation(uint32_t id, uint32_t phase, const char* page, int32_t status, const char* reason) {
    if (id != 81 && id != 82) return;
    std::fprintf(stderr, "OSR navigation view=%u phase=%u status=%d reason=%s url=%s\n",
                 id, phase, status, reason ? reason : "", page ? page : "");
    if (phase != 7 && (!page || std::strcmp(page, fixtureUrl(id)))) return;
    auto& current = navigationPhase[id - 81];
    const int previous = current.load();
    // CEF can announce the same provisional URL again as the initial blank
    // document settles. Still require its commit and successful finish.
    if (((previous == 0 || previous == 1) && phase == 1) || (previous == 1 && phase == 3) ||
        (previous == 3 && phase == 4 && (status == 0 || (status >= 200 && status < 300))))
        current = static_cast<int>(phase);
    else
        current = -1;
}

struct Screen {
    COLORREF control = CLR_INVALID, clear = CLR_INVALID, opaque = CLR_INVALID, half = CLR_INVALID;
};

// Read four isolated pixels including a control just outside the layered
// window. CAPTUREBLT includes the alpha-composited foreground, unlike
// PrintWindow or looking only at the CEF DIB.
static Screen sample(HWND owner, HWND matte, int width, int height) {
    Screen result;
    const int y = origin + height / 2;
    const auto belongs = [&](int x, HWND target) {
        return GetAncestor(WindowFromPoint({x, y}), GA_ROOT) == target;
    };
    if (!belongs(origin - 8, matte) || !belongs(origin + width / 2, owner)) return result;
    HDC desktop = GetDC(nullptr);
    if (!desktop) return result;
    HDC copy = CreateCompatibleDC(desktop);
    HBITMAP pixel = CreateCompatibleBitmap(desktop, 1, 1);
    HGDIOBJ previous = copy && pixel ? SelectObject(copy, pixel) : nullptr;
    if (previous) {
        const auto read = [&](int offset) -> COLORREF {
            return BitBlt(copy, 0, 0, 1, 1, desktop, origin + offset, y, SRCCOPY | CAPTUREBLT)
                ? GetPixel(copy, 0, 0) : CLR_INVALID;
        };
        result.control = read(-8);
        result.clear = read(width / 4);
        result.opaque = read(width / 2);
        result.half = read(3 * width / 4);
        SelectObject(copy, previous);
    }
    if (pixel) DeleteObject(pixel);
    if (copy) DeleteDC(copy);
    ReleaseDC(nullptr, desktop);
    return result;
}

static bool nearColor(COLORREF pixel, COLORREF expected) {
    const auto nearChannel = [](int a, int b) { return a >= b - 2 && a <= b + 2; };
    return pixel != CLR_INVALID && nearChannel(GetRValue(pixel), GetRValue(expected)) &&
        nearChannel(GetGValue(pixel), GetGValue(expected)) && nearChannel(GetBValue(pixel), GetBValue(expected));
}

template<class Init, class State, class Drained>
static void check(HMODULE module, Init init, State state, Drained drained) {
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
    auto probe = symbol<bool(*)(uint32_t, UINT, OSRDpiProbe*)>(module, "cefTestOSRDpi");
    auto subscribe = symbol<void(*)(navigationTest::Handler)>(module, "setWebviewLifecycleHandler");
    auto evaluate = symbol<void(*)(void*, const char*)>(module, "evaluateJavaScriptWithNoCompletion");
    WNDCLASSW background{};
    background.lpfnWndProc = DefWindowProcW;
    background.hInstance = GetModuleHandleW(nullptr);
    background.lpszClassName = L"ElectrobunTestDpiMatte";
    background.hbrBackground = CreateSolidBrush(matteColor);
    HWND matte = nullptr;
    outputTest::onUI(module, [&] {
        if (!background.hbrBackground || !RegisterClassW(&background)) return;
        matte = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, background.lpszClassName, L"",
            WS_POPUP, origin - 16, origin - 16, 672, 416, nullptr, nullptr, background.hInstance, nullptr);
        if (matte) {
            ShowWindow(matte, SW_SHOWNOACTIVATE);
            UpdateWindow(matte);
        }
    });
    require(matte && IsWindowVisible(matte), "Show OSR test backing window");
    unsigned failures = 0;
    for (bool full : {false, true}) {
        const uint32_t id = full ? 82 : 81;
        HWND owner = create(id, origin, origin, 320, 192, 0, "hidden", true, 0, 0,
            nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
        require(owner && SetWindowPos(owner, HWND_TOP, origin, origin, 320, 192,
            SWP_SHOWWINDOW | SWP_NOACTIVATE), "Show borderless transparent Electrobun owner");
        // CEF already bootstraps about:blank. Request the fixture once through
        // the normal initial URL path and await its own navigation events.
        subscribe(navigation);
        void* view = init(id, owner, "cef", fixtureUrl(id), 0, 0, 320, 192, full, "",
            nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", true, true);
        require(view != nullptr, "Create transparent test view");
        until([&] { return state(id).GetNamedBoolean(L"ready"); }, "OSR test browser never became ready");
        const auto& phase = navigationPhase[id - 81];
        until([&] { const auto p = phase.load(); return p == 4 || p < 0; }, "OSR fixture navigation timed out");
        subscribe(nullptr);
        require(phase == 4, "OSR fixture navigation failed before DPI measurement");
        bool first = true;
        for (UINT dpi : {96u, 120u, 144u, 192u, 144u, 120u, 96u}) {
            const int width = MulDiv(320, dpi, 96), height = MulDiv(192, dpi, 96);
            RECT suggested{origin, origin, origin + width, origin + height};
            OSRDpiProbe before{}, now{};
            bool ok = false;
            outputTest::onUI(module, [&] {
                ok = probe(id, dpi, &before);
                if (ok) SendMessageW(owner, WM_DPICHANGED, MAKELONG(dpi, dpi), reinterpret_cast<LPARAM>(&suggested));
            });
            require(ok, "Arm private OSR DPI observation");
            // Only the loaded document can acknowledge the baseline by
            // revealing both CSS markers. Later paints come from DPI alone.
            if (first) evaluate(view, "document.getElementById('osr-fixture').hidden = false");
            const auto deadline = GetTickCount64() + (first ? 8000 : 2500);
            first = false;
            Screen screen{};
            RECT bounds{};
            bool frame = false, composition = false;
            do {
                Sleep(32);
                outputTest::onUI(module, [&] {
                    ok = probe(id, 0, &now) && GetWindowRect(owner, &bounds);
                    if (ok && now.frame > before.frame && now.width == width && now.height == height)
                        screen = sample(owner, matte, width, height);
                });
                require(ok, "Observe real OSR paint and window dimensions");
                frame = now.frame > before.frame && now.dipWidth == 320 && now.dipHeight == 192 &&
                    now.width == width && now.height == height && now.uploaded && EqualRect(&bounds, &suggested) &&
                    now.clear == 0 && now.opaque == (0xff002040u | (dpi << 16)) &&
                    (now.half == 0x80808080u || now.half == 0x7f7f7f7fu);
                composition = nearColor(screen.control, matteColor) && nearColor(screen.clear, matteColor) &&
                    nearColor(screen.opaque, RGB(dpi, 32, 64)) && nearColor(screen.half, RGB(144, 160, 176));
            } while (!(frame && composition) && GetTickCount64() < deadline);
            std::fprintf(stderr,
                "OSR DPI mode=%s actual=%u injected=%u css=%u screenQueries=%u->%u seq=%u->%u "
                "viewport=%dx%d paint=%dx%d owner=(%ld,%ld) %ldx%ld "
                "upload=%d error=%lu DIB_ARGB=%08x/%08x/%08x screen_BGR=%08lx/%08lx/%08lx/%08lx "
                "frame=%d composition=%d\n",
                full ? "auto" : "fixed", GetDpiForWindow(owner), dpi,
                (now.opaque & 0xff00ffffu) == 0xff002040u ? (now.opaque >> 16) & 255u : 0u,
                before.screenQueries, now.screenQueries, before.frame, now.frame, now.dipWidth, now.dipHeight,
                now.width, now.height, bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top,
                now.uploaded, now.error, now.clear, now.opaque, now.half, screen.control, screen.clear, screen.opaque,
                screen.half, int(frame), int(composition));
            if (!frame || !composition) ++failures;
        }
        outputTest::onUI(module, [&] { SendMessageW(owner, WM_CLOSE, 0, 0); });
        require(!IsWindow(owner), "Close DPI fixture window");
        until(drained, "DPI fixture browser did not drain");
    }
    outputTest::onUI(module, [&] {
        DestroyWindow(matte);
        UnregisterClassW(background.lpszClassName, background.hInstance);
    });
    require(!failures, "One or more OSR DPI transitions failed, see frame and composition diagnostics");
    std::puts("PASS: Windows CEF OSR DPI transitions and composited alpha");
}
} // namespace osrDpiTest
