// Shared by the cross-bundler and Hutch. Never instantiate or run user code
// while choosing a host. A new import always opts back into the full runtime.
import { existsSync, lstatSync, readFileSync, realpathSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const sceneImports = new Set([
  'env.abort', 'hop.window', 'hop.size', 'hop.transparent', 'hop.alwaysOnTop',
  'hop.pointerPassthrough', 'hop.move', 'hop.tray', 'hop.trayItem', 'hop.trayCheckbox',
  'hop.cursorPoint', 'hop.displays', 'hop.input', 'hop.resource', 'hop.indexed', 'hop.submit',
])

// The UI runner still includes the core, browser and all desktop services.
// Keep dynamic secondary window templates and unknown imports on the full host.
const uiImports = new Set([
  'updater', 'displays', 'windowFrame', 'windowCommand', 'cursorPoint',
  'httpRequest', 'httpStatus', 'httpRead', 'httpRelease', 'sidecar',
  'socketConnect', 'socketRead', 'socketWrite', 'socketClose', 'quit',
  'requestQuit', 'appLifecycle', 'saveAs', 'fileDrag', 'onQuitRequested',
  'setExitOnLastWindowClosed', 'buildInfo', 'installationId', 'captureScreenRegion', 'dockIcon',
  'minimize', 'maximize', 'restore', 'focus', 'center',
  'fullscreen', 'move', 'resize', 'setTitle', 'notify',
  'setApplicationMenu', 'showContextMenu', 'showMessageBox', 'openFileDialog', 'dialogPath',
  'sessionRequest', 'sessionResult', 'onReady', 'scheduleTimer', 'cancelTimer',
  'onOpenURL', 'claimInstance', 'releaseInstance', 'onLaunch', 'launchEventJSON',
  'onReopen', 'openedURL', 'windowState', 'clipboardFormats', 'isShortcutRegistered',
  'unregisterShortcut', 'unregisterAllShortcuts', 'clipboardReadText', 'nativeImage', 'clipboardImage',
  'clipboardReadHTML', 'clipboardWriteHTML', 'clipboardClear', 'show', 'hide',
  'alwaysOnTop', 'transparent', 'pointerPassthrough', 'size', 'shortcut',
  'sampleColor', 'applications', 'launchApplication', 'openExternal', 'clipboardWriteText',
  'file', 'asset', 'pickPaths', 'pickedPath', 'appDataPath',
  'systemPath', 'shellPath', 'powerCommand', 'trayCommand', 'trayBounds',
  'createTray', 'trayControl', 'trayAction', 'trayFrame', 'trayEventAction',
  'showNotification', 'notificationCapabilities', 'showNotificationWithOptions', 'onNotificationClick', 'notificationClick',
  'insights', 'closeWindow', 'readValue', 'setValue', 'browserView',
  'browserViewEvent', 'browserViewOutput', 'navigate', 'back', 'forward',
  'reload', 'window', 'tray', 'trayItem', 'trayCheckbox',
  'signal', 'text',
])

export function canUseUIRunner(module, resources) {
  const symbols = WebAssembly.Module.exports(module)
  if (!symbols.some(x => x.kind === 'function' && x.name === 'start') ||
      symbols.some(x => x.name === 'frame')) return false
  for (const item of WebAssembly.Module.imports(module)) {
    if (item.kind !== 'function') return false
    if (item.module === 'env' && item.name === 'abort') continue
    if (item.module !== 'hop' || !uiImports.has(item.name)) return false
  }
  const view = text(resources, 'view.html')
  return view !== null && !/gpuview/i.test(view)
}

function text(resources, name) {
  const file = join(resources, name)
  const stat = lstatSync(file, { throwIfNoEntry: false })
  if (!stat) return ''
  if (!stat.isFile()) throw Error('Unexpected Spark resource: ' + name)
  if (stat.size > 16384) return null
  return readFileSync(file, 'utf8').trim()
}

// Only a bare, full-window scene is equivalent to the native drawable.
// Unknown CSS, attributes, additional nodes or content require the layout engine.
export function fullRuntimeReason(module, resources) {
  const imports = new Set()
  for (const item of WebAssembly.Module.imports(module)) {
    if (item.module === 'hop' && ['text', 'signal', 'readValue', 'setValue'].includes(item.name))
      return 'GPU UI bindings'
    const key = item.module + '.' + item.name
    if (item.kind !== 'function' || !sceneImports.has(key) || imports.has(key))
      return 'unsupported import ' + JSON.stringify(key.slice(0, 96))
    imports.add(key)
  }
  if (!imports.has('hop.submit') && !imports.has('hop.indexed')) return 'no Thunder scene'
  const symbols = WebAssembly.Module.exports(module)
  for (const name of ['start', 'frame'])
    if (!symbols.some(x => x.name === name && x.kind === 'function')) return 'missing ' + name
  const view = text(resources, 'view.html')
  if (!/^<gpuview(?:\s+id\s*=\s*(?:"[\w-]+"|'[\w-]+'))?\s*(?:\/>|>\s*<\/gpuview>)$/.test(view))
    return 'view requires GPU UI'
  const css = text(resources, 'style.css')
  if (css === null || !/^(?:body\s*\{\s*margin\s*:\s*0\s*;\s*(?:background\s*:\s*transparent\s*;?\s*)?\}\s*)?(?:gpuview\s*\{\s*(?:display\s*:\s*block\s*;\s*)?width\s*:\s*100vw\s*;\s*height\s*:\s*100vh\s*;?\s*\})?$/.test(css))
    return 'styles require GPU UI'
  return null
}

// A devkit may be reached through a project symlink. A missed CLI dispatch
// must never look like a successful compact selection to Hutch.
const entry = process.argv[1]
if (entry && existsSync(entry) && import.meta.url === pathToFileURL(realpathSync(entry)).href) {
  const [, , file, resources] = process.argv
  const module = new WebAssembly.Module(readFileSync(file))
  // Hutch distinguishes scene (0), full (2) and UI (3) from tool failures.
  if (canUseUIRunner(module, resources)) process.exitCode = 3
  else {
    const reason = fullRuntimeReason(module, resources)
    if (reason) {
      console.error(reason)
      process.exitCode = 2
    }
  }
}
