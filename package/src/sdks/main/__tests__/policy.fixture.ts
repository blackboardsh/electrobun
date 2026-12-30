import { mock } from "bun:test";
import { noWebviewLifecycle } from "./webviewLifecycle.fixture";
import assert from "node:assert/strict";
import { createDownloads } from "../proc/webviewDownloads";
import { createWebviewResources } from "../proc/webviewResources";
import { createWebviewPolicies } from "../proc/webviewPolicy";
import type { Pointer } from "bun:ffi";
import type { RPCTransport } from "../../../shared/rpc";

const calls: string[] = [];
let code = 0;
const policyViews = new Set<number>();
let remote = false;
let legacyCore = false;
let expectedPartition: string | null = null;
const networkPartition = "persist:configured-network";
const profileError = "Profile network configuration is pending or unsupported by this renderer";
const webviewPolicy = createWebviewPolicies(() => remote ? undefined : ({
	electrobunConfigureWebviewPolicy(id, config, wake) {
		assert.equal(id, 7);
		const packet = JSON.parse(new TextDecoder().decode(config.subarray(0, -1)));
		assert.equal(!!wake, packet.methods.length > 0);
		calls.push("configure");
		if (code === 0) policyViews.add(id);
		return code;
	},
	electrobunReadWebviewRequest: () => 8,
	electrobunReplyWebviewRequest: () => 0,
}), () => () => {}, () => ({ ptr: 1 as Pointer }));

let downloadCode = 0;
const downloads = createDownloads(() => remote ? undefined : ({
	electrobunConfigureWebviewDownloads(id) {
		calls.push("downloads");
		return policyViews.has(id) ? 2 : downloadCode;
	},
	electrobunReadWebviewDownload: () => 8,
	electrobunControlWebviewDownload: () => assert.fail("unexpected control"),
}), () => ({ ptr: 1 as Pointer }), async () => assert.fail("unexpected dialog"));

let resourceCode = 0;
let isResource = false;
const webviewResources = createWebviewResources(() => remote ? undefined : ({
	electrobunInstallWebviewResources() { calls.push("resources"); return resourceCode; },
	electrobunReadWebviewResourceEvent: () => 8,
	electrobunBeginWebviewResourceResponse: () => assert.fail("unexpected response"),
	electrobunWriteWebviewResource: () => assert.fail("unexpected data"),
	electrobunCancelWebviewResource: () => assert.fail("unexpected cancellation"),
}), () => () => {}, () => ({ ptr: 1 as Pointer }));

mock.module("../proc/native", () => ({
	...noWebviewLifecycle,
	ffi: {
		browserDrag: { close() {} },
		webviewPolicy,
		webviewResources,
		downloads,
		rollbackWindow(id: number) {
			assert.equal(id, 5);
			assert.equal(BrowserWindow.getById(id), undefined);
			if (legacyCore) return false;
			calls.push("rollback");
			return true;
		},
		request: {
			setExitOnLastWindowClosed() {},
			createWindow({ url }: { url: string }) {
				assert.equal(url, "");
				calls.push("window");
				return 5;
			},
			createWebview(options: Record<string, unknown>) {
				assert.equal(options["url"], null);
				assert.equal(options["partition"], expectedPartition);
				if (options["partition"] === networkPartition && options["renderer"] === "cef") {
					calls.push("reject-profile");
					throw profileError;
				}
				if (options["partition"] === networkPartition) {
					calls.push("ordinary");
					return 8;
				}
				assert.equal(options["sandbox"], true);
				assert.equal(options["preload"], null);
				assert.equal(options["hostWebviewId"], null);
				assert.deepEqual(options["allowedProtocols"], { views: isResource, appData: false });
				assert.equal(String(options["secretKey"]).split(",").length, 32);
				calls.push("empty");
				return 7;
			},
			loadURLInWebView(options: { id: number; url: string }) {
				if (options.id === 8) {
					assert.equal(options.url, url);
					calls.push("load");
					const view = BrowserView.getById(8)!;
					if (!view.sandbox) view.rpcHandler!("first message");
					return;
				}
				assert.deepEqual(options, { id: 7, url: isResource ? "views://app/page.html" : url });
				calls.push("load");
			},
			webviewRemove({ id }: { id: number }) {
				policyViews.delete(id);
				calls.push("remove");
			},
			closeWindow({ winId }: { winId: number }) {
				assert.equal(winId, 5);
				calls.push("close");
			},
		},
	},
}));
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => ({ defaultRenderer: "native" }) } }));
mock.module("../core/Socket", () => ({
	sendMessageToWebviewViaSocket() { assert.fail("legacy send"); },
	removeSocketForWebview(id: number) { assert.equal(id, 8); },
}));
mock.module("../events/eventEmitter", () => ({ default: { on() {} } }));
mock.module("../core/WGPUView", () => ({ WGPUView: class {} }));
const { BrowserView } = await import("../core/BrowserView");
const { BrowserWindow } = await import("../core/BrowserWindow");

const origin = "https://app.example.org";
const url = origin + "/index.html";
const policy = { origin, methods: { theme: () => "dark" } };
const options = { url, policy, frame: { x: 0, y: 0, width: 500, height: 300 } };
const win = new BrowserWindow(options);
assert.equal(win.sandbox, true);
const view = win.webview;
assert.deepEqual(calls.splice(0), ["window", "empty", "configure", "load"]);
assert.equal(view.rpc, undefined);
assert.equal(view.rpcHandler, undefined);
assert.equal(view.getLifecycleState(), null);
assert.throws(() => view.initializeRpcTransport(), /denied/);
assert.throws(() => view.createTransport(), /denied/);
assert.throws(() => view.sendHostMessageToWebviewViaExecute({}), /denied/);
assert.throws(() => view.loadHTML("page"), /denied/);
assert.throws(() => BrowserView.adoptExisting(7, options), /denied/);
await assert.rejects(view.queueHostMessageToWebview({}), /denied/);
view.remove();
win.close();
assert.deepEqual(calls.splice(0), ["remove", "close"]);

