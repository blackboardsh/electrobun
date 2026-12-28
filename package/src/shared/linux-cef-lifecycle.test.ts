import { describe, expect, test } from "bun:test";
import { readFileSync, mkdtempSync, rmSync } from "fs";
import { join } from "path";
import { tmpdir } from "os";
import { spawnSync } from "child_process";

const source = readFileSync(
	join(import.meta.dirname, "../native/linux/nativeWrapper.cpp"),
	"utf8",
);

const countNoArgumentCalls = (functionName: string) =>
	[
		...source.matchAll(
			new RegExp(`\\b${functionName}\\s*\\(\\s*\\)\\s*;`, "g"),
		),
	].length;

describe("Linux CEF view lifecycle", () => {
	test.skipIf(process.platform !== "linux")("queues navigation without stale startup loads or callbacks after close", () => {
		const scratch = mkdtempSync(join(tmpdir(), "electrobun-navigation-"));
		try {
			const binary = join(scratch, "navigation-test");
			const fixture = join(import.meta.dirname, "../native/shared/deferred_navigation_test.cpp");
			const compile = spawnSync(process.env["CXX"] || "c++", [
				"-std=c++17", "-Wall", "-Wextra", "-Werror", fixture, "-o", binary,
			], { encoding: "utf8", timeout: 30_000 });
			expect(compile.status, `${compile.error?.message ?? ""}\n${compile.stderr}`).toBe(0);
			const run = spawnSync(binary, { encoding: "utf8", timeout: 5_000 });
			expect(run.status, `${run.error?.message ?? ""}\n${run.stderr}`).toBe(0);
		} finally {
			rmSync(scratch, { recursive: true, force: true });
		}
	}, 40_000);

	test("detaches owner callbacks on explicit removal and destruction", () => {
		const cefClass = source.indexOf(
			"class CEFWebViewImpl : public AbstractView",
		);
		const destructor = source.slice(
			source.indexOf("~CEFWebViewImpl()", cefClass),
			source.indexOf(
				"void createCEFBrowser",
				source.indexOf("~CEFWebViewImpl()", cefClass),
			),
		);
		const removeStart = source.indexOf("void removeInternal", cefClass);
		const remove = source.slice(
			removeStart,
			source.indexOf("bool canGoBack() override", removeStart),
		);

		expect(destructor).toContain("client->DetachOwnerCallbacks()");
		expect(destructor).toContain("osr_input_.reset()");
		expect(destructor).toContain("browser->GetHost()->CloseBrowser(false)");
		expect(remove).toContain("client->DetachOwnerCallbacks()");
		expect(remove).toContain("osr_input_.reset()");
		expect(remove).not.toContain("OperationGuard guard;");
		expect(remove).toContain("if (isRemoved) return");
		expect(remove).toContain("CloseBrowser(true)");
		expect(remove).toContain("removeForParentDestruction()");
	});

	test("defers close if shutdown, owner removal or a retired asset grant wins creation", () => {
		const afterCreated = source.slice(
			source.indexOf("void OnAfterCreated"),
			source.indexOf("void OnBeforeClose"),
		);

		expect(afterCreated).toMatch(
			/if\s*\(g_shuttingDown\.load\(\)\s*\|\|\s*owner_detached_\.load\(\)\s*\|\|\s*!browserAssets\.publish\(browser->GetIdentifier\(\), assetOwner\)\)\s*\{\s*electrobun::deferCreatedBrowserClose\(browser\);\s*return;\s*\}/,
		);
		expect(afterCreated).not.toContain("->CloseBrowser(");
	});

	test("runs CEF's supported message loop and drains browsers before shutdown", () => {
		const afterCreatedStart = source.indexOf("void OnAfterCreated");
		const afterCreated = source.slice(
			afterCreatedStart,
			source.indexOf("void OnBeforeClose", afterCreatedStart),
		);
		const beforeCloseStart = source.indexOf(
			"void OnBeforeClose",
			afterCreatedStart,
		);
		const beforeClose = source.slice(
			beforeCloseStart,
			source.indexOf("void OnLoadingStateChange", beforeCloseStart),
		);
		const drainStart = source.indexOf("static bool cefBrowsersFinishedClosing");
		const drain = source.slice(
			drainStart,
			source.indexOf("// Global debounce state", drainStart),
		);
		const runLoopStart = source.indexOf("void runCEFEventLoop()");
		const runLoop = source.slice(
			runLoopStart,
			source.indexOf("void runGTKEventLoop()", runLoopStart),
		);
		const webKitLoopStart = source.indexOf("void runGTKEventLoop()");
		const webKitLoop = source.slice(
			webKitLoopStart,
			source.indexOf("void runEventLoop()", webKitLoopStart),
		);

		expect(afterCreated).toContain("ResolveInitialBrowserCreationPending()");
		expect(afterCreated).toContain(
			"g_liveCefBrowsers[browser->GetIdentifier()] = browser",
		);
		expect(beforeClose).toContain(
			"g_liveCefBrowsers.erase(browser->GetIdentifier())",
		);
		expect(drain).toContain("g_pendingCefBrowserCreations.load() != 0");
		expect(drain).toContain("g_liveCefBrowsers.empty()");
		expect(drain).toContain("if (!cefBrowsersFinishedClosing())");
		expect(drain).toContain("CefQuitMessageLoop()");
		expect(drain.indexOf("if (!cefBrowsersFinishedClosing())")).toBeLessThan(
			drain.indexOf("CefQuitMessageLoop()"),
		);

		// CEF owns the GLib integration on Linux. Initialization must happen before
		// entering its loop, and its one shutdown call belongs after the loop exits.
		expect(runLoop).toContain("initializeCEF()");
		expect(runLoop.indexOf("initializeCEF()")).toBeLessThan(
			runLoop.indexOf("CefRunMessageLoop()"),
		);
		expect(runLoop.indexOf("CefRunMessageLoop()")).toBeLessThan(
			runLoop.indexOf("CefShutdown()"),
		);
		expect(countNoArgumentCalls("CefRunMessageLoop")).toBe(1);
		expect(countNoArgumentCalls("CefQuitMessageLoop")).toBe(1);
		expect(countNoArgumentCalls("CefShutdown")).toBe(1);

		// The WebKit-only path still uses GTK's loop and never enters CEF.
		expect(webKitLoop).toContain("gtk_main()");
		expect(webKitLoop).not.toContain("CefRunMessageLoop");
		expect(webKitLoop).not.toContain("CefShutdown");
	});

	test("does not poll CEF from a fixed-interval GTK source", () => {
		expect(countNoArgumentCalls("CefDoMessageLoopWork")).toBe(0);
		expect(source.includes("cef_timer_callback")).toBe(false);
	});

	test("routes the legacy native shutdown export through the coordinated path", () => {
		const shutdownStart = source.indexOf("void shutdownNativeWrapper()");
		const shutdown = source.slice(
			shutdownStart,
			source.indexOf("\n}\n", shutdownStart),
		);

		expect(shutdown).toContain("stopEventLoop()");
		expect(shutdown).not.toContain("CefShutdown()");
	});

	test("removes CEF children before destroying their X11 parent", () => {
		expect(source).toContain("removeCEFViewsForParentWindow(x11_window)");
		expect(source).toContain("view->removeForParentDestruction()");
		expect(source).toContain(
			"never invoke it while holding the map lock",
		);
	});

	test("owns and cancels the temporary OOPIF layout source", () => {
		const clientStart = source.indexOf("class ElectrobunClient");
		const client = source.slice(
			clientStart,
			source.indexOf(
				"// Initialize static debounce timestamp",
				clientStart,
			),
		);
		const detachStart = client.indexOf("void DetachOwnerCallbacks()");
		const detach = client.slice(
			detachStart,
			client.indexOf("void SetBrowserPreloadScript", detachStart),
		);
		const beforeCloseStart = client.indexOf("void OnBeforeClose");
		const beforeClose = client.slice(
			beforeCloseStart,
			client.indexOf("void OnLoadingStateChange", beforeCloseStart),
		);

		expect(client).toContain("guint layout_interval_source_id_");
		expect(client).toContain("layout_interval_source_id_ = g_timeout_add_full(");
		expect(client).toContain("delete static_cast<LayoutIntervalData*>(data)");
		expect(detach).toContain("CancelLayoutInterval()");
		expect(beforeClose).toContain("CancelLayoutInterval()");
	});

	test("forwards OSR input from the shared X11 loop without per-view polling", () => {
		const created = source.indexOf("client->SetBrowserCreatedCallback(");
		const closed = source.indexOf("client->SetBrowserCloseCallback(", created);
		expect(created).toBeGreaterThan(-1);
		expect(closed).toBeGreaterThan(created);
		const osrSetup = source.slice(created, closed).replace(/\s+/g, " ");
		const x11LoopStart = source.indexOf("gboolean process_x11_events");
		const x11Loop = source.slice(
			x11LoopStart,
			source.indexOf("void runCEFEventLoop()", x11LoopStart),
		);

		// The view owns the target. The asynchronous creation callback must
		// not keep the parent connection alive or capture its raw window.
		expect(osrSetup).toContain(
			"[this, connection = std::weak_ptr<X11Connection>(x11win->connection)]",
		);
		expect(osrSetup).toContain(
			"if (this->parentTransparent) { if (auto parent = connection.lock()) { " +
				"osr_input_ = parent->osr.attach(client);",
		);
		expect(source.slice(closed)).toMatch(
			/SetBrowserCloseCallback\([^}]*osr_input_\.reset\(\)/,
		);
		expect(osrSetup).not.toMatch(/g_(?:timeout|idle)_add(?:_full)?\s*\(/);
		expect(osrSetup.includes("processX11EventsForOSR")).toBe(false);
		expect(source.includes("osr_timeout_source_id_")).toBe(false);
		expect(source.includes("osr_idle_source_id_")).toBe(false);
		expect(source).toMatch(/x11win->events\.attach\(display,\s*process_x11_events,/);
		expect(x11Loop).toContain("forwardX11EventToOSRClient(event, *x11win)");
		expect(source).toMatch(
			/forwardX11EventToOSRClient\([^{]+\{\s*auto target = parent\.connection->osr\.current\(\)/,
		);
	});
});
