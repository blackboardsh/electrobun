import { afterAll, beforeAll, describe, expect, spyOn, test } from "bun:test";
import { navigationRulesFor } from "./remote-web-app/src/shared/hosted-app";

describe("hosted app navigation configuration", () => {
	test("defaults to denying navigation outside the exact home origin", () => {
		expect(navigationRulesFor("https://app.example.com/dashboard?next=https://other.example/")).toEqual([
			"^*", "https://app.example.com/*",
		]);
	});
	test("allows explicit sign-in origins and preserves nondefault ports", () => {
		expect(navigationRulesFor("http://localhost:4321/", [
			"https://login.example.com/", "http://localhost:4321/another-path",
		])).toEqual(["^*", "http://localhost:4321/*", "https://login.example.com/*"]);
	});
	test("rejects custom schemes, credentials and wildcard origins", () => {
		for (const url of ["file:///tmp/page.html", "javascript:alert(1)", "https://user:secret@example.com/", "https://*.example.com/"]) {
			expect(() => navigationRulesFor(url)).toThrow();
			expect(() => navigationRulesFor("https://example.com/", [url])).toThrow();
		}
	});
});

describe("hosted app shell with the production webview element", () => {
	// Supply only the DOM surface the shell uses. The native-event dispatcher,
	// attribute navigation, loadURL, and IPC queue remain the production code.
	class ElementFixture extends EventTarget {
		isConnected = true;
		textContent = "";
		attributes = new Map<string, string>();
		getAttribute(name: string) { return this.attributes.get(name) ?? null; }
		hasAttribute(name: string) { return this.attributes.has(name); }
		getBoundingClientRect() { return { x: 0, y: 0, width: 800, height: 600 }; }
		setAttribute(name: string, value: string) {
			const oldValue = this.getAttribute(name);
			this.attributes.set(name, value);
			const element = this as ElementFixture & {
				attributeChangedCallback?: (name: string, oldValue: string | null, value: string) => void;
			};
			element.attributeChangedCallback?.(name, oldValue, value);
		}
		appendChild(child: unknown) { return child; }
	}
	const elements = new Map(["status", "app-title", "origin", "content", "back", "reload", "home"]
		.map((id) => [id, new ElementFixture()]));
	const originalGlobals = new Map(["HTMLElement", "document", "window", "requestAnimationFrame"]
		.map((key) => [key, Object.getOwnPropertyDescriptor(globalThis, key)]));
	const messages: Array<{ type: string; id: string; payload: unknown }> = [];
	const initializations: Array<{ params: Record<string, unknown> }> = [];
	let content: import("../package/src/preload/webviewTag").ElectrobunWebviewTag;
	let createContent: () => typeof content;

	beforeAll(async () => {
		Object.defineProperty(globalThis, "HTMLElement", { configurable: true, value: ElementFixture });
		const { ElectrobunWebviewTag } = await import("../package/src/preload/webviewTag");
		const { handleResponse } = await import("../package/src/preload/internalRpc");
		createContent = () => new ElectrobunWebviewTag();
		Object.defineProperty(globalThis, "requestAnimationFrame", { configurable: true,
			value: (callback: FrameRequestCallback) => { callback(0); return 1; } });
		Object.defineProperty(globalThis, "document", { configurable: true, value: {
			title: "",
			getElementById: (id: string) => elements.get(id),
			createElement: (name: string) => {
				if (name !== "electrobun-webview") throw new Error(`Unexpected element: ${name}`);
				content = new ElectrobunWebviewTag();
				return content;
			},
		} });
		Object.defineProperty(globalThis, "window", { configurable: true, value: {
			__electrobunWebviewId: 1,
			__electrobunWindowId: 1,
			__electrobunInternalBridge: { postMessage(batch: string) {
				for (const serialized of JSON.parse(batch) as string[]) {
					const packet = JSON.parse(serialized);
					if (packet.type === "request" && packet.method === "webviewTagInit") {
						initializations.push(packet);
						handleResponse({ type: "response", id: packet.id, success: true,
							payload: 100 + initializations.length });
					} else messages.push(packet);
				}
			} },
		} });
		await import("./remote-web-app/src/mainview/index");
		// Native initialization/layout is tested by the app fixture. Here the
		// existing child is ready, with src still set to the initial home URL.
		content.webviewId = 42;
	});

	afterAll(async () => {
		// Let the production IPC queue finish before restoring browser globals.
		await Bun.sleep(20);
		for (const [key, descriptor] of originalGlobals) {
			if (descriptor) Object.defineProperty(globalThis, key, descriptor);
			else Reflect.deleteProperty(globalThis, key);
		}
	});

	test("native did-navigate clears the loading status", () => {
		elements.get("status")!.textContent = "Loading hosted application…";
		content.emit("did-navigate", "https://example.com/");
		expect(elements.get("status")!.textContent).toBe("");
	});

	test("native popup requests are reported in the shell", () => {
		elements.get("status")!.textContent = "";
		content.emit("new-window-open", { url: "https://example.com/popup" });
		expect(elements.get("status")!.textContent).toBe("This link requested another window and was not opened.");
	});

	test("Home requests native navigation even when src already contains home", async () => {
		expect(content.getAttribute("src")).toBe("https://example.com/");
		messages.length = 0;
		elements.get("home")!.dispatchEvent(new Event("click"));
		await Bun.sleep(20);
		expect(messages).toContainEqual({ type: "message", id: "webviewTagUpdateSrc",
			payload: { id: 42, url: "https://example.com/" } });
	});

	async function initializeWithRules(attribute: string | null) {
		const view = createContent();
		if (attribute !== null) view.setAttribute("navigation-rules", attribute);
		// Layout observers are unrelated to the initialization payload under test.
		view.setupObservers = () => {};
		try {
			await view.initWebview();
			return initializations.at(-1)!.params;
		} finally {
			view.disconnectedCallback();
		}
	}

	test("malformed and non-string navigation policies reach native initialization as deny-all", async () => {
		const errors = spyOn(console, "error").mockImplementation(() => {});
		try {
			for (const invalid of ['["^*",', '["^*", 7]', '"https://example.com/*"', 'null']) {
				const params = await initializeWithRules(invalid);
				expect(params["navigationRules"]).toEqual(["^*"]);
			}
			expect(errors).toHaveBeenCalledTimes(4);
			for (const [message] of errors.mock.calls) expect(message).toBe("Invalid navigation-rules attribute:");
		} finally {
			errors.mockRestore();
		}
	});

	test("omitted and intentionally empty policies retain their native initialization semantics", async () => {
		expect(await initializeWithRules(null)).not.toHaveProperty("navigationRules");
		for (const empty of ["", "   ", "[]"]) {
			expect((await initializeWithRules(empty))["navigationRules"]).toEqual([]);
		}
		expect((await initializeWithRules('["^*", "https://example.com/*"]'))["navigationRules"])
			.toEqual(["^*", "https://example.com/*"]);
	});
});