for (code of [1, 2, 4]) {
	assert.throws(() => new BrowserWindow(options), /Desktop operation failed/);
	assert.deepEqual(calls.splice(0), ["window", "empty", "configure", "remove", "rollback"]);
	assert.equal(BrowserView.getById(7), undefined);
	assert.equal(BrowserWindow.getById(5), undefined);
}

legacyCore = true;
assert.throws(() => new BrowserWindow(options), /Desktop operation failed/);
assert.deepEqual(calls.splice(0), ["window", "empty", "configure", "remove", "close"]);
legacyCore = false;

code = 0;
const grantsOnly = new BrowserView({ windowId: 5, url, policy: { origin, grants: ["camera"] } });
grantsOnly.remove();
assert.deepEqual(calls.splice(0), ["empty", "configure", "load", "remove"]);
// A normal BrowserWindow can also fail before a view ID is assigned.
expectedPartition = networkPartition;
let active: RPCTransport = { send(message) { calls.push(String(message)); } };
const rpc = {
	setTransport(transport: RPCTransport) {
		calls.push("bind");
		active = transport;
		transport.registerHandler?.(message => calls.push(String(message)));
	},
};
assert.throws(() => new BrowserWindow({ frame: options.frame, renderer: "cef", partition: networkPartition, rpc }),
	(error: unknown) => error === profileError);
assert.deepEqual(calls.splice(0), ["window", "reject-profile", "rollback"]);
assert.equal(BrowserWindow.getById(5), undefined);
assert.equal(BrowserView.getById(7), undefined);

// The rejected view must not steal a caller-owned transport. Control setup
// can also fail after an ID was assigned but before navigation begins.
await active.send!("previous");
assert.deepEqual(calls.splice(0), ["previous"]);
const ordinary = { windowId: 5, renderer: "native" as const, partition: networkPartition, url, rpc, onDownload() {} };
downloadCode = 1;
assert.throws(() => new BrowserView(ordinary), /unavailable/);
await active.send!("previous");
assert.deepEqual(calls.splice(0), ["ordinary", "downloads", "remove", "previous"]);
assert.equal(BrowserView.getById(8), undefined);
downloadCode = 0;
const connected = new BrowserView(ordinary);
assert.deepEqual(calls.splice(0), ["ordinary", "downloads", "bind", "load", "first message"]);
connected.remove();
assert.deepEqual(calls.splice(0), ["bind", "remove"]);

assert.throws(() => new BrowserWindow({
	frame: options.frame, renderer: "native", partition: networkPartition,
	rpc: { setTransport() { calls.push("reject-bind"); throw new Error("bind failed"); } },
}), /bind failed/);
assert.deepEqual(calls.splice(0), ["window", "ordinary", "reject-bind", "remove", "rollback"]);
assert.equal(BrowserWindow.getById(5), undefined);
assert.equal(BrowserView.getById(8), undefined);

expectedPartition = "persist:fixture";
// Native policy and host downloads are mutually exclusive. No initial
// navigation may run when Core rejects the second control.
assert.throws(() => new BrowserWindow({ ...options, partition: expectedPartition, onDownload() {} }), /denied/);
assert.deepEqual(calls.splice(0), ["window", "empty", "configure", "downloads", "remove", "rollback"]);
assert.equal(BrowserWindow.getById(5), undefined);
assert.equal(BrowserView.getById(7), undefined);

expectedPartition = networkPartition;
const downloadOptions = { url, frame: options.frame, sandbox: true, partition: expectedPartition, onDownload() {} };
const optedIn = new BrowserWindow(downloadOptions);
assert.deepEqual(calls.splice(0), ["window", "ordinary", "downloads", "load"]);
assert.equal(optedIn.webview.sandbox, true);
assert.equal(optedIn.webview.acceptDownload(1, "fake"), "invalid_handle");
optedIn.webview.remove();
optedIn.close();
assert.deepEqual(calls.splice(0), ["remove", "close"]);
downloadCode = 1;
assert.throws(() => new BrowserWindow(downloadOptions), /unavailable/);
assert.deepEqual(calls.splice(0), ["window", "ordinary", "downloads", "remove", "rollback"]);
isResource = true;
expectedPartition = null;
const resourceOptions = {
	url: "views://app/page.html", renderer: "cef" as const, frame: options.frame,
	resources: { origin: "views://app", handle() { return assert.fail("unexpected request"); } },
};
const resourceWindow = new BrowserWindow(resourceOptions);
assert.deepEqual(calls.splice(0), ["window", "empty", "resources", "load"]);
assert.equal(resourceWindow.webview.rpc, undefined);
assert.throws(() => resourceWindow.webview.initializeRpcTransport(), /denied/);
assert.throws(() => resourceWindow.webview.loadHTML("page"), /denied/);
resourceWindow.webview.remove();
assert.deepEqual(calls.splice(0), ["remove"]);
resourceCode = 1;
assert.throws(() => new BrowserWindow(resourceOptions), /unavailable/);
assert.deepEqual(calls.splice(0), ["window", "empty", "resources", "remove", "rollback"]);
remote = true;
assert.throws(() => new BrowserWindow(resourceOptions), /unavailable/);
assert.throws(() => new BrowserWindow({ url, onDownload() {} }), /unavailable/);
assert.throws(() => new BrowserView(options), /unavailable/);
assert.throws(() => new BrowserWindow(options), /unavailable/);
assert.deepEqual(calls, []);
