import type { TrayBoundsResult, TrayClickHandler, TrayMenuPosition, TrayMenuTrigger, TrayStatus } from "../proc/trayControls";
import { ffi, type MenuItemConfig, type Rectangle } from "../proc/native";
import electrobunEventEmitter from "../events/eventEmitter";
import { VIEWS_FOLDER } from "./Paths";
import { join } from "path";
import { setTrayNativeImage, type NativeImage } from "./NativeImage";

type NonDividerMenuItem = Exclude<
	MenuItemConfig,
	{ type: "divider" | "separator" }
>;

const TrayMap: { [id: number]: Tray } = {};

export type TrayOptions = {
	title?: string;
	image?: string;
	template?: boolean;
	width?: number;
	height?: number;
};

export class Tray {
	id = 0;
	visible = false;
	title = "";
	image = "";
	template = true;
	width = 16;
	height = 16;
	menu: Array<MenuItemConfig> | null = null;
	private readonly clickHandlers: Array<(event: unknown) => void> = [];
	private menuActions: ReturnType<typeof ffi.internal.createMenuActionScope> | undefined;

	constructor({
		title = "",
		image = "",
		template = true,
		width = 16,
		height = 16,
	}: TrayOptions = {}) {
		this.title = title;
		this.image = image;
		this.template = template;
		this.width = width;
		this.height = height;

		if (this.createNativeTray()) {
			TrayMap[this.id] = this;
		}
	}

	private createNativeTray(): boolean {
		try {
			const trayId = ffi.request.createTray({
				title: this.title,
				image: this.resolveImagePath(this.image),
				template: this.template,
				width: this.width,
				height: this.height,
			}) as number;

			if (!trayId) {
				throw new Error("Tray creation returned an invalid id");
			}

			this.id = trayId;
			// A failed first creation leaves no native ID to own the menu or
			// receive clicks. Restore only on creation, never on ordinary show.
			if (this.menu) this.replaceMenu(this.menu, false);
			for (const handler of this.clickHandlers) {
				electrobunEventEmitter.on(`tray-clicked-${trayId}`, handler);
			}
			this.visible = true;
			return true;
		} catch (error) {
			if (this.id) this.releaseNativeTray();
			console.warn("Tray creation failed:", error);
			console.warn(
				"System tray functionality may not be available on this platform",
			);
			this.visible = false;
			return false;
		}
	}

	resolveImagePath(imgPath: string) {
		if (imgPath.startsWith("views://")) {
			return join(VIEWS_FOLDER, imgPath.replace("views://", ""));
		} else {
			// can specify any file path here
			return imgPath;
		}
	}

	setTitle(title: string) {
		this.title = title;
		if (!this.id) return;
		ffi.request.setTrayTitle({ id: this.id, title });
	}

	/** Core retains a successful replacement. The caller can release the image. */
	setNativeImage(image: NativeImage) {
		setTrayNativeImage(this.id, image);
		this.image = "";
	}

	setImage(imgPath: string) {
		if (this.id) {
			ffi.request.setTrayImage({
				id: this.id,
				image: this.resolveImagePath(imgPath),
			});
		}
		this.image = imgPath;
	}

	setMenu(menu: Array<MenuItemConfig>) {
		if (!this.id) {
			this.menu = menu;
			return;
		}
		this.replaceMenu(menu, false);
	}

	/** Update a live menu. Rejection preserves the previous menu and its action data. */
	updateMenu(menu: Array<MenuItemConfig>): TrayStatus {
		if (!this.id) return "invalid_handle";
		if (!Array.isArray(menu)) return "invalid_argument";
		return this.replaceMenu(menu, true);
	}

	private replaceMenu(menu: Array<MenuItemConfig>, live: boolean): TrayStatus {
		const scope = ffi.internal.createMenuActionScope();
		try {
			const menuWithDefaults = menuConfigWithDefaults(menu, scope);
			const menuConfig = JSON.stringify(menuWithDefaults);
			if (live) {
				const result = ffi.trayControls.updateMenu(this.id, menuConfig);
				if (result !== "ok") return result;
			} else {
				ffi.request.setTrayMenu({ id: this.id, menuConfig });
			}
			this.menu = menu;
			this.menuActions?.dispose();
			this.menuActions = scope;
			return "ok";
		} catch (error) {
			if (live) return "invalid_argument";
			throw error;
		} finally {
			if (this.menuActions !== scope) scope.dispose();
		}
	}

