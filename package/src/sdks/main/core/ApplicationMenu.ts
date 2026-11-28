import { ffi, type ApplicationMenuItemConfig } from "../proc/native";
import electrobunEventEmitter from "../events/eventEmitter";
import { menuConfigWithDefaults } from "./menuConfig";

let currentMenuActions: ReturnType<typeof ffi.internal.createMenuActionScope> | undefined;

export const setApplicationMenu = (menu: Array<ApplicationMenuItemConfig>) => {
	const scope = ffi.internal.createMenuActionScope();
	try {
		const menuWithDefaults = menuConfigWithDefaults(menu, scope);
		ffi.request.setApplicationMenu({ menuConfig: JSON.stringify(menuWithDefaults) });
		currentMenuActions?.dispose();
		currentMenuActions = scope;
	} catch (error) {
		scope.dispose();
		throw error;
	}
};

export const on = (
	name: "application-menu-clicked",
	handler: (event: unknown) => void,
) => {
	const specificName = `${name}`;
	electrobunEventEmitter.on(specificName, handler);
};
