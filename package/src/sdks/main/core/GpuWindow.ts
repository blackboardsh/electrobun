import { GpuWindowMap } from "./windowMaps";
import { ffi } from "../proc/native";
import type { WindowContentLimits } from "../proc/windowDisplay";
import electrobunEventEmitter from "../events/eventEmitter";
import { type Pointer } from "bun:ffi";
import { WGPUView } from "./WGPUView";
import { BuildConfig } from "./BuildConfig";

export type GpuWindowOptionsType = {
	trafficLightOffset?: {
		x: number;
		y: number;
	};
	activate?: boolean;
	title: string;
	frame: {
		x?: number;
		y?: number;
		width: number;
		height: number;
	};
	styleMask?: {};
	titleBarStyle: "hidden" | "hiddenInset" | "default";
	transparent: boolean;
};

const defaultOptions: GpuWindowOptionsType = {
	title: "Electrobun",
	frame: {
		width: 800,
		height: 600,
	},
	titleBarStyle: "default",
	transparent: false,
};

const buildConfig = BuildConfig.getSync();
ffi.request.setExitOnLastWindowClosed({
	enabled: buildConfig.runtime?.exitOnLastWindowClosed ?? true,
});

export { GpuWindowMap };

// Clean up JS wrapper state when a window closes. Native child cleanup is core-owned.
electrobunEventEmitter.on("close", (event: { data: { id: number } }) => {
	const windowId = event.data.id;
	delete GpuWindowMap[windowId];

	// Clean up all WGPU views associated with this window
	for (const view of WGPUView.getAll()) {
		if (view.windowId === windowId) {
			view.remove();
		}
	}

});

export class GpuWindow {
	id = 0;
	title: string = "Electrobun";
	state: "creating" | "created" = "creating";
	transparent: boolean = false;
	trafficLightOffset: { x: number; y: number } = { x: 0, y: 0 };
	frame: {
		x: number;
		y: number;
		width: number;
		height: number;
	} = {
		x: 0,
		y: 0,
		width: 800,
		height: 600,
	};
	wgpuViewId!: number;

	get ptr(): Pointer | null {
		return ffi.request.getWindowPointer({ winId: this.id }) as Pointer | null;
	}

	constructor(options: Partial<GpuWindowOptionsType> = defaultOptions) {
		this.title = options.title || "New Window";
		const centered = options.frame?.x === undefined || options.frame?.y === undefined;
		this.frame = options.frame
			? {
				x: options.frame.x ?? 0,
				y: options.frame.y ?? 0,
				width: options.frame.width,
				height: options.frame.height,
			}
			: { x: 0, y: 0, width: defaultOptions.frame.width, height: defaultOptions.frame.height };
		this.transparent = options.transparent ?? false;
		this.trafficLightOffset = {
			x: options.trafficLightOffset?.x ?? 0,
			y: options.trafficLightOffset?.y ?? 0,
		};

		this.init(options, centered);
	}

	init(
		{ styleMask, titleBarStyle, transparent, activate }: Partial<GpuWindowOptionsType>,
		centered: boolean,
	) {
		const windowId = ffi.request.createWindow({
			title: this.title,
			url: "",
			frame: {
				width: this.frame.width,
				height: this.frame.height,
				x: this.frame.x,
				y: this.frame.y,
			},
			styleMask: {
				Borderless: false,
				Titled: true,
				Closable: true,
				Miniaturizable: true,
				Resizable: true,
				UnifiedTitleAndToolbar: false,
				FullScreen: false,
				FullSizeContentView: false,
				UtilityWindow: false,
				DocModalWindow: false,
				NonactivatingPanel: false,
				HUDWindow: false,
				...(styleMask || {}),
				// hiddenInset: transparent titlebar with inset native controls
				...(titleBarStyle === "hiddenInset"
					? {
							Titled: true,
							FullSizeContentView: true,
						}
					: {}),
				// hidden: no titlebar, no native controls (for fully custom chrome)
				...(titleBarStyle === "hidden"
					? {
							Titled: false,
							FullSizeContentView: true,
						}
					: {}),
			},
			titleBarStyle: titleBarStyle || "default",
			transparent: transparent ?? false,
			activate: activate ?? true,
			centered,
			trafficLightOffset: this.trafficLightOffset,
		});

		if (!windowId) {
			throw "Failed to create window";
		}

		this.id = windowId as number;
		if (centered) {
			this.frame = ffi.request.getWindowFrame({ winId: this.id });
		}

		GpuWindowMap[this.id] = this;

		const wgpuView = new WGPUView({
			frame: {
				x: 0,
				y: 0,
				width: this.frame.width,
				height: this.frame.height,
			},
			windowId: this.id,
			autoResize: true,
			startTransparent: false,
			startPassthrough: false,
		});

		// A transparent window needs its full-window view to alpha-composite
		// (startTransparent would hide the layer entirely — tag semantics).
		if (this.transparent) {
			wgpuView.setAlphaBlending(true);
		}

		this.wgpuViewId = wgpuView.id;
	}

	get wgpuView() {
		return WGPUView.getById(this.wgpuViewId) as WGPUView;
	}

	static getById(id: number) {
		return GpuWindowMap[id];
	}

