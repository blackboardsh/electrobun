// Local Spark desktop only. Register after mounting a window. Each positive
// drop result is a read-only handle scoped to that window's current view.
// Release every handle when done. Closing or re-registering revokes them.
import { BrowserWindow } from "./index"
import { quoteJson } from "./json"

export enum FileDragActions { None = 0, Copy = 1, Link = 2, CopyOrLink = 3 }
export enum FileDragStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4,
  InvalidArgument = -5, InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9
}
@external("hop", "fileDrag")
declare function drag(op: i32, id: i32, ptr: usize, size: i32, handler: string): i32

// Export (windowId: i32, result: i32) receives zero on registration,
// one positive handle per dropped file, or a negative FileDragStatus.
// Use None to remove a registration. Up to 64 handles can be live at once.
export function setFileDrop(owner: BrowserWindow, actions: FileDragActions, handler: string): FileDragStatus {
  if (owner.id < 0) return FileDragStatus.InvalidHandle
  if (!handler.length || u32(actions) > 3) return FileDragStatus.InvalidArgument
  return drag(actions, owner.id, 0, 0, handler)
}

// Start from an active gesture on the source window. Only app-private
// or independently picker-granted files qualify. Export (windowId: i32,
// result: i32) receives Copy, Link, or a negative FileDragStatus.
export function dragFiles(owner: BrowserWindow, paths: string[], actions: FileDragActions, handler: string): FileDragStatus {
  if (owner.id < 0) return FileDragStatus.InvalidHandle
  if (!handler.length || actions < 1 || actions > 3 || !paths.length || paths.length > 64) return FileDragStatus.InvalidArgument
  let remaining = 1 << 20
  const parts = new Array<string>()
  for (let i = 0; i < paths.length; i++) {
    const path = paths[i]
    const n = String.UTF8.byteLength(path)
    if (!n || n > 131072 || n > remaining || path.includes("\0")) return FileDragStatus.InvalidArgument
    remaining -= n
    parts.push(quoteJson(path))
  }
  const data = String.UTF8.encode("[" + parts.join(",") + "]")
  return drag(4 | actions, owner.id, changetype<usize>(data), data.byteLength, handler)
}

export class DroppedFile {
  constructor(public id: i32, public name: string, public x: f64, public y: f64,
              public action: FileDragActions, public size: u64) {}
}

// x and y are logical coordinates measured from the view's top left.
export function getDroppedFile(id: i32): DroppedFile | null {
  const info = new Float64Array(4)
  if (drag(8, id, info.dataStart, 32, "") != 0) return null
  const n = drag(9, id, 0, 0, "")
  if (n <= 0 || n > 131072) return null
  const name = new ArrayBuffer(n)
  if (drag(9, id, changetype<usize>(name), n, "") != n) return null
  return new DroppedFile(id, String.UTF8.decode(name), info[0], info[1], i32(info[2]), u64(info[3]))
}

// One pending read per file. Export (fileId: i32, count: i32) receives a
// byte count, zero at EOF or a negative FileDragStatus. Copy with
// readDroppedChunk during this callback. Release cancels pending callbacks.
export function readDroppedFile(id: i32, offset: u64, length: i32, handler: string): FileDragStatus {
  if (!handler.length || length < 1 || length > 256 * 1024) return FileDragStatus.InvalidArgument
  const request = new Uint8Array(12)
  store<u64>(request.dataStart, offset)
  store<u32>(request.dataStart + 8, length)
  return drag(10, id, request.dataStart, 12, handler)
}
export function readDroppedChunk(id: i32): Uint8Array | null {
  const n = drag(11, id, 0, 0, "")
  if (n < 0 || n > 256 * 1024) return null
  const bytes = new Uint8Array(n)
  if (n > 0 && drag(11, id, bytes.dataStart, n, "") != n) return null
  return bytes
}
export function releaseDroppedFile(id: i32): FileDragStatus { return drag(12, id, 0, 0, "") }
