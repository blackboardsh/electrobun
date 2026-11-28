import { afterAll, expect, mock, test } from "bun:test";
import { createMenuActionScope, deserializeMenuAction, retainedMenuDataCount } from "../proc/menuActions";

let nextTray = 0;
const menus = new Map<string, any[]>();
mock.module("../proc/native", () => ({ ffi: {
	internal: { createMenuActionScope },
	request: {
		createTray: () => ++nextTray,
		removeTray: ({ id }: { id: number }) => menus.delete(`tray:${id}`),
		setTrayMenu: ({ id, menuConfig }: { id: number; menuConfig: string }) => menus.set(`tray:${id}`, JSON.parse(menuConfig)),
		setApplicationMenu: ({ menuConfig }: { menuConfig: string }) => menus.set("app", JSON.parse(menuConfig)),
		showContextMenu: ({ menuConfig }: { menuConfig: string }) => menus.set("context", JSON.parse(menuConfig)),
	},
} }));
mock.module("./Paths", () => ({ VIEWS_FOLDER: "C:/menu-test/views" }));
const { Tray } = await import("./Tray");
const { setApplicationMenu } = await import("./ApplicationMenu");
const { showContextMenu } = await import("./ContextMenu");
afterAll(() => { setApplicationMenu([]); showContextMenu([]); });

test("tray replacement/removal frees only its own data; submenu containers do not serialize actions", () => {
	const a = new Tray();
	const b = new Tray();
	a.setMenu([{ type: "normal", label: "Container", data: "unused", submenu: [{ type: "normal", label: "Old", action: "old", data: "old data" }] }]);
	b.setMenu([{ type: "normal", label: "Other", action: "other", data: "other data" }]);
	const old = menus.get(`tray:${a.id}`)![0];
	expect(old.action).toBeUndefined();
	expect(retainedMenuDataCount()).toBe(2);
	a.setMenu([{ type: "normal", label: "New", action: "new", data: "new data" }]);
	expect(deserializeMenuAction(old.submenu[0].action).stale).toBe(true);
	expect(retainedMenuDataCount()).toBe(2);
	a.remove();
	expect(retainedMenuDataCount()).toBe(1);
	expect(deserializeMenuAction(menus.get(`tray:${b.id}`)![0].action).data).toBe("other data");
	b.remove();
	expect(retainedMenuDataCount()).toBe(0);
});

test("application and context owners stay bounded while preserving repeat clicks", () => {
	for (let generation = 0; generation < 4100; generation++) {
		const menu = Array.from({ length: 16 }, (_, index) => ({ label: `Item ${index}`, action: "select", data: { generation, index } }));
		setApplicationMenu(menu);
		showContextMenu(menu);
		if (retainedMenuDataCount() !== 32) throw new Error("Menu owner replacement leaked payloads");
	}
	const action = menus.get("app")![0].action;
	expect(deserializeMenuAction(action).data).toEqual({ generation: 4099, index: 0 });
	expect(deserializeMenuAction(action).data).toEqual({ generation: 4099, index: 0 });
	setApplicationMenu([{ label: "Role", role: "quit", data: "unused" }]);
	showContextMenu([]);
	expect(retainedMenuDataCount()).toBe(0);
});
