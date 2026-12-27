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
/** Let pointer events pass through the primary desktop window to apps underneath. */
@external("hop", "pointerPassthrough")
export declare function pointerPassthrough(enabled: bool): void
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
const clipboardTextLimit: i32 = 1 << 20
@external("hop", "clipboardReadText")
declare function readClipboard(dest: usize, capacity: i32): i32
// Preserve the zero-argument callback type and the original 64 KiB limit.
export function clipboardReadText(): string {
  return clipboardReadTextBounded(65536)
}
// Read once into a caller-sized buffer. A second read could paste unrelated
// text if another app changed the clipboard between a probe and a copy.
export function clipboardReadTextBounded(maxBytes: i32): string {
  if (maxBytes <= 0 || maxBytes > clipboardTextLimit) return ""
  const buffer = new Uint8Array(maxBytes)
  const n = readClipboard(buffer.dataStart, buffer.length)
  return n > 0 && n <= buffer.length ? String.UTF8.decodeUnsafe(buffer.dataStart, n) : ""
}
@external("hop", "clipboardImage")
declare function clipboardImage(write: i32, ptr: usize, capacity: i32): i32
export function clipboardReadImage(): Uint8Array | null {
  const n = clipboardImage(0, 0, 0)
  if (n <= 0 || n > 16 << 20) return null
  const png = new Uint8Array(n)
  return clipboardImage(0, png.dataStart, n) == n ? png : null
}
export function clipboardWriteImage(png: Uint8Array): bool {
  return clipboardImage(1, png.dataStart, png.length) == 1
}
// Native desktop icons and small thumbnails. Inputs are consumed during
// the call. The host owns the image until close() or app shutdown.
@external("hop", "nativeImage")
declare function nativeImage(op: i32, id: i32, x: i32, y: i32, w: i32, h: i32): i32

export enum ImageStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4, InvalidArgument = -5,
  InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9,
}

export enum ImageFormat { RGBA = 1, PNG = 2, JPEG = 3 }

export class NativeImageInfo {
  constructor(public readonly width: i32, public readonly height: i32, public readonly scale: i32) {}
}

export class NativeImage {
  private constructor(private id: i32) {}
  get status(): i32 { return this.id > 0 ? ImageStatus.Ok : this.id }

  static fromRGBA(bytes: Uint8Array, width: i32, height: i32, scale: i32 = 1000): NativeImage {
    return new NativeImage(nativeImage(0, i32(bytes.dataStart), bytes.length, scale, width, height))
  }
  static decode(bytes: Uint8Array, maxEdge: i32 = 0, scale: i32 = 1000): NativeImage {
    return new NativeImage(nativeImage(1, i32(bytes.dataStart), bytes.length, maxEdge, scale, 0))
  }
  resize(width: i32, height: i32): NativeImage {
    return new NativeImage(this.id > 0 ? nativeImage(2, this.id, 0, 0, width, height) : this.id)
  }
  crop(x: i32, y: i32, width: i32, height: i32): NativeImage {
    return new NativeImage(this.id > 0 ? nativeImage(3, this.id, x, y, width, height) : this.id)
  }
  // Resample to a new scale in thousandths. Close the result separately.
  withScale(scale: i32): NativeImage {
    return new NativeImage(this.id > 0 ? nativeImage(8, this.id, 0, 0, scale, 0) : this.id)
  }
  // Supply 1 byte to 1 MiB. Returns bytes written or a negative ImageStatus
  // without changing out on failure. RGBA is tightly packed. JPEG composites
  // over white at quality 1..100. RGBA and PNG require quality zero.
  copyTo(out: Uint8Array, format: ImageFormat, quality: i32 = format == ImageFormat.JPEG ? 90 : 0): i32 {
    if (this.id <= 0) return this.id
    if (out.length <= 0 || out.length > (1 << 20)) return ImageStatus.InvalidArgument
    const n = nativeImage(9, this.id, i32(out.dataStart), out.length, format, quality)
    return n == 0 || n > out.length ? ImageStatus.Failed : n
  }
  info(): NativeImageInfo | null {
    if (this.id <= 0) return null
    const fields = new Int32Array(3)
    if (nativeImage(4, this.id, i32(fields.dataStart), 0, 0, 0) != 0) return null
    return new NativeImageInfo(fields[0], fields[1], fields[2])
  }
  setTrayImage(tray: Tray): i32 {
    return this.id > 0 ? nativeImage(5, this.id, tray.id, 0, 0, 0) : this.id
  }
  writeClipboard(): i32 {
    return this.id > 0 ? nativeImage(6, this.id, 0, 0, 0, 0) : this.id
  }
  close(): i32 {
    if (this.id <= 0) return this.id
    const result = nativeImage(7, this.id, 0, 0, 0, 0)
    if (result == ImageStatus.Ok) this.id = ImageStatus.Closed
    return result
  }
}

// Native desktop only. No file, generic format or browser-page capability.
@external("hop", "clipboardWriteHTML")
declare function writeHTML(html: usize, htmlLen: i32, text: usize, textLen: i32, png: usize, pngLen: i32): i32
@external("hop", "clipboardReadHTML")
declare function readHTML(ptr: usize, capacity: i32): i32

// Publish a single item. A plain-text fallback is required even when empty.
export function clipboardWriteHTML(html: string, textFallback: string, png: Uint8Array | null = null): bool {
  if (html.length > clipboardTextLimit || textFallback.length > clipboardTextLimit ||
      html.includes("\0") || textFallback.includes("\0") ||
      (png && (png.length < 8 || png.length > 16 << 20))) return false
  const fragment = String.UTF8.encode(html)
  if (fragment.byteLength > clipboardTextLimit) return false
  const text = String.UTF8.encode(textFallback)
  if (text.byteLength > clipboardTextLimit) return false
  return writeHTML(changetype<usize>(fragment), fragment.byteLength,
    changetype<usize>(text), text.byteLength, png ? png.dataStart : 0, png ? png.length : 0) == 1
}

