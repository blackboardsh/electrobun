/// <reference types="bun" preserve="true" />

import electobunEventEmmitter from "./events/eventEmitter";
import { WindowState } from "./core/WindowState";
export type { WindowMode, WindowPlacement } from "./core/WindowState";
import { BrowserWindow, type WindowOptionsType } from "./core/BrowserWindow";
import {
	BrowserView,
	type BrowserViewCreatedHandler,
	type BrowserViewFrame,
	type BrowserViewOptions,
} from "./core/BrowserView";
import { GpuWindow, type GpuWindowOptionsType } from "./core/GpuWindow";
import { WGPUView, type WGPUViewOptions } from "./core/WGPUView";
export type { TrayBoundsResult, TrayClick, TrayClickHandler, TrayMenuPosition, TrayMenuTrigger, TrayStatus } from "./proc/trayControls";
import { NativeImage } from "./core/NativeImage";
export type { NativeImageFormat, NativeImageInfo, NativeImageDecodeOptions } from "./core/NativeImage";
import { Tray, type TrayOptions } from "./core/Tray";
import * as ApplicationMenu from "./core/ApplicationMenu";
import * as ContextMenu from "./core/ContextMenu";
import * as Dock from "./core/Dock";
import type { DockMenuClickedEvent } from "./core/Dock";
import {
	Updater,
	type UpdateStatusType,
	type UpdateStatusEntry,
	type UpdateStatusDetails,
} from "./core/Updater";
import * as Utils from "./core/Utils";
import { Sidecar, SidecarError } from "./core/Sidecar";
export type { SidecarOptions, SidecarExit, SidecarStatus } from "./core/Sidecar";
export { encodeSidecarFrame, SidecarFrameDecoder, SidecarRPC, SidecarRPCError, type SidecarFrame } from "./core/SidecarProtocol";
import type {
	MessageBoxOptions,
	MessageBoxResponse,
	NotificationOptions,
} from "./core/Utils";
import {
	type RPCSchema,
	type RPCRequestOptions,
	type ElectrobunRPCSchema,
	createRPC,
	defineElectrobunRPC,
} from "../../shared/rpc.js";
import type ElectrobunEvent from "./events/event";
import * as PATHS from "./core/Paths";
import * as Socket from "./core/Socket";
import WGPU from "./webGPU";
import webgpu from "./webgpuAdapter";
import type { DesktopTest } from "./DesktopTest";
import type { ElectrobunConfig } from "../../config/ElectrobunConfig";
import type { WindowsWebView2Permission } from "../../config/windowsPermissions";
import { GlobalShortcut, Screen, Power, SystemAppearance, Secrets, Session, WGPUBridge } from "./proc/native";
import type {
	Display,
	Rectangle,
	Point,
	Cookie,
	CookieFilter,
	StorageType,
	MenuItemConfig,
	ApplicationMenuItemConfig,
} from "./proc/native";
import { BuildConfig, type BuildConfigType } from "./core/BuildConfig";
import { Insights, type InsightsConfig, type InsightsProperties } from "./core/Insights";
import { Installation } from "./core/Installation";
import { bridge, hasFFI, launchAPI } from "./proc/native";
import { isLaunchEvent, type InstanceOptions, type LaunchEvent, type SecondInstance } from "./proc/launch";
export type { WebviewDownloadEvent, WebviewDownloadHandler, DownloadStatus, DownloadSaveOptions } from "./proc/webviewDownloads";
export type { WebviewResourceRequest, WebviewResourceResponse, WebviewResources } from "./proc/webviewResources";
export type { WebviewPolicy, WebviewGrant, WebviewRequestContext, WebviewMethod } from "./proc/webviewPolicy";
export type {
	WebviewPageSettings, WebviewOutputCapabilities, WebviewPrintOptions, WebviewPrintResult,
	WebviewPDFOptions, WebviewPNGOptions, WebviewExportResult,
} from "./proc/webviewOutput";
export type { WebviewLifecycleEvent, WebviewLifecycleHandler, WebviewLifecycleState } from "./proc/webviewLifecycle";
export type { ClipboardContent, ClipboardFormat, ClipboardReadResult, ClipboardStatus } from "./proc/clipboard";
export type { NetworkRule, SessionNetworkOptions, NetworkStatus, NetworkSnapshotResult } from "./proc/sessionNetwork";
export type { SecretResult, SecretStatus } from "./proc/secrets";
export type { PowerEvent, PowerState, SleepInhibitorKind, SleepInhibitorResult } from "./proc/power";
export type { SystemAppearanceSnapshot } from "./proc/systemAppearance";
export { DesktopError, type WindowContentLimits } from "./proc/windowDisplay";
export type { FileDragAction, FileDragResult, FileDropEvent, FileDropStatus } from "./proc/fileDrag";
export type { SaveAsOptions, SaveAsResult } from "./proc/saveAs";
export type { LifecycleStatus, LoginItemResult, LoginItemState } from "./proc/lifecycle";
export { InstanceError, type InstanceOptions, type LaunchEvent, type SecondInstance } from "./proc/launch";

