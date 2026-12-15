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