// Raw, untrusted markup. A changing clipboard gets one bounded resize.
export function clipboardReadHTML(): string | null {
  let buffer = new Uint8Array(4096)
  let n = readHTML(buffer.dataStart, buffer.length)
  if (n > clipboardTextLimit) return null
  if (n > buffer.length) {
    buffer = new Uint8Array(n)
    n = readHTML(buffer.dataStart, buffer.length)
  }
  return n < 0 || n > buffer.length ? null : String.UTF8.decodeUnsafe(buffer.dataStart, n)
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
// Desktop only. Register a zero-argument export before taking the initial
// snapshot. Refresh the snapshot on each wake. An empty name unsubscribes.
export function onDisplayChange(handler: string): bool {
  return windowCommand(28, 0, handler, 0, 0) == 1
}
@external("hop", "powerCommand")
declare function powerCommand(op: i32, arg: i32, text: string): i32

export enum PowerFlag { No = 0, Yes = 1, Unknown = 255 }
export enum PowerEvent { StateChanged, WillSleep, DidWake, Snapshot }
export enum SleepInhibitorKind { System = 1, Display = 2 }

export class PowerState {
  private constructor(
    public readonly externalPower: PowerFlag,
    public readonly batteryPresent: PowerFlag,
    public readonly charging: PowerFlag,
    public readonly batteryPercent: i32, // -1 if unknown
    public readonly locked: PowerFlag,
    public readonly sleepNotifications: bool,
    public readonly event: PowerEvent,
  ) {}
  static get(): PowerState | null {
    const bytes = new Uint8Array(7)
    if (powerCommand(0, i32(bytes.dataStart), "") != 0) return null
    return new PowerState(bytes[0], bytes[1], bytes[2], bytes[3] == 255 ? -1 : i32(bytes[3]),
      bytes[4], bytes[5] != 0, bytes[6])
  }
  // Call get() in the exported zero-argument handler for the event snapshot.
  static onChange(handler: string): bool { return powerCommand(1, 0, handler) == 0 }
}

// Hold only for the duration of a task. Release on success, error or cancel.
export class SleepInhibitor {
  private constructor(private id: i32) {}
  static acquire(kind: SleepInhibitorKind, reason: string): SleepInhibitor | null {
    const id = powerCommand(2, kind, reason)
    return id > 0 ? new SleepInhibitor(id) : null
  }
  release(): bool {
    if (!this.id) return false
    const id = this.id
    this.id = 0
    return powerCommand(3, id, "") == 0
  }
}

// System preferences are independent of any theme chosen inside the app.
// AssemblyScript primitives cannot be nullable. Keep unknown states explicit.
export enum SystemColorScheme { Unknown, Light, Dark }
export enum AppearancePreference { Unknown, Off, On }

export class SystemAppearance {
  private constructor(
    public readonly colorScheme: SystemColorScheme,
    public readonly hasAccent: bool,
    public readonly accentRGBA: u32, // straight-alpha sRGB, 0xRRGGBBAA
    public readonly highContrast: AppearancePreference,
    public readonly reducedMotion: AppearancePreference,
  ) {}

  private static preference(available: u32, flags: u32, mask: u32): AppearancePreference {
    if (!(available & mask)) return AppearancePreference.Unknown
    return flags & mask ? AppearancePreference.On : AppearancePreference.Off
  }

  // During delivery this returns the queued sample, without another OS query.
  static get(): SystemAppearance | null {
    const data = new Uint32Array(3)
    if (windowCommand(33, 0, "", i32(data.dataStart), data.byteLength) != 1) return null
    const available = data[0], flags = data[1]
    const scheme = !(available & 1) ? SystemColorScheme.Unknown
      : flags & 1 ? SystemColorScheme.Dark : SystemColorScheme.Light
    return new SystemAppearance(
      scheme, (available & 2) != 0, available & 2 ? data[2] : 0,
      SystemAppearance.preference(available, flags, 4),
      SystemAppearance.preference(available, flags, 8),
    )
  }

  // One zero-argument export per guest. Subscribe before reading the initial
  // snapshot. An empty name unsubscribes and cancels pending delivery.
  static onChange(handler: string): bool {
    return windowCommand(34, 0, handler, 0, 0) == 1
  }
}

function geometryRecord(a: Float64Array, i: i32, rect: Rect): void {
  a[i] = rect.x
  a[i+1] = rect.y
  a[i+2] = rect.width
  a[i+3] = rect.height
}
function monitorRecord(a: Float64Array, i: i32, d: Display): void {
  geometryRecord(a, i, d.bounds)
  a[i+4] = d.scaleFactor
  a[i+5] = d.isPrimary ? 1 : 0
}
// Returns an element of the same snapshot, even if the desktop changed.
export function bestDisplay(displays: Display[], logical: Rect): Display | null {
  const n = displays.length
  if (n < 1 || n > 32) return null
  const a = new Float64Array(4 + 6 * n)
  geometryRecord(a, 0, logical)
  for (let i = 0; i < n; i++) monitorRecord(a, 4 + i * 6, displays[i])
  const index = windowCommand(29, 0, "", i32(a.dataStart), n) - 1
  return index >= 0 && index < n ? displays[index] : null
}
function convertDisplay(op: i32, display: Display, rect: Rect): Rect | null {
  const a = new Float64Array(10)
  geometryRecord(a, 0, rect)
  monitorRecord(a, 4, display)
  return windowCommand(op, 0, "", i32(a.dataStart), 1) == 1 ? rectAt(a, 0) : null
}
// Logical coordinates are global. Backing pixels are local to this display.
export function logicalToPhysical(display: Display, logical: Rect): Rect | null {
  return convertDisplay(30, display, logical)
}
export function physicalToLogical(display: Display, pixels: Rect): Rect | null {
  return convertDisplay(31, display, pixels)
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
  const size = readOpenedURL(0, 0)
  if (size > 262144) return ""
  const out = new Uint8Array(size > 0 ? size : 65536)
  const n = readOpenedURL(out.dataStart, out.length)
  return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n) : ""
}

// Trusted desktop only. Claim during start before creating any windows.
// 1 = primary, 0 = forwarded to the primary, negative = Core status.
// The caller decides whether to quit after forwarding.
@external("hop", "claimInstance")
declare function claimProfile(profile: string): i32
export function claimInstance(profile: string = ""): i32 { return claimProfile(profile) }
@external("hop", "releaseInstance")
export declare function releaseInstance(): i32

