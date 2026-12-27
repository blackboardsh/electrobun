// Only the supervised smoke test writes its own synthetic launch data.
import {
  BrowserWindow, WindowOptions, claimInstance, releaseInstance, launchEventJSON,
  onLaunch, onOpenURL, openedURL, quit, setTimeout, writeTextFile,
} from "electrobun"

let events = ""
let urls = ""
let count = 0

export function start(): void {
  const role = claimInstance("probe 雪")
  if (role != 1) {
    writeTextFile("secondary", role.toString())
    quit()
    return
  }
  const opts = new WindowOptions()
  opts.hidden = true
  opts.activate = false
  new BrowserWindow("Probe", 300, 200, "", opts)
  setTimeout("deadline", 20000)
  // Subscribe after the launch URL has reached the platform delegate.
  setTimeout("subscribe", 250)
}

export function subscribe(): void {
  const status = onLaunch("receive")
  onOpenURL("legacy")
  writeTextFile("subscription", status.toString())
}

export function legacy(): void {
  urls += openedURL() + "\n"
  writeTextFile("urls", urls)
}

export function receive(): void {
  events += launchEventJSON() + "\n"
  writeTextFile("events", events)
  if (++count == 4) setTimeout("finish", 250)
}

export function finish(): void {
  onOpenURL("")
  const status = onLaunch("")
  writeTextFile("finished", status.toString() + "," + releaseInstance().toString())
  quit()
}

export function deadline(): void {
  writeTextFile("timeout", "1")
  quit()
}
