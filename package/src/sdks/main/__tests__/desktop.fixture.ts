import assert from "node:assert/strict";
import { mock } from "bun:test";
import { createWebviewSetup } from "../proc/webviewSetup";
import type { WebviewLifecycleState } from "../proc/webviewLifecycle";
import { noWebviewLifecycle } from "./webviewLifecycle.fixture";

const ops: unknown[][] = [];
const calls: [string, number][] = [];
const record = (name: string, result = false) => ({ id }: { id: number }) => {
	calls.push([name, id]);
	return result;
};
const snapshot: WebviewLifecycleState = {
	webviewId: 46, sequence: 9, documentEpoch: 2, navigationId: 5,
	loading: true, rendererGone: false, committedURL: "https://example.org/",
};
let width = 512.5;
let local = true;
let popupAvailable = true;
let symbolLookups = 0;
const readString = (bytes: Uint8Array) => new TextDecoder().decode(bytes.subarray(0, -1));
const webviewSetup = createWebviewSetup({
	trusted: () => local,
	popup: () => {
		symbolLookups++;
		if (!popupAvailable) return;
		return (id, bytes) => {
			calls.push(["popup", id]);
			return readString(bytes) === "https://example.org/submit";
		};
	},
	preload: () => {
		symbolLookups++;
		return (id, bytes) => {
			calls.push(["isolated", id]);
			return readString(bytes) === "window.marker = 1";
		};
	},
	statusBar: () => { symbolLookups++; return () => true; },
});
mock.module("../proc/native", () => ({
	...noWebviewLifecycle,
	getWebviewLifecycleState(id: number) {
		calls.push(["state", id]);
		return snapshot;
	},
	native: null,
	hasFFI: false,
	hasNotificationCallbacks: false,
	ffi: {
		webviewSetup,
		browserDrag: { close: () => {} },
		windowControls: {
			setContentLimits: (...args: unknown[]) => ops.push(["limits", ...args]),
			setResizable: (...args: unknown[]) => ops.push(["resizable", ...args]),
			setParent: (...args: unknown[]) => ops.push(["parent", ...args]),
		},
		request: {
			setExitOnLastWindowClosed: () => {},
			webviewCanGoBack: record("canGoBack", true),
			webviewCanGoForward: record("canGoForward"),
			webviewGoBack: record("goBack"),
			webviewGoForward: record("goForward"),
			webviewReload: record("reload"),
			webviewFocus: record("focus"),
			resizeWebview: ({ id, frame }: { id: number; frame: { width: number } }) => {
				ops.push(["resize", id, frame]);
				if (frame.width === 9) throw new Error("resize failed");
			},
			getWebviewPointer: () => 1,
			createWebview: (options: { sandbox: boolean; url: string | null; preload: string | null }) => {
				if (options.sandbox) {
					assert.equal(options.url, null);
					assert.equal(options.preload, null);
					calls.push(["empty", 47]);
				}
				return 47;
			},
			setWebviewHTMLContent: record("setHTML"),
			loadHTMLInWebView: record("nativeHTML"),
			loadURLInWebView: record("loadURL"),
			webviewRemove: record("remove"),
			getWindowContentSize: ({ winId }: { winId: number }) => {
				assert.equal(winId, 27);
				return { width, height: 400 };
			},
			listWindowIds: () => [27, 28],
		},
	},
}));
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => ({ defaultRenderer: "native" }) } }));
mock.module("../core/Socket", () => ({ sendMessageToWebviewViaSocket() {}, removeSocketForWebview() {} }));
mock.module("../events/eventEmitter", () => ({ default: { on() {} }, electrobunEventEmitter: {} }));
mock.module("../core/WGPUView", () => ({ WGPUView: class {} }));

const { BrowserView } = await import("../core/BrowserView");
assert.equal(BrowserView.onLifecycle(() => {}), null);
const { BrowserWindow } = await import("../core/BrowserWindow");
const { GpuWindow } = await import("../core/GpuWindow");
const { listWindowIds } = await import("../core/Utils");

