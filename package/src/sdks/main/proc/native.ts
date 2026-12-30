import { createWebviewResources } from "./webviewResources";
import { createDownloads } from "./webviewDownloads";
import { createWebviewPolicies } from "./webviewPolicy";
import { createFileDrag } from "./fileDrag";
import { supportsLifecycleWake, webviewLifecycleObserver, type WebviewLifecycleHandler } from "./webviewLifecycle";
import { createSessionNetwork } from "./sessionNetwork";
import { createSecrets } from "./secrets";
import { createSaveDialogs } from "./saveAs";
import { dirname, join } from "path";
import { watchHostMessages } from "./hostMessageWake";
import electrobunEventEmitter from "../events/eventEmitter";
import ElectrobunEvent from "../events/event";
import {
	BrowserView,
	emitWebviewTagBrowserViewCreated,
} from "../core/BrowserView";
import { WGPUView } from "../core/WGPUView";

import { createTrayControls } from "./trayControls";
import { createMenuActionScope, deserializeMenuAction } from "./menuActions";
import { createWebviewOutput } from "./webviewOutput";
import { createGlobalShortcuts } from "./globalShortcuts";

// todo: set up FFI, this is already in the webworker.

import {
	dlopen,
	suffix,
	JSCallback,
	CString,
	ptr,
	FFIType,
	type Pointer,
} from "bun:ffi";
import { parseWebviewEventBridgeMessage } from "./eventBridge";
import { CStringCallbackResult, ffiCStringToString, toCString } from "./ffiCString";
export { toCString } from "./ffiCString";
import type { NormalizedNotificationOptions } from "../core/notificationOptions";
import { rasterizeNativeText } from "./nativeTextBitmap";
import { initializeInsights } from "../core/Insights";
import { shutdownUpdater } from "./updaterNative";
import { forceExitWithSidecars } from "./sidecarExit";
import { readRpcTransport } from "../core/RpcTransportConfig";
import { check as checkDesktopStatus, DesktopError, bestDisplay, convertRect, createWindowControls, displayObserver, displaySnapshot } from "./windowDisplay";
import { createWebviewSetup } from "./webviewSetup";
import { createPointerLock } from "./pointerLock";
import { createClipboardWatch } from "./clipboardWatch";
import { createClipboard } from "./clipboard";
import { createPower } from "./power";
import { createSystemAppearance } from "./systemAppearance";
import { listWindowIds, readClipboardImage } from "./desktop";
import { watchLaunchEvents, claimInstance, releaseInstance, type InstanceOptions } from "./launch";
import { normalizeNavigationRules } from "./navigationRules";

function getElectrobunLibraryPathCandidates(fileName: string) {
	const candidates = new Set<string>();
	candidates.add(join(process.cwd(), fileName));
	if (process.argv0) {
		candidates.add(join(dirname(process.argv0), fileName));
	}
	return Array.from(candidates);
}

const loadedLibraryPaths = new Map<string, string>();

function tryDlopenCandidates<T extends Record<string, { args: FFIType[]; returns: FFIType }>>(
	fileName: string,
	symbols: T,
) {
	let lastError: unknown = null;
	for (const candidatePath of getElectrobunLibraryPathCandidates(fileName)) {
		try {
			const library = dlopen(candidatePath, symbols);
			loadedLibraryPaths.set(fileName, candidatePath);
			return library;
		} catch (error) {
			lastError = error;
		}
	}
	throw lastError ?? new Error(`Failed to load ${fileName}`);
}

function normalizeFFIPointer(
	value: Pointer | bigint | null | undefined,
): Pointer | null {
	if (value === null || value === undefined || value === 0 || value === 0n) {
		return null;
	}
	if (typeof value !== "bigint") return value;

	const numericPointer = Number(value);
	if (!Number.isSafeInteger(numericPointer)) {
		throw new RangeError("FFI pointer exceeds JavaScript's safe integer range");
	}
	return numericPointer as Pointer;
}

function getWindowPtr(winId: number) {
	return normalizeFFIPointer(core?.symbols.getWindowPointer(winId));
}

function getCoreLastError(): string | null {
	const error = core?.symbols.electrobun_core_last_error();
	if (!error) {
		return null;
	}

	const message = error.toString();
	return message.length > 0 ? message : null;
}

let configuredRpcTransport: ReturnType<typeof readRpcTransport> | undefined;

function ensureWebviewRuntimeConfigured() {
	if (configuredRpcTransport !== undefined) {
		return;
	}

	// Source-only tools can use Utils before the preload build runs. Keep
	// the path literal so app bundlers still include both generated scripts.
	const { preloadScript, preloadScriptSandboxed } = require("../../../preload/.generated/compiled") as {
		preloadScript: string;
		preloadScriptSandboxed: string;
	};
	const transport = readRpcTransport();
	if (!core?.symbols.setWebviewHostTransportEnabled(transport !== "native")) {
		throw new Error(getCoreLastError() || "Failed to select webview RPC transport");
	}
	const configured = core?.symbols.configureWebviewRuntime(
		0,
		toCString(preloadScript),
		toCString(preloadScriptSandboxed),
	);

	if (!configured) {
		throw getCoreLastError() || "Failed to configure webview runtime";
	}

	configuredRpcTransport = transport;
}

const coreFileName =
	process.platform === "win32" ? "ElectrobunCore.dll" : `libElectrobunCore.${suffix}`;
let coreLoadError: unknown = null;
const core = (() => {
	try {
		return tryDlopenCandidates(coreFileName, {
			electrobun_core_last_error: {
				args: [],
				returns: FFIType.cstring,
			},
			getWindowStyle: {
				args: [
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
				],
				returns: FFIType.u32,
			},
			createWindow: {
				args: [
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.u32,
					FFIType.cstring,
					FFIType.bool,
					FFIType.cstring,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
					FFIType.f64,
					FFIType.f64,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
				],
				returns: FFIType.u32,
			},
			getWindowPointer: {
				args: [FFIType.u32],
				returns: FFIType.ptr,
			},
			setWindowTitle: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			minimizeWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			restoreWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			isWindowMinimized: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			maximizeWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			unmaximizeWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			isWindowMaximized: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			showWindow: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			activateWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			hideWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			isWindowVisible: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			closeWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			requestWindowClose: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			setWindowFullScreen: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			isWindowFullScreen: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			setWindowAlwaysOnTop: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			isWindowAlwaysOnTop: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			setWindowVisibleOnAllWorkspaces: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			isWindowVisibleOnAllWorkspaces: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			setWindowPosition: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64],
				returns: FFIType.void,
			},
			centerWindow: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			setWindowButtonPosition: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64],
				returns: FFIType.void,
			},
			getWindowButtonPosition: {
				args: [FFIType.u32, FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			setWindowSize: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64],
				returns: FFIType.void,
			},
			setWindowFrame: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.f64],
				returns: FFIType.void,
			},
			getWindowFrame: {
				args: [FFIType.u32, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			getWindowContentSize: {
				args: [FFIType.u32, FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			getWindowContentOrigin: {
				args: [FFIType.u32, FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			setWebviewHostTransportEnabled: {
				args: [FFIType.bool],
				returns: FFIType.bool,
			},
			configureWebviewRuntime: {
				args: [
					FFIType.u32,
					FFIType.cstring,
					FFIType.cstring,
				],
				returns: FFIType.bool,
			},
			createWebview: {
				args: [
					FFIType.u32,
					FFIType.u32,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.bool,
					FFIType.cstring,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.function,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
				],
				returns: FFIType.u32,
			},
			setNextWebviewAllowedProtocols: {
				args: [FFIType.bool, FFIType.bool],
				returns: FFIType.void,
			},
			getWebviewPointer: {
				args: [FFIType.u32],
				returns: FFIType.ptr,
			},
			resizeWebview: {
				args: [
					FFIType.u32,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.cstring,
				],
				returns: FFIType.void,
			},
			loadURLInWebView: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			loadHTMLInWebView: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			updatePreloadScriptToWebView: {
				args: [FFIType.u32, FFIType.cstring, FFIType.cstring, FFIType.bool],
				returns: FFIType.void,
			},
			webviewCanGoBack: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			webviewCanGoForward: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			webviewGoBack: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewGoForward: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewReload: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewRemove: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			setWebviewHTMLContent: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			webviewSetTransparent: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			webviewSetPassthrough: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			webviewSetHidden: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			webviewSetSpellCheck: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.bool,
			},
			setWebviewNavigationRules: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			webviewFindInPage: {
				args: [FFIType.u32, FFIType.cstring, FFIType.bool, FFIType.bool],
				returns: FFIType.void,
			},
			webviewStopFind: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			evaluateJavaScriptWithNoCompletion: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			sendHostMessageToWebviewViaTransport: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.bool,
			},
			sendPreEncryptedHostMessageToWebviewViaTransport: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.bool,
			},
			popNextQueuedHostMessage: {
				args: [FFIType.ptr],
				returns: FFIType.ptr,
			},
			popQueuedHostMessageBatch: {
				args: [FFIType.u32, FFIType.ptr],
				returns: FFIType.ptr,
			},
			getHostMessageWakeupReadFD: {
				args: [],
				returns: FFIType.int,
			},
			duplicateHostMessageWakeupReadFD: {
				args: [],
				returns: FFIType.int,
			},
			freeCoreString: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			setRuntimeCallbacksAsync: {
				args: [FFIType.bool],
				returns: FFIType.void,
			},
			releaseRuntimeCallbackPayload: {
				args: [FFIType.ptr],
				returns: FFIType.bool,
			},
			clearWebviewHostTransport: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			dispatchHostWebviewEvent: {
				args: [FFIType.u32, FFIType.cstring, FFIType.cstring],
				returns: FFIType.bool,
			},
			sendInternalMessageToWebview: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.bool,
			},
			webviewOpenDevTools: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewCloseDevTools: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewToggleDevTools: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			webviewSetPageZoom: {
				args: [FFIType.u32, FFIType.f64],
				returns: FFIType.void,
			},
			webviewGetPageZoom: {
				args: [FFIType.u32],
				returns: FFIType.f64,
			},
			createWGPUView: {
				args: [
					FFIType.u32,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.bool,
					FFIType.bool,
					FFIType.bool,
				],
				returns: FFIType.u32,
			},
			getWGPUViewPointer: {
				args: [FFIType.u32],
				returns: FFIType.ptr,
			},
			setWGPUViewFrame: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.f64],
				returns: FFIType.void,
			},
			resizeWGPUView: {
				args: [FFIType.u32, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.cstring],
				returns: FFIType.void,
			},
			setWGPUViewTransparent: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			setWGPUViewPassthrough: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			setWGPUViewHidden: {
				args: [FFIType.u32, FFIType.bool],
				returns: FFIType.void,
			},
			removeWGPUView: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			getWGPUViewNativeHandle: {
				args: [FFIType.u32],
				returns: FFIType.ptr,
			},
			runWGPUViewTest: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			wgpuReleaseSurfaceForView: {
				args: [FFIType.ptr],
				returns: FFIType.bool,
			},
			createTray: {
				args: [
					FFIType.cstring,
					FFIType.cstring,
					FFIType.bool,
					FFIType.u32,
					FFIType.u32,
					FFIType.function,
				],
				returns: FFIType.u32,
			},
			showTray: {
				args: [FFIType.u32],
				returns: FFIType.bool,
			},
			hideTray: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			setTrayTitle: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			setTrayImage: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			setTrayMenu: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			removeTray: {
				args: [FFIType.u32],
				returns: FFIType.void,
			},
			getTrayBounds: {
				args: [FFIType.u32],
				returns: FFIType.cstring,
			},
			setApplicationMenu: {
				args: [FFIType.cstring, FFIType.function],
				returns: FFIType.void,
			},
			showContextMenu: {
				args: [FFIType.cstring, FFIType.function],
				returns: FFIType.void,
			},
			moveToTrash: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			showItemInFolder: {
				args: [FFIType.cstring],
				returns: FFIType.void,
			},
			openExternal: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			openPath: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			showNotificationWithOptions: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			setNotificationHandler: {
				args: [FFIType.function],
				returns: FFIType.bool,
			},
			showNotification: {
				args: [
					FFIType.cstring,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.bool,
				],
				returns: FFIType.void,
			},
			setGlobalShortcutCallback: {
				args: [FFIType.function],
				returns: FFIType.void,
			},
			getAllDisplays: {
				args: [],
				returns: FFIType.cstring,
			},
			getPrimaryDisplay: {
				args: [],
				returns: FFIType.cstring,
			},
			getCursorScreenPoint: {
				args: [],
				returns: FFIType.cstring,
			},
			captureScreenRegion: {
				args: [
					FFIType.f64,
					FFIType.f64,
					FFIType.u32,
					FFIType.u32,
					FFIType.ptr,
					FFIType.u64,
				],
				returns: FFIType.bool,
			},
			getMouseButtons: {
				args: [],
				returns: FFIType.u64,
			},
			openFileDialog: {
				args: [
					FFIType.cstring,
					FFIType.cstring,
					FFIType.int,
					FFIType.int,
					FFIType.int,
				],
				returns: FFIType.cstring,
			},
			showMessageBox: {
				args: [
					FFIType.cstring,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.cstring,
					FFIType.int,
					FFIType.int,
				],
				returns: FFIType.int,
			},
			clipboardReadText: {
				args: [],
				returns: FFIType.cstring,
			},
			clipboardWriteText: {
				args: [FFIType.cstring],
				returns: FFIType.void,
			},
			clipboardWriteImage: {
				args: [FFIType.ptr, FFIType.u64],
				returns: FFIType.void,
			},
			clipboardClear: {
				args: [],
				returns: FFIType.void,
			},
			clipboardAvailableFormats: {
				args: [],
				returns: FFIType.cstring,
			},
			setDockMenu: {
				args: [FFIType.cstring, FFIType.function],
				returns: FFIType.bool,
			},
			setDockBadge: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			setDockProgress: {
				args: [FFIType.f64],
				returns: FFIType.bool,
			},
			setDockIconVisible: {
				args: [FFIType.bool],
				returns: FFIType.void,
			},
			isDockIconVisible: {
				args: [],
				returns: FFIType.bool,
			},
			setExitOnLastWindowClosed: {
				args: [FFIType.bool],
				returns: FFIType.void,
			},
			setQuitRequestedHandler: {
				args: [FFIType.function],
				returns: FFIType.void,
			},
			quitGracefully: {
				args: [FFIType.i32, FFIType.i32],
				returns: FFIType.void,
			},
		});
	} catch (err) {
		coreLoadError = err;
		return null;
	}
})();

let nativeWrapperLoadError: unknown = null;
const sessionDescriptors = {
	sessionGetCookies: {
		args: [FFIType.cstring, FFIType.cstring],
		returns: FFIType.cstring,
	},
	sessionSetCookie: {
		args: [FFIType.cstring, FFIType.cstring],
		returns: FFIType.bool,
	},
	sessionRemoveCookie: {
		args: [FFIType.cstring, FFIType.cstring, FFIType.cstring],
		returns: FFIType.bool,
	},
	sessionClearCookies: {
		args: [FFIType.cstring],
		returns: FFIType.void,
	},
	sessionClearStorageData: {
		args: [FFIType.cstring, FFIType.cstring],
		returns: FFIType.void,
	},
} satisfies Record<string, { args: FFIType[]; returns: FFIType }>;

