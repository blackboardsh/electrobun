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
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => config } }));
mock.module("../proc/native", () => ({ ffi: { request: {
	setExitOnLastWindowClosed: () => {},
	createWindow: (options: { activate: boolean }) => { created.push(options); return created.length; },
	showWindow: (options: { activate: boolean }) => shown.push(options),
	activateWindow: () => ++activated,
} } }));
mock.module("../events/eventEmitter", () => ({ default: { on: () => {} } }));
mock.module("../core/BrowserView", () => ({ BrowserView: class { id = 1; } }));
mock.module("../core/WGPUView", () => ({ WGPUView: class {} }));
const { BrowserWindow } = await import("../core/BrowserWindow");
const frame = { x: 10, y: 10, width: 100, height: 100 };
const window = new BrowserWindow({ frame });
new BrowserWindow({ frame, activate: true });
new BrowserWindow({ frame, activate: false });
assert.deepEqual(created.map(({ activate }) => activate), [configured !== "false", true, false]);
window.show();
window.showInactive();
window.activate();
assert.deepEqual(shown.map(({ activate }) => activate), [true, false]);
assert.equal(activated, 1);
