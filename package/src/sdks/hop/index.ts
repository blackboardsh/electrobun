// Hop desktop bindings. Shared application logic can omit this module.
@external("hop", "window")
export declare function window(title: string): void
@external("hop", "tray")
export declare function tray(label: string): void
@external("hop", "signal")
export declare function signal(name: string, value: f64): void

@external("hop", "text")
export declare function text(name: string, value: string): void

// Handlers are named zero-argument exports. Re-registering a handler
// updates its existing menu entry without changing the order.
@external("hop", "trayItem")
export declare function trayItem(label: string, handler: string): void
@external("hop", "trayCheckbox")
export declare function trayCheckbox(label: string, handler: string, checked: bool): void

// Native child windows use sandboxed bundled pages. Titles identify windows.
@external("hop", "openWindow")
export declare function openWindow(title: string, url: string): void
@external("hop", "closeWindow")
export declare function closeWindow(title: string): void
@external("hop", "navigate")
export declare function navigate(url: string): void
@external("hop", "back")
export declare function back(): void
@external("hop", "forward")
export declare function forward(): void
@external("hop", "reload")
export declare function reload(): void

@external("hop", "readValue")
declare function readValue(id: string, ptr: usize, capacity: i32): i32

export function value(id: string): string {
  const buffer = new Uint8Array(8192)
  const n = readValue(id, buffer.dataStart, buffer.length)
  return n > 0 ? String.UTF8.decodeUnsafe(buffer.dataStart, n) : ""
}

@external("hop", "setValue")
export declare function setValue(id: string, value: string): void

@external("hop", "clipboardWriteText")
export declare function clipboardWriteText(value: string): void
@external("hop", "openExternal")
export declare function openExternal(url: string): void
@external("hop", "launchApplication")
export declare function launchApplication(name: string): void
@external("hop", "applications")
declare function applicationNames(dest: usize, capacity: i32): i32

export function applications(): string[] {
  const buffer = new Uint8Array(65536)
  const n = applicationNames(buffer.dataStart, buffer.length)
  return n > 0 ? String.UTF8.decodeUnsafe(buffer.dataStart, n).split("\n") : []
}

// Only files staged by build.copy into assets/ are addressable.
@external("hop", "asset")
declare function readAsset(path: string, dest: usize, capacity: i32): i32
export function asset(path: string): Uint8Array {
  const size = readAsset(path, 0, 0)
  if (size <= 0) return new Uint8Array(0)
  const bytes = new Uint8Array(size)
  if (readAsset(path, bytes.dataStart, size) != size) return new Uint8Array(0)
  return bytes
}

// Set these options during start(), before the host creates the window.
@external("hop", "alwaysOnTop")
export declare function alwaysOnTop(enabled: bool): void
@external("hop", "transparent")
export declare function transparent(enabled: bool): void
@external("hop", "size")
export declare function size(width: f32, height: f32): void
@external("hop", "shortcut")
export declare function shortcut(keys: string, handler: string): void
@external("hop", "show")
export declare function show(): void
@external("hop", "hide")
export declare function hide(): void
@external("hop", "sampleColor")
export declare function sampleColor(handler: string): void

// Window actions are delivered on the host event loop after the current callback.
@external("hop", "minimize")
export declare function minimize(): void
@external("hop", "maximize")
export declare function maximize(): void
@external("hop", "restore")
export declare function restore(): void
@external("hop", "center")
export declare function center(): void
@external("hop", "focus")
export declare function focus(): void
@external("hop", "fullscreen")
export declare function fullscreen(enabled: bool): void
@external("hop", "move")
export declare function move(x: i32, y: i32): void
@external("hop", "resize")
export declare function resize(width: i32, height: i32): void
@external("hop", "setTitle")
export declare function setTitle(title: string): void
@external("hop", "notify")
export declare function notify(title: string, body: string): void
@external("hop", "clipboardReadText")
declare function readClipboard(dest: usize, capacity: i32): i32
export function clipboardReadText(): string {
  const buffer = new Uint8Array(65536)
  const n = readClipboard(buffer.dataStart, buffer.length)
  return n > 0 ? String.UTF8.decodeUnsafe(buffer.dataStart, n) : ""
}
@external("hop", "clipboardClear")
export declare function clipboardClear(): void

