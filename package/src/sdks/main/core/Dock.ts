import { ffi, hasFFI, type ApplicationMenuItemConfig } from "../proc/native";
import electrobunEventEmitter from "../events/eventEmitter";
import type ElectrobunEvent from "../events/event";
import { menuConfigWithDefaults } from "./menuConfig";

export type DockMenuClickedEvent = ElectrobunEvent<
	{ action: string; data?: unknown },
	void
>;

let currentMenuActions: ReturnType<typeof ffi.internal.createMenuActionScope> | undefined;

/** Whether this process can access the native macOS Dock integration. */
export const isSupported = (): boolean => process.platform === "darwin" && hasFFI;

/** Replace the custom Dock menu. Pass null or [] to remove it. */
export const setMenu = (menu: Array<ApplicationMenuItemConfig> | null): boolean => {
	if (!isSupported()) return false;
	const scope = ffi.internal.createMenuActionScope();
	try {
		const menuConfig = JSON.stringify(menuConfigWithDefaults(menu ?? [], scope));
		if (!ffi.request.setDockMenu({ menuConfig })) {
			scope.dispose();
			return false;
		}
		currentMenuActions?.dispose();
		currentMenuActions = scope;
		return true;
	} catch (error) {
		scope.dispose();
		throw error;
	}
};

/**
 * Set the Dock badge text. An empty string removes the badge.
 * Badge visibility depends on macOS notification permission and app icon badge
 * settings. This method does not request permission; true means the native API
 * accepted the label, not that macOS displayed it.
 */
export const setBadge = (label: string): boolean => {
	if (!isSupported()) return false;
	return ffi.request.setDockBadge({ label });
};

/** Show progress from 0 to 1, or pass null to restore the original Dock tile. */
export const setProgress = (progress: number | null): boolean => {
	if (progress !== null &&
		(!Number.isFinite(progress) || progress < 0 || progress > 1)) {
		throw new RangeError("Dock progress must be a finite number between 0 and 1, or null");
	}
	if (!isSupported()) return false;
	return ffi.request.setDockProgress({ progress: progress ?? -1 });
};

/** Request attention while in the background. Returns -1 if no request was made. */
export const bounce = (kind: "informational" | "critical" = "informational"): number => {
	if (kind !== "informational" && kind !== "critical") {
		throw new TypeError("Dock bounce must be informational or critical");
	}
	if (!isSupported()) return -1;
	return ffi.request.requestDockAttention({ critical: kind === "critical" });
};

/** Cancel a previous attention request by its AppKit identifier. */
export const cancelBounce = (id: number): boolean => {
	if (!Number.isSafeInteger(id) || id < 0 || !isSupported()) return false;
	return ffi.request.cancelDockAttention({ id });
};

/** Listen for custom Dock menu actions. Returns a function that removes the listener. */
export const on = (
	name: "dock-menu-clicked",
	handler: (event: DockMenuClickedEvent) => void,
): (() => void) => {
	electrobunEventEmitter.on(name, handler);
	return () => electrobunEventEmitter.off(name, handler);
};