export const native = (() => {
	try {
		const nativeWrapperFileName = `libNativeWrapper.${suffix}`;
		return tryDlopenCandidates(nativeWrapperFileName, {
			// webview
			initWebview: {
				args: [
					FFIType.u32, // webviewId
					FFIType.ptr, // windowPtr
					FFIType.cstring, // renderer
					FFIType.cstring, // url
					FFIType.f64,
					FFIType.f64, // x, y
					FFIType.f64,
					FFIType.f64, // width, height
					FFIType.bool, // autoResize
					FFIType.cstring, // partition
					FFIType.function, // decideNavigation: *const fn (u32, [*:0]const u8) callconv(.C) bool,
					FFIType.function, // webviewEventHandler: *const fn (u32, [*:0]const u8, [*:0]const u8) callconv(.C) void,
					FFIType.function, // eventBridgeHandler: *const fn (u32, [*:0]const u8) callconv(.C) void (events only, always active)
					FFIType.function, // hostBridgePostmessageHandler: *const fn (u32, [*:0]const u8) callconv(.C) void (user RPC, disabled in sandbox)
					FFIType.function, // internalBridgeHandler: *const fn (u32, [*:0]const u8) callconv(.C) void (internal RPC, disabled in sandbox)
					FFIType.cstring, // electrobunPreloadScript
					FFIType.cstring, // customPreloadScript
					FFIType.cstring, // viewsRoot
					FFIType.bool, // transparent
					FFIType.bool, // sandbox - when true, hostBridge and internalBridge are not set up
				],
				returns: FFIType.ptr,
			},
			initWGPUView: {
				args: [
					FFIType.u32, // viewId
					FFIType.ptr, // windowPtr
					FFIType.f64,
					FFIType.f64, // x, y
					FFIType.f64,
					FFIType.f64, // width, height
					FFIType.bool, // autoResize
					FFIType.bool, // startTransparent
					FFIType.bool, // startPassthrough
				],
				returns: FFIType.ptr,
			},
			// Pre-set flags for the next initWebview call (workaround for FFI param count limits)
			setNextWebviewFlags: {
				args: [
					FFIType.bool, // startTransparent
					FFIType.bool, // startPassthrough
				],
				returns: FFIType.void,
			},

			// webviewtag
			webviewCanGoBack: {
				args: [FFIType.ptr],
				returns: FFIType.bool,
			},

			webviewCanGoForward: {
				args: [FFIType.ptr],
				returns: FFIType.bool,
			},
			// Note: callAsyncJavaScript not implemented - CEF doesn't support this directly.
			// Users can use RPC for JavaScript execution.
			resizeWebview: {
				args: [
					FFIType.ptr, // webview handle
					FFIType.f64, // x
					FFIType.f64, // y
					FFIType.f64, // width
					FFIType.f64, // height
					FFIType.cstring, // maskJson
				],
				returns: FFIType.void,
			},

			// These capabilities currently have implementations only in the macOS
			// wrapper. bun:ffi resolves every descriptor eagerly, so including one
			// unavailable symbol would reject the entire native wrapper on Linux and
			// Windows.
			...(process.platform === "darwin"
				? {
					wgpuViewSetAlphaBlending: {
						args: [FFIType.ptr, FFIType.bool],
						returns: FFIType.void,
					},
					setWGPUPointerHandler: {
						args: [FFIType.ptr],
						returns: FFIType.void,
					},
					setWGPUKeyHandler: {
						args: [FFIType.ptr],
						returns: FFIType.void,
					},
					uiMeasureText: {
						args: [
							FFIType.cstring,
							FFIType.cstring,
							FFIType.f64,
							FFIType.ptr,
							FFIType.ptr,
							FFIType.ptr,
						],
						returns: FFIType.void,
					},
					uiRasterizeText: {
						args: [
							FFIType.cstring,
							FFIType.cstring,
							FFIType.f64,
							FFIType.f64,
							FFIType.ptr,
							FFIType.ptr,
						],
						returns: FFIType.ptr,
					},
					uiFreeTextBitmap: {
						args: [FFIType.ptr],
						returns: FFIType.void,
					},
				}
				: {}),
			...(process.platform === "win32"
				? {
					setWindowTextHandler: {
						args: [FFIType.ptr],
						returns: FFIType.void,
					},
				}
				: {}),

			loadURLInWebView: {
				args: [FFIType.ptr, FFIType.cstring],
				returns: FFIType.void,
			},
			loadHTMLInWebView: {
				args: [FFIType.ptr, FFIType.cstring],
				returns: FFIType.void,
			},

			updatePreloadScriptToWebView: {
				args: [
					FFIType.ptr, // webview handle
					FFIType.cstring, // script identifier
					FFIType.cstring, // script
					FFIType.bool, // allframes
				],
				returns: FFIType.void,
			},
			webviewGoBack: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewGoForward: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewReload: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewRemove: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			setWebviewHTMLContent: {
				args: [FFIType.u32, FFIType.cstring],
				returns: FFIType.void,
			},
			startWindowMove: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			stopWindowMove: {
				args: [],
				returns: FFIType.void,
			},
			webviewSetTransparent: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			webviewSetPassthrough: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			webviewSetHidden: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			setWebviewNavigationRules: {
				args: [FFIType.ptr, FFIType.cstring],
				returns: FFIType.void,
			},
			webviewFindInPage: {
				args: [FFIType.ptr, FFIType.cstring, FFIType.bool, FFIType.bool],
				returns: FFIType.void,
			},
			webviewStopFind: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			evaluateJavaScriptWithNoCompletion: {
				args: [FFIType.ptr, FFIType.cstring],
				returns: FFIType.void,
			},
			webviewOpenDevTools: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewCloseDevTools: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewToggleDevTools: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			webviewSetPageZoom: {
				args: [FFIType.ptr, FFIType.f64],
				returns: FFIType.void,
			},
			webviewGetPageZoom: {
				args: [FFIType.ptr],
				returns: FFIType.f64,
			},
			wgpuViewSetFrame: {
				args: [
					FFIType.ptr,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
					FFIType.f64,
				],
				returns: FFIType.void,
			},
			wgpuViewSetTransparent: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			wgpuViewSetPassthrough: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			wgpuViewSetHidden: {
				args: [FFIType.ptr, FFIType.bool],
				returns: FFIType.void,
			},
			wgpuViewRemove: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuViewGetNativeHandle: {
				args: [FFIType.ptr],
				returns: FFIType.ptr,
			},
			wgpuInstanceCreateSurfaceMainThread: {
				args: [FFIType.ptr, FFIType.ptr],
				returns: FFIType.ptr,
			},
			wgpuSurfaceConfigureMainThread: {
				args: [FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuSurfaceCapabilitiesFreeMembersShim: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuSurfaceGetCurrentTextureMainThread: {
				args: [FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuSurfacePresentMainThread: {
				args: [FFIType.ptr],
				returns: FFIType.i32,
			},
			wgpuQueueOnSubmittedWorkDoneShim: {
				args: [FFIType.ptr, FFIType.ptr],
				returns: FFIType.u64,
			},
			wgpuBufferMapAsyncShim: {
				args: [FFIType.ptr, FFIType.u64, FFIType.u64, FFIType.u64, FFIType.ptr],
				returns: FFIType.u64,
			},
			wgpuInstanceWaitAnyShim: {
				args: [FFIType.ptr, FFIType.u64, FFIType.u64],
				returns: FFIType.i32,
			},
			wgpuBufferReadSyncShim: {
				args: [FFIType.ptr, FFIType.ptr, FFIType.u64, FFIType.u64, FFIType.u64, FFIType.ptr],
				returns: FFIType.ptr,
			},
			wgpuBufferReadSyncIntoShim: {
				args: [FFIType.ptr, FFIType.ptr, FFIType.u64, FFIType.u64, FFIType.u64, FFIType.ptr],
				returns: FFIType.i32,
			},
			wgpuBufferReadbackBeginShim: {
				args: [FFIType.ptr, FFIType.u64, FFIType.u64, FFIType.ptr],
				returns: FFIType.ptr,
			},
			wgpuBufferReadbackStatusShim: {
				args: [FFIType.ptr],
				returns: FFIType.i32,
			},
			wgpuBufferReadbackFreeShim: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuRunGPUTest: {
				args: [FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuCreateAdapterDeviceMainThread: {
				args: [FFIType.ptr, FFIType.ptr, FFIType.ptr],
				returns: FFIType.void,
			},
			wgpuCreateSurfaceForView: {
				args: [FFIType.ptr, FFIType.ptr],
				returns: FFIType.ptr,
			},
			// Global keyboard shortcuts
			setGlobalShortcutCallback: {
				args: [FFIType.function],
				returns: FFIType.void,
			},
			registerGlobalShortcut: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			unregisterGlobalShortcut: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},
			unregisterAllGlobalShortcuts: {
				args: [],
				returns: FFIType.void,
			},
			isGlobalShortcutRegistered: {
				args: [FFIType.cstring],
				returns: FFIType.bool,
			},

			...sessionDescriptors,

			setAppReopenHandler: {
				args: [FFIType.function],
				returns: FFIType.void,
			},

			// JSCallback utils for native code to use
			setJSUtils: {
				args: [
					FFIType.function, // get Mimetype from url/filename
					FFIType.function, // get html property from webview
				],
				returns: FFIType.void,
			},
			setWindowIcon: {
				args: [
					FFIType.ptr, // window pointer
					FFIType.cstring, // icon path
				],
				returns: FFIType.void,
			},
			killApp: {
				args: [],
				returns: FFIType.void,
			},
			stopEventLoop: {
				args: [],
				returns: FFIType.void,
			},
			waitForShutdownComplete: {
				args: [FFIType.i32],
				returns: FFIType.void,
			},
			forceExit: {
				args: [FFIType.i32],
				returns: FFIType.void,
			},
			setQuitRequestedHandler: {
				args: [FFIType.function],
				returns: FFIType.void,
			},
			testFFI2: {
				args: [FFIType.function],
				returns: FFIType.void,
			},
			// FFIFn: {
			//   args: [],
			//   returns: FFIType.void
			// },
		});
	} catch (err) {
		nativeWrapperLoadError = err;
		// FFI not available — running as a carrot inside Bunny Ears or in a build-only context.
		return null;
	}
})();

// Resolve additions lazily and independently. A missing symbol must never
// disable the main library or select a different Core or wrapper on disk.
function optionalSymbols<T extends Record<string, { args: FFIType[]; returns: FFIType }>>(
	fileName: string,
	symbols: T,
) {
	const open = (path: string) => dlopen(path, symbols);
	let library: ReturnType<typeof open> | null | undefined;
	return () => {
		if (library === undefined) {
			const path = loadedLibraryPaths.get(fileName);
			try {
				library = path ? open(path) : null;
			} catch {
				library = null;
			}
		}
		return library?.symbols;
	};
}

const paintedShow = optionalSymbols(`libNativeWrapper.${suffix}`, {
	showWindowWhenPainted: { args: [FFIType.u32, FFIType.u32], returns: FFIType.bool },
});

const appKitControls = optionalSymbols(`libNativeWrapper.${suffix}`, {
	setAppAppearance: { args: [FFIType.u32], returns: FFIType.bool },
	requestDockAttention: { args: [FFIType.bool], returns: FFIType.i64 },
	cancelDockAttention: { args: [FFIType.i64], returns: FFIType.bool },
});

const notificationActions = optionalSymbols(`libNativeWrapper.${suffix}`, {
	supportsNotificationActions: { args: [], returns: FFIType.bool },
});

const imageSymbols = optionalSymbols(coreFileName, {
	electrobunImageCreate: {
		args: [FFIType.ptr, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
	electrobunImageInfo: { args: [FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunImageTransform: {
		args: [FFIType.u32, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunImageCopy: {
		args: [FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
	electrobunImageRelease: { args: [FFIType.u32], returns: FFIType.u32 },
});
const activationSymbols = optionalSymbols(coreFileName, {
	presentWindowWithToken: { args: [FFIType.u32, FFIType.cstring], returns: FFIType.bool },
});
const imageSink = optionalSymbols(coreFileName, {
	electrobunImageCopyTo: {
		args: [FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr, FFIType.ptr], returns: FFIType.u32,
	},
});
const imageDecoder = optionalSymbols(coreFileName, {
	electrobunImageDecode: {
		args: [FFIType.ptr, FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});
const nativeTrayImage = optionalSymbols(coreFileName, {
	electrobunSetTrayNativeImage: { args: [FFIType.u32, FFIType.u32], returns: FFIType.u32 },
});
const nativeClipboardImage = optionalSymbols(coreFileName, {
	electrobunWriteClipboardImage: { args: [FFIType.u32], returns: FFIType.u32 },
});
const clipboardObserver = optionalSymbols(`libNativeWrapper.${suffix}`, {
	electrobunWatchClipboard: { args: [FFIType.ptr], returns: FFIType.bool },
});
const clipboardWatch = createClipboardWatch(snapshot =>
	trusted && !!clipboardObserver()?.electrobunWatchClipboard(snapshot));

const clipboardSymbols = optionalSymbols(coreFileName, {
	electrobunWriteClipboard: {
		args: [FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.u32, FFIType.ptr, FFIType.u32], returns: FFIType.u32,
	},
	electrobunReadClipboard: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});
const clipboardImageSymbols = {
	clipboardReadImage: { args: [FFIType.ptr], returns: FFIType.ptr },
	clipboardFreeImage: { args: [FFIType.ptr], returns: FFIType.void },
} satisfies Record<string, { args: FFIType[]; returns: FFIType }>;
const coreImage = optionalSymbols(coreFileName, clipboardImageSymbols);
// Older Core builds did not forward the release operation. Bind both symbols
// from one library to avoid mixing allocators across wrappers (Windows CRT).
const wrapperImage = optionalSymbols(`libNativeWrapper.${suffix}`, clipboardImageSymbols);
const windowIds = optionalSymbols(coreFileName, {
	electrobunListWindowIds: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
});
const menuBarOps = optionalSymbols(`libNativeWrapper.${suffix}`, {
	setApplicationMenuAutoHide: { args: [FFIType.bool], returns: FFIType.void },
});
const pointerOps = optionalSymbols(`libNativeWrapper.${suffix}`, {
	electrobunPointerLock: { args: [FFIType.ptr, FFIType.u32, FFIType.u32, FFIType.ptr], returns: FFIType.bool },
});
const pointerLock = createPointerLock((id, operation, delta) => {
	const handle = trusted && getWindowPtr(id);
	return !!handle && !!pointerOps()?.electrobunPointerLock(handle, id, operation, delta);
});

const effectOps = optionalSymbols(`libNativeWrapper.${suffix}`, {
	setWindowOpacity: { args: [FFIType.ptr, FFIType.u32, FFIType.f64], returns: FFIType.bool },
	setWindowIgnoreMouse: { args: [FFIType.ptr, FFIType.u32, FFIType.bool, FFIType.bool, FFIType.bool], returns: FFIType.bool },
	sampleWindowMouse: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.bool },
	setWindowMaterial: { args: [FFIType.ptr, FFIType.u32, FFIType.u32], returns: FFIType.bool },
});
const taskbarOps = optionalSymbols(`libNativeWrapper.${suffix}`, {
	setWindowSkipTaskbar: { args: [FFIType.ptr, FFIType.u32, FFIType.bool], returns: FFIType.bool },
});
const captionOps = optionalSymbols(`libNativeWrapper.${suffix}`, {
	getWindowCaptionBounds: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.bool },
});
const windowOps = optionalSymbols(coreFileName, {
	electrobunSetWindowContentLimits: { args: [FFIType.u32, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.f64], returns: FFIType.u32 },
	electrobunSetWindowResizable: { args: [FFIType.u32, FFIType.bool], returns: FFIType.u32 },
	electrobunSetWindowParent: { args: [FFIType.u32, FFIType.u32, FFIType.bool], returns: FFIType.u32 },
});
const displayCopy = optionalSymbols(coreFileName, {
	electrobunCopyDisplayJSON: { args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
});
const displayChange = optionalSymbols(coreFileName, {
	electrobunSetDisplayChangeHandler: { args: [FFIType.ptr], returns: FFIType.u32 },
});
const powerSnapshot = optionalSymbols(coreFileName, {
	electrobunGetPowerState: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
});
const powerEvents = optionalSymbols(coreFileName, {
	electrobunSetPowerEventHandler: { args: [FFIType.ptr], returns: FFIType.u32 },
});
// Never allow acquisition without both per-token release and owner cleanup.
const sleepInhibitors = optionalSymbols(coreFileName, {
	electrobunAcquireSleepInhibitor: { args: [FFIType.u32, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunReleaseSleepInhibitor: { args: [FFIType.u64], returns: FFIType.u32 },
	electrobunReleaseAllSleepInhibitors: { args: [], returns: FFIType.u32 },
});
const appearanceSymbols = optionalSymbols(coreFileName, {
	electrobunGetSystemAppearance: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunSetSystemAppearanceChangeHandler: { args: [FFIType.ptr], returns: FFIType.u32 },
});
const displayGeometry = optionalSymbols(coreFileName, {
	electrobunBestDisplay: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunLogicalToPhysical: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunPhysicalToLogical: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
});
const nativePopups = optionalSymbols(`libNativeWrapper.${suffix}`, {
	webviewSetNativePopupURL: { args: [FFIType.u32, FFIType.cstring], returns: FFIType.bool },
});
const isolatedPreloads = optionalSymbols(`libNativeWrapper.${suffix}`, {
	webviewInstallIsolatedPreload: { args: [FFIType.u32, FFIType.cstring], returns: FFIType.bool },
});
const webview2Settings = optionalSymbols(`libNativeWrapper.${suffix}`, {
	webview2SetStatusBar: { args: [FFIType.u32, FFIType.bool], returns: FFIType.bool },
});
const viewTransfer = optionalSymbols(coreFileName, {
	electrobunMoveView: { args: [FFIType.bool, FFIType.u32, FFIType.u32, FFIType.u32], returns: FFIType.u32 },
});
const viewFocus = optionalSymbols(coreFileName, {
	webviewFocus: { args: [FFIType.u32], returns: FFIType.void },
});

// Load this newer macOS capability independently so an older native wrapper
// can continue using the legacy drag path without disabling the rest of FFI.
// Use the exact wrapper already loaded above, never a different candidate.
const darwinWindowMoveNative = (() => {
	const nativeWrapperLoadedPath = loadedLibraryPaths.get(`libNativeWrapper.${suffix}`);
	if (process.platform !== "darwin" || !nativeWrapperLoadedPath) return null;
	try {
		return dlopen(nativeWrapperLoadedPath, {
			startWindowMoveWithEvent: {
				args: [FFIType.ptr, FFIType.f64, FFIType.u32],
				returns: FFIType.void,
			},
		});
	} catch {
		return null;
	}
})();

export const hasFFI = native !== null && core !== null;

// Defer until the module graph is initialized. Insights performs HTTP on its
// native worker and is independent from update checks and window creation.
if (hasFFI) queueMicrotask(() => { initializeInsights(); });

// PostMessage bridge for carrot workers (inter-carrot communication, host events).
// Created when __bunnyCarrotBootstrap exists, regardless of FFI availability.
class PostMessageBridge {
	private requestId = 0;
	private pendingRequests = new Map<number, {
		resolve: (value: unknown) => void;
		reject: (error: Error) => void;
	}>();
	private eventHandlers = new Map<string, Set<(payload: unknown) => void>>();

	constructor() {
		if (typeof self !== "undefined" && typeof self.addEventListener === "function") {
			self.addEventListener("message", (event: MessageEvent) => {
				this.handleMessage(event.data);
			});
		}
	}

	sendAction(action: string, payload?: unknown) {
		self.postMessage({ type: "action", action, payload });
	}

	requestHost<T = unknown>(method: string, params?: unknown): Promise<T> {
		const id = ++this.requestId;
		self.postMessage({ type: "host-request", requestId: id, method, params });
		return new Promise<T>((resolve, reject) => {
			this.pendingRequests.set(id, {
				resolve: (v) => resolve(v as T),
				reject,
			});
		});
	}

	on(name: string, handler: (payload: unknown) => void) {
		const handlers = this.eventHandlers.get(name) ?? new Set();
		handlers.add(handler);
		this.eventHandlers.set(name, handlers);
		return () => {
			handlers.delete(handler);
			if (handlers.size === 0) this.eventHandlers.delete(name);
		};
	}

	emit(name: string, payload: unknown) {
		this.eventHandlers.get(name)?.forEach((h) => {
			try { h(payload); } catch (e) { console.error(`[bridge] event handler failed: ${name}`, e); }
		});
	}

	private handleMessage(message: any) {
		if (!message || typeof message !== "object" || !("type" in message)) return;

		if (message.type === "host-response") {
			const pending = this.pendingRequests.get(message.requestId);
			if (!pending) return;
			this.pendingRequests.delete(message.requestId);
			if (message.success) {
				pending.resolve(message.payload);
			} else {
				pending.reject(new Error(message.error || "Host request failed"));
			}
		} else if (message.type === "event") {
			this.emit(message.name, message.payload);
		} else if (message.type === "init") {
			this.emit("init", message);
		}
	}
}

const isCarrotWorker = !!(globalThis as any).__bunnyCarrotBootstrap;

// Optional privileged APIs must use the exact Core already loaded by this
// process. Never route process control through ffi.request or the host bridge.
export function trustedCorePath(): string | undefined {
	return hasFFI && !isCarrotWorker ? loadedLibraryPaths.get(coreFileName) : undefined;
}

export const bridge: PostMessageBridge | null = isCarrotWorker ? new PostMessageBridge() : null;

// Proxy wrapper: routes ffi.request calls through FFI when available,
// or through the postMessage bridge when running as a carrot without FFI.
function createFfiRequestProxy(ffiRequest: Record<string, Function>): Record<string, Function> {
	if (hasFFI) return ffiRequest;

	return new Proxy(ffiRequest, {
		get(target, method: string) {
			if (typeof method !== "string") return target[method];
			return (params?: unknown) => {
				if (!bridge) {
					const loadFailures = [
						["ElectrobunCore", coreLoadError],
						["NativeWrapper", nativeWrapperLoadError],
					]
						.filter((entry) => entry[1] !== null)
						.map(([library, error]) =>
							`${library}: ${error instanceof Error ? error.message : String(error)}`,
						);
					const loadFailureDetail =
						loadFailures.length > 0 ? ` (${loadFailures.join("; ")})` : "";
					throw new Error(
						`Electrobun FFI is unavailable and no host bridge exists for request ${method}${loadFailureDetail}`,
					);
				}
				return bridge.requestHost(method, params);
			};
		},
	});
}

// const _callbacks: unknown[] = [];

// NOTE: Bun seems to hit limits on args or arg types. eg: trying to send 12 bools results
// in only about 8 going through then params after that. I think it may be similar to
// a zig bug I ran into last year. So check number of args in a signature when alignment issues occur.

// Non-null accessor for use inside _ffiImpl — these methods are only called when hasFFI is true.
const core_ = core!;
const native_ = native!;

type DarwinNativeWrapperSymbols = {
	wgpuViewSetAlphaBlending: (view: Pointer, enabled: boolean) => void;
	setWGPUPointerHandler: (handler: Pointer | null) => void;
	setWGPUKeyHandler: (handler: Pointer | null) => void;
	uiMeasureText: (
		text: ReturnType<typeof toCString>,
		fontName: ReturnType<typeof toCString>,
		size: number,
		width: Pointer,
		height: Pointer,
		ascent: Pointer,
	) => void;
	uiRasterizeText: (
		text: Pointer,
		fontName: Pointer,
		size: number,
		scale: number,
		width: Pointer,
		height: Pointer,
	) => Pointer | null;
	uiFreeTextBitmap: (pixels: Pointer) => void;
};

type WindowsNativeWrapperSymbols = {
	setWindowTextHandler: (handler: Pointer | null) => void;
};

// Conditional descriptor spreads become optional zero-argument functions in
// Bun's mapped FFI types. Restore the callable shape while keeping absence
// explicit on platforms that do not register these symbols.
function getDarwinNativeWrapperSymbols(): Partial<DarwinNativeWrapperSymbols> {
	return native_.symbols as unknown as Partial<DarwinNativeWrapperSymbols>;
}

function getWindowsNativeWrapperSymbols(): Partial<WindowsNativeWrapperSymbols> {
	return native_.symbols as unknown as Partial<WindowsNativeWrapperSymbols>;
}

core?.symbols.setRuntimeCallbacksAsync(true);

type QueuedHostMessageBatchEntry = {
	webviewId: number;
	message: string;
};

const HOST_MESSAGE_BATCH_SIZE = 256;
const HOST_MESSAGE_BATCHES_PER_TURN = 4;
const HOST_MESSAGE_BATCH_ERROR_LENGTH = 0xffff_ffff;
const queuedHostMessageBatchLengthBuf = new Uint32Array(1);

const readOwnedRuntimeCallbackPayload = (messagePointer: Pointer): string => {
	try {
		return new CString(messagePointer).toString();
	} finally {
		core_.symbols.releaseRuntimeCallbackPayload(messagePointer);
	}
};

let hostMessagesStopped = false;
let scheduledHostMessageDrain: ReturnType<typeof setTimeout> | undefined;

const scheduleHostMessageDrain = (delay: number) => {
	if (hostMessagesStopped || scheduledHostMessageDrain !== undefined) {
		return;
	}

	scheduledHostMessageDrain = setTimeout(() => {
		scheduledHostMessageDrain = undefined;
		drainQueuedHostMessages();
	}, delay);
};

const drainQueuedHostMessages = () => {
	if (!core || hostMessagesStopped) {
		return;
	}

	for (let batchIndex = 0; batchIndex < HOST_MESSAGE_BATCHES_PER_TURN; batchIndex++) {
		// One bounded crossing avoids paying FFI and CString costs per packet.
		const messagePtr = core_.symbols.popQueuedHostMessageBatch(
			HOST_MESSAGE_BATCH_SIZE,
			ptr(queuedHostMessageBatchLengthBuf),
		) as Pointer | null;

		if (!messagePtr) {
			// Empty queues are the normal polling case. Only cross the FFI CString
			// boundary for the explicit error sentinel returned by the core.
			if (queuedHostMessageBatchLengthBuf[0] === HOST_MESSAGE_BATCH_ERROR_LENGTH) {
				console.error(
					"failed to pop queued host message batch:",
					getCoreLastError() ?? "unknown core error",
				);
				scheduleHostMessageDrain(16);
			}
			return;
		}

		try {
			const entries = JSON.parse(
				new CString(
					messagePtr,
					0,
					queuedHostMessageBatchLengthBuf[0],
				).toString(),
			) as QueuedHostMessageBatchEntry[];
			for (const { webviewId, message } of entries) {
				try {
					const webview = BrowserView.ensureWrapped(webviewId);
					if (!webview) {
						continue;
					}

					webview.rpcHandler?.(JSON.parse(message));
				} catch (err) {
					console.error("error draining queued host message:", {
						webviewId,
						messagePreview: message.slice(0, 500),
						error:
							err instanceof Error
								? { name: err.name, message: err.message, stack: err.stack }
								: err,
					});
				}
			}
		} catch (err) {
			console.error("error decoding queued host message batch:", {
				error:
					err instanceof Error
						? { name: err.name, message: err.message, stack: err.stack }
						: err,
			});
		} finally {
			core_.symbols.freeCoreString(messagePtr);
		}
	}

	// Yield after bounded work. The Unix wakeup remains signaled until the queue
	// is empty, so a continuation is required rather than waiting for a new edge.
	scheduleHostMessageDrain(0);
};

const hostWakeSymbols = optionalSymbols(coreFileName, {
	setHostMessageWakeHandler: { args: [FFIType.ptr, FFIType.bool], returns: FFIType.u32 },
});

// Keep the callback rooted through worker teardown. A native invocation
// queued before unregistering can still reach the stopped observer.
let hostWake: JSCallback | undefined;
let stopHostObserver: (() => void) | undefined;
function attachHostWake(wake: () => void) {
	const api = hasFFI && !isCarrotWorker ? hostWakeSymbols() : undefined;
	if (!api) return;
	const callback = new JSCallback(wake, { args: [], returns: "void", threadsafe: true });
	if (!callback.ptr || api.setHostMessageWakeHandler(callback.ptr, true) !== 0) {
		callback.close();
		return;
	}
	hostWake = callback;
	return () => {
		if (hostWake?.ptr) api.setHostMessageWakeHandler(hostWake.ptr, false);
	};
}

function stopHostMessages() {
	if (hostMessagesStopped) return;
	hostMessagesStopped = true;
	if (scheduledHostMessageDrain !== undefined) clearTimeout(scheduledHostMessageDrain);
	stopHostObserver?.();
}

if (core) {
	stopHostObserver = watchHostMessages(process.versions, core_.symbols, drainQueuedHostMessages, attachHostWake);
	process.once("exit", stopHostMessages);
}

const _ffiImpl = {
	request: {
		createWindow: (params: {
			url: string | null;
			title: string;
			frame: {
				width: number;
				height: number;
				x: number;
				y: number;
			};
			styleMask: {
				Borderless: boolean;
				Titled: boolean;
				Closable: boolean;
				Miniaturizable: boolean;
				Resizable: boolean;
				UnifiedTitleAndToolbar: boolean;
				FullScreen: boolean;
				FullSizeContentView: boolean;
				UtilityWindow: boolean;
				DocModalWindow: boolean;
				NonactivatingPanel: boolean;
				HUDWindow: boolean;
			};
			titleBarStyle: string;
			skipTaskbar?: boolean;
			transparent: boolean;
			hidden?: boolean;
			activate?: boolean;
			centered?: boolean;
			trafficLightOffset?: {
				x: number;
				y: number;
			};
		}): number => {
			const {
				url: _url,
				title,
				frame: { x, y, width, height },
				styleMask: {
					Borderless,
					Titled,
					Closable,
					Miniaturizable,
					Resizable,
					UnifiedTitleAndToolbar,
					FullScreen,
					FullSizeContentView,
					UtilityWindow,
					DocModalWindow,
					NonactivatingPanel,
					HUDWindow,
				},
				titleBarStyle,
				transparent,
				hidden = false,
				activate = true,
				centered = false,
				trafficLightOffset = { x: 0, y: 0 },
			} = params;

			const styleMask = core_.symbols.getWindowStyle(
				Borderless,
				Titled,
				Closable,
				Miniaturizable,
				Resizable,
				UnifiedTitleAndToolbar,
				FullScreen,
				FullSizeContentView,
				UtilityWindow,
				DocModalWindow,
				NonactivatingPanel,
				HUDWindow,
			);

			const windowId = core_.symbols.createWindow(
				// frame
				x,
				y,
				width,
				height,
				// Windows-only creation flag, applied before the first ShowWindow.
				process.platform === "win32" && params.skipTaskbar ? styleMask | (1 << 16) : styleMask,
				// style
				toCString(titleBarStyle),
				transparent,
				toCString(title),
				hidden,
				activate,
				centered,
				trafficLightOffset.x,
				trafficLightOffset.y,
				// callbacks
				windowCloseCallback,
				windowMoveCallback,
				windowResizeCallback,
				windowFocusCallback,
				windowBlurCallback,
				windowKeyCallback,
				windowShouldCloseCallback,
			);

			if (!windowId) {
				throw getCoreLastError() || "Failed to create window";
			}

			return windowId;
		},
		getWindowPointer: (params: { winId: number }): Pointer | null => {
			return getWindowPtr(params.winId);
		},
		setTitle: (params: { winId: number; title: string }) => {
			const { winId, title } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set window title. Window no longer exists`;
			}

			core_.symbols.setWindowTitle(winId, toCString(title));
		},

		closeWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				// Window already closed — silently ignore the race condition
				return;
			}

			core_.symbols.closeWindow(winId);
			// Note: Cleanup of BrowserWindowMap happens in the windowCloseCallback
		},

		requestWindowClose: (params: { winId: number }) => {
			if (!getWindowPtr(params.winId)) return;
			core_.symbols.requestWindowClose(params.winId);
		},

		showWindowWhenPainted: (winId: number, webviewId: number): boolean =>
			process.platform === "darwin" && !!paintedShow()?.showWindowWhenPainted(winId, webviewId),

		showWindow: (params: { winId: number; activate?: boolean }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't show window. Window no longer exists`;
			}

			core_.symbols.showWindow(winId, params.activate ?? true);
		},

		presentWindowWithToken: (winId: number, token: string): boolean => {
			if (process.platform !== "linux" || !getWindowPtr(winId)) return false;
			return activationSymbols()?.presentWindowWithToken(winId, toCString(token)) ?? false;
		},

		activateWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't activate window. Window no longer exists`;
			}

			core_.symbols.activateWindow(winId);
		},

		hideWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't hide window. Window no longer exists`;
			}

			core_.symbols.hideWindow(winId);
		},

		isWindowVisible: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowVisible(winId);
		},

		minimizeWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't minimize window. Window no longer exists`;
			}

			core_.symbols.minimizeWindow(winId);
		},

		restoreWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't restore window. Window no longer exists`;
			}

			core_.symbols.restoreWindow(winId);
		},

		isWindowMinimized: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowMinimized(winId);
		},

		maximizeWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't maximize window. Window no longer exists`;
			}

			core_.symbols.maximizeWindow(winId);
		},

		unmaximizeWindow: (params: { winId: number }) => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't unmaximize window. Window no longer exists`;
			}

			core_.symbols.unmaximizeWindow(winId);
		},

		isWindowMaximized: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowMaximized(winId);
		},

		setWindowFullScreen: (params: { winId: number; fullScreen: boolean }) => {
			const { winId, fullScreen } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set fullscreen. Window no longer exists`;
			}

			core_.symbols.setWindowFullScreen(winId, fullScreen);
		},

		isWindowFullScreen: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowFullScreen(winId);
		},

		setWindowAlwaysOnTop: (params: { winId: number; alwaysOnTop: boolean }) => {
			const { winId, alwaysOnTop } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set always on top. Window no longer exists`;
			}

			core_.symbols.setWindowAlwaysOnTop(winId, alwaysOnTop);
		},

		isWindowAlwaysOnTop: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowAlwaysOnTop(winId);
		},

		setWindowVisibleOnAllWorkspaces: (params: {
			winId: number;
			visibleOnAllWorkspaces: boolean;
		}) => {
			const { winId, visibleOnAllWorkspaces } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set visible on all workspaces. Window no longer exists`;
			}

			core_.symbols.setWindowVisibleOnAllWorkspaces(
				winId,
				visibleOnAllWorkspaces,
			);
		},

		isWindowVisibleOnAllWorkspaces: (params: { winId: number }): boolean => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return false;
			}

			return core_.symbols.isWindowVisibleOnAllWorkspaces(winId);
		},

		setWindowPosition: (params: { winId: number; x: number; y: number }) => {
			const { winId, x, y } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set window position. Window no longer exists`;
			}

			core_.symbols.setWindowPosition(winId, x, y);
		},

		centerWindow: (params: { winId: number }) => {
			const { winId } = params;
			if (!getWindowPtr(winId)) {
				throw `Can't center window. Window no longer exists`;
			}
			core_.symbols.centerWindow(winId);
		},

		setWindowButtonPosition: (params: { winId: number; x: number; y: number }) => {
			const { winId, x, y } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set window button position. Window no longer exists`;
			}

			core_.symbols.setWindowButtonPosition(winId, x, y);
		},

		getWindowButtonPosition: (params: {
			winId: number;
		}): { x: number; y: number } => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return { x: 0, y: 0 };
			}

			const xBuf = new Float64Array(1);
			const yBuf = new Float64Array(1);
			core_.symbols.getWindowButtonPosition(winId, ptr(xBuf), ptr(yBuf));

			return { x: xBuf[0]!, y: yBuf[0]! };
		},

		setWindowSize: (params: {
			winId: number;
			width: number;
			height: number;
		}) => {
			const { winId, width, height } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set window size. Window no longer exists`;
			}

			core_.symbols.setWindowSize(winId, width, height);
		},

		setWindowFrame: (params: {
			winId: number;
			x: number;
			y: number;
			width: number;
			height: number;
		}) => {
			const { winId, x, y, width, height } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				throw `Can't set window frame. Window no longer exists`;
			}

			core_.symbols.setWindowFrame(winId, x, y, width, height);
		},

		getWindowFrame: (params: {
			winId: number;
		}): { x: number; y: number; width: number; height: number } => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return { x: 0, y: 0, width: 0, height: 0 };
			}

			// Create buffers to receive the output values
			const xBuf = new Float64Array(1);
			const yBuf = new Float64Array(1);
			const widthBuf = new Float64Array(1);
			const heightBuf = new Float64Array(1);

			core_.symbols.getWindowFrame(
				winId,
				ptr(xBuf),
				ptr(yBuf),
				ptr(widthBuf),
				ptr(heightBuf),
			);

			return {
				x: xBuf[0]!,
				y: yBuf[0]!,
				width: widthBuf[0]!,
				height: heightBuf[0]!,
			};
		},
		getWindowContentOrigin: (params: {
			winId: number;
		}): { x: number; y: number } => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);

			if (!windowPtr) {
				return { x: 0, y: 0 };
			}

			const xBuf = new Float64Array(1);
			const yBuf = new Float64Array(1);
			core_.symbols.getWindowContentOrigin(winId, ptr(xBuf), ptr(yBuf));

			return { x: xBuf[0]!, y: yBuf[0]! };
		},
		listWindowIds: () => listWindowIds(windowIds()?.electrobunListWindowIds),
		getWindowContentSize: (params: {
			winId: number;
		}): { width: number; height: number } => {
			const { winId } = params;
			const windowPtr = getWindowPtr(winId);
			if (!windowPtr) return { width: 0, height: 0 };

			const widthBuf = new Float64Array(1);
			const heightBuf = new Float64Array(1);
			core_.symbols.getWindowContentSize(winId, ptr(widthBuf), ptr(heightBuf));
			return { width: widthBuf[0]!, height: heightBuf[0]! };
		},
		createWebview: (params: {
			windowId: number;
			hostWebviewId: number | null;
			renderer: "cef" | "native";
			secretKey: string;
			url: string | null;
			partition: string | null;
			preload: string | null;
			viewsRoot: string | null;
			allowedProtocols: { views: boolean; appData: boolean };
			frame: {
				x: number;
				y: number;
				width: number;
				height: number;
			};
			autoResize: boolean;
			navigationRules: string | null;
			sandbox: boolean;
			startTransparent: boolean;
			startPassthrough: boolean;
			spellCheck: boolean;
		}): number => {
			const {
				windowId,
				hostWebviewId,
				renderer,
				secretKey,
				url,
				partition,
				preload,
				viewsRoot,
				allowedProtocols,
				frame: { x, y, width, height },
				autoResize,
				sandbox,
				startTransparent,
				startPassthrough,
				spellCheck,
			} = params;
			const navigationRules = normalizeNavigationRules(params.navigationRules);
			ensureWebviewRuntimeConfigured();
			// Finish fallible conversions before setting one-shot permissions.
			const rendererBytes = toCString(renderer);
			// Install initial restrictions before starting the first navigation.
			const initialURLBytes = toCString(navigationRules === null ? url || "" : "");
			const partitionBytes = toCString(partition || "persist:default");
			const secretKeyBytes = toCString(secretKey);
			const preloadBytes = toCString(preload || "");
			const viewsRootBytes = toCString(viewsRoot || "");
			core_.symbols.setNextWebviewAllowedProtocols(
				allowedProtocols.views,
				allowedProtocols.appData,
			);

			const webviewId = core_.symbols.createWebview(
				windowId,
				hostWebviewId || 0,
				rendererBytes,
				initialURLBytes,
				x,
				y,
				width,
				height,
				autoResize,
				partitionBytes,
				webviewDecideNavigation,
				webviewEventJSCallback,
				eventBridgeHandler,
				hostBridgePostmessageHandler,
				internalBridgeHandler,
				secretKeyBytes,
				preloadBytes,
				viewsRootBytes,
				sandbox, // When true, hostBridge and internalBridge are not set up in native code
				startTransparent,
				startPassthrough,
				spellCheck,
			);

			if (!webviewId) {
				throw getCoreLastError() || "Failed to create webview";
			}
			if (navigationRules !== null) {
				core_.symbols.setWebviewNavigationRules(webviewId, toCString(navigationRules));
				if (url) core_.symbols.loadURLInWebView(webviewId, toCString(url));
			}

			// A native wake may have fired before createWebview returned.
			viewLifecycle?.schedule(webviewId);
			return webviewId;
		},
		getWebviewPointer: (params: { id: number }): Pointer | null => {
			return normalizeFFIPointer(core_.symbols.getWebviewPointer(params.id));
		},
		resizeWebview: (params: {
			id: number;
			frame: { x: number; y: number; width: number; height: number };
			masks?: string;
		}) => {
			const { id, frame: { x, y, width, height }, masks = "[]" } = params;
			core_.symbols.resizeWebview(id, x, y, width, height, toCString(masks));
			const error = getCoreLastError();
			if (error) throw new Error(error);
		},
		loadURLInWebView: (params: { id: number; url: string }) => {
			core_.symbols.loadURLInWebView(params.id, toCString(params.url));
		},
		loadHTMLInWebView: (params: { id: number; html: string }) => {
			core_.symbols.loadHTMLInWebView(params.id, toCString(params.html));
		},
		updatePreloadScriptToWebView: (params: {
			id: number;
			scriptIdentifier: string;
			script: string;
			allFrames: boolean;
		}) => {
			core_.symbols.updatePreloadScriptToWebView(
				params.id,
				toCString(params.scriptIdentifier),
				toCString(params.script),
				params.allFrames,
			);
		},
		webviewFocus: (params: { id: number }) => {
			viewFocus()?.webviewFocus(params.id);
		},
		webviewCanGoBack: (params: { id: number }) => {
			return core_.symbols.webviewCanGoBack(params.id);
		},
		webviewCanGoForward: (params: { id: number }) => {
			return core_.symbols.webviewCanGoForward(params.id);
		},
		webviewGoBack: (params: { id: number }) => {
			core_.symbols.webviewGoBack(params.id);
		},
		webviewGoForward: (params: { id: number }) => {
			core_.symbols.webviewGoForward(params.id);
		},
		webviewReload: (params: { id: number }) => {
			core_.symbols.webviewReload(params.id);
		},
		webviewRemove: (params: { id: number }) => {
			webviewOutput.close(params.id);
			core_.symbols.webviewRemove(params.id);
		},
		setWebviewHTMLContent: (params: { id: number; html: string }) => {
			core_.symbols.setWebviewHTMLContent(params.id, toCString(params.html));
		},
		webviewSetTransparent: (params: { id: number; transparent: boolean }) => {
			core_.symbols.webviewSetTransparent(params.id, params.transparent);
		},
		webviewSetPassthrough: (params: { id: number; passthrough: boolean }) => {
			core_.symbols.webviewSetPassthrough(params.id, params.passthrough);
		},
		webviewSetHidden: (params: { id: number; hidden: boolean }) => {
			core_.symbols.webviewSetHidden(params.id, params.hidden);
		},
		webviewSetSpellCheck: (params: { id: number; enabled: boolean }) => {
			return core_.symbols.webviewSetSpellCheck(params.id, params.enabled);
		},
		setWebviewNavigationRules: (params: { id: number; rulesJson: string }) => {
			core_.symbols.setWebviewNavigationRules(params.id, toCString(params.rulesJson));
		},
		webviewFindInPage: (params: {
			id: number;
			searchText: string;
			forward: boolean;
			matchCase: boolean;
		}) => {
			core_.symbols.webviewFindInPage(
				params.id,
				toCString(params.searchText),
				params.forward,
				params.matchCase,
			);
		},
		webviewStopFind: (params: { id: number }) => {
			core_.symbols.webviewStopFind(params.id);
		},

		createWGPUView: (params: {
			windowId: number;
			frame: {
				x: number;
				y: number;
				width: number;
				height: number;
			};
			autoResize: boolean;
			startTransparent: boolean;
			startPassthrough: boolean;
		}): number => {
			const {
				windowId,
				frame: { x, y, width, height },
				autoResize,
				startTransparent,
				startPassthrough,
			} = params;

			const viewId = core_.symbols.createWGPUView(
				windowId,
				x,
				y,
				width,
				height,
				autoResize,
				startTransparent,
				startPassthrough,
			);

			if (!viewId) {
				throw "Failed to create WGPUView";
			}

			return viewId;
		},
		getWGPUViewPointer: (params: { id: number }): Pointer | null => {
			return normalizeFFIPointer(core_.symbols.getWGPUViewPointer(params.id));
		},

		wgpuViewSetFrame: (params: {
			id: number;
			x: number;
			y: number;
			width: number;
			height: number;
		}) => {
			core_.symbols.setWGPUViewFrame(
				params.id,
				params.x,
				params.y,
				params.width,
				params.height,
			);
		},
		resizeWGPUView: (params: {
			id: number;
			frame: { x: number; y: number; width: number; height: number };
			masks?: string;
		}) => {
			const { id, frame: { x, y, width, height }, masks = "[]" } = params;
			core_.symbols.resizeWGPUView(
				id,
				x,
				y,
				width,
				height,
				toCString(masks),
			);
		},

		wgpuViewSetTransparent: (params: { id: number; transparent: boolean }) => {
			core_.symbols.setWGPUViewTransparent(params.id, params.transparent);
		},

		wgpuViewSetAlphaBlending: (params: { id: number; enabled: boolean }) => {
			const setAlphaBlending =
				getDarwinNativeWrapperSymbols().wgpuViewSetAlphaBlending;
			if (typeof setAlphaBlending !== "function") return;
			const viewPointer = normalizeFFIPointer(
				core_.symbols.getWGPUViewPointer(params.id),
			);
			if (!viewPointer) return;
			setAlphaBlending(viewPointer, params.enabled);
		},

		wgpuViewSetPassthrough: (params: {
			id: number;
			passthrough: boolean;
		}) => {
			core_.symbols.setWGPUViewPassthrough(params.id, params.passthrough);
		},

		wgpuViewSetHidden: (params: { id: number; hidden: boolean }) => {
			core_.symbols.setWGPUViewHidden(params.id, params.hidden);
		},

		wgpuViewRemove: (params: { id: number }) => {
			fileDrag.close(params.id);
			core_.symbols.removeWGPUView(params.id);
		},
		wgpuViewGetNativeHandle: (params: { id: number }): Pointer | null => {
			return normalizeFFIPointer(
				core_.symbols.getWGPUViewNativeHandle(params.id),
			);
		},
		runWGPUViewTest: (params: { id: number }) => {
			core_.symbols.runWGPUViewTest(params.id);
		},

		evaluateJavascriptWithNoCompletion: (params: {
			id: number;
			js: string;
		}) => {
			core_.symbols.evaluateJavaScriptWithNoCompletion(
				params.id,
				toCString(params.js),
			);
		},
		sendHostMessageToWebviewViaTransport: (params: {
			id: number;
			messageJson: string;
		}): boolean => {
			return core_.symbols.sendHostMessageToWebviewViaTransport(
				params.id,
				toCString(params.messageJson),
			);
		},
		sendPreEncryptedHostMessageToWebviewViaTransport: (params: {
			id: number;
			encryptedPacketJson: string;
		}): boolean => {
			return core_.symbols.sendPreEncryptedHostMessageToWebviewViaTransport(
				params.id,
				toCString(params.encryptedPacketJson),
			);
		},
		clearWebviewHostTransport: (params: { id: number }) => {
			core_.symbols.clearWebviewHostTransport(params.id);
		},
		webviewOpenDevTools: (params: { id: number }) => {
			core_.symbols.webviewOpenDevTools(params.id);
		},
		webviewCloseDevTools: (params: { id: number }) => {
			core_.symbols.webviewCloseDevTools(params.id);
		},
		webviewToggleDevTools: (params: { id: number }) => {
			core_.symbols.webviewToggleDevTools(params.id);
		},
		webviewSetPageZoom: (params: { id: number; zoomLevel: number }) => {
			core_.symbols.webviewSetPageZoom(params.id, params.zoomLevel);
		},
		webviewGetPageZoom: (params: { id: number }): number => {
			return core_.symbols.webviewGetPageZoom(params.id);
		},
		setExitOnLastWindowClosed: (params: { enabled: boolean }) => {
			core_.symbols.setExitOnLastWindowClosed(params.enabled);
		},
		quitGracefully: (params: { code: number; timeoutMs: number }) => {
			fileDrag.stop();
			browserDrag.stop();
			clipboardWatch.stop();
			pointerLock.stop();
			webviewOutput.stop();
			saveDialogs.stop();
			displayEvents.stop();
			power.stop();
			appearance.stop();
			trayControls.stop();
			stopViewLifecycle();
			stopLaunchEvents();
			stopHostMessages();
			shutdownUpdater();
			core_.symbols.quitGracefully(params.code, params.timeoutMs);
		},

		createTray: (params: {
			title: string;
			image: string;
			template: boolean;
			width: number;
			height: number;
		}): number => {
			const { title, image, template, width, height } = params;

			const trayId = core_.symbols.createTray(
				toCString(title),
				toCString(image),
				template,
				width,
				height,
				trayItemHandler,
			);

			if (!trayId) {
				throw "Failed to create tray";
			}

			return trayId;
		},
		showTray: (params: { id: number }): boolean => {
			return core_.symbols.showTray(params.id);
		},
		hideTray: (params: { id: number }): void => {
			core_.symbols.hideTray(params.id);
		},
		setTrayTitle: (params: { id: number; title: string }): void => {
			const { id, title } = params;
			core_.symbols.setTrayTitle(id, toCString(title));
		},
		setTrayImage: (params: { id: number; image: string }): void => {
			const { id, image } = params;
			core_.symbols.setTrayImage(id, toCString(image));
			const error = getCoreLastError();
			if (error) throw new Error(error);
		},
		setTrayMenu: (params: {
			id: number;
			// json string of config
			menuConfig: string;
		}): void => {
			const { id, menuConfig } = params;
			core_.symbols.setTrayMenu(id, toCString(menuConfig));
			const error = getCoreLastError();
			if (error) throw new Error(error);
		},

		removeTray: (params: { id: number }): void => {
			trayControls.remove(params.id);
			core_.symbols.removeTray(params.id);
		},
		getTrayBounds: (params: { id: number }): Rectangle => {
			const jsonStr = core_.symbols.getTrayBounds(params.id);
			if (!jsonStr) {
				return { x: 0, y: 0, width: 0, height: 0 };
			}

			try {
				return JSON.parse(jsonStr.toString());
			} catch {
				return { x: 0, y: 0, width: 0, height: 0 };
			}
		},
		setApplicationMenu: (params: { menuConfig: string }): void => {
			const { menuConfig } = params;

			core_.symbols.setApplicationMenu(
				toCString(menuConfig),
				applicationMenuHandler,
			);
		},
		showContextMenu: (params: { menuConfig: string }): void => {
			const { menuConfig } = params;

			core_.symbols.showContextMenu(toCString(menuConfig), contextMenuHandler);
		},
		moveToTrash: (params: { path: string }): boolean => {
			const { path } = params;

			return core_.symbols.moveToTrash(toCString(path));
		},
		showItemInFolder: (params: { path: string }): void => {
			const { path } = params;

			core_.symbols.showItemInFolder(toCString(path));
		},
		openExternal: (params: { url: string }): boolean => {
			const { url } = params;
			return core_.symbols.openExternal(toCString(url));
		},
		openPath: (params: { path: string }): boolean => {
			const { path } = params;
			return core_.symbols.openPath(toCString(path));
		},
		supportsNotificationActions: (): boolean =>
			process.platform === "darwin" && !!notificationActions()?.supportsNotificationActions(),
		showNotification: (params: NormalizedNotificationOptions): void => {
			if (hasNotificationCallbacks) {
				if (!core_.symbols.showNotificationWithOptions(toCString(JSON.stringify(params)))) {
					throw new Error("Native notification request was not accepted");
				}
				return;
			}
			// Older native wrappers only support basic delivery.
			core_.symbols.showNotification(
				toCString(params.title), toCString(params.body),
				toCString(params.subtitle), params.silent,
			);
		},
		setDockMenu: (params: { menuConfig: string }): boolean => {
			return core_.symbols.setDockMenu(toCString(params.menuConfig), dockMenuHandler);
		},
		setDockBadge: (params: { label: string }): boolean => {
			return core_.symbols.setDockBadge(toCString(params.label));
		},
		setDockProgress: (params: { progress: number }): boolean => {
			return core_.symbols.setDockProgress(params.progress);
		},
		setAppAppearance: ({ mode }: { mode: number }): boolean =>
			!!appKitControls()?.setAppAppearance(mode),
		requestDockAttention: ({ critical }: { critical: boolean }): number =>
			Number(appKitControls()?.requestDockAttention(critical) ?? -1),
		cancelDockAttention: ({ id }: { id: number }): boolean =>
			!!appKitControls()?.cancelDockAttention(BigInt(id)),
		setDockIconVisible: (params: { visible: boolean }): void => {
			core_.symbols.setDockIconVisible(params.visible);
		},
		isDockIconVisible: (): boolean => {
			return core_.symbols.isDockIconVisible();
		},
		openFileDialog: (params: {
			startingFolder: string;
			allowedFileTypes: string;
			canChooseFiles: boolean;
			canChooseDirectory: boolean;
			allowsMultipleSelection: boolean;
		}): string => {
			const {
				startingFolder,
				allowedFileTypes,
				canChooseFiles,
				canChooseDirectory,
				allowsMultipleSelection,
			} = params;
			const payload = core_.symbols.openFileDialog(
				toCString(startingFolder),
				toCString(allowedFileTypes),
				canChooseFiles ? 1 : 0,
				canChooseDirectory ? 1 : 0,
				allowsMultipleSelection ? 1 : 0,
			);

			return payload?.toString() ?? "[]";
		},
		showMessageBox: (params: {
			type?: string;
			title?: string;
			message?: string;
			detail?: string;
			buttons?: string[];
			defaultId?: number;
			cancelId?: number;
		}): number => {
			const {
				type = "info",
				title = "",
				message = "",
				detail = "",
				buttons = ["OK"],
				defaultId = 0,
				cancelId = -1,
			} = params;
			// Convert buttons array to comma-separated string
			const buttonsStr = buttons.join(",");
			return core_.symbols.showMessageBox(
				toCString(type),
				toCString(title),
				toCString(message),
				toCString(detail),
				toCString(buttonsStr),
				defaultId,
				cancelId,
			);
		},

		// Clipboard API
		clipboardReadText: (): string | null => {
			const result = core_.symbols.clipboardReadText();
			if (!result) return null;
			return result.toString();
		},
		clipboardWriteText: (params: { text: string }): void => {
			core_.symbols.clipboardWriteText(toCString(params.text));
		},
		clipboardReadImage: (): Uint8Array | null => {
			return readClipboardImage(coreImage() ?? wrapperImage());
		},
		clipboardWriteImage: (params: { pngData: Uint8Array }): void => {
			const { pngData } = params;
			core_.symbols.clipboardWriteImage(ptr(pngData), BigInt(pngData.length));
		},
		clipboardClear: (): void => {
			core_.symbols.clipboardClear();
		},
		clipboardAvailableFormats: (): string[] => {
			const result = core_.symbols.clipboardAvailableFormats();
			if (!result) return [];
			const formatsStr = result.toString();
			if (!formatsStr) return [];
			return formatsStr.split(",").filter((f) => f.length > 0);
		},

		// ffifunc: (params: {}): void => {
		//   const {

		//   } = params;

		//   native_.symbols.ffifunc(

		//   );
		// },
	},
	internal: {
		getRpcTransport: () => configuredRpcTransport,
		createMenuActionScope,
		deserializeMenuAction,
	},
};