// Register a zero-argument export or pass "" to detach. Returns zero on
// success or a negative Core status. Events stay queued until registration.
@external("hop", "onLaunch")
export declare function onLaunch(handler: string): i32
@external("hop", "launchEventJSON")
declare function readLaunchEvent(ptr: usize, capacity: i32): i32
// Available during the handler only. URL/file opens carry url and a
// second-instance event carries the original application argv and cwd.
export function launchEventJSON(): string {
  const n = readLaunchEvent(0, 0)
  if (n <= 0 || n > 1048576) return ""
  const out = new Uint8Array(n)
  return readLaunchEvent(out.dataStart, n) == n ? String.UTF8.decodeUnsafe(out.dataStart, n) : ""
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


// Each BrowserWindow owns an independent native desktop window. Host actions
// are queued, so use Ready before inspecting the initial frame.
@external("hop", "windowCommand")
declare function windowCommand(op: i32, id: i32, text: string, a: i32, b: i32): i32

export enum WindowEvent {
  Ready = 1,
  Closed,
  Focus,
  Blur,
  Move,
  Resize,
  CloseRequested,
}

export class WindowOptions {
  deferClose: bool = false
  hidden: bool = false
  activate: bool = true
  transparent: bool = false
  resizable: bool = true
  closable: bool = true
  minimizable: bool = true
  titleBarStyle: string = "default"

  // Command zero has no existing window ID, so that argument carries creation flags.
  flags(): i32 {
    let style: i32 = 0
    if (this.titleBarStyle == "hidden") style = 64
    else if (this.titleBarStyle == "hiddenInset") style = 128
    else if (this.titleBarStyle != "default") return -1
    return style | (i32(this.deferClose) << 8) | i32(this.hidden) | (i32(!this.activate) << 1) |
      (i32(this.transparent) << 2) | (i32(!this.resizable) << 3) |
      (i32(!this.closable) << 4) | (i32(!this.minimizable) << 5)
  }
}

// Child GPU UI. Handlers use the same zero-argument exports as the main view.
@external("hop", "uiWindow")
declare function uiWindow(op: i32, handle: i32, name: string, aux: usize, capacity: i32): i32

// Additional window ID during its UI handler or Thunder frame, zero otherwise.
export function currentUIWindowId(): i32 { return uiWindow(6, 0, "", 0, 0) }

// Yield the current native programmable overlay after this frame. The next
// scene input, resize or requestSceneFrame() resumes normal pacing. Keep
// drawing continuously when the host doesn't support the hint.
export function waitForSceneInput(): bool {
  if (isDefined(SPARK_NATIVE)) return uiWindow(7, 0, "", 0, 0) == 1
  return false
}

// Use a guest window ID, with zero for the primary. Return false for a
// closed window, a missing overlay or an unsupported host.
export function requestSceneFrame(id: i32 = 0): bool {
  if (isDefined(SPARK_NATIVE)) return id >= 0 && uiWindow(8, id, "", 0, 0) == 1
  return false
}

// Snapshot of live BrowserWindow IDs in ascending order, including hidden
// windows. Zero identifies an attached primary. Older hosts return null.
export function listWindowIds(): Int32Array | null {
  const ids = new Int32Array(33) // Primary plus up to 32 children.
  const result = windowCommand(24, 0, "", i32(ids.dataStart), ids.byteLength)
  return result > 0 && result <= ids.length + 1 ? ids.subarray(0, result - 1) : null
}

// Accept only guest IDs returned by listWindowIds. Like BrowserWindow.focus,
// this requests focus through the desktop queue.
export function focusWindow(id: i32): bool {
  return id >= 0 && windowCommand(32, id, "", 0, 0) == 1
}

export class BrowserWindow {
  readonly id: i32

  constructor(title: string | null, width: i32 = 640, height: i32 = 480, handler: string = "", options: WindowOptions | null = null) {
    const flags = options ? options.flags() : 0
    this.id = title === null ? 0 : flags < 0 ? -1 : windowCommand(0, flags, title, width, height)
    if (handler.length && this.id >= 0) this.onEvent(handler)
  }

  // Call once after WindowEvent.Ready. Define initial values before the
  // first mount turn. Each window has its own template, fields, signals
  // and optional Thunder scene (one gpuview per document).
  mountUI(html: string, css: string = ""): bool {
    return uiWindow(0, this.id, html, changetype<usize>(css), 0) != 0
  }
  uiMounted(): bool { return uiWindow(1, this.id, "", 0, 0) != 0 }
  uiSignal(name: string, value: f64): bool {
    const data = new Float64Array(1)
    data[0] = value
    return uiWindow(2, this.id, name, data.dataStart, 0) != 0
  }
  uiText(name: string, value: string): bool {
    return uiWindow(3, this.id, name, changetype<usize>(value), 0) != 0
  }
  uiValue(id: string): string {
    const out = new Uint8Array(8192)
    const n = uiWindow(4, this.id, id, out.dataStart, out.length)
    return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n) : ""
  }
  setUIValue(id: string, value: string): bool {
    return uiWindow(5, this.id, id, changetype<usize>(value), 0) != 0
  }
  static primary(): BrowserWindow { return new BrowserWindow(null) }
  private send(op: i32, text: string = "", a: i32 = 0, b: i32 = 0): i32 {
    return this.id >= 0 ? windowCommand(op, this.id, text, a, b) : 0
  }
  close(): void { this.send(1) }
  requestClose(): void { this.send(17) }
  setFrame(x: i32, y: i32, width: i32, height: i32): bool {
    if (width < 64 || height < 64 || width > 8192 || height > 8192) return false
    return this.send(18, width.toString() + "," + height.toString(), x, y) != 0
  }
  // These return true only if queued. The optional completion export receives
  // (guestWindowId: i32, coreStatus: i32), with zero indicating success.
  // Each zero limit leaves that dimension unconstrained, in logical units.
  setContentLimits(minWidth: i32, minHeight: i32, maxWidth: i32 = 0, maxHeight: i32 = 0, completion: string = ""): bool {
    const limits = new Int32Array(4)
    limits[0] = minWidth
    limits[1] = minHeight
    limits[2] = maxWidth
    limits[3] = maxHeight
    return this.send(25, completion, i32(limits.dataStart)) == 1
  }
  setResizable(enabled: bool, completion: string = ""): bool {
    return this.send(26, completion, i32(enabled)) == 1
  }
  // null detaches. The primary window (ID zero) is a real parent.
  setParent(parent: BrowserWindow | null, modal: bool = false, completion: string = ""): bool {
    if (parent && parent.id < 0) return false
    return this.send(27, completion, parent ? parent.id : -1, i32(modal)) == 1
  }
  setVisibleOnAllWorkspaces(enabled: bool): bool { return this.send(19, "", i32(enabled)) != 0 }
  isVisibleOnAllWorkspaces(): bool { return this.send(20) == 1 }
  setWindowButtonPosition(x: i32, y: i32): bool { return this.send(21, "", x, y) != 0 }
  getWindowButtonPosition(): Point | null {
    const data = new Float64Array(2)
    if (!this.send(22, "", i32(data.dataStart))) return null
    return new Point(data[0], data[1])
  }
  show(): void { this.send(2) }
  hide(): void { this.send(3) }
  focus(): void { this.send(4) }
  move(x: i32, y: i32): void { this.send(5, "", x, y) }
  resize(width: i32, height: i32): void { this.send(6, "", width, height) }
  // Reports queue admission only. The window may close before dispatch.
  tryMaximize(): bool { return this.send(7) == 1 }
  maximize(): void { this.tryMaximize() }
  minimize(): void { this.send(8) }
  restore(): void { this.send(9) }
  fullscreen(enabled: bool): void { this.send(10, "", i32(enabled)) }
  alwaysOnTop(enabled: bool): void { this.send(11, "", i32(enabled)) }
  setTitle(title: string): void { this.send(12, title) }
  center(): void { this.send(13) }
  onEvent(handler: string): void { this.send(14, handler) }
  exists(): bool { return (this.send(15) & 1) != 0 }
  isVisible(): bool { return (this.send(15) & 2) != 0 }
  isMinimized(): bool { return (this.send(15) & 4) != 0 }
  isMaximized(): bool { return (this.send(15) & 8) != 0 }
  isFullscreen(): bool { return (this.send(15) & 16) != 0 }
  isAlwaysOnTop(): bool { return (this.send(15) & 32) != 0 }
  // Origin (0, 0), dimensions in logical pixels without window decorations.
  getContentBounds(): Rect | null {
    const data = new Float64Array(4)
    if (!this.send(23, "", i32(data.dataStart))) return null
    return new Rect(data[0], data[1], data[2], data[3])
  }
  getFrame(): Rect | null {
    const data = new Float64Array(4)
    if (!this.send(16, "", i32(data.dataStart))) return null
    return new Rect(data[0], data[1], data[2], data[3])
  }
}