	setTitle(title: string) {
		this.title = title;
		return ffi.request.setTitle({ winId: this.id, title });
	}

	/** Hide and lock the pointer while focused. Escape or focus loss releases it. */
	lockPointer(onMove: (event: import("../proc/pointerLock").PointerMotion) => void): boolean {
		return ffi.pointerLock.lock(this.id, onMove);
	}

	unlockPointer(): void {
		ffi.pointerLock.stop(this.id);
	}

	close() {
		// Native view removal detaches mounted UI renderers; the runtime's close
		// event later disposes JS wrappers and their WebGPU contexts.
		return ffi.request.closeWindow({ winId: this.id });
	}

	requestClose() {
		return ffi.request.requestWindowClose({ winId: this.id });
	}

	activate() {
		return ffi.request.activateWindow({ winId: this.id });
	}

	focus() {
		console.log(
			"[electrobun] GpuWindow.focus() is deprecated. Use window.activate() instead.",
		);
		return this.activate();
	}

	private visible = true;

	show() {
		this.visible = true;
		return ffi.request.showWindow({ winId: this.id, activate: true });
	}

	showInactive() {
		this.visible = true;
		return ffi.request.showWindow({ winId: this.id, activate: false });
	}

	hide() {
		this.visible = false;
		return ffi.request.hideWindow({ winId: this.id });
	}

	isVisible(): boolean {
		return this.visible;
	}

	minimize() {
		return ffi.request.minimizeWindow({ winId: this.id });
	}

	unminimize() {
		return ffi.request.restoreWindow({ winId: this.id });
	}

	isMinimized(): boolean {
		return ffi.request.isWindowMinimized({ winId: this.id });
	}

	maximize() {
		return ffi.request.maximizeWindow({ winId: this.id });
	}

	unmaximize() {
		return ffi.request.unmaximizeWindow({ winId: this.id });
	}

	isMaximized(): boolean {
		return ffi.request.isWindowMaximized({ winId: this.id });
	}

	setFullScreen(fullScreen: boolean) {
		return ffi.request.setWindowFullScreen({ winId: this.id, fullScreen });
	}

	isFullScreen(): boolean {
		return ffi.request.isWindowFullScreen({ winId: this.id });
	}

	setAlwaysOnTop(alwaysOnTop: boolean) {
		return ffi.request.setWindowAlwaysOnTop({ winId: this.id, alwaysOnTop });
	}

	isAlwaysOnTop(): boolean {
		return ffi.request.isWindowAlwaysOnTop({ winId: this.id });
	}

	setPosition(x: number, y: number) {
		this.frame.x = x;
		this.frame.y = y;
		return ffi.request.setWindowPosition({ winId: this.id, x, y });
	}

	setWindowButtonPosition(x: number, y: number) {
		return ffi.request.setWindowButtonPosition({ winId: this.id, x, y });
	}

	center() {
		ffi.request.centerWindow({ winId: this.id });
		this.frame = ffi.request.getWindowFrame({ winId: this.id });
	}

	getWindowButtonPosition(): { x: number; y: number } {
		return ffi.request.getWindowButtonPosition({ winId: this.id });
	}

	/** Replace all limits in logical units. Omitted or zero dimensions clear that limit. */
	setContentLimits(limits: WindowContentLimits = {}) {
		ffi.windowControls.setContentLimits(this.id, limits);
	}

	setResizable(enabled: boolean) {
		ffi.windowControls.setResizable(this.id, enabled);
	}

	/** Attach to a browser or GPU window, or pass null to detach. */
	setParent(parent: { readonly id: number } | null, modal = false) {
		ffi.windowControls.setParent(this.id, parent, modal);
	}

	setSize(width: number, height: number) {
		this.frame.width = width;
		this.frame.height = height;
		return ffi.request.setWindowSize({ winId: this.id, width, height });
	}

	setFrame(x: number, y: number, width: number, height: number) {
		this.frame = { x, y, width, height };
		return ffi.request.setWindowFrame({ winId: this.id, x, y, width, height });
	}

	getFrame(): { x: number; y: number; width: number; height: number } {
		const frame = ffi.request.getWindowFrame({ winId: this.id });
		this.frame = frame;
		return frame;
	}

	/** Content area in window-local logical units, or null if unavailable. */
	getContentBounds(): { x: number; y: number; width: number; height: number } | null {
		const { width, height } = ffi.request.getWindowContentSize({ winId: this.id });
		return width > 0 && height > 0 ? { x: 0, y: 0, width, height } : null;
	}

	getPosition(): { x: number; y: number } {
		const frame = this.getFrame();
		return { x: frame.x, y: frame.y };
	}

	getSize(): { width: number; height: number } {
		const frame = this.getFrame();
		return { width: frame.width, height: frame.height };
	}

	on(name: string, handler: (event: unknown) => void) {
		const specificName = `${name}-${this.id}`;
		electrobunEventEmitter.on(specificName, handler);
		return () => this.off(name, handler);
	}

	off(name: string, handler: (event: unknown) => void) {
		const specificName = `${name}-${this.id}`;
		electrobunEventEmitter.off(specificName, handler);
	}
}
