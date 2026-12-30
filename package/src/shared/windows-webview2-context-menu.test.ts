import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const source = readFileSync(new URL("../native/win/webview2_context_menu.h", import.meta.url), "utf8");
const install = new Function("window", source.split('LR"MENU(')[1]!.split(')MENU"')[0]!);

function page() {
	const events: CustomEvent[] = [];
	let listen: (event: unknown) => void;
	const window = {
		addEventListener(name: string, listener: typeof listen) {
			if (name === "contextmenu") listen = listener;
		},
		get top() { return this; },
		__electrobunContextMenu: undefined as unknown as {
			take(): { token: string; items: unknown[] } | null;
			select(token: string, index: number): void;
		},
	};
	install(window);
	const menu = window.__electrobunContextMenu;
	return {
		menu, events,
		open(items: unknown[], defaultPrevented = false) {
			const row = {
				isConnected: true,
				hasAttribute: () => true,
				getAttribute: () => JSON.stringify(items),
				dispatchEvent: (event: CustomEvent) => events.push(event),
			};
			listen({ isTrusted: true, defaultPrevented, composedPath: () => [{}, row] });
			return menu.take();
		},
	};
}

const command = { label: "Pin", command: "pin", payload: { id: 42 } };

test("context commands retain payloads locally and dispatch exactly once", () => {
	const { open, menu, events } = page();
	const request = open([command])!;
	expect(JSON.stringify(request)).not.toContain("payload");
	expect(menu.take()).toBeNull();
	menu.select(request.token, 0);
	menu.select(request.token, 0);
	expect(events).toHaveLength(1);
	expect(events[0]!.type).toBe("electrobun-context-menu-select");
	expect(events[0]!.detail).toEqual({ command: "pin", payload: { id: 42 } });
});

test("a stale selection cannot reach a new document or a newer menu", () => {
	const first = page();
	const old = first.open([command])!;
	const next = page();
	next.open([command]);
	next.menu.select(old.token, 0);
	first.open([command]);
	first.menu.select(old.token, 0);
	expect(first.events).toHaveLength(0);
	expect(next.events).toHaveLength(0);
});

test("cancelled, malformed, oversized and disabled commands never execute", () => {
	const { open, menu, events } = page();
	expect(open([command], true)).toBeNull();
	expect(open([{ ...command, label: "bad\tlabel" }])).toBeNull();
	expect(open(new Array(17).fill(command))).toBeNull();
	expect(open([{ ...command, enabled: "false" }])).toBeNull();
	const disabled = open([{ ...command, enabled: false }])!;
	menu.select(disabled.token, 0);
	expect(events).toHaveLength(0);
});

test("immediate ExecuteScript failure completes the same single-use deferral", () => {
	expect(source).toMatch(/FAILED\(sender->ExecuteScript\([^;]+\s+deferred->complete\(\);/);
	expect(source).toContain("auto held = std::move(value);");
	expect(source).not.toContain("put_Handled");
});
