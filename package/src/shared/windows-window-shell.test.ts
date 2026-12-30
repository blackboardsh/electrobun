import { describe, expect, it, spyOn } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { expectOverlayDipContract } from "../preload/__tests__/overlayDipContract";
import * as internalRpc from "../preload/internalRpc";

const windowsWrapper = readFileSync(
	join(import.meta.dirname, "../native/win/nativeWrapper.cpp"),
	"utf8",
);

function sourceBetween(start: string, end: string) {
	const startIndex = windowsWrapper.indexOf(start);
	const endIndex = windowsWrapper.indexOf(end, startIndex + start.length);
	if (startIndex < 0 || endIndex < 0) {
		throw new Error(`Could not find native source section: ${start} ... ${end}`);
	}
	return windowsWrapper.slice(startIndex, endIndex);
}

describe("Windows per-monitor DPI and window shell", () => {
	it("selects PMv2 before creating the event-loop HWND", () => {
		const setup = sourceBetween(
			"ELECTROBUN_EXPORT bool prepareMainThreadDispatcher(",
			"ELECTROBUN_EXPORT void startEventLoop(",
		);
		const eventLoop = sourceBetween(
			"ELECTROBUN_EXPORT void startEventLoop(",
			"ELECTROBUN_EXPORT void stopEventLoop()",
		);

		expect(windowsWrapper).toContain("SetProcessDpiAwarenessContext");
		expect(windowsWrapper).toContain("SetThreadDpiAwarenessContext");
		expect(eventLoop).toContain("prepareMainThreadDispatcher()");
		const configure = setup.indexOf("configurePerMonitorDpiAwareness()");
		expect(configure).toBeGreaterThanOrEqual(0);
		expect(configure).toBeLessThan(setup.indexOf("CreateWindowW("));
	});

	it("accepts the suggested per-monitor rectangle on DPI changes", () => {
		const dpiChange = sourceBetween("case WM_DPICHANGED:", "case WM_NCCALCSIZE:");
		expect(dpiChange).toContain("suggested->left");
		expect(dpiChange).toContain("suggested->right - suggested->left");
		expect(dpiChange).toContain("SetWindowPos(");
		expect(dpiChange).toContain("NotifyParentWindowPositionChanged()");
	});

	it("updates WebView2 and reports topology-aware logical coordinates on move", () => {
		const move = sourceBetween("case WM_MOVE:", "case WM_SIZE:");
		expect(move).toContain("NotifyParentWindowPositionChanged()");
		expect(move).toContain("GetWindowRect(hwnd, &physicalFrame)");
		expect(move).toContain("windowsMonitorForHandle(");
		expect(move).toContain("physicalScreenPointToLogical(");
		expect(move).toContain("data->moveHandler(");
		expect(move.indexOf("physicalScreenPointToLogical(")).toBeLessThan(
			move.indexOf("data->moveHandler("),
		);
		expect(move).not.toContain("GET_X_LPARAM(lParam)");
		expect(move).not.toContain("GET_Y_LPARAM(lParam)");
	});

	it("uses the logical monitor topology for public window and screen geometry", () => {
		const creation = sourceBetween(
			"ELECTROBUN_EXPORT HWND createWindowWithFrameAndStyleFromWorker(",
			"ELECTROBUN_EXPORT void setWindowTitle(",
		);
		const windowGeometry = sourceBetween(
			"ELECTROBUN_EXPORT void setWindowPosition(",
			"ELECTROBUN_EXPORT void resizeWebview(",
		);
		const screenGeometry = sourceBetween(
			"static std::string serializeWindowsDisplay(",
			" * COOKIE MANAGEMENT API",
		);

		expect(creation).toContain("windowsMonitorForLogicalPoint(");
		expect(creation).toContain("logicalToPhysicalScreenRect(");
		expect(windowGeometry).toContain("logicalScreenPointToPhysical(");
		expect(windowGeometry).toContain("physicalScreenPointToLogical(");
		expect(windowGeometry).toContain("physicalToLogicalCoordinate(");
		expect(screenGeometry).toContain("windowsLogicalMonitors()");
		expect(screenGeometry).toContain("windowsMonitorForHandle(");
		expect(screenGeometry).toContain("const RECT& bounds = monitor.logicalBounds");
		expect(screenGeometry).toContain(
			"const RECT& workArea = monitor.logicalWorkArea",
		);
		expect(screenGeometry).toContain("physicalScreenPointToLogical(");
	});

	it("translates Windows UI input from the drawable client origin", () => {
		const contentOrigin = sourceBetween(
			"ELECTROBUN_EXPORT void getWindowContentOrigin(",
			"ELECTROBUN_EXPORT void resizeWebview(",
		);

		expect(contentOrigin).toContain("ClientToScreen(hwnd, &clientOrigin)");
		expect(contentOrigin).toContain("physicalScreenPointToLogical(");
	});

	it("sizes full-window UI surfaces from the drawable client area", () => {
		const contentSize = sourceBetween(
			"ELECTROBUN_EXPORT void getWindowContentSize(",
			"ELECTROBUN_EXPORT void resizeWebview(",
		);
		const initialization = sourceBetween(
			"ELECTROBUN_EXPORT AbstractView* initWGPUView(",
			"ELECTROBUN_EXPORT MyScriptMessageHandlerWithReply*",
		);

		expect(contentSize).toContain("GetClientRect(hwnd, &clientRect)");
		expect(contentSize).toContain("physicalToLogicalCoordinate(");
		expect(initialization).toContain("GetClientRect(containerHwnd, &physicalBounds)");
	});

	it("routes committed WM_CHAR text separately from virtual-key events", () => {
		const textBridge = sourceBetween(
			"typedef void (*WindowTextHandler)",
			"static void updateWindowTheme(",
		);
		const inputMessages = sourceBetween(
			"// Forward mouse and keyboard events to CEF OSR view if present",
			"case WM_CLOSE:",
		);

		expect(textBridge).toContain("std::atomic<WindowTextHandler>");
		expect(textBridge).toContain("value < 0x20 || value == 0x7f");
		expect(textBridge).toContain("value >= 0xd800 && value <= 0xdbff");
		expect(textBridge).toContain("value >= 0xdc00 && value <= 0xdfff");
		expect(textBridge).toContain("0x10000 + ((high - 0xd800) << 10)");
		expect(inputMessages).toContain("if (data && msg == WM_CHAR)");
		expect(inputMessages).toContain("dispatchWindowText(");
	});

	it("registers WGPU child views on their owning UI thread", () => {
		const initialization = sourceBetween(
			"ELECTROBUN_EXPORT AbstractView* initWGPUView(",
			"ELECTROBUN_EXPORT MyScriptMessageHandlerWithReply*",
		);
		const dispatchEnd = initialization.indexOf("\n    });");
		const retention = initialization.indexOf("retainWGPUView(view);");
		const registration = initialization.indexOf("container->AddAbstractView(view);");

		expect(retention).toBeGreaterThan(0);
		expect(retention).toBeLessThan(dispatchEnd);
		expect(registration).toBeGreaterThan(0);
		expect(registration).toBeLessThan(dispatchEnd);
		expect(initialization).toContain("bool initialized = false");
		expect(initialization).toContain("if (!initialized)");
	});

	it("preserves native-layer z-order when resizing WGPU child views", () => {
		const wgpuResize = sourceBetween(
			"class WGPUView : public AbstractView {",
			"    void setTransparent(bool transparent) override {",
		);
		const explicitZOrder = sourceBetween(
			"void BringViewToFront(AbstractView* targetView)",
			"    ~ContainerView()",
		);

		expect(wgpuResize).toContain("SWP_NOZORDER");
		expect(wgpuResize).not.toContain("SetWindowPos(hwnd, HWND_TOP");
		expect(explicitZOrder).toContain("SetWindowPos(view->hwnd, HWND_TOP");
	});

	it("enables Dawn's shared fence for cross-device presentation", () => {
		const bridgeState = sourceBetween(
			"// DComp zero-copy bridge function pointers",
			"static std::wstring getExecutableDirW()",
		);
		const bridgeInitialization = sourceBetween(
			"static bool initDCompBridgeForSurface(",
			"ELECTROBUN_EXPORT void wgpuSurfaceConfigureMainThread(",
		);
		// acquire and present are shared by Dawn surfaces and UI views
		const bridgeFrames = sourceBetween(
			"static bool dcompBridgeAcquire(",
			"ELECTROBUN_EXPORT uint64_t wgpuQueueOnSubmittedWorkDoneShim(",
		);
		const deviceCreation = sourceBetween(
			"ELECTROBUN_EXPORT void wgpuCreateAdapterDeviceMainThread(",
			"ELECTROBUN_EXPORT void loadHTMLInWebView(",
		);

		expect(bridgeState).toContain("WGPUProcDeviceImportSharedFence");
		expect(bridgeState).toContain("WGPUSharedFence presentationSharedFence");
		expect(bridgeInitialization).toContain("presentDevice->CreateFence(");
		expect(bridgeInitialization).toContain("presentationFence->CreateSharedHandle(");
		expect(bridgeInitialization).toContain("p_wgpuDeviceImportSharedFence(");
		expect(bridgeInitialization).toContain(
			"if (!hasDXGISharedHandle || !hasSharedFence)",
		);
		expect(bridgeInitialization).toContain("using normal HWND surface");
		expect(bridgeFrames).toContain("beginDesc.fences = &presentationFence");
		expect(bridgeFrames).toContain("presentContext->Wait(");
		expect(bridgeFrames).toContain("presentContext->Signal(");
		expect(bridgeFrames).toContain("bridge->unusable.store(true)");
		expect(bridgeFrames).not.toContain("pendingFences");
		// The shared request test verifies all four feature combinations.
		// Only this platform opts its native wrapper into D3D12 interop.
		expect(deviceCreation).toContain("electrobun::wgpu::AdapterMode::D3D12Interop");
	});

	it("converts public child-view DIPs to raw Win32 pixels and reapplies them on DPI changes", () => {
		const initialWebView2Bounds = sourceBetween(
			"static RECT initialWebView2Bounds(",
			"// Internal factory method for creating WebView2 instances",
		);
		const resizeWebview = sourceBetween(
			"ELECTROBUN_EXPORT void resizeWebview(",
			"// Internal function to stop window movement",
		);
		const dpiChange = sourceBetween("case WM_DPICHANGED:", "case WM_NCCALCSIZE:");

		// The initial bounds resolve the latest logical frame at the container's
		// DPI through the view's shared DIP-to-pixel helper.
		const physicalFrameForDpi = sourceBetween(
			"bool physicalFrameForDpi(UINT dpi, RECT& frame)",
			"UINT parentDpi() const",
		);
		expect(initialWebView2Bounds).toContain("physicalFrameForDpi(");
		expect(initialWebView2Bounds).toContain("windowsDpiForWindow(containerHwnd)");
		expect(physicalFrameForDpi).toContain("logicalToPhysicalRect(");
		expect(resizeWebview).toContain("setLogicalFrame(x, y, width, height)");
		expect(resizeWebview).toContain("logicalToPhysicalRect(");
		expect(resizeWebview).toContain("abstractView->parentDpi()");
		expect(dpiChange).toContain("ResizeFixedViewsForDpi(");
	});

	it("keeps preload overlay frames and masks in DIPs until the native boundary", async () => {
		expectOverlayDipContract("windows");
		// The scale can invalidate the native view without changing CSS geometry.
		// Check what both real elements hand to the bridge at creation and on
		// a cross-monitor move, including a custom hole and a clipped left edge.
		const frame = { x: -20.25, y: 40.5, width: 800.5, height: 600.25 };
		const mask = { getBoundingClientRect: () => ({ x: 15.25, y: 55.75, width: 10.5, height: 9.75 }) };
		const host = Object.assign(new EventTarget(), {
			__electrobunPlatform: "windows", innerWidth: 1200, innerHeight: 900, devicePixelRatio: 1,
		});
		const globals = {
			window: host,
			document: { querySelectorAll: (selector: string) => selector === "#mask" ? [mask] : [] },
			HTMLElement: EventTarget,
			ResizeObserver: class {
				observe() {}
				disconnect() {}
			},
			requestAnimationFrame: () => 0,
		};
		const originals = Object.keys(globals).map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)] as const);
		const request = spyOn(internalRpc, "request").mockResolvedValue(42);
		const send = spyOn(internalRpc, "send").mockImplementation(() => {});
		try {
			for (const [name, value] of Object.entries(globals)) {
				Object.defineProperty(globalThis, name, { configurable: true, value });
			}
			const { ElectrobunWebviewTag } = await import("../preload/webviewTag");
			const { ElectrobunWgpuTag } = await import("../preload/wgpuTag");
			for (const scale of [1, 2]) {
				for (const tag of [new ElectrobunWebviewTag(), new ElectrobunWgpuTag()]) {
					host.devicePixelRatio = scale;
					Object.assign(tag, {
						isConnected: true,
						getAttribute: (name: string) => name === "masks" ? "#mask" : null,
						hasAttribute: (name: string) => name === "masks",
						getBoundingClientRect: () => ({ ...frame }),
					});
					request.mockClear();
					send.mockClear();
					try {
						const prefix = "initWebview" in tag ? "webviewTag" : "wgpuTag";
						if ("initWebview" in tag) await tag.initWebview();
						else await tag.initWgpuView();
						expect(request).toHaveBeenCalledTimes(1);
						expect(request).toHaveBeenCalledWith(`${prefix}Init`, expect.objectContaining({ frame }));
						expect(send).toHaveBeenCalledTimes(1);
						host.devicePixelRatio = scale === 1 ? 2 : 1;
						host.dispatchEvent(new Event("scroll"));
						expect(send).toHaveBeenCalledTimes(2);
						for (const [type, payload] of send.mock.calls) {
							expect(type).toBe(`${prefix}Resize`);
							expect(payload).toMatchObject({ id: 42, frame });
							expect(JSON.parse((payload as { masks: string }).masks)).toEqual([
								{ x: 35.5, y: 15.25, width: 10.5, height: 9.75 },
								{ x: 0, y: 0, width: 20.25, height: 600.25 },
							]);
						}
						tag.addMaskSelector("#mask", { radius: 100 });
						const rounded = send.mock.calls.at(-1)![1] as { masks: string };
						expect(JSON.parse(rounded.masks)[0]).toEqual({
							x: 35.5, y: 15.25, width: 10.5, height: 9.75, radius: 4.875,
						});
					} finally {
						tag.disconnectedCallback();
					}
				}
			}
		} finally {
			send.mockRestore();
			request.mockRestore();
			for (const [name, descriptor] of originals) {
				if (descriptor) Object.defineProperty(globalThis, name, descriptor);
				else Reflect.deleteProperty(globalThis, name);
			}
		}
	});

	it("reports CEF OSR geometry in DIPs while retaining physical paint buffers", () => {
		const renderGeometry = sourceBetween(
			"void GetViewRect(",
			"void OnPaint(",
		);

		expect(renderGeometry).toContain("physicalToLogicalSize(");
		expect(renderGeometry).toContain("CefDisplay::ConvertScreenRectFromPixels(");
		expect(renderGeometry).toContain(
			"CefDisplay::GetDisplayMatchingBounds(pixelRoot, true)",
		);
		expect(renderGeometry).toContain("display->GetDeviceScaleFactor()");
		expect(renderGeometry).toContain("display->GetBounds()");
		expect(renderGeometry).toContain("display->GetWorkArea()");
		expect(windowsWrapper).toContain("browser->GetHost()->NotifyScreenInfoChanged()");
		expect(windowsWrapper).toContain("browser->GetHost()->NotifyMoveOrResizeStarted()");
	});

	it("keeps DIP masks aligned with physical child-view hit tests and regions", () => {
		const maskHitTest = sourceBetween(
			"bool isPointInMask(POINT localPoint)",
			"// Virtual methods for subclass-specific functionality",
		);
		expect(maskHitTest).toContain("PtInRect(&hole, localPoint)");
		expect(windowsWrapper).toContain("electrobun::applyOverlayPixels(browserHwnd, maskJSON, parentDpi(), appliedHoles)");
		expect(windowsWrapper).toContain("electrobun::applyOverlayPixels(hwnd, maskJSON, parentDpi(), appliedHoles)");
		expect(windowsWrapper).toContain("appliedHoles = std::move(localHoles)");
	});

	it("keeps popup maximize inside the destination monitor work area", () => {
		const minMax = sourceBetween("case WM_GETMINMAXINFO:", "case WM_DPICHANGED:");
		expect(minMax).toContain("(style & WS_POPUP) != 0");
		expect(minMax).toContain("MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)");
		expect(minMax).toContain("rcWork.left - monitorInfo.rcMonitor.left");
		expect(minMax).toContain("rcWork.right - monitorInfo.rcWork.left");
	});

	it("lets WebView2 follow monitor scale/origin and native app-region hit testing", () => {
		expect(windowsWrapper).toContain(
			"ctrl3->put_ShouldDetectMonitorScaleChanges(TRUE)",
		);
		expect(windowsWrapper).toContain(
			"COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS",
		);
		expect(windowsWrapper).toContain(
			"settings9->put_IsNonClientRegionSupportEnabled(TRUE)",
		);
	});

	it("keeps native title bars synchronized with the Windows app theme", () => {
		const appearance = readFileSync(
			join(import.meta.dirname, "../native/win/appearance_observer.h"),
			"utf8",
		);
		expect(appearance).toContain('L"AppsUseLightTheme"');
		expect(windowsWrapper).toContain("readAppsUseDarkTheme(&useDarkTheme)");
		expect(windowsWrapper).toContain("case WM_SETTINGCHANGE:");
		expect(windowsWrapper).toContain("updateWindowTheme(hwnd)");
		expect(windowsWrapper).toContain(
			"setWindowAttribute(hwnd, 19, &useDarkTheme, sizeof(useDarkTheme))",
		);
	});

	it("returns focus to embedded web content when a window is activated", () => {
		const activation = sourceBetween(
			"static void activateVisibleWindow(HWND hwnd)",
			"ELECTROBUN_EXPORT void showWindow",
		);
		expect(windowsWrapper).toContain(
			"controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC)",
		);
		expect(windowsWrapper).toContain("browser->GetHost()->SetFocus(true)");
		expect(windowsWrapper).toContain("void FocusActiveView()");
		expect(activation).toContain("FocusActiveView()");
	});

	it("resizes the windowless CEF viewport before requesting a repaint", () => {
		const cefResize = sourceBetween(
			"void resize(const RECT& frame, const char* masksJson) override {",
			"// CEF-specific implementation of mask functionality",
		);
		expect(cefResize).toContain("if (is_osr_mode)");
		expect(cefResize).toContain("client->SetOSRViewSize(width, height)");
		expect(cefResize.indexOf("SetOSRViewSize"))
			.toBeLessThan(cefResize.indexOf("WasResized"));
	});

	it("keeps native child views alive until the core close callback unregisters them", () => {
		const closeWindow = sourceBetween(
			"ELECTROBUN_EXPORT void closeWindow(",
			"ELECTROBUN_EXPORT void requestWindowClose(",
		);
		const windowProc = sourceBetween(
			"LRESULT CALLBACK WindowProc(",
			"static void removeTransientNotificationIcon(",
		);

		expect(closeWindow).toContain("PostMessage(hwnd, WM_CLOSE");
		expect(closeWindow).not.toContain("g_containerViews.erase");
		expect(windowProc).toContain("case WM_DESTROY:");
		expect(windowProc).toContain("g_containerViews.erase(hwnd)");
	});
});
