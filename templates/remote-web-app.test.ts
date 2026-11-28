import { afterAll, beforeAll, describe, expect, test } from "bun:test";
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
		textContent = "";
		attributes = new Map<string, string>();
		getAttribute(name: string) { return this.attributes.get(name) ?? null; }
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
	const originalGlobals = new Map(["HTMLElement", "document", "window"]
		.map((key) => [key, Object.getOwnPropertyDescriptor(globalThis, key)]));
	const messages: Array<{ type: string; id: string; payload: unknown }> = [];
	let content: import("../package/src/preload/webviewTag").ElectrobunWebviewTag;

	beforeAll(async () => {
		Object.defineProperty(globalThis, "HTMLElement", { configurable: true, value: ElementFixture });
		const { ElectrobunWebviewTag } = await import("../package/src/preload/webviewTag");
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
			__electrobunInternalBridge: { postMessage(batch: string) {
				for (const packet of JSON.parse(batch) as string[]) messages.push(JSON.parse(packet));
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

	test("native load completion clears the loading status", () => {
		elements.get("status")!.textContent = "Loading hosted application…";
		content.emit("load-finished", {});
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
});
