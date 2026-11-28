// Context menus intentionally share ApplicationMenuItemConfig for now:
// - macOS supports role-based context menu items.
// - Windows has partial role behavior.
// - Linux showContextMenu is currently unsupported.
// Keep role typed here to avoid removing working macOS capability.
import { ffi, type ApplicationMenuItemConfig } from "../proc/native";
import electrobunEventEmitter from "../events/eventEmitter";
import { roleLabelMap } from "./menuRoles";

type NonDividerMenuItem = {
	type?: "normal";
	label?: string;
	tooltip?: string;
	action?: string;
	role?: string;
	data?: unknown;
	submenu?: Array<ApplicationMenuItemConfig>;
	enabled?: boolean;
	checked?: boolean;
	hidden?: boolean;
	accelerator?: string;
};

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

const menuConfigWithDefaults = (
	menu: Array<ApplicationMenuItemConfig>,
	scope: ReturnType<typeof ffi.internal.createMenuActionScope>,
): Array<ApplicationMenuItemConfig> => {
	return menu.map((item) => {
		if (item.type === "divider" || item.type === "separator") {
			return { type: "divider" } as const;
		} else {
			const menuItem = item as NonDividerMenuItem;
			// Use shared serialization method
			const actionWithDataId = menuItem.submenu || menuItem.role
				? "" : scope.serialize(
				menuItem.action || "",
				menuItem.data,
			);

			return {
				label:
					menuItem.label ||
					roleLabelMap[menuItem.role as keyof typeof roleLabelMap] ||
					"",
				type: menuItem.type || "normal",
				// application menus can either have an action or a role. not both.
				...(menuItem.submenu ? {} : menuItem.role
					? { role: menuItem.role }
					: { action: actionWithDataId }),
				// default enabled to true unless explicitly set to false
				enabled: menuItem.enabled === false ? false : true,
				checked: Boolean(menuItem.checked),
				hidden: Boolean(menuItem.hidden),
				...(menuItem.tooltip ? { tooltip: menuItem.tooltip } : {}),
				...(menuItem.accelerator ? { accelerator: menuItem.accelerator } : {}),
				...(menuItem.submenu
					? { submenu: menuConfigWithDefaults(menuItem.submenu, scope) }
					: {}),
			};
		}
	});
};
