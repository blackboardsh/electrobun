import { expect, test } from "bun:test";
import { createMenuActionScope, deserializeMenuAction, retainedMenuDataCount } from "./menuActions";

test("repeated clicks retain data until the owning menu is replaced or removed", () => {
	const scope = createMenuActionScope();
	const data = { value: "reference", callback: () => true };
	const action = scope.serialize("open|with|pipes", data);
	expect(deserializeMenuAction(action)).toEqual({ action: "open|with|pipes", data });
	expect(deserializeMenuAction(action).data).toBe(data);
	scope.dispose();
	expect(deserializeMenuAction(action)).toEqual({ action: "open|with|pipes", data: undefined, stale: true });
	expect(retainedMenuDataCount()).toBe(0);
});

test("6000 menu replacements release unclicked data and cannot alias an older action", () => {
	let previous = createMenuActionScope();
	const first = previous.serialize("old", { generation: -1 });
	for (let generation = 0; generation < 6000; generation++) {
		const next = createMenuActionScope();
		for (let item = 0; item < 16; item++) next.serialize("item", { generation, item });
		previous.dispose();
		previous = next;
		if (retainedMenuDataCount() !== 16) throw new Error("Replaced menu data leaked");
	}
	expect(deserializeMenuAction(first).stale).toBe(true);
	previous.dispose();
	expect(retainedMenuDataCount()).toBe(0);
});

test("independent menu owners preserve each other's payloads and data-free items allocate nothing", () => {
	const tray = createMenuActionScope();
	const app = createMenuActionScope();
	const trayAction = tray.serialize("tray", "tray data");
	const appAction = app.serialize("app", "app data");
	for (let item = 0; item < 100000; item++) tray.serialize("label", undefined);
	expect(retainedMenuDataCount()).toBe(2);
	tray.dispose();
	expect(deserializeMenuAction(trayAction).stale).toBe(true);
	expect(deserializeMenuAction(appAction)).toEqual({ action: "app", data: "app data" });
	app.dispose();
	app.dispose();
	expect(retainedMenuDataCount()).toBe(0);
});