// Logical coordinates. The host writes records into guest memory and never
// returns a pointer into the native process or the browser.
export class Point {
  constructor(public x: f64, public y: f64) {}
}
export class Rect {
  constructor(public x: f64, public y: f64, public width: f64, public height: f64) {}
}
export class Display {
  constructor(
    public id: i64,
    public bounds: Rect,
    public workArea: Rect,
    public scaleFactor: f64,
    public isPrimary: bool,
  ) {}
}

@external("hop", "displays")
declare function readDisplays(dest: usize, capacity: i32, primary: bool): i32
@external("hop", "windowFrame")
declare function readWindowFrame(dest: usize): i32
@external("hop", "cursorPoint")
declare function readCursorPoint(dest: usize): bool
@external("hop", "quit")
export declare function quit(): void

function rectAt(a: Float64Array, i: i32): Rect {
  return new Rect(a[i], a[i+1], a[i+2], a[i+3])
}
function displayAt(a: Float64Array, i: i32): Display {
  return new Display(i64(a[i]), rectAt(a, i+1), rectAt(a, i+5), a[i+9], a[i+10] != 0)
}
export function getPrimaryDisplay(): Display | null {
  const a = new Float64Array(11)
  if (readDisplays(a.dataStart, 1, true) != 1) return null
  return displayAt(a, 0)
}
export function getAllDisplays(): Display[] {
  const a = new Float64Array(11 * 32)
  const n = readDisplays(a.dataStart, 32, false)
  const result = new Array<Display>()
  for (let i = 0; i < n; i++) result.push(displayAt(a, i * 11))
  return result
}
export function getCursorScreenPoint(): Point | null {
  const a = new Float64Array(2)
  if (!readCursorPoint(a.dataStart)) return null
  return new Point(a[0], a[1])
}
export function getWindowFrame(): Rect | null {
  const a = new Float64Array(4)
  if (!readWindowFrame(a.dataStart)) return null
  return rectAt(a, 0)
}

// Private app storage and files explicitly selected using openFileDialog.
@external("hop", "file")
declare function storageAccess(op: i32, path: string, ptr: usize, size: i32): i32

function storageRead(op: i32, path: string): Uint8Array | null {
  const size = storageAccess(op, path, 0, 0)
  if (size < 0 || size > 8388608) return null
  const bytes = new Uint8Array(size)
  if (storageAccess(op + 1, path, bytes.dataStart, size) != size) return null
  return bytes
}

export function fileExists(path: string): bool {
  return storageAccess(0, path, 0, 0) >= 0
}

export function readFile(path: string): Uint8Array | null {
  return storageRead(0, path)
}

export function readTextFile(path: string): string | null {
  const bytes = readFile(path)
  return bytes == null ? null : String.UTF8.decodeUnsafe(bytes.dataStart, bytes.length)
}

export function writeFile(path: string, bytes: Uint8Array): bool {
  return storageAccess(2, path, bytes.dataStart, bytes.length) == 0
}

export function writeTextFile(path: string, text: string): bool {
  return writeFile(path, Uint8Array.wrap(String.UTF8.encode(text)))
}

export function removeFile(path: string): bool {
  return storageAccess(3, path, 0, 0) == 0
}

export function listFiles(path: string = ""): string[] {
  const bytes = storageRead(4, path)
  if (bytes == null || bytes.length == 0) return new Array<string>()
  return String.UTF8.decodeUnsafe(bytes.dataStart, bytes.length).split("\n").sort()
}

// Responses remain available until httpRelease. Up to eight requests may be
// pending or retained at once. A zero id means the request wasn't queued.
@external("hop", "httpRequest")
declare function sendRequest(method: string, url: string, handler: string, body: string, headers: string): i32
export function httpRequest(method: string, url: string, handler: string, body: string = "", headers: string = ""): i32 {
  return sendRequest(method, url, handler, body, headers)
}
@external("hop", "httpStatus")
export declare function httpStatus(id: i32): i32
@external("hop", "httpRead")
declare function readResponse(id: i32, ptr: usize, capacity: i32): i32
export function httpBytes(id: i32): Uint8Array {
  const size = readResponse(id, 0, 0)
  if (size <= 0 || size > 1048576) return new Uint8Array(0)
  const bytes = new Uint8Array(size)
  return readResponse(id, bytes.dataStart, size) == size ? bytes : new Uint8Array(0)
}
export function httpText(id: i32): string {
  return String.UTF8.decode(httpBytes(id).buffer)
}
@external("hop", "httpRelease")
export declare function httpRelease(id: i32): void

