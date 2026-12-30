import type { WebviewResources } from "../proc/webviewResources";
import type { WebviewDownloadHandler } from "../proc/webviewDownloads";
import type { WebviewPolicy } from "../proc/webviewPolicy";
import { ffi } from "../proc/native";
import type { WindowContentLimits } from "../proc/windowDisplay";
import electrobunEventEmitter from "../events/eventEmitter";
import { BrowserView } from "./BrowserView";
import { type Pointer } from "bun:ffi";
import { BuildConfig } from "./BuildConfig";
import { type RPCWithTransport } from "../../../shared/rpc.js";
import { WGPUView } from "./WGPUView";

import { forwardMouse } from "./windowMouse";

function clampOpacity(value: number) {
	if (!Number.isFinite(value)) throw new RangeError("Window opacity must be finite");
	return Math.max(0, Math.min(1, value));
}

const buildConfig = BuildConfig.getSync();
ffi.request.setExitOnLastWindowClosed({
	enabled: buildConfig.runtime?.exitOnLastWindowClosed ?? true,
});

export type WindowOptionsType<T = undefined, Empty extends boolean = boolean> = {
	/** Leave the window empty for manually attached BrowserViews. */
	skipDefaultWebview?: Empty;
	/** Strict, native-verified main-document capabilities. Requires url and forces sandbox. */
	policy?: WebviewPolicy;
	/** Opt into streamed subresources for a single bundled CEF document. Forces sandbox. */
	resources?: WebviewResources;
	/** Opt in before navigation. Requested downloads must be accepted or cancelled within 30s. */
	onDownload?: WebviewDownloadHandler;
	/** Storage/network partition for the window's initial BrowserView. */
	partition?: string | null;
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
	url: string | null;
	html: string | null;
	/** Inline main-frame script in a private WKContentWorld. Requires macOS native and sandbox: true. */
	isolatedPreload?: string;
	/** Accept native popup requests for one exact HTTP(S) URL. Requires sandbox on WKWebView or WebView2. */
	nativePopupURL?: string;
	preload: string | null;
	viewsRoot: string | null;
	allowedProtocols: {
		views?: boolean;
		appData?: boolean;
	};
	renderer: "native" | "cef";
	rpc?: T;
	styleMask?: {};
	// titleBarStyle options:
	// - 'default': normal titlebar with native window controls
	// - 'hidden': no titlebar, no native window controls (for fully custom chrome)
	// - 'hiddenInset': inset native controls on macOS; resize handles without
	//   a system titlebar on Windows and Linux's native GTK backend
	titleBarStyle: "hidden" | "hiddenInset" | "default" | "overlay";
	opacity?: number;
	backgroundMaterial?: "none" | "vibrancy" | "mica" | "acrylic";
	// transparent: when true, window background is transparent (see-through)
	transparent: boolean;
	// passthrough: when true, mouse events pass through transparent regions
	passthrough: boolean;
	// Enables macOS system spell checking for native WKWebView content.
	spellCheck: boolean;
	/** Show the link-hover status bar in Windows WebView2 (default true). */
	statusBar?: boolean;
	hidden?: boolean;
	/** Windows only. Hide this window from the taskbar and Alt+Tab. */
	skipTaskbar?: boolean;
	navigationRules: string | null;
	// Sandbox mode: when true, disables RPC and only allows event emission
	// Use for untrusted content (remote URLs) to prevent malicious sites from
	// accessing internal APIs, creating OOPIFs, or communicating with Bun
	sandbox: boolean;
};

const defaultOptions: Omit<WindowOptionsType, "rpc"> = {
	title: "Electrobun",
	frame: {
		width: 800,
		height: 600,
	},
	url: "https://electrobun.dev",
	html: null,
	preload: null,
	viewsRoot: null,
	allowedProtocols: { views: true, appData: false },
	renderer: buildConfig.defaultRenderer,
	titleBarStyle: "default",
	transparent: false,
	passthrough: false,
	spellCheck: false,
	hidden: false,
	navigationRules: null,
	sandbox: false,
};

export const BrowserWindowMap: {
	[id: number]: BrowserWindow<RPCWithTransport, boolean>;
} = {};

const stopForwarding = new Map<number, () => void>();

