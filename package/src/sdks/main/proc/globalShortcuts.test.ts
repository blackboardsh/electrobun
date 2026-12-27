import { expect, test } from "bun:test";
import { createGlobalShortcuts } from "./globalShortcuts";

test("only the first registration attempt starts the native shortcut listener", () => {
	const events: string[] = [];
	let dispatch!: (accelerator: string) => void;
	const shortcuts = createGlobalShortcuts({
		install(callback) {
			events.push("install");
			dispatch = callback;
			return callback;
		},
		register(key) {
			events.push(key);
			return key !== "unavailable";
		},
		unregister: (key) => key === "Ctrl+K",
		unregisterAll() {},
		isRegistered: () => false,
	});

	expect(shortcuts.isRegistered("Ctrl+K")).toBe(false);
	expect(shortcuts.unregister("unknown")).toBe(false);
	shortcuts.unregisterAll();
	expect(events).toEqual([]);

	const hits: string[] = [];
	expect(shortcuts.register("unavailable", () => hits.push("failed"))).toBe(false);
	expect(shortcuts.register("Ctrl+K", () => hits.push("first"))).toBe(true);
	expect(shortcuts.register("Ctrl+K", () => hits.push("duplicate"))).toBe(false);
	dispatch("unavailable");
	dispatch("Ctrl+K");
	expect(shortcuts.unregister("Ctrl+K")).toBe(true);
	dispatch("Ctrl+K");
	shortcuts.unregisterAll();
	expect(shortcuts.register("Ctrl+K", () => hits.push("second"))).toBe(true);
	dispatch("Ctrl+K");
	shortcuts.unregisterAll();
	dispatch("Ctrl+K");
	expect(events).toEqual(["install", "unavailable", "Ctrl+K", "Ctrl+K"]);
	expect(hits).toEqual(["first", "second"]);
});

test("shortcuts are inert without a native backend", () => {
	const shortcuts = createGlobalShortcuts(null);
	expect(shortcuts.register("Ctrl+K", () => {})).toBe(false);
	expect(shortcuts.isRegistered("Ctrl+K")).toBe(false);
	expect(shortcuts.unregister("Ctrl+K")).toBe(false);
	shortcuts.unregisterAll();
});
