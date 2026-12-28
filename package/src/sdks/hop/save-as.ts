// Desktop-only, scoped, write-once destination. No pathname or reusable
// filesystem permission is returned to the guest. This API publishes new
// files only. Existing files return Unavailable because OS paths cannot
// by themselves establish the identity of a confirmed overwrite target.
import { BrowserWindow } from "./index"
import { quoteJson } from "./json"

export enum SaveStatus {
  Ready = 1, Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4,
  InvalidArgument = -5, InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9
}
export class SaveAsOptions {
  constructor(public filename: string = "", public extensions: string = "", public folder: string = "") {}
}
@external("hop", "saveAs")
declare function save(op: i32, id: i32, ptr: usize, size: i32, handler: string): i32

// Returns a positive guest ID or negative SaveStatus. The export
// (id: i32, status: i32) receives Ready for each available write slot.
// On Ready submit one chunk, finish, or cancel. All nonpositive events
// are terminal. Extensions are hints, for example "txt,md,tar.gz".
export function saveAs(owner: BrowserWindow, options: SaveAsOptions, handler: string): i32 {
  if (owner.id < 0) return SaveStatus.InvalidHandle
  if (!handler.length || options.filename.length > 255 ||
      options.extensions.length > 2047 || options.folder.length > 131072) return SaveStatus.InvalidArgument
  const data = String.UTF8.encode('{"filename":' + quoteJson(options.filename) +
    ',"extensions":' + quoteJson(options.extensions) + ',"folder":' + quoteJson(options.folder) + '}')
  return save(0, owner.id, changetype<usize>(data), data.byteLength, handler)
}
// A chunk is copied before return. Large documents need no aggregate copy.
export const saveChunkLimit: i32 = 256 * 1024
export function writeSaveAs(id: i32, bytes: Uint8Array): SaveStatus {
  if (bytes.length < 1 || bytes.length > saveChunkLimit) return SaveStatus.InvalidArgument
  return save(1, id, bytes.dataStart, bytes.length, "")
}
// Once finish is accepted the commit can no longer be cancelled.
export function finishSaveAs(id: i32): SaveStatus { return save(2, id, 0, 0, "") }
export function cancelSaveAs(id: i32): SaveStatus { return save(3, id, 0, 0, "") }