// Window IDs and BrowserView IDs are separate. Operations keep their target
// even when another view is focused or another window uses the same title.
@external("hop", "browserView")
declare function browserView(op: i32, id: i32, argument: string, param: i32): i32
@external("hop", "browserViewEvent")
declare function browserViewEvent(id: i32, field: i32, ptr: usize, cap: i32): i32

@external("hop", "browserViewOutput")
declare function browserViewOutput(op: i32, id: i32, handler: string, settings: usize): i32

export enum WebviewOutputCapability {
  Print = 1, PDF = 2, Snapshot = 4, PrintSettings = 8, PDFSettings = 16, PrintDialogOnly = 32,
}

export enum WebviewOutputStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4, InvalidArgument = -5,
  InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9,
}

// Page dimensions and margins in points (72 per inch).
export class WebviewPageSettings {
  constructor(
    public width: f64, public height: f64,
    public marginTop: f64 = 0, public marginRight: f64 = 0,
    public marginBottom: f64 = 0, public marginLeft: f64 = 0,
  ) {}
}

// Host-authenticated main document events. Sequence gaps indicate missing
// records. The originating view is the guest handle passed to the callback.
export class BrowserViewLifecycle {
  constructor(
    public phase: string,
    public url: string,
    public sequence: u64,
    public navigationId: u64,
    public documentEpoch: u64,
    public code: i32,
    public reason: string,
  ) {}
}

// Latest observed main document. webviewId is the Spark handle. The URL
// excludes provisional and same-document changes and can be empty.
export class BrowserViewLifecycleState {
  constructor(
    public webviewId: i32,
    public sequence: u64,
    public navigationId: u64, // Zero when idle.
    public documentEpoch: u64,
    public loading: bool,
    public rendererGone: bool,
    public committedURL: string,
  ) {}
}

