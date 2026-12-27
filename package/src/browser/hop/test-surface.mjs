// Review guard for API growth. This inventory does not prove runtime behavior.
// Keep the public compatibility guide and Kitchen cases in sync with changes.
import { strict as assert } from 'node:assert'
import { readFileSync } from 'node:fs'

const read = path => readFileSync(new URL('../../sdks/' + path, import.meta.url), 'utf8')
const names = (src, pattern) => Array.from(src.matchAll(pattern), m => m[1])
function review(label, actual, groups) {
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
    setWindowPosition setWindowSize setWindowFrame getWindowFrame closeWindow requestWindowClose`,
  views: `createWebview resizeWebview loadURLInWebview updatePreloadScriptToWebview canWebviewGoBack
    canWebviewGoForward webviewFocus webviewGoBack webviewGoForward reloadWebview removeWebview setWebviewTransparent
    setWebviewPassthrough setWebviewHidden setWebviewSpellCheck setWebviewNavigationRules webviewFindInPage
    webviewStopFind openWebviewDevTools closeWebviewDevTools toggleWebviewDevTools setWebviewPageZoom
    getWebviewPageZoom evaluateJavaScriptWithNoCompletion sendMessageToWebview
    setWebviewLifecycleWakeHandler readWebviewLifecycleEvent`,
  bundledMarkupOnly: 'loadHTMLInWebview setWebviewHTMLContent',
  desktop: `createTray setApplicationMenuJson showContextMenuJson showTray hideTray setTrayTitle getTrayBounds
    removeTray setDockIconVisible isDockIconVisible getPrimaryDisplay getAllDisplays getCursorScreenPoint
    captureScreenRegion moveToTrash showItemInFolder openExternal openPath openFileDialog openFileDialogPaths
    showMessageBox showNotification setGlobalShortcutCallback registerGlobalShortcut unregisterGlobalShortcut
    unregisterAllGlobalShortcuts isGlobalShortcutRegistered clipboardReadText clipboardWriteText clipboardClear
    clipboardAvailableFormatsCsv sessionGetCookies sessionSetCookie sessionRemoveCookie sessionClearCookies
    sessionClearStorageData setURLOpenHandler setAppReopenHandler setQuitRequestedHandler setExitOnLastWindowClosed quitGracefully`,
  services: `getInstallationId insightsTrack insightsTrackJson insightsIdentify insightsReset insightsSetEnabled
    insightsGetInstallationId insightsFlush updaterAvailable updaterCheck updaterDownload updaterRequestApply
    updaterApproveApply updaterReconcile updaterCancel updaterGetState updaterGetEvents`,
  hostOwned: `load close setWebviewHostTransportEnabled configureWebviewRuntimeFromExecutableDir defaultWindowStyle
    sendHostMessageToWebview popNextQueuedHostMessage freeCoreString installationConfigure installationConfigureJson
    insightsConfigure insightsConfigureJson insightsShutdown updaterConfigure updaterRequestJson updaterGetStateJson
    updaterGetEventsJson updaterShutdown sendInternalMessageToWebview freeDialogPaths stopEventLoop
    waitForShutdownComplete forceExit runMainThread`,
  dawnOnly: `createWGPUView setWGPUViewFrame resizeWGPUView setWGPUViewTransparent setWGPUViewPassthrough
    setWGPUViewHidden removeWGPUView getWGPUViewPointer getWGPUViewNativeHandle runWGPUViewTest
    toggleWGPUViewTestShader wgpuCreateSurfaceForView wgpuCreateAdapterDeviceMainThread wgpuSurfaceConfigureMainThread
    wgpuSurfaceGetCurrentTextureMainThread wgpuSurfacePresentMainThread`,
})

const bun = read('main/index.ts')
const block = bun.match(/^export \{([\s\S]*?)^};/m)[1]
review('Bun named runtime exports', [
  ...names(bun, /^export (?:const|function|class) (\w+)/gm),
  ...block.split(',').map(v => v.trim()).filter(v => v && !v.startsWith('type ')),
], {
  counterparts: 'BrowserWindow BrowserView Tray Updater Insights ApplicationMenu ContextMenu GlobalShortcut Screen Session',
  partial: 'GpuWindow Utils Dock PATHS BuildConfig app',
  bundledPageRPC: 'createRPC defineElectrobunRPC',
  bunTransport: 'Socket',
  dawnOnly: 'WGPUView WGPU webgpu WGPUBridge',
  bunnyEars: 'Carrots',
})
review('Bun Utils', names(read('main/core/Utils.ts'), /^export (?:const|function) (\w+)/gm), {
  counterparts: `moveToTrash showItemInFolder openExternal openPath setDockIconVisible isDockIconVisible
    showNotification quit openFileDialog showMessageBox clipboardReadText clipboardWriteText clipboardClear
    clipboardAvailableFormats clipboardReadImage clipboardWriteImage paths screenCapture`,
  lifecycleDifferences: 'requestQuitApproval cancelQuitApproval quitAfterApproval',
  desktopNotifications: 'onNotificationClick notificationCapabilities',
  hostOwned: 'resolveInstalledRootNameForPaths',
})