// Clean up JS wrapper state when a window closes. Native child cleanup is core-owned.
electrobunEventEmitter.on("close", (event: { data: { id: number } }) => {
	const windowId = event.data.id;
	stopForwarding.get(windowId)?.();
	stopForwarding.delete(windowId);
	delete BrowserWindowMap[windowId];

	// Clean up all webviews associated with this window
	for (const view of BrowserView.getAll()) {
		if (view.windowId === windowId) {
			view.remove();
		}
	}

	// Clean up all WGPU views associated with this window
	const wgpuViews = WGPUView.getAll().filter(v => v.windowId === windowId);
	for (const view of wgpuViews) {
		try {
			view.remove();
		} catch (e) {
			console.error(`Error cleaning up WGPU view ${view.id}:`, e);
		}
	}

});

export class BrowserWindow<T extends RPCWithTransport = RPCWithTransport, Empty extends boolean = false> {
	id = 0;
	title: string = "Electrobun";
	state: "creating" | "created" = "creating";
	url: string | null = null;
	html: string | null = null;
	preload: string | null = null;
	viewsRoot: string | null = null;
	allowedProtocols: { views: boolean; appData: boolean } = {
		views: true,
		appData: false,
	};
	renderer: "native" | "cef" = "native";
	backgroundMaterial: NonNullable<WindowOptionsType["backgroundMaterial"]> = "none";
	transparent: boolean = false;
	passthrough: boolean = false;
	spellCheck: boolean = false;
	hidden: boolean = false;
	trafficLightOffset: { x: number; y: number } = { x: 0, y: 0 };
	navigationRules: string | null = null;
	// Sandbox mode disables RPC and only allows event emission (for untrusted content)
	sandbox: boolean = false;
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
	// todo (yoav): make this an array of ids or something
	webviewId!: Empty extends true ? undefined : number;

	get ptr(): Pointer | null {
		return ffi.request.getWindowPointer({ winId: this.id }) as Pointer | null;
	}

	constructor(options: Partial<WindowOptionsType<T, Empty>> = defaultOptions as Partial<WindowOptionsType<T, Empty>>) {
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
		this.url = options.url || null;
		this.html = options.html ?? null;
		this.preload = options.preload || null;
		this.viewsRoot = options.viewsRoot || null;
		this.allowedProtocols = {
			views: options.allowedProtocols?.views ?? (options.nativePopupURL === undefined),
			appData: options.allowedProtocols?.appData ?? false,
		};
		this.renderer = options.renderer || defaultOptions.renderer;
		this.transparent = options.transparent ?? false;
		this.passthrough = options.passthrough ?? false;
		this.spellCheck = options.spellCheck ?? false;
		this.hidden = options.hidden ?? false;
		this.trafficLightOffset = {
			x: options.trafficLightOffset?.x ?? 0,
			y: options.trafficLightOffset?.y ?? 0,
		};
		this.navigationRules = options.navigationRules || null;
		this.sandbox = options.sandbox ?? false;

		this.init(options, centered);
	}

