import assert from "node:assert/strict";
import { mock } from "bun:test";

const ops: unknown[][] = [];
const calls: [string, number][] = [];
const record = (name: string, result = false) => ({ id }: { id: number }) => {
	calls.push([name, id]);
	return result;
};
let width = 512.5;
mock.module("../proc/native", () => ({
	onWebviewLifecycle: () => null,
	native: null,
	hasNotificationCallbacks: false,
	ffi: {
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
			getWebviewPointer: () => 1,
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
assert.deepEqual(interact(), [false, false]);
assert.deepEqual(calls, ["canGoBack", "canGoForward", "goBack", "goForward", "reload", "focus"].map(name => [name, 45]));
for (const renderer of ["cef", "native"] as const) {
	calls.length = 0;
	const page = BrowserView.adoptExisting(46, { renderer })!;
	page.loadHTML("live");
	const late = Promise.resolve().then(() => page.loadHTML("late"));
	page.remove();
	await late;
	assert.equal(page.html, "live");
	const expected = renderer === "cef" ? ["setHTML", "loadURL", "remove"] : ["nativeHTML", "remove"];
	assert.deepEqual(calls, expected.map(name => [name, 46]));
}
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