const view = Object.assign(Object.create(BrowserView.prototype), { id: 45, isRemoved: false });
for (const autoResize of [true, false]) {
	view.autoResize = autoResize;
	const frame = { x: -4, y: 1.5, width: 0, height: 88 };
	view.setFrame(frame);
	assert.deepEqual(ops.splice(0), [["resize", 45, frame]]);
	assert.equal(view.autoResize, autoResize);
	assert.notEqual(view.frame, frame);
	for (const key of Object.keys(frame)) {
		assert.throws(() => view.setFrame({ ...frame, [key]: Infinity }), TypeError);
		assert.throws(() => view.setFrame({ ...frame, [key]: NaN }), TypeError);
	}
	assert.throws(() => view.setFrame({ ...frame, height: -1 }), RangeError);
	assert.throws(() => view.setFrame({ ...frame, width: -1 }), RangeError);
	assert.equal(ops.length, 0);
	assert.throws(() => view.setFrame({ ...frame, width: 9 }), /resize failed/);
	ops.pop();
	assert.deepEqual(view.frame, frame);
}
const interact = () => {
	const history = [view.canGoBack(), view.canGoForward()];
	view.goBack();
	view.goForward();
	view.reload();
	view.focus();
	return history;
};
assert.deepEqual(interact(), [true, false]);
view.isRemoved = true;
view.setFrame({ x: 0, y: 0, width: 50, height: 50 });
assert.equal(ops.length, 0);
assert.deepEqual(interact(), [false, false]);
assert.deepEqual(calls, ["canGoBack", "canGoForward", "goBack", "goForward", "reload", "focus"].map(name => [name, 45]));
for (const renderer of ["cef", "native"] as const) {
	calls.length = 0;
	const page = BrowserView.adoptExisting(46, { renderer })!;
	assert.deepEqual(page.getLifecycleState(), snapshot);
	page.loadHTML("live");
	const late = Promise.resolve().then(() => page.loadHTML("late"));
	page.remove();
	assert.equal(page.getLifecycleState(), null);
	await late;
	assert.equal(page.html, "live");
	const expected = renderer === "cef" ? ["setHTML", "loadURL", "remove"] : ["nativeHTML", "remove"];
	assert.deepEqual(calls, ["state", ...expected].map(name => [name, 46]));
}
calls.length = 0;
const sandboxed = { sandbox: true, url: "https://example.org" };
const nativePopupURL = "https://example.org/submit";
const isolatedPreload = "window.marker = 1";
local = false;
assert.throws(() => new BrowserWindow({ ...sandboxed, nativePopupURL }), /unavailable/);
assert.throws(() => new BrowserWindow({ ...sandboxed, isolatedPreload }), /unavailable/);
assert.equal(webviewSetup.setNativePopupURL(47, nativePopupURL), false);
assert.equal(webviewSetup.installIsolatedPreload(47, isolatedPreload), false);
assert.equal(webviewSetup.setStatusBar(47, false), false);
assert.equal(symbolLookups, 0);
assert.equal(calls.length, 0);
local = true;
assert.throws(() => new BrowserView({ ...sandboxed, renderer: "cef", isolatedPreload }), /WKWebView/);
assert.throws(() => new BrowserView({ ...sandboxed, renderer: "cef", nativePopupURL }), /WKWebView/);
assert.equal(calls.length, 0);
if (process.platform === "darwin" || process.platform === "win32") {
	assert.throws(() => new BrowserView({ ...sandboxed, nativePopupURL: "file:///private" }), TypeError);
	popupAvailable = false;
	assert.throws(() => new BrowserView({ ...sandboxed, nativePopupURL }), /unavailable/);
	assert.equal(calls.length, 0);
	popupAvailable = true;
	assert.throws(() => new BrowserView({ ...sandboxed, nativePopupURL: "https://example.org/reject" }), /Unable to configure/);
	assert.deepEqual(calls.splice(0), [["empty", 47], ["popup", 47], ["remove", 47]]);
	const popup = new BrowserView({ ...sandboxed, nativePopupURL });
	popup.remove();
	assert.deepEqual(calls.splice(0), [["empty", 47], ["popup", 47], ["loadURL", 47], ["remove", 47]]);
}
if (process.platform === "darwin") {
	assert.throws(() => new BrowserView({ isolatedPreload }), TypeError);
	assert.throws(() => new BrowserView({ ...sandboxed, isolatedPreload, preload: "page()" }), TypeError);
	assert.throws(() => new BrowserView({ ...sandboxed, isolatedPreload: "reject()" }), /Unable to install/);
	assert.deepEqual(calls.splice(0), [["empty", 47], ["isolated", 47], ["remove", 47]]);
	const isolated = new BrowserView({ ...sandboxed, isolatedPreload });
	isolated.remove();
	assert.deepEqual(calls.splice(0), [["empty", 47], ["isolated", 47], ["loadURL", 47], ["remove", 47]]);
}
const startup = new BrowserView({ html: "initial", renderer: "native" });
startup.loadURL("https://example.org/");
await new Promise(resolve => setTimeout(resolve, 150));
assert.deepEqual(calls, [["loadURL", 47]]);
startup.remove();
calls.length = 0;
const empty = new BrowserView({ html: "", renderer: "native" });
await new Promise(resolve => setTimeout(resolve, 150));
assert.deepEqual(calls, [["nativeHTML", 47]]);
empty.remove();
assert.deepEqual(listWindowIds(), [27, 28]);
for (const Window of [BrowserWindow, GpuWindow]) {
	const win = Object.assign(Object.create(Window.prototype), { id: 27 });
	win.setContentLimits({ minWidth: 200, maxHeight: 702.5 });
	win.setContentLimits();
	win.setResizable(false);
	win.setParent({ id: 28 }, true);
	win.setParent(null);
	assert.deepEqual(ops.splice(0), [
		["limits", 27, { minWidth: 200, maxHeight: 702.5 }], ["limits", 27, {}],
		["resizable", 27, false], ["parent", 27, { id: 28 }, true], ["parent", 27, null, false],
	]);
	width = 512.5;
	assert.deepEqual(win.getContentBounds(), { x: 0, y: 0, width, height: 400 });
	width = 0;
	assert.equal(win.getContentBounds(), null);
}
