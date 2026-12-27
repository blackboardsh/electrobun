import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

// Source contracts complement the real delayed-controller Kitchen regression.
// These assertions alone do not establish Windows runtime or visible UI coverage.
const source = readFileSync(join(import.meta.dirname, "../native/win/nativeWrapper.cpp"), "utf8");

function section(start: string, end: string, text = source) {
	const offset = text.indexOf(start);
	const limit = text.indexOf(end, offset + start.length);
	if (offset < 0 || limit < 0) throw new Error(`Missing native section: ${start} ... ${end}`);
	return text.slice(offset, limit);
}

function precedes(text: string, earlier: string, later: string) {
	expect(text).toContain(earlier);
	expect(text).toContain(later);
	expect(text.indexOf(earlier)).toBeLessThan(text.indexOf(later));
}

const view = section("class WebView2View : public AbstractView", "ComPtr<ICoreWebView2Controller> getController()");
const controllerCompletion = section("auto controllerCompletedHandler =", "const auto held = g_webview2TestHeldControllers.find(view->webviewId);");

describe("Windows WebView2 asynchronous initialization source contracts", () => {
	test("applies a view's browser accelerator opt-out before navigation", () => {
		const init = section("ELECTROBUN_EXPORT AbstractView* initWebview(", "ELECTROBUN_EXPORT AbstractView* initWGPUView(");
		precedes(init, "const bool browserAcceleratorKeysEnabled = nextBrowserAcceleratorKeysEnabled;", "nextBrowserAcceleratorKeysEnabled = true;");
		expect(init).toContain("transparent, sandbox, browserAcceleratorKeysEnabled");

		const creation = section("static std::shared_ptr<WebView2View> createWebView2View(", "// Create WebView2 environment");
		precedes(creation, "view->browserAcceleratorKeysEnabled = browserAcceleratorKeysEnabled;", "MainThreadDispatcher::dispatch_sync(");
		precedes(controllerCompletion, "if (!view->browserAcceleratorKeysEnabled)", "settings3->put_AreBrowserAcceleratorKeysEnabled(FALSE);");
		precedes(controllerCompletion, "settings3->put_AreBrowserAcceleratorKeysEnabled(FALSE);", "// Navigate to URL or load pending HTML");
	});

	test("registers ownership before controller creation can enqueue initial navigation", () => {
		const creation = section("// Store URL and scripts in view to survive async callbacks", "// Create WebView2 environment");
		precedes(creation, "retainAbstractView(view);", "MainThreadDispatcher::dispatch_sync(");
		const factoryCall = section("ELECTROBUN_EXPORT AbstractView* initWebview(", "ELECTROBUN_EXPORT AbstractView* initWGPUView(");
		expect(factoryCall).not.toContain("retainAbstractView(webview2View)");
	});

	test("retains the latest visibility request before checking controller readiness", () => {
		const transparent = section("void setTransparent(bool transparent) override", "// Override passthrough implementation", view);
		precedes(transparent, "if (removed) return;", "pendingStartTransparent = transparent;");
		precedes(transparent, "pendingStartTransparent = transparent;", "if (!controller || !isCreationComplete)");
		expect(transparent).toContain("controller->put_IsVisible(transparent ? FALSE : TRUE)");
	});

	test("retains both desired and logical passthrough state before controller readiness", () => {
		const passthrough = section("void setPassthrough(bool enable) override", "void resize(const RECT& frame", view);
		precedes(passthrough, "if (removed) return;", "pendingStartPassthrough = enable;");
		precedes(passthrough, "pendingStartPassthrough = enable;", "if (!controller || !containerHwnd)");
		precedes(passthrough, "AbstractView::setPassthrough(enable)", "if (!controller || !containerHwnd)");
	});

	test("retains bounds and masks without a controller and applies COM bounds without a second queue", () => {
		const resize = view.slice(view.indexOf("void resize(const RECT& frame"));
		precedes(resize, "if (removed) return;", "visualBounds = frame;");
		precedes(resize, "visualBounds = frame;", "if (!controller) return;");
		precedes(resize, "if (masksJson)", 'maskJSON = next == "[]" ? "" : next;');
		precedes(resize, 'maskJSON = next == "[]" ? "" : next;', "if (!maskJSON.empty()) clipRequested.store(true);");
		precedes(resize, "clipRequested.store(true);", "if (!controller) return;");
		precedes(resize, "controller->put_Bounds(frame)", "if (clipRequested.load()) applyVisualMask();");
		precedes(resize, "if (!controller) return;", "controller->put_Bounds(frame)");
		expect(resize).not.toContain("MainThreadDispatcher::dispatch_async");
		expect(resize).not.toContain("Controller is NULL, cannot resize");
	});

	test("reconciles current geometry, masks and input before revealing and marking the controller ready", () => {
		const reconcile = controllerCompletion.slice(controllerCompletion.indexOf("// The resize queue can have been drained before"));
		precedes(controllerCompletion, "ctrl->put_IsVisible(FALSE)", "view->setController(");
		precedes(reconcile, "view->consumePendingResize(pendingFrame, pendingMasks)", "bounds = initialWebView2Bounds(container->GetHwnd(), view.get());");
		precedes(reconcile, "view->resize(pendingFrame, pendingMasks.c_str());", "view->resize(bounds, view->maskJSON.c_str());");
		precedes(reconcile, "view->resize(bounds, view->maskJSON.c_str());", "view->applyVisualMask();");
		precedes(reconcile, "view->applyVisualMask();", "view->setPassthrough(view->pendingStartPassthrough);");
		precedes(reconcile, "view->setPassthrough(view->pendingStartPassthrough);", "ctrl->put_IsVisible(view->pendingStartTransparent ? FALSE : TRUE);");
		precedes(reconcile, "ctrl->put_IsVisible(view->pendingStartTransparent ? FALSE : TRUE);", "view->setCreationComplete(true);");
		precedes(reconcile, "view->setCreationComplete(true);", "g_webview2Views[containerHwnd] = view.get();");
		expect(controllerCompletion).not.toContain("pendingStartTransparent = false");
		expect(controllerCompletion).not.toContain("pendingStartPassthrough = false");
	});

	test("checks parent identity before either asynchronous callback uses the captured container", () => {
		const current = section("static bool isCurrentWebView2Container(", "void WebView2View::observeKeyboardFocus(");
		expect(current).toContain("view->isRemoved() || view->creationFailed || g_eventLoopStopping.load()");
		expect(current).toContain("!IsWindow(view->parentWindow)");
		expect(current).toContain("g_containerViews.find(view->parentWindow)");
		expect(current).toContain("current->second.get() == container");
		expect(current).not.toContain("container->");
		const environment = section("auto environmentCompletedHandler =", "auto controllerCompletedHandler =");
		precedes(environment, "if (!isCurrentWebView2Container(view.get(), container))", "container->GetHwnd()");
		precedes(controllerCompletion, "if (!isCurrentWebView2Container(view.get(), container))", "container->GetHwnd()");
		const staleController = section("if (!isCurrentWebView2Container(view.get(), container))", "if (FAILED(result))", controllerCompletion);
		precedes(staleController, "if (controller) controller->Close();", "return S_OK;");
	});

	test("ignores delayed focus changes from a removed view, replaced controller or closed parent", () => {
		const focus = section("void WebView2View::observeKeyboardFocus(", "// Private native regression seam");
		const callback = section("const auto changed =", "observingGotFocus =", focus);
		precedes(callback, "const auto view = owner.lock();", "if (!view || sender != view->controller.Get()");
		precedes(callback, "!isCurrentWebView2Container(view.get(), container)", "!findRetainedAbstractView(view.get())) return;");
		precedes(callback, "!findRetainedAbstractView(view.get())) return;", "container->");
		precedes(callback, "if (focused) container->RememberFocusedView(view.get());", "view->webviewEventHandler(");
		expect(focus).toContain("changed(sender, true);");
		expect(focus).toContain("changed(sender, false);");
	});

	test("removal cancels queued and held initialization before closing controller references", () => {
		const removal = section("void remove() override", "// Override transparency implementation", view);
		precedes(removal, "removed = true;", "controller->Close()");
		precedes(removal, "isCreationComplete = false;", "controller->Close()");
		precedes(removal, "g_pendingResizeQueue.remove(this);", "controller->Close()");
		precedes(removal, "g_webview2TestHeldControllers.erase(webviewId);", "controller->Close()");
		expect(view).toContain("return isCreationComplete && !creationFailed && !removed;");
	});

	test("limits diagnostic controls to opt-in processes, the native thread and an exact held view", () => {
		const hooks = section("static bool webview2KitchenTestsEnabled()", "// Internal factory method for creating WebView2 instances");
		for (const name of ["webview2TestHoldNextController", "webview2TestReleaseController", "webview2TestGetState"]) {
			expect(hooks).toContain(`extern "C" ELECTROBUN_EXPORT bool ${name}(`);
		}
		expect(hooks).toContain('g_electrobunChannel == "dev" ||');
		expect(hooks).toContain('getEnvironmentVariableWide(L"ELECTROBUN_KITCHEN_WEBVIEW2_TEST") == L"1"');
		const webviewHooks = hooks.slice(hooks.indexOf('extern "C" ELECTROBUN_EXPORT bool webview2TestHoldNextController('));
		expect(webviewHooks.match(/MainThreadDispatcher::dispatch_sync/g)).toHaveLength(3);
		expect(hooks.match(/if \(!webview2KitchenTestsEnabled\(\)/g)).toHaveLength(3);
		const release = section("ELECTROBUN_EXPORT bool webview2TestReleaseController(", "ELECTROBUN_EXPORT bool webview2TestGetState(", hooks);
		expect(release).toContain("g_webview2TestHeldControllers.find(webviewId)");
		precedes(release, "g_webview2TestHeldControllers.erase(held);", "createController();");
		const snapshot = hooks.slice(hooks.indexOf("ELECTROBUN_EXPORT bool webview2TestGetState("));
		expect(snapshot).toContain("view->consumePendingResize(pendingFrame, pendingMasks)");
		expect(snapshot).toContain("controller->get_Bounds(&bounds)");
		expect(snapshot).toContain("controller->get_IsVisible(&visible)");
		expect(snapshot).toContain("view->pendingResizeGeneration.load()");
		expect(snapshot).not.toContain("storePendingResize(");
		expect(snapshot).not.toContain("setLogicalFrame(");
	});
});
