#pragma once
// Interactive only. Exercise both hosting models against the same runtime,
// dark document, window procedure and PMv2 DPI policy without shipping a
// second WebView2 input, accessibility and clipping implementation.
#include <dcomp.h>
#include <windowsx.h>
#include <UIAutomation.h>
#pragma comment(lib, "dcomp.lib")
#pragma comment(lib, "uiautomationcore.lib")

namespace resizeProbe {
static ComPtr<ICoreWebView2Controller> controller;
static ComPtr<ICoreWebView2CompositionController> composition;
static ComPtr<IDCompositionDevice> device;
static ComPtr<IDCompositionTarget> target;
static ComPtr<IDCompositionVisual> visual;
static bool ready;

static void error(const std::exception& exception) {
    std::fprintf(stderr, "Resize probe failed: %s\n", exception.what());
    PostQuitMessage(1);
}

static LRESULT CALLBACK message(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    if (msg == WM_CLOSE) {
        PostQuitMessage(ready ? 0 : 1);
        return 0;
    }
    if (msg == WM_DPICHANGED) {
        auto rect = reinterpret_cast<RECT*>(l);
        SetWindowPos(hwnd, nullptr, rect->left, rect->top, rect->right - rect->left,
            rect->bottom - rect->top, SWP_NOZORDER | SWP_NOACTIVATE);
        return 0;
    }
    if (controller && msg == WM_SIZE && w != SIZE_MINIMIZED) {
        RECT rect{};
        GetClientRect(hwnd, &rect);
        if (FAILED(controller->put_Bounds(rect))) PostQuitMessage(1);
    }
    if (controller && msg == WM_MOVE) controller->NotifyParentWindowPositionChanged();
    if (composition) {
        if (msg == WM_GETOBJECT && static_cast<LONG>(l) == UiaRootObjectId) {
            ComPtr<ICoreWebView2CompositionController2> accessible;
            ComPtr<IUnknown> unknown;
            ComPtr<IRawElementProviderSimple> provider;
            if (SUCCEEDED(composition.As(&accessible)) &&
                SUCCEEDED(accessible->get_AutomationProvider(&unknown)) && unknown &&
                SUCCEEDED(unknown.As(&provider)))
                return UiaReturnRawElementProvider(hwnd, w, l, provider.Get());
        }
        if (msg == WM_MOUSEMOVE || msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP || msg == WM_MOUSEWHEEL) {
            POINT pt{GET_X_LPARAM(l), GET_Y_LPARAM(l)};
            if (msg == WM_MOUSEWHEEL) ScreenToClient(hwnd, &pt);
            if (msg == WM_LBUTTONDOWN) {
                SetCapture(hwnd);
                controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
            } else if (msg == WM_LBUTTONUP && GetCapture() == hwnd) ReleaseCapture();
            composition->SendMouseInput(static_cast<COREWEBVIEW2_MOUSE_EVENT_KIND>(msg),
                static_cast<COREWEBVIEW2_MOUSE_EVENT_VIRTUAL_KEYS>(LOWORD(w)),
                msg == WM_MOUSEWHEEL ? GET_WHEEL_DELTA_WPARAM(w) : 0, pt);
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, w, l);
}

static void start(ICoreWebView2Controller* ctrl) {
    check(ctrl != nullptr, "missing controller");
    controller = ctrl;
    RECT rect{};
    GetClientRect(host, &rect);
    hr(ctrl->put_Bounds(rect), "set probe bounds");
    hr(ctrl->put_IsVisible(TRUE), "show probe");
    ComPtr<ICoreWebView2> browser;
    hr(ctrl->get_CoreWebView2(&browser), "get browser");
    hr(browser->NavigateToString(LR"(<style>html{background:#101318;color:white;font:18px system-ui}
      body{height:180vh}input,button{padding:12px}</style>
      <button onclick="this.textContent='Clicked'">Test click</button>
      <label>Keyboard <input></label>
      <p id="metrics"></p><script>function update(){document.getElementById('metrics').textContent=
      innerWidth+' x '+innerHeight+' at '+devicePixelRatio+' DPR'} onresize=update;update()</script>)"),
      "navigate dark fixture");
    ready = true;
    ShowWindow(host, SW_SHOW);
}

static int run(const wchar_t* profile, bool useComposition) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return 1;
    WNDCLASSW wc{};
    wc.lpfnWndProc = message;
    wc.lpszClassName = L"ElectrobunResizeProbe";
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    if (!RegisterClassW(&wc)) return 1;
    host = CreateWindowW(wc.lpszClassName, useComposition ? L"B - DirectComposition" : L"A - Windowed",
        WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, 100, 100, 800, 500, nullptr, nullptr, wc.hInstance, nullptr);
    if (!host) return 1;
    HRESULT result = CreateCoreWebView2EnvironmentWithOptions(nullptr, profile, nullptr,
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
        [useComposition](HRESULT status, ICoreWebView2Environment* env) -> HRESULT {
            try {
                hr(status, "create environment");
                environment = env;
                if (useComposition) {
                    ComPtr<ICoreWebView2Environment3> factory;
                    hr(environment.As(&factory), "get composition factory");
                    hr(DCompositionCreateDevice2(nullptr, IID_PPV_ARGS(&device)), "create DComp device");
                    hr(device->CreateTargetForHwnd(host, TRUE, &target), "target HWND");
                    hr(device->CreateVisual(&visual), "create visual");
                    hr(target->SetRoot(visual.Get()), "attach visual");
                    hr(factory->CreateCoreWebView2CompositionController(host,
                        Callback<ICoreWebView2CreateCoreWebView2CompositionControllerCompletedHandler>(
                        [](HRESULT status, ICoreWebView2CompositionController* value) -> HRESULT {
                            try {
                                hr(status, "create composition controller");
                                composition = value;
                                ComPtr<ICoreWebView2Controller> ctrl;
                                hr(composition.As(&ctrl), "get controller");
                                hr(value->put_RootVisualTarget(visual.Get()), "connect visual");
                                hr(device->Commit(), "commit visual");
                                start(ctrl.Get());
                            } catch (const std::exception& ex) { error(ex); }
                            return S_OK;
                        }).Get()), "start composition controller");
                } else {
                    hr(env->CreateCoreWebView2Controller(host,
                        Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                        [](HRESULT status, ICoreWebView2Controller* value) -> HRESULT {
                            try { hr(status, "create windowed controller"); start(value); }
                            catch (const std::exception& ex) { error(ex); }
                            return S_OK;
                        }).Get()), "start windowed controller");
                }
            } catch (const std::exception& ex) { error(ex); }
            return S_OK;
        }).Get());
    MSG msg{};
    int exitCode = 1;
    if (SUCCEEDED(result)) {
        while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (msg.message == WM_QUIT) exitCode = static_cast<int>(msg.wParam);
    }
    if (composition) composition->put_RootVisualTarget(nullptr);
    composition.Reset();
    if (controller) controller->Close();
    controller.Reset();
    visual.Reset();
    target.Reset();
    device.Reset();
    environment.Reset();
    DestroyWindow(host);
    CoUninitialize();
    return exitCode;
}
} // namespace resizeProbe
