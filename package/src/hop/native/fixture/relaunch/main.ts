import {
  BrowserWindow, WindowOptions, claimInstance, fileExists, onQuitRequested,
  quit, readTextFile, setTimeout, writeTextFile,
} from "electrobun"
import { LifecycleStatus, relaunch } from "electrobun/lifecycle"

let requests = 0

export function start(): void {
  if (claimInstance("restart") != 1) unreachable()
  const options = new WindowOptions()
  options.hidden = true
  options.activate = false
  new BrowserWindow("Relaunch", 300, 200, "", options)
  setTimeout("deadline", 12000)
  if (fileExists("phase")) {
    if (readTextFile("phase") != "approved") unreachable()
    writeTextFile("phase", "replacement")
    quit()
    return
  }
  onQuitRequested("decide")
  if (relaunch(["veto"], "vetoed") != LifecycleStatus.Ok) unreachable()
}

export function decide(): void {
  if (++requests == 1) return
  if (requests != 2 || !writeTextFile("phase", "approved")) unreachable()
  quit()
}

export function vetoed(status: i32): void {
  if (status != LifecycleStatus.Cancelled || requests != 1) unreachable()
  if (relaunch(["--uninstall", "--automation", "", "雪 mobile"], "failed") != LifecycleStatus.Ok) unreachable()
}

export function failed(status: i32): void { unreachable() }
export function deadline(): void { unreachable() }
