// The dependency-free Zig inventory also runs in the local release preflight.
import { read, review } from './test-core-surface.mjs'
import { build } from 'esbuild'

// Ask esbuild for every runtime export, including named
// re-exports and aliases. No FFI or desktop code executes during this check.
async function runtimeExports(file) {
  const { metafile } = await build({
    stdin: { contents: read(file), loader: 'ts', sourcefile: file },
    format: 'esm', write: false, metafile: true,
    tsconfigRaw: { compilerOptions: { verbatimModuleSyntax: true } },
  })
  return Object.values(metafile.outputs)[0].exports.filter(name => name !== 'default')
}

review('Bun named runtime exports', await runtimeExports('main/index.ts'), {
  imageHandles: "NativeImage",
  hostOwned: "Secrets",
  counterparts: 'BrowserWindow WindowState BrowserView Tray Updater Insights ApplicationMenu ContextMenu GlobalShortcut Screen Power SystemAppearance Session',
  partial: 'GpuWindow Utils Dock PATHS BuildConfig app',
  // Spark exposes status codes and byte streams via sidecarStart/read/write.
  sidecarStreams: 'Sidecar',
  bunSidecarProtocol: 'encodeSidecarFrame SidecarFrameDecoder SidecarRPC SidecarRPCError',
  statusInsteadOfExceptions: 'SidecarError DesktopError InstanceError',
  bundledPageRPC: 'createRPC defineElectrobunRPC',
  bunTransport: 'Socket',
  dawnOnly: 'WGPUView WGPU webgpu WGPUBridge',
  bunnyEars: 'Carrots',
})
review('Bun Utils', await runtimeExports('main/core/Utils.ts'), {
  counterparts: `moveToTrash showItemInFolder openExternal openPath setDockIconVisible isDockIconVisible
    showNotification quit openFileDialog showMessageBox clipboardReadText clipboardWriteText clipboardClear
    clipboardAvailableFormats clipboardReadImage clipboardWriteImage paths screenCapture`,
  guestHandles: 'listWindowIds saveAs',
  nativeLifecycle: 'getLoginItem setLoginItem relaunch',
  lifecycleDifferences: 'requestQuitApproval cancelQuitApproval quitAfterApproval',
  desktopNotifications: 'onNotificationClick notificationCapabilities',
  nativeHostOnly: "getSystemInfo onClipboardChange setAppearance",
  hostOwned: "clipboardRead clipboardWrite resolveInstalledRootNameForPaths",
})