	init(
		{
			rpc,
			policy,
			resources,
			onDownload,
			partition,
			skipDefaultWebview,
			isolatedPreload,
			nativePopupURL,
			statusBar,
			sandbox,
			styleMask,
			titleBarStyle,
			skipTaskbar,
			opacity,
			backgroundMaterial,
			transparent,
			hidden,
			activate,
		}: Partial<WindowOptionsType<T>>,
		centered: boolean,
	) {
		const strict = policy !== undefined || resources !== undefined;
		const requiresSetup = isolatedPreload !== undefined || nativePopupURL !== undefined;
		if (requiresSetup) ffi.webviewSetup.assertAvailable(nativePopupURL !== undefined, isolatedPreload !== undefined);
		if (policy !== undefined) ffi.webviewPolicy.assertAvailable();
		if (resources !== undefined) ffi.webviewResources.assertAvailable();
		if (strict) this.sandbox = true;
		if (onDownload !== undefined) ffi.downloads.assertAvailable(onDownload);
		if (titleBarStyle === "overlay" &&
			(process.platform !== "win32" || this.renderer !== "native" || transparent)) {
			titleBarStyle = "default";
		}
		const alpha = opacity === undefined ? 1 : clampOpacity(opacity);
		const material = transparent && backgroundMaterial && backgroundMaterial !== "none"
			? backgroundMaterial : undefined;
		const deferShow = !hidden && (alpha !== 1 || !!material);
		const windowId = ffi.request.createWindow({
			title: this.title,
			url: !strict && !requiresSetup && onDownload === undefined ? this.url || "" : "",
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
			skipTaskbar: skipTaskbar ?? false,
			transparent: transparent ?? false,
			hidden: deferShow || !!hidden,
			activate: activate ?? buildConfig.runtime?.activateOnLaunch ?? true,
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

		BrowserWindowMap[this.id] = this;

		if (alpha !== 1) this.setOpacity(alpha);
		if (material && !(process.platform === "win32" && this.renderer === "cef") &&
			ffi.windowEffects.material(this.id, material)) this.backgroundMaterial = material;
		if (deferShow) ffi.request.showWindow({
			winId: this.id, activate: activate ?? buildConfig.runtime?.activateOnLaunch ?? true,
		});
		if (skipDefaultWebview) return;
		const viewOptions = {
			// TODO: decide whether we want to keep sending url/html
			// here, if we're manually calling loadURL/loadHTML below
			// then we can remove it from the api here
			url: this.url,
			html: this.html,
			preload: this.preload,
			...(isolatedPreload === undefined ? {} : { isolatedPreload }),
			...(nativePopupURL === undefined ? {} : { nativePopupURL }),
			viewsRoot: this.viewsRoot,
			allowedProtocols: this.allowedProtocols,
			// frame: this.frame,
			renderer: this.renderer,
			frame: {
				x: 0,
				y: 0,
				width: this.frame.width,
				height: this.frame.height,
			},
			...(rpc === undefined ? {} : { rpc }),
			// todo: we need to send the window here and attach it in one go
			// then the view creation code in objc can toggle between offscreen
			// or on screen views depending on if windowId is null
			// does this mean browserView needs to track the windowId or handle it ephemerally?
			windowId: this.id,
			navigationRules: this.navigationRules,
			sandbox: strict ? sandbox ?? true : this.sandbox,
			...(resources === undefined ? {} : { resources }),
			...(policy === undefined ? {} : { policy }),
			...(onDownload === undefined ? {} : { onDownload }),
			partition: partition ?? null,
			startPassthrough: this.passthrough,
			spellCheck: this.spellCheck,
			...(statusBar === undefined ? {} : { statusBar }),
		};

		try {
			this.webviewId = new BrowserView(viewOptions).id as typeof this.webviewId;
		} catch (error) {
			delete BrowserWindowMap[this.id];
			// Older Core versions can only perform the normal forced close.
			if (!ffi.rollbackWindow(this.id)) ffi.request.closeWindow({ winId: this.id });
			throw error;
		}
	}

	get webview() {
		const view = this.webviewId === undefined ? undefined : BrowserView.getById(this.webviewId);
		return view as Empty extends true ? undefined : BrowserView<T>;
	}

	static getById(id: number) {
		return BrowserWindowMap[id];
	}

	setTitle(title: string) {
		this.title = title;
		return ffi.request.setTitle({ winId: this.id, title });
	}

	/**
	 * Toggles macOS system spell checking for this window's native WKWebView.
	 * Returns false when the current renderer/platform does not support it.
	 */
	setSpellCheck(enabled: boolean): boolean {
		this.spellCheck = enabled;
		return this.webview?.setSpellCheck(enabled) ?? false;
	}

	/** Hide and lock the pointer while focused. Escape or focus loss releases it. */
	lockPointer(onMove: (event: import("../proc/pointerLock").PointerMotion) => void): boolean {
		return ffi.pointerLock.lock(this.id, onMove);
	}

	unlockPointer(): void {
		ffi.pointerLock.stop(this.id);
	}

	close() {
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
			"[electrobun] BrowserWindow.focus() is deprecated. Use window.activate() instead.",
		);
		return this.activate();
	}

	show(): void;
	/** Linux GTK only. True means GTK received the token, not that focus was granted. */
	show(token: string): boolean;
	show(token?: string): boolean | void {
		if (token === undefined) {
			return ffi.request.showWindow({ winId: this.id, activate: true });
		}
		if (typeof token !== "string" || !token || /[\s\u0000-\u001f\u007f]/u.test(token) ||
			Buffer.byteLength(token, "utf8") > 4096) return false;
		return ffi.request.presentWindowWithToken(this.id, token);
	}

	/** Opt in to a WebKit snapshot while revealing a hidden macOS window.
	 * False means no show was scheduled. Call show() for the normal fallback. */
	showWhenPainted(): boolean {
		return this.webviewId !== undefined && ffi.request.showWindowWhenPainted(this.id, this.webviewId);
	}

	showInactive() {
		return ffi.request.showWindow({ winId: this.id, activate: false });
	}

	hide() {
		return ffi.request.hideWindow({ winId: this.id });
	}

	isVisible(): boolean {
		return ffi.request.isWindowVisible({ winId: this.id });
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

	/** Overlay caption buttons in physical client pixels, or null when absent. */
	getCaptionButtonBounds() {
		return ffi.windowChrome.getCaptionButtonBounds(this.id);
	}

	setOpacity(value: number): boolean {
		const alpha = clampOpacity(value);
		// SetLayeredWindowAttributes breaks CEF's per-pixel UpdateLayeredWindow path.
		if (process.platform === "win32" && this.transparent && this.renderer === "cef") return false;
		return ffi.windowEffects.opacity(this.id, alpha);
	}

	setIgnoreMouseEvents(ignore: boolean, options: { forward?: boolean } = {}): boolean {
		const forward = ignore && !!options.forward;
		if (forward && this.webviewId === undefined) return false;
		if (!ffi.windowEffects.ignore(this.id, ignore, forward, this.transparent && this.renderer === "cef")) return false;
		stopForwarding.get(this.id)?.();
		stopForwarding.delete(this.id);
		if (forward) {
			stopForwarding.set(this.id, forwardMouse(
				(out) => ffi.windowEffects.sample(this.id, out),
				(script) => this.webview?.executeJavascript(script),
			));
		}
		return true;
	}

	setSkipTaskbar(skip: boolean): boolean {
		return ffi.windowChrome.setWindowSkipTaskbar(this.id, skip);
	}

	setAlwaysOnTop(alwaysOnTop: boolean) {
		return ffi.request.setWindowAlwaysOnTop({ winId: this.id, alwaysOnTop });
	}

	isAlwaysOnTop(): boolean {
		return ffi.request.isWindowAlwaysOnTop({ winId: this.id });
	}
	
	setVisibleOnAllWorkspaces(visibleOnAllWorkspaces: boolean) {
		return ffi.request.setWindowVisibleOnAllWorkspaces({ winId: this.id, visibleOnAllWorkspaces });
	}
	
	isVisibleOnAllWorkspaces(): boolean {
		return ffi.request.isWindowVisibleOnAllWorkspaces({ winId: this.id });
	}

	setPosition(x: number, y: number) {
		this.frame.x = x;
		this.frame.y = y;
		return ffi.request.setWindowPosition({ winId: this.id, x, y });
	}

	center() {
		ffi.request.centerWindow({ winId: this.id });
		this.frame = ffi.request.getWindowFrame({ winId: this.id });
	}

	setWindowButtonPosition(x: number, y: number) {
		return ffi.request.setWindowButtonPosition({ winId: this.id, x, y });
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
		// Update internal state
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

	/**
	 * Set the page zoom level for the window's webview (WebKit only).
	 * @param zoomLevel - The zoom level (1.0 = 100%, 1.5 = 150%, etc.)
	 */
	setPageZoom(zoomLevel: number) {
		this.webview?.setPageZoom(zoomLevel);
	}

	/**
	 * Get the current page zoom level for the window's webview.
	 * @returns The current zoom level (1.0 = 100%)
	 */
	getPageZoom(): number {
		return this.webview?.getPageZoom() ?? 1.0;
	}

	// todo (yoav): move this to a class that also has off, append, prepend, etc.
	// name should only allow browserWindow events
	on(name: string, handler: (event: unknown) => void) {
		const specificName = `${name}-${this.id}`;
		electrobunEventEmitter.on(specificName, handler);
	}
}