// Carrot boot state — populated from __bunnyCarrotBootstrap injected by Bunny Ears
let _carrotManifest: Record<string, unknown> | null = null;
let _carrotContext: { currentDir?: string; statePath?: string; logsPath?: string; authToken?: string | null; channel?: string } | null = null;

const _bootstrap = (globalThis as any).__bunnyCarrotBootstrap as { manifest?: any; context?: any } | undefined;
if (_bootstrap) {
	_carrotManifest = _bootstrap.manifest ?? null;
	_carrotContext = _bootstrap.context ?? null;
}

if (bridge) {
	bridge.on("init", (payload: any) => {
		if (payload?.manifest) _carrotManifest = payload.manifest;
		if (payload?.context) _carrotContext = payload.context;
	});

	// Forward host events to the local event emitter so ApplicationMenu.on(),
	// ContextMenu.on(), etc. work in carrot workers
	for (const eventName of ["application-menu-clicked", "context-menu-clicked"]) {
		bridge.on(eventName, (payload: unknown) => {
			electobunEventEmmitter.emitEvent({ type: eventName, data: payload } as any);
		});
	}

	// Update local auth token when the host notifies of a change (e.g., Farm login)
	bridge.on("auth-token-changed", (payload: unknown) => {
		const token = (payload as any)?.token;
		if (token && _carrotContext) {
			_carrotContext.authToken = token;
		}
	});

	// Clear local auth token on logout
	bridge.on("auth-token-cleared", () => {
		if (_carrotContext) {
			_carrotContext.authToken = null;
		}
	});
}

export const Carrots = {
	async invoke<T = unknown>(
		carrotId: string,
		method: string,
		params?: unknown,
		options?: { windowId?: string },
	): Promise<T> {
		if (!bridge) throw new Error("Carrots.invoke() is only available when running as a carrot inside Bunny Ears");
		return bridge.requestHost<T>("invoke-carrot", { carrotId, method, params, windowId: options?.windowId });
	},
	emit(carrotId: string, name: string, payload?: unknown) {
		if (!bridge) throw new Error("Carrots.emit() is only available when running as a carrot inside Bunny Ears");
		bridge.sendAction("emit-carrot-event", { carrotId, name, payload });
	},
	async list() {
		if (!bridge) throw new Error("Carrots.list() is only available when running as a carrot inside Bunny Ears");
		return bridge.requestHost<Array<{
			id: string; name: string; description: string; version: string;
			mode: string; status: string; devMode: boolean;
			remoteUIs?: Array<{ id: string; name: string; path: string }>;
			slateUIs?: Array<{ id: string; name: string; path: string }>;
			contributions?: {
				fileActivators?: Array<{
					baseName?: string;
					nodeType?: "file" | "dir" | "any";
					slate: {
						type: string;
						name?: string;
						icon?: string;
						config?: Record<string, unknown>;
					};
				}>;
			};
		}>>("list-carrots");
	},
	async start(carrotId: string) {
		if (!bridge) throw new Error("Carrots.start() is only available when running as a carrot inside Bunny Ears");
		return bridge.requestHost<{ ok: boolean }>("start-carrot", { id: carrotId });
	},
	async stop(carrotId: string) {
		if (!bridge) throw new Error("Carrots.stop() is only available when running as a carrot inside Bunny Ears");
		return bridge.requestHost<{ ok: boolean }>("stop-carrot", { id: carrotId });
	},
};

function onAppEvent(name: "launch", handler: (payload: LaunchEvent) => void): () => void;
function onAppEvent(name: "second-instance", handler: (payload: SecondInstance) => void): () => void;
function onAppEvent(name: "open-url", handler: (payload: { url: string }) => void): () => void;
function onAppEvent(name: string, handler: (payload: unknown) => void): () => void;
function onAppEvent(name: string, handler: (payload: any) => void) {
	if (bridge) return isLaunchEvent(name) ? () => {} : bridge.on(name, handler);
	const listener = (event: { data: unknown }) => handler(event.data);
	electobunEventEmmitter.on(name, listener);
	return () => { electobunEventEmmitter.off(name, listener); };
}

