import assert from "node:assert/strict";
import { mock } from "bun:test";

const closes: Array<(event: { data: { id: number } }) => void> = [];
const removed: string[] = [];
const moves: unknown[][] = [];
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => ({ defaultRenderer: "native" }) } }));
mock.module("../core/Socket", () => ({ removeSocketForWebview() {}, sendMessageToWebviewViaSocket() {} }));
mock.module("../events/eventEmitter", () => ({ default: {
	on(event: string, handler: typeof closes[number]) { if (event === "close") closes.push(handler); },
} }));
mock.module("../proc/native", () => ({
	onWebviewLifecycle() {}, getWebviewLifecycleState() {},
	ffi: {
		moveView(...args: unknown[]) {
			if (args[2] === 9) throw new Error("closed");
			moves.push(args);
		},
		browserDrag: { close() {} },
		request: {
			setExitOnLastWindowClosed() {},
			getWebviewPointer: () => 1,
			getWGPUViewPointer: () => 2,
			webviewRemove: () => removed.push("browser"),
			wgpuViewRemove: () => removed.push("gpu"),
		},
	},
}));
const { BrowserWindow, BrowserWindowMap } = await import("../core/BrowserWindow");
const { GpuWindow, GpuWindowMap } = await import("../core/GpuWindow");
const { BrowserView } = await import("../core/BrowserView");
const { WGPUView } = await import("../core/WGPUView");
const browser = BrowserView.adoptExisting(5, { windowId: 1 })!;
const gpu = WGPUView.adoptExisting(5, { windowId: 2 })!;
BrowserWindowMap[1] = Object.assign(Object.create(BrowserWindow.prototype), { id: 1, webviewId: 5 });
GpuWindowMap[2] = Object.assign(Object.create(GpuWindow.prototype), { id: 2, wgpuViewId: 5 });
for (const view of [browser, gpu]) assert.throws(() => view.moveToWindow({ id: 9 }), /closed/);
assert.equal(BrowserWindowMap[1]!.webview, browser);
assert.equal(GpuWindowMap[2]!.wgpuView, gpu);
browser.moveToWindow({ id: 3 }, 8);
gpu.moveToWindow({ id: 3 });
assert.equal(BrowserWindowMap[1]!.webview, undefined);
assert.equal(GpuWindowMap[2]!.wgpuView, undefined);
assert.deepEqual(moves, [[false, 5, 3, 8], [true, 5, 3]]);
assert.equal(browser.hostWebviewId, 8);
const close = (id: number) => closes.forEach(handler => handler({ data: { id } }));
close(1);
close(2);
assert.deepEqual(removed, []);
assert.equal(BrowserView.getById(5), browser);
assert.equal(WGPUView.getById(5), gpu);
close(3);
assert.deepEqual(removed.sort(), ["browser", "gpu"]);
for (const view of [browser, gpu]) assert.throws(() => view.moveToWindow({ id: 4 }), /invalid_handle/);