// Menu actions and lifecycle handlers are zero-argument exports.
@external("hop", "setApplicationMenu")
export declare function setApplicationMenu(json: string): void
@external("hop", "showContextMenu")
export declare function showContextMenu(json: string): void
@external("hop", "onReady")
export declare function onReady(handler: string): void
@external("hop", "onReopen")
export declare function onReopen(handler: string): void
@external("hop", "onOpenURL")
export declare function onOpenURL(handler: string): void
@external("hop", "openedURL")
declare function readOpenedURL(ptr: usize, capacity: i32): i32
export function openedURL(): string {
  const out = new Uint8Array(65536)
  const n = readOpenedURL(out.dataStart, out.length)
  return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n) : ""
}

// Resolve modal dialogs after returning to the native event loop.
@external("hop", "showMessageBox")
export declare function showMessageBox(title: string, message: string, buttonsCSV: string, handler: string): void
@external("hop", "openFileDialog")
declare function selectFile(handler: string, allowedTypesCSV: string): void
export function openFileDialog(handler: string, allowedTypesCSV: string = "*"): void {
  selectFile(handler, allowedTypesCSV)
}
@external("hop", "dialogPath")
declare function readDialogPath(ptr: usize, capacity: i32): i32
export function dialogPath(): string {
  const out = new Uint8Array(65536)
  const n = readDialogPath(out.dataStart, out.length)
  return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n) : ""
}

@external("hop", "windowState")
declare function windowState(): i32
export function isVisible(): bool { return (windowState() & 1) != 0 }
export function isMinimized(): bool { return (windowState() & 2) != 0 }
export function isMaximized(): bool { return (windowState() & 4) != 0 }
export function isFullscreen(): bool { return (windowState() & 8) != 0 }
export function isAlwaysOnTop(): bool { return (windowState() & 16) != 0 }

@external("hop", "unregisterShortcut")
export declare function unregisterShortcut(keys: string): void
@external("hop", "unregisterAllShortcuts")
export declare function unregisterAllShortcuts(): void
@external("hop", "isShortcutRegistered")
export declare function isShortcutRegistered(keys: string): bool
@external("hop", "clipboardFormats")
declare function readFormats(ptr: usize, capacity: i32): i32
export function clipboardFormats(): string[] {
  const out = new Uint8Array(8192)
  const n = readFormats(out.dataStart, out.length)
  return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n).split(",") : []
}

// The native core owns update metadata, download verification and helper launch.
@external("hop", "updater")
declare function runUpdater(action: i32, operationId: string, approvalId: string, ptr: usize, capacity: i32): i32

export function updaterAvailable(): bool {
  return runUpdater(0, "", "", 0, 0) == 1
}

class UpdateReply {
  bytes: Uint8Array = new Uint8Array(16384)
  offset: i32 = 0
  length: i32 = 0
  constructor(action: i32, operationId: string, approvalId: string) {
    this.length = runUpdater(action, operationId, approvalId, this.bytes.dataStart, this.bytes.length)
  }
  field(): string {
    if (this.offset + 4 > this.length) return ""
    const n = load<u32>(this.bytes.dataStart + this.offset)
    this.offset += 4
    if (n > <u32>(this.length - this.offset)) return ""
    const result = String.UTF8.decodeUnsafe(this.bytes.dataStart + this.offset, n)
    this.offset += n
    return result
  }
}

export class UpdateRequest {
  accepted: bool = false
  operationId: string = ""
  error: string = ""
}

export class UpdateState {
  version: string = ""
  channel: string = ""
  operationId: string = ""
  operation: string = ""
  operationState: string = ""
  updateVersion: string = ""
  approvalId: string = ""
  preparedHash: string = ""
  updateAvailable: bool = false
  updateReady: bool = false
  quitReady: bool = false
  error: string = ""
}

export function updaterState(): UpdateState | null {
  const reply = new UpdateReply(1, "", "")
  if (reply.length <= 0) return null
  const state = new UpdateState()
  state.version = reply.field()
  state.channel = reply.field()
  state.operationId = reply.field()
  state.operation = reply.field()
  state.operationState = reply.field()
  state.updateVersion = reply.field()
  state.approvalId = reply.field()
  state.preparedHash = reply.field()
  state.updateAvailable = reply.field() == "1"
  state.updateReady = reply.field() == "1"
  state.quitReady = reply.field() == "1"
  state.error = reply.field()
  return state
}