const outputSymbols = optionalSymbols(coreFileName, {
	electrobunWebviewOutputCapabilities: { args: [FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunStartWebviewOutputWithWake: {
		args: [FFIType.u32, FFIType.u32, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunReadWebviewOutput: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
	electrobunCancelWebviewOutput: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
	electrobunReleaseWebviewOutput: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
});
// Resolve the capture/start pair atomically. An older Core can still print
// or export directly, but cannot safely wait for a destination dialog.
const outputDocumentSymbols = optionalSymbols(coreFileName, {
	electrobunGetWebviewOutputDocument: { args: [FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunStartWebviewOutputForDocumentWithWake: {
		args: [FFIType.u32, FFIType.u64, FFIType.u32, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
});
// Never proxy output paths or print requests to a guest. Keep the zero-arg
// callback rooted through shutdown, including any already queued wakes.
const webviewOutput = createWebviewOutput(
	() => trusted && supportsLifecycleWake(process.versions) ? outputSymbols() : undefined,
	options => saveDialogs.saveAs(options),
	wake => {
		process.once("exit", webviewOutput.stop);
		return new JSCallback(wake, { args: [], returns: "void", threadsafe: true });
	},
	() => trusted && supportsLifecycleWake(process.versions) ? outputDocumentSymbols() : undefined,
);
// Resolve each tray extension separately. Partial native support must not
// disable unrelated methods or make them available through ffi.request.
function trayOperation(name: string, ...args: FFIType[]) {
	const open = optionalSymbols(coreFileName, { [name]: { args, returns: FFIType.u32 } });
	return (...values: (number | Pointer | Uint8Array | Float64Array | null)[]) =>
		trusted ? open()?.[name]?.(...values) : undefined;
}

const trayControls = createTrayControls({
	tooltip: trayOperation("electrobunSetTrayTooltip", FFIType.u32, FFIType.ptr),
	click: trayOperation("electrobunSetTrayClickHandler", FFIType.u32, FFIType.ptr),
	trigger: trayOperation("electrobunSetTrayMenuTrigger", FFIType.u32, FFIType.u32),
	popup: trayOperation("electrobunPopupTrayMenu", FFIType.u32, FFIType.u32, FFIType.f64, FFIType.f64),
	update: trayOperation("electrobunUpdateTrayMenu", FFIType.u32, FFIType.ptr),
	bounds: trayOperation("electrobunGetTrayBounds", FFIType.u32, FFIType.ptr),
	popupBounds: trayOperation("electrobunGetTrayPopupBounds", FFIType.u32, FFIType.f64, FFIType.f64, FFIType.f64, FFIType.ptr),
}, dispatch => trusted && supportsLifecycleWake(process.versions)
	? new JSCallback(dispatch, { args: [FFIType.u32, FFIType.ptr], returns: "void", threadsafe: true })
	: undefined, readOwnedRuntimeCallbackPayload);

const dragSymbols = optionalSymbols(coreFileName, {
	electrobunSetFileDrop: { args: [FFIType.u32, FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunReadFileDrop: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunDragFilesWithWake: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.u32, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunReadDragFiles: { args: [FFIType.u32, FFIType.u64, FFIType.ptr], returns: FFIType.u32 },
	electrobunReleaseDragFiles: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
});
const fileDrag = createFileDrag(
	() => trusted ? dragSymbols() : undefined,
	wake => new JSCallback(wake, { args: [FFIType.u32], returns: "void", threadsafe: true }),
	wake => new JSCallback(wake, { args: [], returns: "void", threadsafe: true }),
);

const webDragSymbols = optionalSymbols(coreFileName, {
	electrobunDragWebviewFilesWithWake: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.u32, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
});
// Separate owners: a browser and GPU surface can share the same numeric ID.
const browserDrag = createFileDrag(
	() => {
		const api = trusted ? dragSymbols() : undefined;
		const start = trusted ? webDragSymbols()?.electrobunDragWebviewFilesWithWake : undefined;
		return api && start ? { ...api, electrobunDragFilesWithWake: start } : undefined;
	},
	wake => new JSCallback(wake, { args: [FFIType.u32], returns: "void", threadsafe: true }),
	wake => new JSCallback(wake, { args: [], returns: "void", threadsafe: true }),
);

const saveSymbols = optionalSymbols(coreFileName, {
	electrobunSaveAsWithWake: {
		args: [FFIType.u32, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunReadSaveAs: {
		args: [FFIType.u32, FFIType.u64, FFIType.ptr, FFIType.u32, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunCancelSaveAs: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
	electrobunReleaseSaveAs: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
});
const saveDialogs = createSaveDialogs(
	() => trusted ? saveSymbols() : undefined,
	wake => new JSCallback(wake, { args: [], returns: "void", threadsafe: true }),
);

const downloadSymbols = optionalSymbols(coreFileName, {
	electrobunConfigureWebviewDownloads: { args: [FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunReadWebviewDownload: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
	electrobunControlWebviewDownload: {
		args: [FFIType.u32, FFIType.u32, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});
const downloads = createDownloads(
	() => trusted && supportsLifecycleWake(process.versions) ? downloadSymbols() : undefined,
	wake => new JSCallback(wake, { args: [FFIType.u32], returns: "void", threadsafe: true }),
	saveDialogs.saveAs,
);

const resourceSymbols = optionalSymbols(coreFileName, {
	electrobunInstallWebviewResources: { args: [FFIType.u32, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunReadWebviewResourceEvent: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
	electrobunBeginWebviewResourceResponse: {
		args: [FFIType.u32, FFIType.u64, FFIType.u32, FFIType.ptr, FFIType.u64, FFIType.ptr, FFIType.ptr],
		returns: FFIType.u32,
	},
	electrobunWriteWebviewResource: {
		args: [FFIType.u32, FFIType.u64, FFIType.ptr, FFIType.u32], returns: FFIType.u32,
	},
	electrobunCancelWebviewResource: { args: [FFIType.u32, FFIType.u64], returns: FFIType.u32 },
});
const webviewResources = createWebviewResources(
	() => trusted && supportsLifecycleWake(process.versions) ? resourceSymbols() : undefined,
	onWebviewLifecycle,
	wake => new JSCallback(wake, { args: [FFIType.u32], returns: "void", threadsafe: true }),
);

const policySymbols = optionalSymbols(coreFileName, {
	electrobunConfigureWebviewPolicy: { args: [FFIType.u32, FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunReadWebviewRequest: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
	electrobunReplyWebviewRequest: {
		args: [FFIType.u32, FFIType.u64, FFIType.bool, FFIType.ptr], returns: FFIType.u32,
	},
});
// Policy configuration and replies are never forwarded over the host proxy.
const webviewPolicy = createWebviewPolicies(
	() => trusted && supportsLifecycleWake(process.versions) ? policySymbols() : undefined,
	onWebviewLifecycle,
	wake => new JSCallback(wake, { args: [FFIType.u32], returns: "void", threadsafe: true }),
);

const windowRollback = optionalSymbols(coreFileName, {
	electrobunRollbackWindow: { args: [FFIType.u32], returns: FFIType.void },
});

export const ffi = {
	// These settings must complete synchronously before the first navigation.
	// The worker request proxy returns a Promise and cannot provide that guarantee.
	webviewSetup: createWebviewSetup({
		trusted: () => trusted,
		popup: () => nativePopups()?.webviewSetNativePopupURL,
		preload: () => isolatedPreloads()?.webviewInstallIsolatedPreload,
		statusBar: () => webview2Settings()?.webview2SetStatusBar,
	}),
	// Constructor rollback may suppress app quit. Keep it off the request proxy.
	rollbackWindow(id: number): boolean {
		const api = trusted ? windowRollback() : undefined;
		if (!api) return false;
		api.electrobunRollbackWindow(id);
		return true;
	},
	webviewResources,
	trayControls,
	downloads,
	webviewPolicy,
	// Native image ownership stays local to the trusted host.
	images: {
		core: () => trusted ? imageSymbols() : undefined,
		copyTo: () => trusted ? imageSink()?.electrobunImageCopyTo : undefined,
		decoder: () => trusted ? imageDecoder()?.electrobunImageDecode : undefined,
		tray: () => trusted ? nativeTrayImage()?.electrobunSetTrayNativeImage : undefined,
		clipboard: () => trusted ? nativeClipboardImage()?.electrobunWriteClipboardImage : undefined,
	},
	// Keep multi-format clipboard access out of the worker request proxy.
	clipboardWatch,
	clipboard: createClipboard(() => trusted ? clipboardSymbols() : undefined),
	fileDrag,
	browserDrag,
	saveAs: saveDialogs.saveAs,
	webviewOutput,
	// Never route login settings or restart arguments over the worker bridge.
	lifecycle: {
		getLoginItem: (state: Uint32Array) =>
			trusted ? loginSymbols()?.electrobunGetLoginItem(state) : undefined,
		setLoginItem: (enabled: boolean, state: Uint32Array) =>
			trusted ? loginSymbols()?.electrobunSetLoginItem(enabled, state) : undefined,
		relaunchApproved: (bytes: Uint8Array) =>
			trusted ? relaunchSymbols()?.electrobunRelaunchApproved(bytes, bytes.length) : undefined,
	},
	// Window ownership is process-local. Never forward it via the host proxy.
	pointerLock,
	windowEffects: {
		opacity(id: number, value: number) {
			const handle = trusted && getWindowPtr(id);
			return !!handle && !!effectOps()?.setWindowOpacity(handle, id, value);
		},
		material(id: number, type: "vibrancy" | "mica" | "acrylic") {
			const handle = trusted && getWindowPtr(id);
			const code = { vibrancy: 1, mica: 2, acrylic: 3 }[type];
			return !!handle && !!code && !!effectOps()?.setWindowMaterial(handle, id, code);
		},
		ignore(id: number, value: boolean, forward: boolean, osr: boolean) {
			const handle = trusted && getWindowPtr(id);
			return !!handle && !!effectOps()?.setWindowIgnoreMouse(handle, id, value, forward, osr);
		},
		sample(id: number, output: Float64Array) {
			const handle = trusted && getWindowPtr(id);
			return !!handle && output.length >= 3 && !!effectOps()?.sampleWindowMouse(handle, id, output);
		},
	},
	windowChrome: {
		setMenuAutoHide(enabled: boolean): boolean {
			if (!trusted || process.platform !== "win32") return false;
			const ops = menuBarOps();
			if (!ops) return false;
			ops.setApplicationMenuAutoHide(enabled);
			return true;
		},
		setWindowSkipTaskbar(winId: number, skip: boolean): boolean {
			if (!trusted || process.platform !== "win32") return false;
			const handle = getWindowPtr(winId);
			return !!handle && !!taskbarOps()?.setWindowSkipTaskbar(handle, winId, skip);
		},
		getCaptionButtonBounds(winId: number): Rectangle | null {
			if (!trusted || process.platform !== "win32") return null;
			const handle = getWindowPtr(winId);
			const rect = new Int32Array(4);
			if (!handle || !captionOps()?.getWindowCaptionBounds(handle, winId, rect)) return null;
			return { x: rect[0]!, y: rect[1]!, width: rect[2]!, height: rect[3]! };
		},
	},
	moveView(gpu: boolean, id: number, destination: number, host = 0) {
		if (![id, destination, host].every(value => Number.isInteger(value) && value >= 0 && value <= 0xffffffff)
			|| !id || !destination) throw new DesktopError("invalid_handle");
		checkDesktopStatus(trusted ? viewTransfer()?.electrobunMoveView(gpu, id, destination, host) : undefined);
	},
	windowControls: createWindowControls(() => trusted ? windowOps() : undefined),
	request: createFfiRequestProxy(_ffiImpl.request as unknown as Record<string, Function>) as typeof _ffiImpl.request,
	internal: _ffiImpl.internal,
};

// Optional wrapper extensions are resolved from the same library the raw
// WebGPU shims came from, and only when an adapter actually needs them.
export const webgpuStatusSymbols = optionalSymbols(`libNativeWrapper.${suffix}`, {
	wgpuBufferMapStatusCallbackShim: { args: [], returns: FFIType.ptr },
	wgpuQueueWorkDoneStatusCallbackShim: { args: [], returns: FFIType.ptr },
});

export const webgpuReadbackSymbols = optionalSymbols(`libNativeWrapper.${suffix}`, {
	wgpuBufferReadbackBeginCopyShim: {
		args: [FFIType.ptr, FFIType.u64, FFIType.u64], returns: FFIType.ptr,
	},
	wgpuBufferReadbackCopyShim: {
		args: [FFIType.ptr, FFIType.ptr, FFIType.u64], returns: FFIType.i32,
	},
});

export const WGPUBridge = {
	available: !!native?.symbols?.wgpuInstanceCreateSurfaceMainThread,
	instanceCreateSurface: (instancePtr: Pointer, descriptorPtr: Pointer): Pointer =>
		native_.symbols.wgpuInstanceCreateSurfaceMainThread(
			instancePtr as any,
			descriptorPtr as any,
		) as Pointer,
	surfaceConfigure: (surfacePtr: Pointer, configPtr: Pointer) =>
		native_.symbols.wgpuSurfaceConfigureMainThread(
			surfacePtr as any,
			configPtr as any,
		),
	surfaceCapabilitiesFreeMembers: (capabilitiesPtr: Pointer) =>
		native_.symbols.wgpuSurfaceCapabilitiesFreeMembersShim(
			capabilitiesPtr as any,
		),
	surfaceGetCurrentTexture: (surfacePtr: Pointer, surfaceTexturePtr: Pointer) =>
		native_.symbols.wgpuSurfaceGetCurrentTextureMainThread(
			surfacePtr as any,
			surfaceTexturePtr as any,
		),
	surfacePresent: (surfacePtr: Pointer): number =>
		native_.symbols.wgpuSurfacePresentMainThread(surfacePtr as any),
	queueOnSubmittedWorkDone: (queuePtr: Pointer, callbackInfoPtr: Pointer): bigint =>
		native_.symbols.wgpuQueueOnSubmittedWorkDoneShim(
			queuePtr as any,
			callbackInfoPtr as any,
		),
	bufferMapAsync: (
		bufferPtr: Pointer,
		mode: bigint,
		offset: bigint,
		size: bigint,
		callbackInfoPtr: Pointer,
	): bigint =>
		native_.symbols.wgpuBufferMapAsyncShim(
			bufferPtr as any,
			mode as any,
			offset as any,
			size as any,
			callbackInfoPtr as any,
		),
	instanceWaitAny: (
		instancePtr: Pointer,
		futureId: bigint,
		timeoutNs: bigint,
	): number =>
		native_.symbols.wgpuInstanceWaitAnyShim(
			instancePtr as any,
			futureId as any,
			timeoutNs as any,
		),
	bufferReadSync: (
		instancePtr: Pointer,
		bufferPtr: Pointer,
		offset: bigint,
		size: bigint,
		timeoutNs: bigint,
		outSizePtr: Pointer,
	): Pointer =>
		native_.symbols.wgpuBufferReadSyncShim(
			instancePtr as any,
			bufferPtr as any,
			offset as any,
			size as any,
			timeoutNs as any,
			outSizePtr as any,
		) as Pointer,
	bufferReadSyncInto: (
		instancePtr: Pointer,
		bufferPtr: Pointer,
		offset: bigint,
		size: bigint,
		timeoutNs: bigint,
		dstPtr: Pointer,
	): number =>
		native_.symbols.wgpuBufferReadSyncIntoShim(
			instancePtr as any,
			bufferPtr as any,
			offset as any,
			size as any,
			timeoutNs as any,
			dstPtr as any,
		),
	bufferReadbackBegin: (
		bufferPtr: Pointer,
		offset: bigint,
		size: bigint,
		dstPtr: Pointer,
	): Pointer =>
		native_.symbols.wgpuBufferReadbackBeginShim(
			bufferPtr as any,
			offset as any,
			size as any,
			dstPtr as any,
		) as Pointer,
	bufferReadbackStatus: (jobPtr: Pointer): number =>
		native_.symbols.wgpuBufferReadbackStatusShim(jobPtr as any),
	bufferReadbackFree: (jobPtr: Pointer) =>
		native_.symbols.wgpuBufferReadbackFreeShim(jobPtr as any),
	runTest: (viewId: number) => {
		const view = WGPUView.getById(viewId);
		if (!view?.ptr) {
			console.error(`wgpuRunGPUTest: WGPUView not found for id ${viewId}`);
			return;
		}
		if (!native?.symbols?.wgpuRunGPUTest) {
			console.error("wgpuRunGPUTest not available");
			return;
		}
		native_.symbols.wgpuRunGPUTest(view.ptr);
	},
	createAdapterDeviceMainThread: (
		instancePtr: Pointer,
		surfacePtr: Pointer,
		outAdapterDevicePtr: Pointer,
	) =>
		native_.symbols.wgpuCreateAdapterDeviceMainThread(
			instancePtr as any,
			surfacePtr as any,
			outAdapterDevicePtr as any,
		),
	createSurfaceForView: (instancePtr: Pointer, viewPtr: Pointer): Pointer | null => {
		if (!native?.symbols?.wgpuCreateSurfaceForView) return null;
		return native_.symbols.wgpuCreateSurfaceForView(instancePtr as any, viewPtr as any) as Pointer;
	},
	releaseSurfaceForView: (surfacePtr: Pointer): boolean =>
		!!core_.symbols.wgpuReleaseSurfaceForView(surfacePtr as any),
};


// Worker management. Move to a different file
process.on("uncaughtException", (err) => {
	console.error("Uncaught exception in worker:", err);
	stopHostMessages();
	// NativeWrapper.forceExit bypasses Core and can race sidecar cleanup.
	forceExitWithSidecars();
	fileDrag.stop();
	browserDrag.stop();
	clipboardWatch.stop();
	pointerLock.stop();
	webviewOutput.stop();
	saveDialogs.stop();
	displayEvents.stop();
	power.stop();
	appearance.stop();
	trayControls.stop();
	stopViewLifecycle();
	stopLaunchEvents();
	shutdownUpdater();
	if (native) {
		native_.symbols.stopEventLoop();
		native_.symbols.waitForShutdownComplete(5000);
		native_.symbols.forceExit(1);
	} else {
		process.exit(1);
	}
});

process.on("unhandledRejection", (reason, _promise) => {
	console.error("Unhandled rejection in worker:", reason);
});

process.on("SIGINT", () => {
	console.log("[electrobun] Received SIGINT, running quit sequence...");
	const { quit } = require("../core/Utils") as typeof import("../core/Utils");
	quit();
});

process.on("SIGTERM", () => {
	console.log("[electrobun] Received SIGTERM, running quit sequence...");
	const { quit } = require("../core/Utils") as typeof import("../core/Utils");
	quit();
});

// const testCallback = new JSCallback(
//   (windowId, x, y) => {
//     console.log(`TEST FFI Callback reffed GLOBALLY in js`);
//     // Your window move handler implementation
//   },
//   {
//     args: [],
//     returns: "void",
//     threadsafe: true,

//   }
// );

const windowCloseCallback = new JSCallback(
	(id) => {
		saveDialogs.close(id);
		const handler = electrobunEventEmitter.events.window.close;
		const event = handler({
			id,
		});

		// emit specific event first so user per-window handlers run
		// before the global handler (e.g. exitOnLastWindowClosed)
		electrobunEventEmitter.emitEvent(event, id);
		electrobunEventEmitter.emitEvent(event);
	},
	{
		args: ["u32"],
		returns: "void",
		threadsafe: true,
	},
);

const windowShouldCloseCallback = new JSCallback(
	(id) => {
		const handler = electrobunEventEmitter.events.window.willClose;
		const event = handler({ id });

		electrobunEventEmitter.emitEvent(event, id);
		electrobunEventEmitter.emitEvent(event);

		if (!event.responseWasSet || event.response?.allow !== false) {
			core_.symbols.closeWindow(id);
		}
	},
	{
		args: ["u32"],
		returns: "void",
		threadsafe: true,
	},
);

const windowMoveCallback = new JSCallback(
	(id, x, y) => {
		const handler = electrobunEventEmitter.events.window.move;
		const event = handler({
			id,
			x,
			y,
		});

		// global event
		electrobunEventEmitter.emitEvent(event);
		electrobunEventEmitter.emitEvent(event, id);
	},
	{
		args: ["u32", "f64", "f64"],
		returns: "void",
		threadsafe: true,
	},
);

const windowResizeCallback = new JSCallback(
	(id, x, y, width, height) => {
		const handler = electrobunEventEmitter.events.window.resize;
		const event = handler({
			id,
			x,
			y,
			width,
			height,
		});

		// global event
		electrobunEventEmitter.emitEvent(event);
		electrobunEventEmitter.emitEvent(event, id);
	},
	{
		args: ["u32", "f64", "f64", "f64", "f64"],
		returns: "void",
		threadsafe: true,
	},
);

const windowFocusCallback = new JSCallback(
	(id) => {
		const handler = electrobunEventEmitter.events.window.focus;
		const event = handler({
			id,
		});

		// global event
		electrobunEventEmitter.emitEvent(event);
		electrobunEventEmitter.emitEvent(event, id);
	},
	{
		args: ["u32"],
		returns: "void",
		threadsafe: true,
	},
);

const windowBlurCallback = new JSCallback(
	(id) => {
		const handler = electrobunEventEmitter.events.window.blur;
		const event = handler({
			id,
		});
		
		// global event
        electrobunEventEmitter.emitEvent(event);
        electrobunEventEmitter.emitEvent(event, id);
  },
  {
		args: ["u32"],
		returns: "void",
		threadsafe: true,
	},
);

// Native pointer events from WGPU views. Type: 0 move, 1 down, 2 up,
// 3 wheel, 4 enter, 5 exit. Registered lazily by enableWGPUPointerEvents.
const wgpuPointerCallback = new JSCallback(
	(viewId, type, x, y, buttonOrDx, dy, modifiers) => {
		electrobunEventEmitter.emit(`wgpu-pointer-${viewId}`, {
			type,
			x,
			y,
			buttonOrDx,
			dy,
			modifiers,
		});
	},
	{
		args: ["u32", "u32", "f64", "f64", "f64", "f64", "u32"],
		returns: "void",
		threadsafe: true,
	},
);

// Key events from WGPU views carrying the layout-produced characters.
const wgpuKeyCallback = new JSCallback(
	(viewId, keyCode, modifiers, isDown, isRepeat, charsPtr) => {
		const chars = ffiCStringToString(charsPtr);
		electrobunEventEmitter.emit(`wgpu-key-${viewId}`, {
			keyCode,
			modifiers,
			isDown: Boolean(isDown),
			isRepeat: Boolean(isRepeat),
			chars,
		});
	},
	{
		args: ["u32", "u32", "u32", "u32", "u32", FFIType.cstring],
		returns: "void",
		threadsafe: true,
	},
);

function getNativeTextSymbols() {
	if (!hasFFI) return null;

	const {
		uiMeasureText: measureText,
		uiRasterizeText: rasterizeText,
		uiFreeTextBitmap: freeTextBitmap,
	} = getDarwinNativeWrapperSymbols();
	if (
		typeof measureText !== "function" ||
		typeof rasterizeText !== "function" ||
		typeof freeTextBitmap !== "function"
	) {
		return null;
	}

	return { measureText, rasterizeText, freeTextBitmap };
}

// CoreText-backed text for the UI runtime (macOS native wrapper).
export const nativeText = {
	available(): boolean {
		return getNativeTextSymbols() !== null;
	},
	measure(
		text: string,
		fontName: string,
		size: number,
	): { w: number; h: number; ascent: number } {
		const symbols = getNativeTextSymbols();
		if (!symbols) throw new Error("Native text is unavailable");

		const w = new Float64Array(1);
		const h = new Float64Array(1);
		const ascent = new Float64Array(1);
		symbols.measureText(
			toCString(text),
			toCString(fontName),
			size,
			ptr(w),
			ptr(h),
			ptr(ascent),
		);
		return { w: w[0]!, h: h[0]!, ascent: ascent[0]! };
	},
	rasterize(
		text: string,
		fontName: string,
		size: number,
		scale: number,
	): { width: number; height: number; data: Uint8Array } | null {
		const symbols = getNativeTextSymbols();
		if (!symbols) return null;

		return rasterizeNativeText(symbols, text, fontName, size, scale);
	},
};

let wgpuKeyEventsEnabled = false;
/** Route native key events (with characters) as `wgpu-key-<viewId>`. */
export function enableWGPUKeyEvents(): boolean {
	if (wgpuKeyEventsEnabled) return true;
	if (!hasFFI) return false;
	try {
		const setKeyHandler = getDarwinNativeWrapperSymbols().setWGPUKeyHandler;
		if (typeof setKeyHandler !== "function") {
			return false;
		}
		setKeyHandler(wgpuKeyCallback.ptr);
		wgpuKeyEventsEnabled = true;
		return true;
	} catch {
		return false;
	}
}

// Win32's WM_CHAR stream contains the text produced by the active keyboard
// layout (including composed/dead-key and IME output). It is deliberately
// separate from keyDown, which remains the source of editing/navigation keys.
const windowTextCallback = new JSCallback(
	(windowId, codePoint) => {
		electrobunEventEmitter.emit(`window-text-${windowId}`, {
			text: String.fromCodePoint(codePoint),
		});
	},
	{
		args: ["u32", "u32"],
		returns: "void",
		threadsafe: true,
	},
);

let windowTextEventsEnabled = false;
export function enableWindowTextEvents(): boolean {
	if (windowTextEventsEnabled) return true;
	if (process.platform !== "win32" || !hasFFI) return false;
	try {
		const setHandler =
			getWindowsNativeWrapperSymbols().setWindowTextHandler;
		if (typeof setHandler !== "function") return false;
		setHandler(windowTextCallback.ptr);
		windowTextEventsEnabled = true;
		return true;
	} catch {
		return false;
	}
}

let wgpuPointerEventsEnabled = false;
/**
 * Route native pointer events (move/down/up/wheel/enter/exit) from all WGPU
 * views onto the event emitter as `wgpu-pointer-<viewId>`. Returns false when
 * the native wrapper does not support it (older binaries / other platforms).
 */
export function enableWGPUPointerEvents(): boolean {
	if (wgpuPointerEventsEnabled) return true;
	if (!hasFFI) return false;
	try {
		const setPointerHandler =
			getDarwinNativeWrapperSymbols().setWGPUPointerHandler;
		if (typeof setPointerHandler !== "function") {
			return false;
		}
		setPointerHandler(wgpuPointerCallback.ptr);
		wgpuPointerEventsEnabled = true;
		return true;
	} catch {
		return false;
	}
}

// global event
const windowKeyCallback = new JSCallback(
	(id, keyCode, modifiers, isDown, isRepeat) => {
		const handler = isDown
			? electrobunEventEmitter.events.window.keyDown
			: electrobunEventEmitter.events.window.keyUp;
		const event = handler({
			id,
			keyCode,
			modifiers,
			isRepeat: !!isRepeat,
		});
		electrobunEventEmitter.emitEvent(event);
		electrobunEventEmitter.emitEvent(event, id);
	},
	{
		args: ["u32", "u32", "u32", "u32", "u32"],
		returns: "void",
		threadsafe: true,
	},
);

const mimeTypeCallbackResult = new CStringCallbackResult();
const getMimeType = new JSCallback(
	(filePath) => {
		const _filePath = ffiCStringToString(filePath);
		const mimeType = Bun.file(_filePath).type; // || "application/octet-stream";

		// For this usecase we generally don't want the charset included in the mimetype
		// otherwise it can break. eg: for html with text/javascript;charset=utf-8 browsers
		// will tend to render the code/text instead of interpreting the html.

		return mimeTypeCallbackResult.toPointer(mimeType.split(";")[0]!);
	},
	{
		args: [FFIType.cstring],
		returns: FFIType.cstring,
		// threadsafe: true
	},
);

const htmlCallbackResult = new CStringCallbackResult();
const getHTMLForWebviewSync = new JSCallback(
	(webviewId) => {
		const webview = BrowserView.ensureWrapped(webviewId);

		return htmlCallbackResult.toPointer(webview?.html || "");
	},
	{
		args: [FFIType.u32],
		returns: FFIType.cstring,
		// threadsafe: true
	},
);

if (native) native_.symbols.setJSUtils(getMimeType, getHTMLForWebviewSync);

const viewLifecycleSymbols = optionalSymbols(coreFileName, {
	electrobunSetWebviewLifecycleWakeHandler: { args: [FFIType.ptr], returns: FFIType.u32 },
	electrobunReadWebviewLifecycleEvent: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});

// Older Core versions still support the event stream without snapshots.
const viewStateSymbols = optionalSymbols(coreFileName, {
	electrobunGetWebviewLifecycleState: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});

let viewWake: JSCallback | undefined;
let viewLifecycle: ReturnType<typeof webviewLifecycleObserver> | undefined;
let lifecycleStopped = false;

function stopViewLifecycle() {
	webviewResources.stop();
	downloads.stop();
	webviewPolicy.stop();
	lifecycleStopped = true;
	viewLifecycle?.stop();
}

export function onWebviewLifecycle(handler: WebviewLifecycleHandler): (() => void) | null {
	if (!trusted || lifecycleStopped || !supportsLifecycleWake(process.versions)) return null;
	const api = viewLifecycleSymbols();
	if (!api) return null;
	if (!viewLifecycle) {
		process.once("exit", stopViewLifecycle);
		viewLifecycle = webviewLifecycleObserver(wake => {
			// Queued JS callbacks can outlive an unsubscribe. Keep the trampoline
			// rooted and reuse it across subscriptions for this worker's lifetime.
			viewWake ??= new JSCallback(wake, { args: ["u32"], returns: "void", threadsafe: true });
			if (api.electrobunSetWebviewLifecycleWakeHandler(viewWake.ptr) !== 0) return;
			return {
				read: api.electrobunReadWebviewLifecycleEvent,
				readState: (id, dst, capacity, used) =>
					viewStateSymbols()?.electrobunGetWebviewLifecycleState(id, dst, capacity, used) ?? 1,
				detach: () => api.electrobunSetWebviewLifecycleWakeHandler(null),
			};
		});
	}
	return viewLifecycle.subscribe(handler);
}

export function getWebviewLifecycleState(id: number) {
	return viewLifecycle?.getState(id) ?? null;
}

const launchSymbols = optionalSymbols(coreFileName, {
	electrobunSetLaunchWakeHandler: { args: [FFIType.ptr], returns: FFIType.u32 },
	electrobunReadLaunchEvent: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
});
const loginSymbols = optionalSymbols(coreFileName, {
	electrobunGetLoginItem: { args: [FFIType.ptr], returns: FFIType.u32 },
	electrobunSetLoginItem: { args: [FFIType.bool, FFIType.ptr], returns: FFIType.u32 },
});
const relaunchSymbols = optionalSymbols(coreFileName, {
	electrobunRelaunchApproved: { args: [FFIType.ptr, FFIType.u32], returns: FFIType.u32 },
});
const instanceSymbols = optionalSymbols(coreFileName, {
	electrobunClaimInstance: { args: [FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32 },
	electrobunReleaseInstance: { args: [], returns: FFIType.u32 },
});

// No proxy fallback. Neither launch payloads nor instance ownership belong in a
// carrot or remote view. The old URL callback borrows a pointer only until it
// returns, which is too early for a threadsafe JSCallback to read it.
const trusted = hasFFI && !isCarrotWorker;

const secretSymbols = optionalSymbols(coreFileName, {
	electrobunSecret: {
		args: [FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr, FFIType.u32, FFIType.ptr],
		returns: FFIType.u32,
	},
});
// Deliberately outside ffi.request. No bridge, renderer or native wrapper fallback.
export const Secrets = createSecrets(() => trusted ? secretSymbols()?.electrobunSecret : undefined);

export const launchAPI = {
	get available() { return !!launchWatcher?.attach(); },
	claim: (options: InstanceOptions) =>
		claimInstance(launchWatcher?.attach() ? instanceSymbols() : undefined, options),
	release: () => releaseInstance(trusted ? instanceSymbols() : undefined),
};

let launchWake: JSCallback | undefined;
const launchWatcher = trusted ? watchLaunchEvents(electrobunEventEmitter, wake => {
	const api = launchSymbols();
	if (!api) return;
	launchWake = new JSCallback(wake, { args: [], returns: "void", threadsafe: true });
	if (api.electrobunSetLaunchWakeHandler(launchWake.ptr) !== 0) {
		launchWake.close();
		launchWake = undefined;
		return;
	}
	return api.electrobunReadLaunchEvent;
}) : undefined;

function stopLaunchEvents() {
	launchWatcher?.stop();
	// A wake may already be queued on this worker. Keep the callback rooted
	// through worker teardown and make queued notifications harmless.
	if (launchWake) launchSymbols()?.electrobunSetLaunchWakeHandler(null);
}

if (native) {
	const appReopenCallback = new JSCallback(
		() => {
			if (process.platform === "darwin") {
				core_.symbols.setDockIconVisible(true);
			}
			const handler = electrobunEventEmitter.events.app.reopen;
			const event = handler({});
			electrobunEventEmitter.emitEvent(event);
		},
		{ args: [], returns: "void", threadsafe: true },
	);
	if (process.platform === "darwin") {
		native_.symbols.setAppReopenHandler(appReopenCallback);
	}

	const quitRequestedCallback = new JSCallback(
		() => {
			const { quit } = require("../core/Utils") as typeof import("../core/Utils");
			quit();
		},
		{ args: [], returns: "void", threadsafe: true },
	);
	core_.symbols.setQuitRequestedHandler(quitRequestedCallback);
}

// Keep this callback rooted for the process lifetime. Core owns its payload
// until readOwnedRuntimeCallbackPayload releases it on the runtime thread.
const notificationCallback = new JSCallback(
	(_id, messagePointer) => {
		const json = readOwnedRuntimeCallbackPayload(messagePointer);
		const data = JSON.parse(json);
		if (typeof data.id !== "string" || typeof data.actionIdentifier !== "string") return;
		electrobunEventEmitter.emitEvent(electrobunEventEmitter.events.app.notificationClicked(data));
	},
	{ args: [FFIType.u32, FFIType.ptr], returns: "void", threadsafe: true },
);
export const hasNotificationCallbacks = Boolean(
	native && core_.symbols.setNotificationHandler(notificationCallback),
);

export const GlobalShortcut = createGlobalShortcuts(native ? {
	install(dispatch) {
		const callback = new JSCallback(
			(acceleratorPtr) => dispatch(readOwnedRuntimeCallbackPayload(acceleratorPtr)),
			{ args: [FFIType.ptr], returns: "void", threadsafe: true },
		);
		core_.symbols.setGlobalShortcutCallback(callback);
		return callback;
	},
	register: (key) => native_.symbols.registerGlobalShortcut(toCString(key)),
	unregister: (key) => native_.symbols.unregisterGlobalShortcut(toCString(key)),
	unregisterAll: () => native_.symbols.unregisterAllGlobalShortcuts(),
	isRegistered: (key) => native_.symbols.isGlobalShortcutRegistered(toCString(key)),
} : null);

// Types for Screen API
export interface Rectangle {
	x: number;
	y: number;
	width: number;
	height: number;
}

export interface Display {
	id: number;
	bounds: Rectangle;
	workArea: Rectangle;
	scaleFactor: number;
	isPrimary: boolean;
}

export interface Point {
	x: number;
	y: number;
}

// A wake may already be queued when the last subscriber detaches. Reuse
// the same rooted callback on reattach, and ignore queued wakes at shutdown.
let displayWake: JSCallback | undefined;
const displayEvents = displayObserver(wake => {
	const api = trusted ? displayChange() : undefined;
	if (!api) return;
	if (!wake) return api.electrobunSetDisplayChangeHandler(null);
	displayWake ??= new JSCallback(wake, { args: [], returns: "void", threadsafe: true });
	return api.electrobunSetDisplayChangeHandler(displayWake.ptr);
}, getAllDisplays);

let powerCallback: JSCallback | undefined;
let powerCleanup = false;
function installPowerCleanup() {
	if (powerCleanup) return;
	powerCleanup = true;
	process.once("exit", power.stop);
}

const power = createPower(
	(available, flags, percent) => trusted ? powerSnapshot()?.electrobunGetPowerState(available, flags, percent) : undefined,
	handler => {
		if (!trusted || !powerSnapshot() || !supportsLifecycleWake(process.versions)) return;
		const api = powerEvents();
		if (!api) return;
		if (!handler) return api.electrobunSetPowerEventHandler(null);
		installPowerCleanup();
		powerCallback ??= new JSCallback(handler, {
			args: ["u32", "u32", "u32", "u32"], returns: "void", threadsafe: true,
		});
		return api.electrobunSetPowerEventHandler(powerCallback.ptr);
	},
	() => {
		const api = trusted ? sleepInhibitors() : undefined;
		if (api) installPowerCleanup();
		return api;
	},
);

export const Power = {
	/** Unknown fields are null. Returns null when the system has no power data. */
	getState: power.getState,
	/** Register before reading the initial state. No initial event is emitted.
	 * Returns unsubscribe or null when unavailable. Bun 1.4.4+ or Cottontail. */
	onEvent: power.onEvent,
	/** Prevent idle system sleep, or also display sleep with "display".
	 * Explicit lock and sleep remain available. Call release() in a finally block. */
	acquireSleepInhibitor: power.acquireSleepInhibitor,
};

let appearanceCallback: JSCallback | undefined;
const appearance = createSystemAppearance(
	(available, flags, accent) =>
		trusted ? appearanceSymbols()?.electrobunGetSystemAppearance(available, flags, accent) : undefined,
	handler => {
		const api = trusted ? appearanceSymbols() : undefined;
		if (!api) return;
		if (!handler) return api.electrobunSetSystemAppearanceChangeHandler(null);
		if (!supportsLifecycleWake(process.versions)) return;
		// Native detach cannot cancel notifications already queued on the JS
		// worker. Keep one rooted trampoline for the lifetime of this worker.
		if (!appearanceCallback) {
			appearanceCallback = new JSCallback(handler, {
				args: ["u32", "u32", "u32"], returns: "void", threadsafe: true,
			});
			process.once("exit", appearance.stop);
		}
		return api.electrobunSetSystemAppearanceChangeHandler(appearanceCallback.ptr);
	},
);

export const SystemAppearance = {
	/** Read system preferences without applying an app theme. Null if unavailable. */
	get: appearance.get,
	/**
	 * Subscribe before calling get(). No initial callback. Subsequent changes
	 * may coalesce to the latest preferences. Requires Bun 1.4.4+ or Cottontail.
	 * Returns an unsubscribe function or null when observation is unavailable.
	 */
	onChange: appearance.onChange,
};

function getAllDisplays(): Display[] {
	if (!hasFFI) return [];
	const value = displaySnapshot(displayCopy()?.electrobunCopyDisplayJSON, false, () => core_.symbols.getAllDisplays()?.toString());
	return Array.isArray(value) ? value : [];
}

export const Screen = {
	getPrimaryDisplay: (): Display => {
		const value = hasFFI && displaySnapshot(displayCopy()?.electrobunCopyDisplayJSON, true, () => core_.symbols.getPrimaryDisplay()?.toString());
		if (value && typeof value === "object" && !Array.isArray(value)) return value as Display;
		return {
			id: 0,
			bounds: { x: 0, y: 0, width: 0, height: 0 },
			workArea: { x: 0, y: 0, width: 0, height: 0 },
			scaleFactor: 1,
			isPrimary: true,
		};
	},
	getAllDisplays,

	/** Subscribe before taking the initial snapshot. Returns an unsubscribe function. */
	onDisplaysChanged: displayEvents.subscribe,

	/** Largest logical overlap or nearest display. Ties prefer the primary display. */
	bestDisplay: (rect: Rectangle, displays: readonly Display[] = getAllDisplays()) =>
		bestDisplay(displayGeometry()?.electrobunBestDisplay, rect, displays),

	/** Global logical coordinates to backing pixels relative to this display. */
	logicalToPhysical: (display: Display, rect: Rectangle) =>
		convertRect(displayGeometry()?.electrobunLogicalToPhysical, display, rect),

	/** Display-relative backing pixels to global logical coordinates. */
	physicalToLogical: (display: Display, rect: Rectangle) =>
		convertRect(displayGeometry()?.electrobunPhysicalToLogical, display, rect),

	/**
	 * Get the current cursor position in screen coordinates
	 * @returns Point with x and y coordinates
	 */
	getCursorScreenPoint: (): Point => {
		const jsonStr = hasFFI ? core_.symbols.getCursorScreenPoint() : null;
		if (!jsonStr) {
			return { x: 0, y: 0 };
		}
		try {
			return JSON.parse(jsonStr.toString());
		} catch {
			return { x: 0, y: 0 };
		}
	},

	/**
	 * Capture a rectangular region of the desktop as row-major RGBA pixels.
	 * Coordinates and dimensions use Electrobun's logical screen coordinate
	 * system; fractional origins are aligned down to the logical pixel grid.
	 * On Wayland, the first call starts the desktop's monitor-sharing portal and
	 * returns null until the user approves a monitor and its first frame arrives.
	 * Returns null when capture is unavailable or the rectangle is invalid.
	 */
	captureRegion: (rectangle: Rectangle): Uint8Array | null => {
		const { x, y, width, height } = rectangle;
		if (
			!hasFFI ||
			!Number.isFinite(x) ||
			!Number.isFinite(y) ||
			!Number.isSafeInteger(width) ||
			!Number.isSafeInteger(height) ||
			width <= 0 ||
			height <= 0 ||
			width > 0xffffffff ||
			height > 0xffffffff
		) {
			return null;
		}

		const byteLength = width * height * 4;
		if (!Number.isSafeInteger(byteLength)) return null;
		const originX = Math.floor(x);
		const originY = Math.floor(y);

		try {
			const pixels = new Uint8Array(byteLength);
			const captured = core_.symbols.captureScreenRegion(
				originX,
				originY,
				width,
				height,
				ptr(pixels),
				BigInt(byteLength),
			);
			return captured ? pixels : null;
		} catch {
			return null;
		}
	},

	/**
	 * Get current mouse button bitmask (bit 0 = left, bit 1 = right, bit 2 = middle)
	 */
	getMouseButtons: (): bigint => {
		try {
			return hasFFI ? core_.symbols.getMouseButtons() : BigInt(0);
		} catch {
			return 0n;
		}
	},
};

// Types for Session/Cookie API
export interface Cookie {
	name: string;
	value: string;
	domain?: string;
	path?: string;
	secure?: boolean;
	httpOnly?: boolean;
	sameSite?: "no_restriction" | "lax" | "strict";
	expirationDate?: number; // Unix timestamp in seconds
}

export interface CookieFilter {
	url?: string;
	name?: string;
	domain?: string;
	path?: string;
	secure?: boolean;
	session?: boolean;
}

export type StorageType =
	| "cookies"
	| "localStorage"
	| "sessionStorage"
	| "indexedDB"
	| "webSQL"
	| "cache"
	| "all";

// Bind the network service and the session operations as one feature. Core
// must see every first use before it can allow an immutable configuration.
const networkSymbols = optionalSymbols(coreFileName, {
	...sessionDescriptors,
	electrobunConfigureSessionNetwork: { args: [FFIType.ptr, FFIType.ptr], returns: FFIType.u32 },
	electrobunReadSessionNetwork: {
		args: [FFIType.ptr, FFIType.ptr, FFIType.u32, FFIType.ptr], returns: FFIType.u32,
	},
});
const sessionOperations = () => networkSymbols() ?? native_.symbols;

// Cookies API for a session
class SessionCookies {
	private partitionId: string;

	constructor(partitionId: string) {
		this.partitionId = partitionId;
	}

	/**
	 * Get cookies matching the filter criteria
	 * @param filter - Optional filter to match cookies
	 * @returns Array of matching cookies
	 */
	get(filter?: CookieFilter): Cookie[] {
		const filterJson = JSON.stringify(filter || {});
		const result = sessionOperations().sessionGetCookies(
			toCString(this.partitionId),
			toCString(filterJson),
		);
		if (!result) return [];
		try {
			return JSON.parse(result.toString());
		} catch {
			return [];
		}
	}

	/**
	 * Set a cookie
	 * @param cookie - The cookie to set
	 * @returns true if the cookie was set successfully
	 */
	set(cookie: Cookie): boolean {
		const cookieJson = JSON.stringify(cookie);
		return sessionOperations().sessionSetCookie(
			toCString(this.partitionId),
			toCString(cookieJson),
		);
	}

	/**
	 * Remove a specific cookie
	 * @param url - The URL associated with the cookie
	 * @param name - The name of the cookie
	 * @returns true if the cookie was removed successfully
	 */
	remove(url: string, name: string): boolean {
		return sessionOperations().sessionRemoveCookie(
			toCString(this.partitionId),
			toCString(url),
			toCString(name),
		);
	}

	/**
	 * Clear all cookies for this session
	 */
	clear(): void {
		sessionOperations().sessionClearCookies(toCString(this.partitionId));
	}
}

// Session class representing a storage partition
export type { SessionInstance };
class SessionInstance {
	readonly partition: string;
	readonly cookies: SessionCookies;

	constructor(partition: string) {
		this.partition = partition;
		this.cookies = new SessionCookies(partition);
	}

	/**
	 * Clear storage data for this session
	 * Windows WebView2 does not support clearing only sessionStorage; that type
	 * is ignored. Other requested types are still cleared. Use 'all' for a full reset.
	 * @param types - Array of storage types to clear, or 'all' to clear everything
	 */
	clearStorageData(types: StorageType[] | "all" = "all"): void {
		const typesArray = types === "all" ? ["all"] : types;
		sessionOperations().sessionClearStorageData(
			toCString(this.partition),
			toCString(JSON.stringify(typesArray)),
		);
	}
}

// Cache of session instances
const sessionCache = new Map<string, SessionInstance>();

// Session module for storage/cookie management
export const Session = {
	...createSessionNetwork(() => trusted ? networkSymbols() : undefined),
	/**
	 * Get or create a session for a given partition
	 * @param partition - The partition identifier (e.g., "persist:myapp" or "ephemeral")
	 * @returns Session instance for the partition
	 */
	fromPartition: (partition: string): SessionInstance => {
		let session = sessionCache.get(partition);
		if (!session) {
			session = new SessionInstance(partition);
			sessionCache.set(partition, session);
		}
		return session;
	},

	/**
	 * Get the default session (persist:default partition)
	 */
	get defaultSession(): SessionInstance {
		return Session.fromPartition("persist:default");
	},
};

// DEPRECATED: This callback is no longer used for navigation decisions.
// Navigation rules are now stored in native code and evaluated synchronously
// without calling back to Bun. Use webview.setNavigationRules() instead.
// This callback is kept for FFI signature compatibility but is not called.
const webviewDecideNavigation = new JSCallback(
	(_webviewId, _url) => {
		return true;
	},
	{
		args: [FFIType.u32, FFIType.cstring],
		returns: FFIType.u32,
		threadsafe: true,
	},
);

const webviewEventHandler = (id: number, eventName: string, detail: string) => {
	BrowserView.ensureWrapped(id);

	core_.symbols.dispatchHostWebviewEvent(
		id,
		toCString(eventName),
		toCString(detail),
	);

	const eventMap: Record<string, string> = {
		"will-navigate": "willNavigate",
		"did-navigate": "didNavigate",
		"did-navigate-in-page": "didNavigateInPage",
		"did-commit-navigation": "didCommitNavigation",
		"dom-ready": "domReady",
		"new-window-open": "newWindowOpen",
		"host-message": "hostMessage",
		"download-started": "downloadStarted",
		"download-progress": "downloadProgress",
		"download-completed": "downloadCompleted",
		"download-failed": "downloadFailed",
		"load-started": "loadStarted",
		"load-committed": "loadCommitted",
		"load-finished": "loadFinished",
	};

	const mappedName = eventMap[eventName];
	const handler = mappedName
		? (electrobunEventEmitter.events.webview as Record<string, unknown>)[
				mappedName
			]
		: undefined;

	if (!handler) {
		// console.error(
		// 	"[webviewEventHandler] No handler found for event:",
		// 	eventName,
		// 	"(mapped to:",
		// 	mappedName,
		// 	")",
		// );
		return { success: false };
	}

	// Parse JSON data for events that send JSON
	let parsedDetail = detail;
	if (
		eventName === "new-window-open" ||
		eventName === "host-message" ||
		eventName === "download-started" ||
		eventName === "download-progress" ||
		eventName === "download-completed" ||
		eventName === "download-failed"
	) {
		try {
			parsedDetail = JSON.parse(detail);
		} catch (e) {
			console.error("[webviewEventHandler] Failed to parse JSON:", e);
			// Fallback to string if parsing fails (backward compatibility)
			parsedDetail = detail;
		}
	}

	const event = (
		handler as (data: { detail: string }) => ElectrobunEvent<unknown, unknown>
	)({
		detail: parsedDetail,
	});

	// global event
	electrobunEventEmitter.emitEvent(event);
	electrobunEventEmitter.emitEvent(event, id);
	return { success: true };
};

const webviewEventJSCallback = new JSCallback(
	(id, _eventName, _detail) => {
		let eventName = "";
		let detail = "";

		try {
			eventName = ffiCStringToString(_eventName);
			detail = ffiCStringToString(_detail);
		} catch (err) {
			console.error("[webviewEventJSCallback] Error converting strings:", err);
			console.error("[webviewEventJSCallback] Raw values:", {
				_eventName,
				_detail,
			});
			return;
		}

		webviewEventHandler(id, eventName, detail);
	},
	{
		args: [FFIType.u32, FFIType.cstring, FFIType.cstring],
		returns: FFIType.void,
		threadsafe: true,
	},
);

const hostBridgePostmessageHandler = new JSCallback(
	(id, msg) => {
		try {
			const rawMessage = ffiCStringToString(msg).trim();
			if (!rawMessage || (rawMessage[0] !== "{" && rawMessage[0] !== "[")) {
				return;
			}
			const msgJson = JSON.parse(rawMessage);

			const webview = BrowserView.ensureWrapped(id);
			if (!webview) {
				return;
			}

			webview.rpcHandler?.(msgJson);
		} catch (err) {
			console.error("error sending message to host: ", err);
		}
	},
	{
		args: [FFIType.u32, FFIType.cstring],
		returns: FFIType.void,
		threadsafe: true,
	},
);

// internalRPC (bun <-> browser internal stuff)
// BrowserView.rpc (user defined bun <-> browser rpc unique to each webview)
// nativeRPC (internal bun <-> native rpc)

// eventBridgeHandler: handles ONLY webview events (dom-ready, navigation, etc.)
// This is available on ALL webviews including sandboxed ones.
// It cannot process RPC requests - only event emission.
const eventBridgeHandler = new JSCallback(
	(id: number, msg: Pointer | null) => {
		try {
			if (!msg) return;
			const rawMessage = readOwnedRuntimeCallbackPayload(msg).trim();
			const event = parseWebviewEventBridgeMessage(id, rawMessage);
			if (event) {
				webviewEventHandler(event.id, event.eventName, event.detail);
			}
		} catch (err) {
			console.error("error in eventBridgeHandler: ", err);
		}
	},
	{
		// Keep the owned allocation as a pointer so it can be released after use.
		args: [FFIType.u32, FFIType.ptr],
		returns: FFIType.void,
		threadsafe: true,
	},
);

// internalBridgeHandler: handles internal RPC (webview tags, drag regions, etc.)
// This is only available on trusted (non-sandboxed) webviews.
const internalBridgeHandler = new JSCallback(
	(id: number, msg: Pointer | null) => {
		try {
			if (!msg) return;
			const rawMessage = readOwnedRuntimeCallbackPayload(msg);
			const event = parseWebviewEventBridgeMessage(id, rawMessage.trim());
			if (event) {
				webviewEventHandler(event.id, event.eventName, event.detail);
				return;
			}
			const jsonBatch = JSON.parse(rawMessage);

			if (!Array.isArray(jsonBatch)) return;
			jsonBatch.forEach((msgStr: string) => {
				// if (!msgStr.length) {
				//   console.error('WEBVIEW EVENT SENT TO WEBVIEW TAG BRIDGE HANDLER?', )
				//   return;
				// }
				const msgJson = JSON.parse(msgStr);

				if (msgJson.type === "message") {
					const handler = (
						internalRpcHandlers.message as Record<
							string,
							(params: unknown, sourceId: number) => void
						>
					)[msgJson.id];
					handler?.(msgJson.payload, id);
				} else if (msgJson.type === "request") {
					const handler = (
						internalRpcHandlers.request as Record<
							string,
							(params: unknown) => unknown
						>
					)[msgJson.method];

					const payload = handler?.(msgJson.params);

					const resultObj = {
						type: "response",
						id: msgJson.id,
						success: true,
						payload,
					};
					core_.symbols.sendInternalMessageToWebview(
						msgJson.hostWebviewId,
						toCString(JSON.stringify(resultObj)),
					);
				}
			});
		} catch (err) {
			console.error("error in internalBridgeHandler: ", err);
			// console.log('msgStr: ', id, new CString(msg));
		}
	},
	{
		// Keep the owned allocation as a pointer so it can be released after use.
		args: [FFIType.u32, FFIType.ptr],
		returns: FFIType.void,
		threadsafe: true,
	},
);

const trayItemHandler = new JSCallback(
	(id, action) => {
		// Never let this throw. A raised exception unwinds through the native
		// FFI trampoline (statusItemClicked: in nativeWrapper.mm), which leaves
		// the tray wedged: the click does no work at all and the window keeps
		// presenting its previous frame. The bridge handlers above take the
		// same precaution.
		try {
			// Note: Some invisible character that doesn't appear in .length
			// is causing issues
			const actionString = readOwnedRuntimeCallbackPayload(action).trim();

			// Use shared deserialization method
			const { action: actualAction, data, stale } = deserializeMenuAction(actionString);
			if (stale) return;

			const event = electrobunEventEmitter.events.tray.trayClicked({
				id,
				action: actualAction,
				data, // Always include data property (undefined if no data)
			});

			// Per-tray listeners first: a throwing global listener must not
			// starve the handler the application registered via Tray.on().
			electrobunEventEmitter.emitEvent(event, id);
			electrobunEventEmitter.emitEvent(event);
		} catch (err) {
			console.error("error in trayItemHandler: ", err);
		}
	},
	{
		args: [FFIType.u32, FFIType.ptr],
		returns: FFIType.void,
		threadsafe: true,
	},
);

const applicationMenuHandler = new JSCallback(
	(id, action) => {
		try {
			const actionString = readOwnedRuntimeCallbackPayload(action);

			// Use shared deserialization method
			const { action: actualAction, data, stale } = deserializeMenuAction(actionString);
			if (stale) return;

			const event = electrobunEventEmitter.events.app.applicationMenuClicked({
				id,
				action: actualAction,
				data, // Always include data property (undefined if no data)
			});

			// global event
			electrobunEventEmitter.emitEvent(event);
		} catch (error) {
			console.error("error in applicationMenuHandler:", error);
		}
	},
	{
		args: [FFIType.u32, FFIType.ptr],
		returns: FFIType.void,
		threadsafe: true,
	},
);

const dockMenuHandler = new JSCallback(
	(_id, action) => {
		try {
			const { action: actualAction, data, stale } = deserializeMenuAction(readOwnedRuntimeCallbackPayload(action));
			if (stale) return;
			const event = electrobunEventEmitter.events.app.dockMenuClicked({ action: actualAction, data });
			electrobunEventEmitter.emitEvent(event);
		} catch (error) {
			// Exceptions cannot unwind through AppKit's native menu callback.
			console.error("error in dockMenuHandler:", error);
		}
	},
	{ args: [FFIType.u32, FFIType.ptr], returns: FFIType.void, threadsafe: true },
);

const contextMenuHandler = new JSCallback(
	(_id, action) => {
		try {
			const actionString = readOwnedRuntimeCallbackPayload(action);

			// Use shared deserialization method
			const { action: actualAction, data, stale } = deserializeMenuAction(actionString);
			if (stale) return;

			const event = electrobunEventEmitter.events.app.contextMenuClicked({
				action: actualAction,
				data, // Always include data property (undefined if no data)
			});

			electrobunEventEmitter.emitEvent(event);
		} catch (error) {
			console.error("error in contextMenuHandler:", error);
		}
	},
	{
		args: [FFIType.u32, FFIType.ptr],
		returns: FFIType.void,
		threadsafe: true,
	},
);

type WebviewTagInitParams = {
	url: string | null;
	html: string | null;
	preload: string | null;
	renderer: "native" | "cef";
	partition: string | null;
	frame: { x: number; y: number; width: number; height: number };
	hostWebviewId: number;
	windowId: number;
	navigationRules: string | string[] | null;
	sandbox: boolean;
	transparent: boolean;
	passthrough: boolean;
	spellCheck: boolean;
};

type WgpuTagInitParams = {
	windowId: number;
	frame: { x: number; y: number; width: number; height: number };
	transparent: boolean;
	passthrough: boolean;
};

export const internalRpcHandlers = {
	request: {
		// todo: this shouldn't be getting method, just params.
		webviewTagInit: (params: WebviewTagInitParams) => {
			const {
				hostWebviewId,
				windowId,
				renderer,
				html,
				preload,
				partition,
				frame,
				navigationRules,
				sandbox,
				transparent,
				passthrough,
				spellCheck,
			} = params;

			const url = !params.url && !html ? "https://electrobun.dev" : params.url;

			const webviewForTag = new BrowserView({
				url,
				html,
				preload,
				partition,
				frame,
				hostWebviewId,
				autoResize: false,
				windowId,
				renderer, //: "cef",
				navigationRules: normalizeNavigationRules(navigationRules),
				sandbox,
				startTransparent: transparent,
				startPassthrough: passthrough,
				spellCheck,
			});

			// Emit synchronously before resolving the preload request so callers can
			// attach RPC transport without polling or racing tag initialization.
			emitWebviewTagBrowserViewCreated(webviewForTag);

			return webviewForTag.id;
		},
		wgpuTagInit: (params: WgpuTagInitParams) => {
			const {
				windowId,
				frame,
				transparent,
				passthrough,
			} = params;

			const viewForTag = new WGPUView({
				windowId,
				frame,
				autoResize: false,
				startTransparent: transparent,
				startPassthrough: passthrough,
			});

			return viewForTag.id;
		},
		webviewTagCanGoBack: (params: { id: number }) => {
			return core_.symbols.webviewCanGoBack(params.id);
		},
		webviewTagCanGoForward: (params: { id: number }) => {
			return core_.symbols.webviewCanGoForward(params.id);
		},
		webviewTagSetSpellCheck: (params: { id: number; enabled: boolean }) => {
			return core_.symbols.webviewSetSpellCheck(params.id, params.enabled);
		},
		restoreWindowFocusAfterExternalDrop: (params: { windowId: number }) => {
			if (!getWindowPtr(params.windowId)) return false;
			core_.symbols.activateWindow(params.windowId);
			return true;
		},
	},
	message: {
		webviewTagFocus: (params: { id: number; host: boolean }, sourceId: number) => {
			const child = BrowserView.getById(params.id);
			if (!child || child.hostWebviewId !== sourceId) return;
			(params.host ? BrowserView.getById(sourceId) : child)?.focus();
		},
		webviewTagResize: (params: {
			id: number;
			frame: { x: number; y: number; width: number; height: number };
			masks: string;
		}) => {
			const { x, y, width, height } = params.frame;
			core_.symbols.resizeWebview(
				params.id,
				x,
				y,
				width,
				height,
				toCString(params.masks ?? "[]"),
			);
		},
		wgpuTagResize: (params: {
			id: number;
			frame: { x: number; y: number; width: number; height: number };
			masks: string;
		}) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagResize: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}

			const { x, y, width, height } = params.frame;
			// Keep the JS wrapper's frame current so main-process consumers
			// (e.g. a UI tree mounted into this view) observe tag moves.
			view.frame = { x, y, width, height };
			native_.symbols.resizeWebview(
				view.ptr,
				x,
				y,
				width,
				height,
				toCString(params.masks ?? "[]"),
			);
		},
		uiTagMount: (params: { id: number; name: string }) => {
			// An <electrobun-ui> tag finished creating its native view; let a
			// registered UI root (see electrobun/main/ui registerUIRoot) mount.
			electrobunEventEmitter.emit("ui-tag-mount", {
				id: params.id,
				name: params.name,
			});
		},
		webviewTagUpdateSrc: (params: { id: number; url: string }) => {
			const webview = BrowserView.ensureWrapped(params.id);
			if (webview) {
				webview.url = params.url;
			}
			core_.symbols.loadURLInWebView(params.id, toCString(params.url));
		},
		webviewTagUpdateHtml: (params: { id: number; html: string }) => {
			const webview = BrowserView.ensureWrapped(params.id);
			if (!webview) {
				console.error(`webviewTagUpdateHtml: BrowserView not found for id ${params.id}`);
				return;
			}

			webview.loadHTML(params.html);
			webview.html = params.html;
		},
		webviewTagUpdatePreload: (params: { id: number; preload: string }) => {
			const webview = BrowserView.ensureWrapped(params.id);
			if (webview) {
				webview.preload = params.preload;
			}
			core_.symbols.updatePreloadScriptToWebView(
				params.id,
				toCString("electrobun_custom_preload_script"),
				toCString(params.preload),
				true,
			);
		},
		webviewTagGoBack: (params: { id: number }) => {
			core_.symbols.webviewGoBack(params.id);
		},
		webviewTagGoForward: (params: { id: number }) => {
			core_.symbols.webviewGoForward(params.id);
		},
		webviewTagReload: (params: { id: number }) => {
			core_.symbols.webviewReload(params.id);
		},
		webviewTagRemove: (params: { id: number }) => {
			const webview = BrowserView.ensureWrapped(params.id);
			if (!webview) {
				console.error(`webviewTagRemove: BrowserView not found for id ${params.id}`);
				return;
			}
			webview.remove();
		},
		startWindowMove: (params: {
			id: number;
			mouseDownTimestamp?: number;
			clickCount?: number;
		}) => {
			const windowPtr = getWindowPtr(params.id);
			if (!windowPtr) return;
			const { mouseDownTimestamp, clickCount } = params;
			const startWithEvent = darwinWindowMoveNative?.symbols.startWindowMoveWithEvent;
			if (startWithEvent && typeof mouseDownTimestamp === "number" &&
				Number.isFinite(mouseDownTimestamp) && mouseDownTimestamp > 0 &&
				typeof clickCount === "number" && Number.isInteger(clickCount) &&
				clickCount > 0 && clickCount <= 0xffffffff) {
				startWithEvent(windowPtr, mouseDownTimestamp, clickCount);
				return;
			}
			native_.symbols.startWindowMove(windowPtr);
		},
		stopWindowMove: (_params: unknown) => {
			native_.symbols.stopWindowMove();
		},
		webviewTagSetTransparent: (params: {
			id: number;
			transparent: boolean;
		}) => {
			core_.symbols.webviewSetTransparent(params.id, params.transparent);
		},
		wgpuTagSetTransparent: (params: {
			id: number;
			transparent: boolean;
		}) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagSetTransparent: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}
			native_.symbols.wgpuViewSetTransparent(view.ptr, params.transparent);
		},
		webviewTagSetPassthrough: (params: {
			id: number;
			enablePassthrough: boolean;
		}) => {
			core_.symbols.webviewSetPassthrough(params.id, params.enablePassthrough);
		},
		wgpuTagSetPassthrough: (params: { id: number; passthrough: boolean }) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagSetPassthrough: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}
			native_.symbols.wgpuViewSetPassthrough(view.ptr, params.passthrough);
		},
		webviewTagSetHidden: (params: { id: number; hidden: boolean }) => {
			core_.symbols.webviewSetHidden(params.id, params.hidden);
		},
		wgpuTagSetHidden: (params: { id: number; hidden: boolean }) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagSetHidden: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}
			native_.symbols.wgpuViewSetHidden(view.ptr, params.hidden);
		},
		wgpuTagRemove: (params: { id: number }) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagRemove: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}
			view.remove();
		},
		wgpuTagRunTest: (params: { id: number }) => {
			const view = WGPUView.getById(params.id);
			if (!view?.ptr) {
				console.error(
					`wgpuTagRunTest: WGPUView not found or has no ptr for id ${params.id}`,
				);
				return;
			}
			if (!native?.symbols?.wgpuRunGPUTest) {
				console.error("wgpuTagRunTest: wgpuRunGPUTest not available");
				return;
			}
			native_.symbols.wgpuRunGPUTest(view.ptr);
		},
		webviewTagSetNavigationRules: (params: { id: number; rules: string[] }) => {
			const rulesJson = JSON.stringify(params.rules);
			const webview = BrowserView.ensureWrapped(params.id);
			if (webview) {
				webview.navigationRules = rulesJson;
			}
			core_.symbols.setWebviewNavigationRules(params.id, toCString(rulesJson));
		},
		webviewTagFindInPage: (params: {
			id: number;
			searchText: string;
			forward: boolean;
			matchCase: boolean;
		}) => {
			core_.symbols.webviewFindInPage(
				params.id,
				toCString(params.searchText),
				params.forward,
				params.matchCase,
			);
		},
		webviewTagStopFind: (params: { id: number }) => {
			core_.symbols.webviewStopFind(params.id);
		},
		webviewTagOpenDevTools: (params: { id: number }) => {
			core_.symbols.webviewOpenDevTools(params.id);
		},
		webviewTagCloseDevTools: (params: { id: number }) => {
			core_.symbols.webviewCloseDevTools(params.id);
		},
		webviewTagToggleDevTools: (params: { id: number }) => {
			core_.symbols.webviewToggleDevTools(params.id);
		},
		webviewTagExecuteJavascript: (params: { id: number; js: string }) => {
			core_.symbols.evaluateJavaScriptWithNoCompletion(
				params.id,
				toCString(params.js),
			);
		},
		webviewEvent: (params: unknown) => {
			console.log("-----------------+webviewEvent", params);
		},
	},
};

// todo: consider renaming to TrayMenuItemConfig
export type MenuItemConfig =
	| { type: "divider" | "separator" }
	| {
			type: "normal";
			label: string;
			tooltip?: string;
			action?: string;
			data?: any;
			submenu?: Array<MenuItemConfig>;
			enabled?: boolean;
			checked?: boolean;
			hidden?: boolean;
	  };

export type ApplicationMenuItemConfig =
	| { type: "divider" | "separator" }
	| {
			type?: "normal";
			label: string;
			tooltip?: string;
			action?: string;
			data?: any;
			submenu?: Array<ApplicationMenuItemConfig>;
			enabled?: boolean;
			checked?: boolean;
			hidden?: boolean;
			accelerator?: string;
	  }
	| {
			type?: "normal";
			label?: string;
			tooltip?: string;
			role?: string;
			data?: any;
			submenu?: Array<ApplicationMenuItemConfig>;
			enabled?: boolean;
			checked?: boolean;
			hidden?: boolean;
			accelerator?: string;
	  };