// Desktop views are always sandboxed. A bundled views:// page may use
// Spark messaging. Remote https:// pages get no Spark bridge or grants.
// WebView2 can reuse permissions previously stored in a profile. Use a
// fresh, app-specific partition never shared with privileged views when
// prior permissions must be excluded. Existing partitions are preserved.
export class BrowserView {
  readonly id: i32
  constructor(windowId: i32, url: string, handler: string = "", partition: string = "persist:default", autoResize: bool = true) {
    const ok = partition == "persist:default" || browserView(23, windowId, partition, 0) > 0
    this.id = ok ? browserView(0, windowId, url, autoResize ? 0 : 1) : 0
    if (this.id && handler.length) this.onEvent(handler)
  }
  // Native desktop, bundled views only. Zero accepts a request. Its handler
  // receives (viewId: i32, status: i32) and never the Save As destination.
  outputCapabilities(): i32 { return browserViewOutput(0, this.id, "", 0) }
  private output(kind: i32, handler: string, settings: WebviewPageSettings | null): i32 {
    if (settings === null) return browserViewOutput(kind, this.id, handler, 0)
    const page = new Float64Array(6)
    page[0] = settings.width
    page[1] = settings.height
    page[2] = settings.marginTop
    page[3] = settings.marginRight
    page[4] = settings.marginBottom
    page[5] = settings.marginLeft
    return browserViewOutput(kind, this.id, handler, page.dataStart)
  }
  print(handler: string, settings: WebviewPageSettings | null = null): i32 {
    return this.output(WebviewOutputCapability.Print, handler, settings)
  }
  savePDF(handler: string, settings: WebviewPageSettings | null = null): i32 {
    return this.output(WebviewOutputCapability.PDF, handler, settings)
  }
  saveSnapshot(handler: string): i32 {
    return this.output(WebviewOutputCapability.Snapshot, handler, null)
  }
  cancelOutput(): i32 { return browserViewOutput(-1, this.id, "", 0) }
  private call(op: i32, arg: string = "", param: i32 = 0): bool {
    return browserView(op, this.id, arg, param) > 0
  }
  setFrame(x: i32, y: i32, width: i32, height: i32): bool {
    return this.call(1, x.toString() + "," + y.toString() + "," + width.toString() + "," + height.toString())
  }
  // A bundled page's Spark.measureWebview result, applied in one native resize.
  applyLayout(layout: string): bool { return this.call(29, layout) }
  // Cutouts in view-local logical pixels. The UI below receives input there.
  setMask(rects: Rect[]): bool {
    if (rects.length > 32) return false
    let json = "["
    for (let i = 0; i < rects.length; i++) {
      const r = rects[i]
      if (r.x != i32(r.x) || r.y != i32(r.y) || r.width != i32(r.width) || r.height != i32(r.height) ||
          Math.abs(r.x) > 32768 || Math.abs(r.y) > 32768 ||
          r.width <= 0 || r.height <= 0 || r.width > 32768 || r.height > 32768) return false
      if (i) json += ","
      json += '{"x":' + i32(r.x).toString() + ',"y":' + i32(r.y).toString()
        + ',"width":' + i32(r.width).toString() + ',"height":' + i32(r.height).toString() + '}'
    }
    return this.call(28, json + "]")
  }
  clearMask(): bool { return this.call(28, "[]") }
  // Replace trusted markup in a ready bundled page without changing its URL.
  setHTML(html: string): bool { return this.call(25, html) }
  loadURL(url: string): bool { return this.call(2, url) }
  goBack(): bool { return this.call(3) }
  goForward(): bool { return this.call(4) }
  reload(): bool { return this.call(5) }
  remove(): bool { return this.call(6) }
  // Request keyboard focus for a visible page without activating its window.
  focus(): bool { return this.call(30) }
  setHidden(hidden: bool): bool { return this.call(7, "", i32(hidden)) }
  setTransparent(value: bool): bool { return this.call(8, "", i32(value)) }
  setPassthrough(value: bool): bool { return this.call(9, "", i32(value)) }
  setPageZoom(zoom: f64): bool { return zoom >= 0.25 && zoom <= 5 && this.call(10, "", i32(zoom * 1000)) }
  findInPage(text: string, forward: bool = true, matchCase: bool = false): bool {
    return this.call(11, text, i32(forward) + 2 * i32(matchCase))
  }
  stopFind(): bool { return this.call(12) }
  openDevTools(): bool { return this.call(13, "", 1) }
  closeDevTools(): bool { return this.call(13) }
  toggleDevTools(): bool { return this.call(13, "", 2) }
  setSpellCheck(enabled: bool): bool { return this.call(14, "", i32(enabled)) }
  canGoBack(): bool { return this.call(15) }
  canGoForward(): bool { return this.call(16) }
  getPageZoom(): f64 { return f64(browserView(17, this.id, "", 0)) / 1000 }
  exists(): bool { return this.call(18) }
  executeJavascript(script: string): bool { return this.call(19, script) }
  sendMessage(message: string): bool { return this.call(20, message) }
  onEvent(handler: string): bool { return this.call(21, handler) }
  // Subscribe immediately after construction to include initial navigation.
  // Pass "" to unsubscribe. Browser previews and older hosts return false
  // when subscribing. This never replaces the page message or RPC handler.
  onLifecycle(handler: string): bool { return this.call(31, handler) }
  // Read after a sequence gap without consuming events. Subscribe at creation.
  // Returns null before tracking, after removal, on older hosts or in previews.
  getLifecycleState(): BrowserViewLifecycleState | null {
    if (!this.id) return null
    // Field 7 returns three little-endian counters, two flags and up to
    // 4096 bytes of UTF-8 URL in one read, including outside a callback.
    const header = 26
    const bytes = new Uint8Array(header + 4096)
    const n = browserViewEvent(this.id, 7, bytes.dataStart, bytes.length)
    if (n < header || n > bytes.length) return null
    return new BrowserViewLifecycleState(
      this.id, load<u64>(bytes.dataStart), load<u64>(bytes.dataStart + 8),
      load<u64>(bytes.dataStart + 16), bytes[24] != 0, bytes[25] != 0,
      String.UTF8.decodeUnsafe(bytes.dataStart + header, n - header),
    )
  }
  setPreload(script: string): bool { return this.call(22, script) }
  // Set immediately after construction to include the first load. Rules
  // can further restrict the original views:// or https:// boundary only.
  // Invalid initial rules prevent the first load. An empty array clears rules.
  setNavigationRules(rulesJson: string): bool { return this.call(24, rulesJson) }
  private static field(id: i32, field: i32): string {
    const bytes = new Uint8Array(field == 1 || field == 6 ? 32768 : 128)
    const n = browserViewEvent(id, field, bytes.dataStart, bytes.length)
    return n > 0 ? String.UTF8.decodeUnsafe(bytes.dataStart, n) : ""
  }
  static lifecycle(id: i32): BrowserViewLifecycle | null {
    const sequence = BrowserView.field(id, 2)
    if (!sequence.length) return null
    return new BrowserViewLifecycle(
      BrowserView.field(id, 0), BrowserView.field(id, 1), U64.parseInt(sequence),
      U64.parseInt(BrowserView.field(id, 3)), U64.parseInt(BrowserView.field(id, 4)),
      I32.parseInt(BrowserView.field(id, 5)), BrowserView.field(id, 6),
    )
  }
  static eventName(id: i32): string { return BrowserView.field(id, 0) }
  static eventDetail(id: i32): string { return BrowserView.field(id, 1) }
}


// Once the exported handler runs, dialogPaths() holds the latest selection.
@external("hop", "pickPaths")
declare function pickPaths(handler: string, types: string, start: string, flags: i32): void
@external("hop", "pickedPath")
declare function pickedPath(index: i32, ptr: usize, capacity: i32): i32
export function selectFiles(handler: string, typesCSV: string = "*", multiple: bool = true, startFolder: string = "~/"): void {
  pickPaths(handler, typesCSV, startFolder, multiple ? 5 : 1)
}
export function selectFolder(handler: string, multiple: bool = false, startFolder: string = "~/"): void {
  pickPaths(handler, "*", startFolder, multiple ? 6 : 2)
}
export function dialogPaths(): string[] {
  const result = new Array<string>()
  for (let i = 0; i < 256; i++) {
    const n = pickedPath(i, 0, 0)
    if (n <= 0 || n > 65536) break
    const bytes = new Uint8Array(n)
    if (pickedPath(i, bytes.dataStart, n) != n) break
    result.push(String.UTF8.decode(bytes.buffer))
  }
  return result
}

@external("hop", "appDataPath")
declare function dataPath(ptr: usize, capacity: i32): i32
export function appDataPath(): string {
  const n = dataPath(0, 0)
  if (n <= 0 || n > 65536) return ""
  const bytes = new Uint8Array(n)
  return dataPath(bytes.dataStart, n) == n ? String.UTF8.decode(bytes.buffer) : ""
}

@external("hop", "shellPath")
declare function shellPath(op: i32, path: string): i32
export function openPath(path: string): bool { return shellPath(1, path) != 0 }
export function showItemInFolder(path: string): bool { return shellPath(2, path) != 0 }
export function moveToTrash(path: string): bool { return shellPath(3, path) != 0 }

@external("hop", "showNotification")
declare function sendNotification(title: string, body: string, subtitle: string, silent: bool): void
export function showNotification(title: string, body: string = "", subtitle: string = "", silent: bool = false): void {
  sendNotification(title, body, subtitle, silent)
}

// Pass an explicit id for click routing. The desktop reports support,
// independently of notification permission or the user's Focus settings.
@external("hop", "showNotificationWithOptions")
export declare function showNotificationWithOptions(optionsJson: string): bool
@external("hop", "notificationCapabilities")
declare function notificationFlags(): i32
export class NotificationCapabilities {
  get clickEvents(): bool { return (notificationFlags() & 1) != 0 }
  get foregroundPresentation(): bool { return (notificationFlags() & 2) != 0 }
}
export const notificationCapabilities = new NotificationCapabilities()

