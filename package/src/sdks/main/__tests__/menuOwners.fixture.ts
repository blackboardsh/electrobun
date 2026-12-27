import assert from "node:assert/strict";
import { mock } from "bun:test";
import { createMenuActionScope, deserializeMenuAction, retainedMenuDataCount } from "../proc/menuActions";

let nextTray = 0;
let rejectReplacement = false;
const menus = new Map<string, any[]>();
mock.module("../proc/native", () => ({ ffi: {
	internal: { createMenuActionScope },
	trayControls: {
		updateMenu(id: number, menuConfig: string) {
			if (rejectReplacement) return "would_block";
			menus.set(`tray:${id}`, JSON.parse(menuConfig));
			return "ok";
		},
	},
	request: {
		createTray: () => ++nextTray,
		removeTray: ({ id }: { id: number }) => menus.delete(`tray:${id}`),
		setTrayMenu: ({ id, menuConfig }: { id: number; menuConfig: string }) => {
			if (rejectReplacement) throw new Error("Rejected tray menu");
			menus.set(`tray:${id}`, JSON.parse(menuConfig));
		},
		setTrayImage: () => {
			if (rejectReplacement) throw new Error("Rejected tray image");
		},
		setApplicationMenu: ({ menuConfig }: { menuConfig: string }) => menus.set("app", JSON.parse(menuConfig)),
		showContextMenu: ({ menuConfig }: { menuConfig: string }) => menus.set("context", JSON.parse(menuConfig)),
	},
} }));
mock.module("../core/Paths", () => ({ VIEWS_FOLDER: "C:/menu-test/views" }));
const { Tray } = await import("../core/Tray");
const { setApplicationMenu } = await import("../core/ApplicationMenu");
const { showContextMenu } = await import("../core/ContextMenu");

const scenario = process.argv[2];
try {
	if (scenario === "tray") {
		const a = new Tray();
		const b = new Tray();
		a.setMenu([{ type: "normal", label: "Container", data: "unused", submenu: [{ type: "normal", label: "Old", action: "old", data: "old data" }] }]);
		b.setMenu([{ type: "normal", label: "Other", action: "other", data: "other data" }]);
		const old = menus.get(`tray:${a.id}`)![0];
		assert.equal(old.action, undefined);
		assert.equal(retainedMenuDataCount(), 2);
		const previous = a.menu;
		a.setImage("previous.png");
		rejectReplacement = true;
		assert.throws(() => a.setImage("rejected.png"), /Rejected tray image/);
		assert.equal(a.image, "previous.png");
		assert.throws(() => a.setMenu([{ type: "normal", label: "Bad", action: "bad", data: "rejected" }]), /Rejected tray menu/);
		assert.equal(a.menu, previous);
		assert.equal(a.updateMenu([{ type: "normal", label: "Busy", data: 123 }]), "would_block");
		assert.equal(a.menu, previous);
		assert.equal(deserializeMenuAction(old.submenu[0].action).data, "old data");
		assert.equal(retainedMenuDataCount(), 2);
		rejectReplacement = false;
		a.setMenu([{ type: "normal", label: "New", action: "new", data: "new data" }]);
		assert.equal(deserializeMenuAction(old.submenu[0].action).stale, true);
		assert.equal(retainedMenuDataCount(), 2);
		const replaced = menus.get(`tray:${a.id}`)![0].action;
		assert.equal(a.updateMenu([{ type: "normal", label: "Live", action: "now", data: "live" }]), "ok");
		assert.equal(deserializeMenuAction(replaced).stale, true);
		assert.deepEqual(deserializeMenuAction(menus.get(`tray:${a.id}`)![0].action), { action: "now", data: "live" });
		assert.equal(retainedMenuDataCount(), 2);
		a.remove();
		assert.equal(a.updateMenu([]), "invalid_handle");
		assert.equal(retainedMenuDataCount(), 1);
		assert.equal(deserializeMenuAction(menus.get(`tray:${b.id}`)![0].action).data, "other data");
		b.remove();
		assert.equal(retainedMenuDataCount(), 0);
	} else if (scenario === "application-context") {
		for (let generation = 0; generation < 4100; generation++) {
			const menu = Array.from({ length: 16 }, (_, index) => ({ label: `Item ${index}`, action: "select", data: { generation, index } }));
			setApplicationMenu(menu);
			showContextMenu(menu);
			if (retainedMenuDataCount() !== 32) throw new Error("Menu owner replacement leaked payloads");
		}
		const action = menus.get("app")![0].action;
		assert.deepEqual(deserializeMenuAction(action).data, { generation: 4099, index: 0 });
		assert.deepEqual(deserializeMenuAction(action).data, { generation: 4099, index: 0 });
		setApplicationMenu([{ label: "Role", role: "quit", data: "unused" }]);
		showContextMenu([]);
		assert.equal(retainedMenuDataCount(), 0);
	} else {
		throw new Error(`Unknown menu ownership scenario: ${scenario}`);
	}
} finally {
	setApplicationMenu([]);
	showContextMenu([]);
}
console.log(`PASS menu ownership ${scenario}`);