	setTooltip(text: string): TrayStatus {
		return ffi.trayControls.setTooltip(this.id, text);
	}

	/** Configure detailed activation events independently of legacy tray-clicked actions. */
	setClickHandler(handler: TrayClickHandler | null): TrayStatus {
		return ffi.trayControls.setClickHandler(this.id, handler);
	}

	setMenuTrigger(trigger: TrayMenuTrigger): TrayStatus {
		return ffi.trayControls.setMenuTrigger(this.id, trigger);
	}

	popupMenu(position: TrayMenuPosition = "tray"): TrayStatus {
		return ffi.trayControls.popupMenu(this.id, position);
	}

	/** Fresh top-left logical screen bounds; unavailable for hidden trays. */
	getVisibleBounds(): TrayBoundsResult {
		return ffi.trayControls.getVisibleBounds(this.id);
	}

	/** Anchored popup placement clamped to the display's work area. */
	getPopupBounds(width: number, height: number, gap = 0): TrayBoundsResult {
		return ffi.trayControls.getPopupBounds(this.id, width, height, gap);
	}

	on(name: "tray-clicked", handler: (event: unknown) => void) {
		if (this.id) electrobunEventEmitter.on(`${name}-${this.id}`, handler);
		this.clickHandlers.push(handler);
	}

	setVisible(visible: boolean) {
		if (visible === this.visible) {
			return;
		}

		if (!visible) {
			if (this.id) ffi.request.hideTray({ id: this.id });
			this.visible = false;
			return;
		}

		if (!this.id) {
			if (this.createNativeTray()) {
				TrayMap[this.id] = this;
			}
			return;
		}

		this.visible = ffi.request.showTray({ id: this.id }) as boolean;
	}

	getBounds(): Rectangle {
		return ffi.request.getTrayBounds({ id: this.id });
	}

	private releaseNativeTray() {
		const trayId = this.id;
		if (trayId) {
			ffi.request.removeTray({ id: trayId });
			for (const handler of this.clickHandlers) {
				electrobunEventEmitter.off(`tray-clicked-${trayId}`, handler);
			}
		}
		this.visible = false;
		delete TrayMap[trayId];
		this.menuActions?.dispose();
		this.menuActions = undefined;
		this.id = 0;
	}

	remove() {
		const trayId = this.id;
		console.log("Tray.remove() called for id:", trayId);
		this.releaseNativeTray();
		this.menu = null;
		this.clickHandlers.length = 0;
		console.log("Tray removed from TrayMap");
	}

	static getById(id: number) {
		return TrayMap[id];
	}

	static getAll() {
		return Object.values(TrayMap);
	}

	static removeById(id: number) {
		const tray = TrayMap[id];
		if (tray) {
			tray.remove();
		}
	}
}

const menuConfigWithDefaults = (
	menu: Array<MenuItemConfig>,
	scope: ReturnType<typeof ffi.internal.createMenuActionScope>,
): Array<MenuItemConfig> => {
	return menu.map((item) => {
		if (item.type === "divider" || item.type === "separator") {
			return { type: "divider" } as const;
		} else {
			const menuItem = item as NonDividerMenuItem;
			// Use shared serialization method
			const actionWithDataId = menuItem.submenu
				? "" : scope.serialize(
				menuItem.action || "",
				menuItem.data,
			);

			return {
				label: menuItem.label || "",
				type: menuItem.type || "normal",
				...(menuItem.submenu ? {} : { action: actionWithDataId }),
				// default enabled to true unless explicitly set to false
				enabled: menuItem.enabled === false ? false : true,
				checked: Boolean(menuItem.checked),
				hidden: Boolean(menuItem.hidden),
				...(menuItem.tooltip ? { tooltip: menuItem.tooltip } : {}),
				...(menuItem.submenu
					? { submenu: menuConfigWithDefaults(menuItem.submenu, scope) }
					: {}),
			};
		}
	});
};