@external("hop", "onNotificationClick")
export declare function onNotificationClick(handler: string): bool
@external("hop", "notificationClick")
declare function readNotificationField(field: i32, dest: usize, cap: i32): i32
function notificationField(field: i32): string {
  const length = readNotificationField(field, 0, 0)
  if (length <= 0) return ""
  const bytes = new Uint8Array(length)
  if (readNotificationField(field, bytes.dataStart, length) != length) return ""
  return String.UTF8.decodeUnsafe(bytes.dataStart, length)
}
export class NotificationClick {
  constructor(public id: string, public actionIdentifier: string, public dataJson: string) {}
}
export function getNotificationClick(): NotificationClick | null {
  const id = notificationField(0)
  if (!id.length) return null
  return new NotificationClick(id, notificationField(1), notificationField(2))
}

@external("hop", "trayCommand")
declare function trayCommand(op: i32, title: string): void
export function showTray(): void { trayCommand(1, "") }
export function removeTray(): void { trayCommand(4, "") }
export function hideTray(): void { trayCommand(2, "") }
export function setTrayTitle(title: string): void { trayCommand(3, title) }
@external("hop", "trayBounds")
declare function readTrayBounds(ptr: usize): i32
export function getTrayBounds(): Rect | null {
  const data = new Float64Array(4)
  return readTrayBounds(data.dataStart) == 0 ? null : rectAt(data, 0)
}


// Desktop only. The exported handler takes (id, event, status, kind, code),
// all i32. Started failure and Released success retire the guest ID. Waited
// reports a termination kind and the 32-bit code. Ready reports the stream
// in kind. Readiness is one-shot, so rearm only after draining available data.
export enum SidecarEvent { Started = 1, Waited, Released, Ready }
export enum SidecarStream { Stdin, Stdout, Stderr }
export enum SidecarTermination { Exited = 1, Signal, Stopped, Unknown }
export enum SidecarStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4,
  InvalidArgument = -5, InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9
}
@external("hop", "sidecar")
declare function sidecar(op: i32, id: i32, ptr: usize, length: i32, value: i32): i32

// Pass {"name":"declaredName","args":["..."],"env":{"KEY":"..."}}.
// Returns a positive local ID on acceptance or a negative SidecarStatus.
// Wait for Started before using the ID. Only declared helpers may launch.
export function sidecarStart(optionsJson: string, handler: string): i32 {
  if (!optionsJson.length || optionsJson.length > 65536 || !handler.length) return SidecarStatus.InvalidArgument
  const bytes = String.UTF8.encode(optionsJson)
  if (bytes.byteLength > 65536) return SidecarStatus.InvalidArgument
  return sidecar(1, 0, changetype<usize>(bytes), bytes.byteLength, changetype<i32>(handler))
}
// Wait and release complete asynchronously. Drain both streams concurrently
// with a wait. Release also interrupts pending waits and closes all streams.
export function sidecarWait(id: i32, timeoutMs: i32): i32 { return sidecar(2, id, 0, 0, timeoutMs) }
export function sidecarRelease(id: i32): i32 { return sidecar(3, id, 0, 0, 0) }
export function sidecarReady(id: i32, stream: SidecarStream): i32 { return sidecar(4, id, 0, 0, stream) }
export function sidecarCloseInput(id: i32): i32 { return sidecar(5, id, 0, 0, 0) }
export function sidecarCancel(id: i32): i32 { return sidecar(6, id, 0, 0, 0) }
// Nonblocking partial counts, at most 64 KiB per call, or negative status.
// Use sidecarReady on WouldBlock instead of retrying inside a tight loop.
export function sidecarRead(id: i32, stream: SidecarStream, out: Uint8Array): i32 {
  return sidecar(7, id, out.dataStart, out.length, stream)
}
export function sidecarWrite(id: i32, bytes: Uint8Array): i32 {
  return sidecar(8, id, bytes.dataStart, bytes.length, 0)
}

// Socket payloads are available during the exported callback (id, event).
export enum SocketEvent { Open = 1, Text, Binary, Close, Error }
@external("hop", "socketConnect")
export declare function socketConnect(url: string, handler: string): i32
@external("hop", "socketWrite")
declare function socketWrite(id: i32, ptr: usize, length: i32, binary: bool): bool
@external("hop", "socketRead")
declare function socketRead(id: i32, ptr: usize, capacity: i32): i32
@external("hop", "socketClose")
export declare function socketClose(id: i32): void

export function socketSend(id: i32, text: string): bool {
  const data = String.UTF8.encode(text)
  return socketWrite(id, changetype<usize>(data), data.byteLength, false)
}
export function socketSendBytes(id: i32, data: Uint8Array): bool {
  return socketWrite(id, data.dataStart, data.length, true)
}
export function socketBytes(id: i32): Uint8Array {
  const n = socketRead(id, 0, 0)
  if (n <= 0 || n > 1048576) return new Uint8Array(0)
  const data = new Uint8Array(n)
  return socketRead(id, data.dataStart, n) == n ? data : new Uint8Array(0)
}
export function socketText(id: i32): string {
  return String.UTF8.decode(socketBytes(id).buffer)
}

// Session operations run after this guest call returns. The exported handler
// receives a request ID; its result is valid for the duration of the callback.
@external("hop", "sessionRequest")
declare function sessionRequest(op: i32, partition: string, data: string, extra: string, handler: string): i32
@external("hop", "sessionResult")
declare function sessionResult(id: i32, ptr: usize, capacity: i32): i32

export class Session {
  constructor(public partition: string = "persist:default") {}
  static fromPartition(name: string): Session { return new Session(name) }
  static defaultSession(): Session { return new Session() }
  static available(): bool { return sessionRequest(0, "", "", "", "") == 1 }
  getCookies(filterJson: string, handler: string): i32 {
    return sessionRequest(1, this.partition, filterJson, "", handler)
  }
  setCookie(cookieJson: string, handler: string): i32 {
    return sessionRequest(2, this.partition, cookieJson, "", handler)
  }
  removeCookie(url: string, name: string, handler: string): i32 {
    return sessionRequest(3, this.partition, url, name, handler)
  }
  clearCookies(handler: string): i32 {
    return sessionRequest(4, this.partition, "", "", handler)
  }
  clearStorageData(typesJson: string, handler: string): i32 {
    return sessionRequest(5, this.partition, typesJson, "", handler)
  }
  static succeeded(id: i32): bool { return sessionResult(id, 0, 0) >= 0 }
  static cookiesJson(id: i32): string | null {
    const n = sessionResult(id, 0, 0)
    if (n <= 0 || n > 1048576) return null
    const bytes = new Uint8Array(n)
    if (sessionResult(id, bytes.dataStart, n) != n) return null
    return String.UTF8.decodeUnsafe(bytes.dataStart, n)
  }
}


