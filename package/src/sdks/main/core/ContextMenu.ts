// Context menus intentionally share ApplicationMenuItemConfig for now:
// - macOS supports role-based context menu items.
// - Windows has partial role behavior.
// - Linux GTK dispatches action names for menu items.
// Keep role typed here to avoid removing working macOS capability.
import { ffi, type ApplicationMenuItemConfig } from "../proc/native";
import electrobunEventEmitter from "../events/eventEmitter";
import { menuConfigWithDefaults } from "./menuConfig";

// macOS presents asynchronously. Keep only the most recent popup generation,
// including a cancelled popup, until the next show call replaces it.
let currentMenuActions: ReturnType<typeof ffi.internal.createMenuActionScope> | undefined;

export const showContextMenu = (menu: Array<ApplicationMenuItemConfig>) => {
	const scope = ffi.internal.createMenuActionScope();
	try {
		const menuWithDefaults = menuConfigWithDefaults(menu, scope);
		ffi.request.showContextMenu({ menuConfig: JSON.stringify(menuWithDefaults) });
		currentMenuActions?.dispose();
		currentMenuActions = scope;
	} catch (error) {
		scope.dispose();
		throw error;
	}
};

export const on = (
	name: "context-menu-clicked",
	handler: (event: unknown) => void,
) => {
	const specificName = `${name}`;
	electrobunEventEmitter.on(specificName, handler);
};