export const app = {
	/** Read this app profile's persisted install ID without enabling Insights or making a request.
	 * Suitable for a copy action in About, Help, or app settings. Returns null when
	 * the native core or local identity storage is unavailable.
	 */
	getInstallationId(): string | null {
		return Installation.getId();
	},
	on: onAppEvent,
	get launchEventsAvailable() { return launchAPI.available; },
	/** True for the primary, false after forwarding. Never exits automatically. */
	claimInstance(options: InstanceOptions): boolean { return launchAPI.claim(options); },
	releaseInstance(): void { launchAPI.release(); },
	getLoginItem: Utils.getLoginItem,
	setLoginItem: Utils.setLoginItem,
	relaunch: Utils.relaunch,
	quit() {
		Utils.quit();
	},
	get isPackaged() {
		return BuildConfig.getSync().isPackaged;
	},
	get isCarrotMode() {
		return !hasFFI;
	},
	get manifest() {
		return _carrotManifest;
	},
	get currentDir() {
		return _carrotContext?.currentDir ?? "";
	},
	get statePath() {
		return _carrotContext?.statePath ?? "";
	},
	get logsPath() {
		return _carrotContext?.logsPath ?? "";
	},
	get authToken() {
		return _carrotContext?.authToken ?? null;
	},
	async fetchAuthToken(): Promise<string | null> {
		if (!bridge) return null;
		const result = await bridge.requestHost<{ token: string | null }>("get-auth-token");
		if (result?.token && _carrotContext) {
			_carrotContext.authToken = result.token;
		}
		return result?.token ?? null;
	},
	async setAuthToken(token: string): Promise<void> {
		if (!bridge) return;
		await bridge.requestHost("set-auth-token", { token });
		if (_carrotContext) {
			_carrotContext.authToken = token;
		}
	},
	async setDeviceToken(token: string, tokenId?: string): Promise<void> {
		if (!bridge) return;
		await bridge.requestHost("set-device-token", { token, tokenId });
	},
	async getMachineInfo(): Promise<{ machineId: string; hostname: string; platform: string }> {
		if (!bridge) {
			return { machineId: "", hostname: "", platform: "" };
		}
		return bridge.requestHost<{ machineId: string; hostname: string; platform: string }>(
			"get-machine-info",
		);
	},
	async updateCarrots(): Promise<void> {
		if (!bridge) return;
		await bridge.requestHost("update-carrots");
	},
	async getWebBridgePort(): Promise<number | null> {
		if (!bridge) return null;
		const result = await bridge.requestHost<{ port: number | null }>("get-web-bridge-port");
		return typeof result?.port === "number" ? result.port : null;
	},
	get channel() {
		return _carrotContext?.channel ?? "";
	},
	openManager() {
		if (bridge) bridge.sendAction("open-manager");
	},
	openBunnyWindow(payload?: { screenX?: number; screenY?: number }) {
		if (bridge) bridge.sendAction("open-bunny-window", payload);
	},
	async getWindowFrame(windowId?: string) {
		if (!bridge) return null;
		return bridge.requestHost<{ x: number; y: number; width: number; height: number } | null>("window-get-frame", { windowId });
	},
};

// Named Exports
export {
	type RPCSchema,
	type RPCRequestOptions,
	type ElectrobunRPCSchema,
	type ElectrobunEvent,
	type DesktopTest,
	type ElectrobunConfig,
	type WindowsWebView2Permission,
	type BuildConfigType,
	type InsightsConfig,
	type InsightsProperties,
	type WindowOptionsType,
	type BrowserViewFrame,
	type BrowserViewOptions,
	type BrowserViewCreatedHandler,
	type GpuWindowOptionsType,
	type WGPUViewOptions,
	type TrayOptions,
	type MessageBoxOptions,
	type MessageBoxResponse,
	type NotificationOptions,
	type MenuItemConfig,
	type ApplicationMenuItemConfig,
	type DockMenuClickedEvent,
	type Display,
	type Rectangle,
	type Point,
	type Cookie,
	type CookieFilter,
	type StorageType,
	type UpdateStatusType,
	type UpdateStatusEntry,
	type UpdateStatusDetails,
	createRPC,
	defineElectrobunRPC,
	BrowserWindow,
	WindowState,
	BrowserView,
	GpuWindow,
	WGPUView,
	NativeImage,
	Tray,
	Updater,
	Insights,
	Utils,
	Sidecar,
	SidecarError,
	ApplicationMenu,
	ContextMenu,
	Dock,
	PATHS,
	Socket,
	WGPU,
	webgpu,
	GlobalShortcut,
	Screen,
	Power,
	SystemAppearance,
	Secrets,
	Session,
	WGPUBridge,

	BuildConfig,
};

// Default Export
const Electrobun = {
	app,
	BrowserWindow,
	WindowState,
	BrowserView,
	GpuWindow,
	WGPUView,
	NativeImage,
	Tray,
	Updater,
	Insights,
	Utils,
	Sidecar,
	SidecarError,
	ApplicationMenu,
	ContextMenu,
	Dock,
	GlobalShortcut,
	Screen,
	Power,
	SystemAppearance,
	Secrets,
	Session,
	WGPUBridge,

	BuildConfig,
	events: electobunEventEmmitter,
	PATHS,
	Socket,
	WGPU,
	webgpu,
};

// Electrobun
export default Electrobun;