@external("hop", "systemPath")
declare function readSystemDir(name: string, ptr: usize, capacity: i32): i32
export function systemPath(name: string): string {
  const n = readSystemDir(name, 0, 0)
  if (n <= 0 || n > 65536) return ""
  const bytes = new Uint8Array(n)
  return readSystemDir(name, bytes.dataStart, n) == n ? String.UTF8.decode(bytes.buffer) : ""
}

// A request can be deferred to save work. quit() always completes the exit.
@external("hop", "onQuitRequested")
export declare function onQuitRequested(handler: string): void
@external("hop", "requestQuit")
export declare function requestQuit(): void
@external("hop", "setExitOnLastWindowClosed")
export declare function setExitOnLastWindowClosed(enabled: bool): void

@external("hop", "buildInfo")
declare function buildInfo(field: i32, ptr: usize, cap: i32): i32

export class BuildConfig {
  private static read(field: i32): string {
    const n = buildInfo(field, 0, 0)
    if (n <= 0 || n > 65536) return ""
    const data = new Uint8Array(n)
    if (buildInfo(field, data.dataStart, n) != n) return ""
    return String.UTF8.decodeUnsafe(data.dataStart, n)
  }
  static get mainProcess(): string { return "spark" }
  static get channel(): string { return BuildConfig.read(0) }
  static get isPackaged(): bool {
    const channel = BuildConfig.channel
    return channel == "stable" || channel == "canary"
  }
  static get identifier(): string { return BuildConfig.read(1) }
  static get name(): string { return BuildConfig.read(2) }
  static get version(): string { return BuildConfig.read(3) }
  static get platform(): string { return BuildConfig.read(4) }
  static get arch(): string { return BuildConfig.read(5) }
}

@external("hop", "installationId")
declare function installationId(ptr: usize, cap: i32): i32
export function getInstallationId(): string | null {
  const out = new Uint8Array(1024)
  const n = installationId(out.dataStart, out.length)
  return n > 0 ? String.UTF8.decodeUnsafe(out.dataStart, n) : null
}

@external("hop", "captureScreenRegion")
declare function captureRgba(x: i32, y: i32, width: i32, height: i32, out: usize): i32
export function captureScreenRegion(x: i32, y: i32, width: i32, height: i32): Uint8Array | null {
  if (width <= 0 || height <= 0 || i64(width) * height > 2097152) return null
  const pixels = new Uint8Array(width * height * 4)
  return captureRgba(x, y, width, height, pixels.dataStart) == 1 ? pixels : null
}

@external("hop", "dockIcon")
declare function dockIcon(command: i32): i32
export function setDockIconVisible(visible: bool): bool { return dockIcon(visible ? 1 : 0) == 1 }
export function isDockIconVisible(): bool { return dockIcon(2) == 1 }

// The page bridge has a small, explicit wire vocabulary. Validate the type on
// both legs before exposing a value to a typed AssemblyScript callback.
export class RpcMethod<P, R> {
  constructor(public name: string) {}
}
export class RpcResult<T> {
  constructor(public value: T, public error: string = "") {}
  get ok(): bool { return this.error.length == 0 }
}
function rpcDefault<T>(): T {
  if (isString<T>()) return changetype<T>("")
  return <T>0
}
function rpcEncode<T>(value: T): string {
  if (isString<T>()) return "s" + changetype<string>(value)
  if (isBoolean<T>()) return value ? "b1" : "b0"
  if (isInteger<T>() && isSigned<T>() && sizeof<T>() == 4) return "i" + value.toString()
  ERROR("Spark RPC supports string, bool or i32")
}
function rpcDecode<T>(wire: string): RpcResult<T> {
  const data = wire.slice(1)
  if (isString<T>()) {
    if (wire.startsWith("s")) return new RpcResult<T>(changetype<T>(data))
  } else if (isBoolean<T>()) {
    if (wire == "b0" || wire == "b1") return new RpcResult<T>(<T>(wire == "b1"))
  } else if (isInteger<T>() && isSigned<T>() && sizeof<T>() == 4) {
    const n = I32.parseInt(data)
    if (wire.startsWith("i") && n.toString() == data) return new RpcResult<T>(<T>n)
  } else ERROR("Spark RPC supports string, bool or i32")
  return new RpcResult<T>(rpcDefault<T>(), "invalid-value")
}
function rpcName(name: string): bool {
  if (name.length == 0 || name.length > 63) return false
  for (let i = 0; i < name.length; i++) {
    const c = name.charCodeAt(i)
    if (c >= 65 && c <= 90 || c >= 97 && c <= 122) continue
    if (!i || !(c >= 48 && c <= 57 || c == 95 || c == 46 || c == 45)) return false
  }
  return true
}

abstract class RpcEndpoint {
  abstract call(wire: string): string
}
class RpcHandler<P,R> extends RpcEndpoint {
  constructor(private fn: (input: P) => RpcResult<R>) { super() }
  call(wire: string): string {
    const input = rpcDecode<P>(wire)
    if (!input.ok) return "einvalid-value"
    const output = this.fn(input.value)
    return output.ok ? "r" + rpcEncode<R>(output.value) : "e" + output.error
  }
}
abstract class RpcPending {
  abstract finish(wire: string, error: string): void
}
class RpcCallback<R> extends RpcPending {
  constructor(private fn: (reply: RpcResult<R>) => void) { super() }
  finish(wire: string, error: string): void {
    this.fn(error.length ? new RpcResult<R>(rpcDefault<R>(), error) : rpcDecode<R>(wire))
  }
}

export class SparkRPC {
  private handlers: Map<string, RpcEndpoint> = new Map<string, RpcEndpoint>()
  private pending: Map<string, RpcPending> = new Map<string, RpcPending>()
  private serial: i32 = 0
  private closed: bool = false

  constructor(private view: BrowserView) {}

  handle<P,R>(method: RpcMethod<P,R>, fn: (input: P) => RpcResult<R>): bool {
    if (this.closed || !rpcName(method.name)) return false
    this.handlers.set(method.name, new RpcHandler<P,R>(fn))
    return true
  }

