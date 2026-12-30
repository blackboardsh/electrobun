import assert from "node:assert/strict";
import { mock } from "bun:test";
import type { BuildConfigType } from "../core/BuildConfig";

const configured = process.argv[2];
const config: BuildConfigType = {
	defaultRenderer: "native", availableRenderers: ["native"], channel: "dev", isPackaged: false,
	runtime: configured === "default" ? {} : { activateOnLaunch: configured === "true" },
};
const created: Array<{ activate: boolean }> = [];
const shown: Array<{ activate: boolean }> = [];
let activated = 0;
const tokens: string[] = [];
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => config } }));
mock.module("../proc/native", () => ({ ffi: { request: {
	setExitOnLastWindowClosed: () => {},
	createWindow: (options: { activate: boolean }) => { created.push(options); return created.length; },
	showWindow: (options: { activate: boolean }) => shown.push(options),
	activateWindow: () => ++activated,
	showWindowWhenPainted: (winId: number, viewId: number) => winId === 1 && viewId === 1,
	presentWindowWithToken: (_id: number, token: string) => {
		tokens.push(token);
		return token !== "unavailable";
	},
} } }));
mock.module("../events/eventEmitter", () => ({ default: { on: () => {} } }));
const partitions: Array<string | null> = [];
mock.module("../core/BrowserView", () => ({ BrowserView: class {
	id = 1;
	constructor(options: { partition: string | null }) { partitions.push(options.partition); }
} }));
mock.module("../core/WGPUView", () => ({ WGPUView: class {} }));
const { BrowserWindow } = await import("../core/BrowserWindow");
const frame = { x: 10, y: 10, width: 100, height: 100 };
const window = new BrowserWindow({ frame });
new BrowserWindow({ frame, activate: true });
new BrowserWindow({ frame, activate: false });
assert.deepEqual(created.map(({ activate }) => activate), [configured !== "false", true, false]);
const empty = new BrowserWindow({ frame, skipDefaultWebview: true });
assert.equal(empty.webview, undefined);
assert.equal(empty.webviewId, undefined);
assert.equal(empty.showWhenPainted(), false);
assert.equal(window.showWhenPainted(), true);
assert.equal(BrowserWindow.getById(empty.id), empty);
new BrowserWindow({ frame, partition: "persist:work" });
assert.deepEqual(partitions, [null, null, null, "persist:work"]);
window.show();
window.showInactive();
window.activate();
assert.deepEqual(shown.map(({ activate }) => activate), [true, false]);
assert.equal(activated, 1);
assert.equal(window.show("activation-123"), true);
assert.equal(window.show("unavailable"), false);
for (const token of ["", "invalid token", "embedded\0nul", "x".repeat(4097)]) {
	assert.equal(window.show(token), false);
}
assert.deepEqual(tokens, ["activation-123", "unavailable"]);
assert.equal(shown.length, 2);
