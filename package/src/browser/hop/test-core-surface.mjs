// Review guard for API growth. This inventory does not prove runtime behavior.
// Keep the public compatibility guide and Kitchen cases in sync with changes.
import { strict as assert } from 'node:assert'
import { readFileSync } from 'node:fs'

export const read = path => readFileSync(new URL('../../sdks/' + path, import.meta.url), 'utf8')
const names = (src, pattern) => Array.from(src.matchAll(pattern), m => m[1])
export function review(label, actual, groups) {
  const expected = Object.values(groups).flatMap(s => s.trim().split(/\s+/))
  assert.deepEqual(actual.sort(), expected.sort(), label + ' changed. Review Spark coverage, tests and compatibility guide.')
  console.log(label, actual.length, 'entries reviewed')
}

const core = read('zig/electrobun.zig').match(/pub const Core = struct \{([\s\S]*?)^};/m)[1]
review('Zig Core', names(core, /^    pub fn (\w+)\(/gm), {
  windows: `createWindow setWindowTitle minimizeWindow restoreWindow isWindowMinimized maximizeWindow
    unmaximizeWindow isWindowMaximized setWindowFullScreen isWindowFullScreen setWindowAlwaysOnTop
    isWindowAlwaysOnTop setWindowVisibleOnAllWorkspaces isWindowVisibleOnAllWorkspaces showWindow
    activateWindow hideWindow isWindowVisible setWindowButtonPosition getWindowButtonPosition centerWindow
    setWindowPosition setWindowSize setWindowFrame getWindowFrame closeWindow requestWindowClose
    getWindowContentBounds listWindowIds setWindowContentLimits setWindowParent setWindowResizable`,
  views: `createWebview resizeWebview getWebviewLifecycleState loadURLInWebview updatePreloadScriptToWebview canWebviewGoBack
    canWebviewGoForward webviewFocus webviewGoBack webviewGoForward reloadWebview removeWebview setWebviewTransparent
    setWebviewPassthrough setWebviewHidden setWebviewSpellCheck setWebviewNavigationRules webviewFindInPage
    webviewStopFind openWebviewDevTools closeWebviewDevTools toggleWebviewDevTools setWebviewPageZoom
    getWebviewPageZoom evaluateJavaScriptWithNoCompletion sendMessageToWebview
    setWebviewLifecycleWakeHandler readWebviewLifecycleEvent`,
  hostResources: `beginWebviewResourceResponse cancelWebviewResource createResourceWebview readWebviewResourceEvent writeWebviewResource`,
  hostNetwork: `configureSessionNetwork readSessionNetwork`,
  nativeImages: `createImage decodeImage setTrayNativeImage writeClipboardImage`,
  scopedOutput: `getWebviewOutputDocument startWebviewOutputForDocument cancelWebviewOutput readWebviewOutput releaseWebviewOutput startWebviewOutput webviewOutputCapabilities`,
  trustedDownloads: `configureWebviewDownloads controlWebviewDownload readWebviewDownload`,
  bundledMarkupOnly: 'loadHTMLInWebview setWebviewHTMLContent',
  // Save As grants one writable destination and drops grant read handles.
  // The host retains Core tokens, paths, release and cancellation duties.
  scopedFiles: `saveAs readSaveAs cancelSaveAs releaseSaveAs
    setFileDrop readFileDrop dragFiles readDragFiles releaseDragFiles`,
  launch: `claimInstance releaseInstance setLaunchWakeHandler readLaunchEvent getLoginItem setLoginItem relaunch`,
  appearance: `getSystemAppearance setSystemAppearanceChangeHandler`,
  power: `acquireSleepInhibitor getPowerState releaseSleepInhibitor setPowerEventHandler`,
  tray: `getTrayBoundsLogical getTrayPopupBounds popupTrayMenu setTrayClickHandler setTrayMenuTrigger setTrayTooltip updateTrayMenuJson`,
  displays: `bestDisplay logicalToPhysical physicalToLogical setDisplayChangeHandler`,
  notifications: `notificationCapabilities setNotificationHandler showNotificationWithOptions`,
  desktop: `createTray setTrayImage setTrayMenuJson clipboardReadPNG clipboardWritePNG
    setApplicationMenuJson showContextMenuJson showTray hideTray setTrayTitle getTrayBounds
    removeTray setDockIconVisible isDockIconVisible getPrimaryDisplay getAllDisplays getCursorScreenPoint
    captureScreenRegion moveToTrash showItemInFolder openExternal openPath openFileDialog openFileDialogPaths
    showMessageBox showNotification setGlobalShortcutCallback registerGlobalShortcut unregisterGlobalShortcut
    unregisterAllGlobalShortcuts isGlobalShortcutRegistered clipboardReadText clipboardWriteText clipboardClear
    clipboardAvailableFormatsCsv sessionGetCookies sessionSetCookie sessionRemoveCookie sessionClearCookies
    sessionClearStorageData setURLOpenHandler setAppReopenHandler setQuitRequestedHandler setExitOnLastWindowClosed quitGracefully`,
  services: `startSidecar getInstallationId insightsTrack insightsTrackJson insightsIdentify insightsReset insightsSetEnabled
    insightsGetInstallationId insightsFlush updaterAvailable updaterCheck updaterDownload updaterRequestApply
    updaterApproveApply updaterReconcile updaterCancel updaterGetState updaterGetEvents`,
  // Moving a live native child changes window ownership and bridge routing.
  hostViewTransfer: 'moveWebviewToWindow moveWGPUViewToWindow',
  hostOwned: `getSecret setSecret deleteSecret freeSecret
    readClipboard writeClipboard readClipboardFiles
    createPolicyWebview readWebviewRequest replyWebviewRequest
    load close setWebviewHostTransportEnabled configureWebviewRuntimeFromExecutableDir defaultWindowStyle
    sendHostMessageToWebview popNextQueuedHostMessage freeCoreString installationConfigure installationConfigureJson
    insightsConfigure insightsConfigureJson insightsShutdown updaterConfigure updaterRequestJson updaterGetStateJson
    updaterGetEventsJson updaterShutdown sendInternalMessageToWebview freeDialogPaths stopEventLoop
    waitForShutdownComplete forceExit runMainThread`,
  dawnOnly: `createWGPUView setWGPUViewFrame resizeWGPUView setWGPUViewTransparent setWGPUViewPassthrough
    setWGPUViewHidden removeWGPUView getWGPUViewPointer getWGPUViewNativeHandle runWGPUViewTest
    toggleWGPUViewTestShader wgpuCreateSurfaceForView wgpuCreateAdapterDeviceMainThread wgpuSurfaceConfigureMainThread
    wgpuSurfaceGetCurrentTextureMainThread wgpuSurfacePresentMainThread`,
})
