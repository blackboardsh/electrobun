// Opt-in desktop lifecycle API, imported from "electrobun/lifecycle".
import { quoteJson } from "./json"

export enum LifecycleStatus {
  Ok = 0, Unavailable = -1, Denied = -2, Cancelled = -3, Failed = -4,
  InvalidArgument = -5, InvalidHandle = -6, BufferTooSmall = -7, WouldBlock = -8, Closed = -9
}
export enum LoginItemState {
  Unknown = -1, Disabled = 0, Enabled, RequiresApproval, NotFound
}
export class LoginItemResult {
  constructor(public status: LifecycleStatus, public state: LoginItemState) {}
}

@external("hop", "appLifecycle")
declare function lifecycle(op: i32, ptr: usize, len: i32, handler: string): i32

function login(op: i32): LoginItemResult {
  const out = new Int32Array(1)
  out[0] = LoginItemState.Unknown
  const status = lifecycle(op, out.dataStart, 4, "")
  return new LoginItemResult(status, out[0])
}
export function getLoginItem(): LoginItemResult { return login(0) }
// Denied can carry RequiresApproval when user action is necessary.
export function setLoginItem(enabled: bool): LoginItemResult { return login(enabled ? 2 : 1) }

// Returns Ok when queued. The error export (status: i32) runs after a
// veto or failed launch. The existing onQuitRequested handler calls quit()
// to approve, or returns without approving to veto. For an async prompt,
// call deferRelaunch() inside the handler, then quit() or cancelRelaunch().
export function relaunch(args: string[], onError: string): LifecycleStatus {
  if (!onError.length || args.length > 4096) return LifecycleStatus.InvalidArgument
  const parts: string[] = []
  let size = 2
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    if (arg.length > 65536 || arg.includes("\0")) return LifecycleStatus.InvalidArgument
    const part = quoteJson(arg)
    size += String.UTF8.byteLength(part) + (i ? 1 : 0)
    if (size > 65536) return LifecycleStatus.InvalidArgument
    parts.push(part)
  }
  const bytes = String.UTF8.encode("[" + parts.join(",") + "]")
  return lifecycle(3, changetype<usize>(bytes), bytes.byteLength, onError)
}
export function deferRelaunch(): LifecycleStatus { return lifecycle(4, 0, 0, "") }
export function cancelRelaunch(): LifecycleStatus { return lifecycle(5, 0, 0, "") }