function updateRequest(action: i32, operationId: string = "", approvalId: string = ""): UpdateRequest {
  const reply = new UpdateReply(action, operationId, approvalId)
  const result = new UpdateRequest()
  if (reply.length <= 0) {
    result.error = reply.length == 0 ? "UpdaterUnavailable" : "UpdaterResponseUnavailable"
    return result
  }
  result.accepted = reply.field() == "1"
  result.operationId = reply.field()
  result.error = reply.field()
  return result
}

export function updaterCheck(): UpdateRequest { return updateRequest(2) }
export function updaterDownload(): UpdateRequest { return updateRequest(3) }
export function updaterRequestApply(): UpdateRequest { return updateRequest(4) }
export function updaterApproveApply(operationId: string, approvalId: string, approved: bool): UpdateRequest {
  return updateRequest(approved ? 5 : 6, operationId, approvalId)
}
export function updaterCancel(operationId: string): UpdateRequest { return updateRequest(7, operationId) }
export function updaterReconcile(): UpdateRequest { return updateRequest(8) }

// Collection policy and installation identity are owned by the native core.
@external("hop", "insights")
declare function insightsHost(op: i32, name: string, value: string, ptr: usize, capacity: i32): i32

export class Insights {
  static available(): bool {
    return insightsHost(0, "", "", 0, 0) == 1
  }
  static setEnabled(enabled: bool): void {
    insightsHost(enabled ? 1 : 2, "", "", 0, 0)
  }
  static track(name: string, propertiesJson: string = "{}"): bool {
    return insightsHost(3, name, propertiesJson, 0, 0) == 1
  }
  static identify(userId: string): void {
    insightsHost(4, userId, "", 0, 0)
  }
  static reset(): void {
    insightsHost(5, "", "", 0, 0)
  }
  static flush(): void {
    insightsHost(6, "", "", 0, 0)
  }
  static getInstallationId(): string | null {
    const bytes = new Uint8Array(128)
    const n = insightsHost(7, "", "", bytes.dataStart, bytes.length)
    return n > 0 ? String.UTF8.decodeUnsafe(bytes.dataStart, n) : null
  }
}

export class UpdateOperation {
  operation: string = ""
  state: string = ""
  error: string = ""
  updateVersion: string = ""
  updateAvailable: bool = false
  updateReady: bool = false
}

export function updaterOperation(operationId: string): UpdateOperation | null {
  const reply = new UpdateReply(9, operationId, "")
  if (reply.length <= 0) return null
  const op = new UpdateOperation()
  op.operation = reply.field()
  op.state = reply.field()
  op.error = reply.field()
  op.updateVersion = reply.field()
  op.updateAvailable = reply.field() == "1"
  op.updateReady = reply.field() == "1"
  return op
}

export class UpdateEvent {
  nextSequence: u64 = 0
  overflow: bool = false
  operationId: string = ""
  status: string = ""
  message: string = ""
  progress: f64 = -1
  error: string = ""
}

export function updaterNextEvent(afterSequence: u64 = 0): UpdateEvent | null {
  const reply = new UpdateReply(10, afterSequence.toString(), "")
  if (reply.length <= 0) return null
  const event = new UpdateEvent()
  event.nextSequence = U64.parseInt(reply.field())
  event.overflow = reply.field() == "1"
  event.operationId = reply.field()
  event.status = reply.field()
  event.message = reply.field()
  const progress = reply.field()
  if (progress.length) event.progress = F64.parseFloat(progress)
  event.error = reply.field()
  return event
}

// Handlers are zero-argument exports and run on the desktop event loop.
@external("hop", "scheduleTimer")
declare function scheduleTimer(handler: string, delay: i32, repeat: bool): i32
@external("hop", "cancelTimer")
declare function cancelTimer(id: i32): void
export function setTimeout(handler: string, delay: i32): i32 {
  return scheduleTimer(handler, delay, false)
}
export function setInterval(handler: string, delay: i32): i32 {
  return scheduleTimer(handler, delay, true)
}
export function clearInterval(id: i32): void { cancelTimer(id) }
export function clearTimeout(id: i32): void { cancelTimer(id) }