  request<P,R>(method: RpcMethod<P,R>, input: P, fn: (reply: RpcResult<R>) => void, timeout: i32 = 5000): void {
    const cb = new RpcCallback<R>(fn)
    if (this.closed) return cb.finish("", "closed")
    if (!rpcName(method.name)) return cb.finish("", "invalid-method")
    if (timeout < 1 || timeout > 60000) return cb.finish("", "invalid-timeout")
    if (this.pending.size >= 32) return cb.finish("", "busy")
    this.serial = this.serial == i32.MAX_VALUE ? 1 : this.serial + 1
    const key = this.serial.toString()
    const packet = "q" + key + ":" + method.name + ":" + rpcEncode<P>(input)
    if (packet.length > 4000) return cb.finish("", "too-large")
    if (packet.includes("\0")) return cb.finish("", "invalid-value")
    if (!browserView(27, this.view.id, key, timeout)) return cb.finish("", "unavailable")
    if (!browserView(26, this.view.id, packet, 0)) {
      browserView(27, this.view.id, key, 0)
      return cb.finish("", "unavailable")
    }
    this.pending.set(key, cb)
  }

  // Call from the owning view's exported event handler.
  dispatch(id: i32): bool {
    if (this.closed || id != this.view.id) return false
    const event = BrowserView.eventName(id)
    if (event != "rpc" && event != "rpc-timeout") return false
    const packet = BrowserView.eventDetail(id)
    if (event == "rpc-timeout") {
      this.finish(packet, "", "timeout")
      return true
    }
    const end = packet.indexOf(":")
    if (end < 2 || end > 11 || packet.length > 4000 || packet.includes("\0")) return true
    const key = packet.slice(1, end)
    const n = I32.parseInt(key)
    if (n <= 0 || n.toString() != key) return true
    const body = packet.slice(end + 1)
    const kind = packet.charAt(0)
    if (kind == "q") {
      const sep = body.indexOf(":")
      const name = body.slice(0, sep)
      const data = sep > 0 && this.handlers.has(name)
        ? this.handlers.get(name).call(body.slice(sep + 1)) : "eunknown-method"
      let reply = data.charAt(0) + key + ":" + data.slice(1)
      if (reply.length > 4000 || reply.includes("\0")) reply = "e" + key + ":invalid-value"
      browserView(26, id, reply, 0)
    } else if (kind == "r" || kind == "e") {
      this.finish(key, body, kind == "e" ? (body.length ? body : "handler-error") : "")
    }
    return true
  }

  private finish(key: string, value: string, error: string): void {
    if (!this.pending.has(key)) return
    const cb = this.pending.get(key)
    this.pending.delete(key)
    browserView(27, this.view.id, key, 0)
    cb.finish(value, error)
  }

  dispose(): void {
    if (this.closed) return
    this.closed = true
    this.handlers.clear()
    const keys = this.pending.keys()
    for (let i = 0; i < keys.length; i++) this.finish(keys[i], "", "closed")
  }
}

// Independent trays coexist with the original tray() convenience API.
@external("hop", "createTray")
declare function createTray(title: string, handler: string, image: string, template: bool, size: i32): i32
@external("hop", "trayAction")
declare function trayAction(id: i32, op: i32, value: string): bool
@external("hop", "trayFrame")
declare function trayFrame(id: i32, dest: usize): bool
@external("hop", "trayEventAction")
declare function trayEventAction(id: i32, dest: usize, capacity: i32): i32

@external("hop", "trayControl")
declare function trayControl(id: i32, op: i32, value: string, arg: i32): i32

export enum TrayMenuTrigger { Default, Left, Right, Either, Manual }
export enum TrayButton { Unknown, Left, Right, Middle }
export enum TrayStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Failed = -4, InvalidArgument = -5,
  InvalidHandle = -6, WouldBlock = -8, Closed = -9,
}

export class TrayClick {
  constructor(private flags: i32) {}
  get button(): TrayButton { return this.flags & 3 }
  get shift(): bool { return (this.flags & 4) != 0 }
  get control(): bool { return (this.flags & 8) != 0 }
  get alt(): bool { return (this.flags & 16) != 0 }
  get meta(): bool { return (this.flags & 32) != 0 }
}

export class Tray {
  readonly id: i32
  constructor(title: string, handler: string = "", image: string = "", template: bool = false, size: i32 = 22) {
    this.id = createTray(title, handler, image, template, size)
  }
  exists(): bool { return trayAction(this.id, 0, "") }
  show(): bool { return trayAction(this.id, 1, "") }
  hide(): bool { return trayAction(this.id, 2, "") }
  setTitle(title: string): bool { return trayAction(this.id, 3, title) }
  remove(): bool { return trayAction(this.id, 4, "") }
  setImage(image: string): bool { return trayAction(this.id, 5, image) }
  setMenu(json: string): bool { return trayAction(this.id, 6, json) }
  getBounds(): Rect | null {
    const data = new Float64Array(4)
    return trayFrame(this.id, data.dataStart) ? rectAt(data, 0) : null
  }
  // Native only. Check each TrayStatus independently for platform support.
  setTooltip(text: string): i32 { return trayControl(this.id, 0, text, 0) }
  // Separate from the constructor's action handler. Export (id: i32, flags: i32).
  onClick(handler: string): i32 { return trayControl(this.id, 1, handler, 0) }
  updateMenu(json: string): i32 { return trayControl(this.id, 2, json, 0) }
  setMenuTrigger(trigger: TrayMenuTrigger): i32 { return trayControl(this.id, 3, "", trigger) }
  popupMenu(): i32 { return trayControl(this.id, 4, "", 0) }
  popupMenuAtCursor(): i32 { return trayControl(this.id, 5, "", 0) }
  popupMenuAt(x: f64, y: f64): i32 {
    const point = new Float64Array(2)
    point[0] = x
    point[1] = y
    return trayControl(this.id, 6, "", i32(point.dataStart))
  }
  getBoundsLogical(): Rect | null {
    const data = new Float64Array(4)
    return trayControl(this.id, 7, "", i32(data.dataStart)) == 0 ? rectAt(data, 0) : null
  }
  getPopupBounds(width: f64, height: f64, gap: f64 = 0): Rect | null {
    const data = new Float64Array(4)
    data[0] = width
    data[1] = height
    data[2] = gap
    return trayControl(this.id, 8, "", i32(data.dataStart)) == 0 ? rectAt(data, 0) : null
  }
  static action(id: i32): string {
    const length = trayEventAction(id, 0, 0)
    if (length <= 0) return ""
    const bytes = new Uint8Array(length)
    if (trayEventAction(id, bytes.dataStart, length) != length) return ""
    return String.UTF8.decodeUnsafe(bytes.dataStart, length)
  }
}
