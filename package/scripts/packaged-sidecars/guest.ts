// Only the sidecar imports and app-owned storage cross the guest boundary.
import {
  BrowserWindow, WindowOptions, quit, setTimeout, writeTextFile,
  SidecarEvent as Event, SidecarStream as Stream, SidecarStatus as Status,
  SidecarTermination, sidecarStart, sidecarWait, sidecarWrite, sidecarRead,
  sidecarCloseInput, sidecarReady, sidecarRelease, sidecarCancel
} from "electrobun"

const data = new Uint8Array(65557)
const probe = new Uint8Array(8191)
const diagnostic = Uint8Array.wrap(String.UTF8.encode("text 🐇ok"))
let handle: i32 = 0
let sent = 0
let output = 0
let errors = 0
let closed = 0
let done = false

function fail(message: string): void {
  writeTextFile("failure", message)
  quit()
}
export function expired(): void { fail("deadline") }

export function start(): void {
  const opts = new WindowOptions()
  opts.hidden = true
  opts.activate = false
  new BrowserWindow("Reader", 250, 180, "", opts)
  setTimeout("expired", 20000)
  for (let i = 0; i < data.length; i++) data[i] = <u8>(i % 251)
  handle = sidecarStart('{"name":"reader","args":["text 🐇"],"env":{"READER_MODE":"ok"}}', "observe")
  if (handle <= 0) fail("start " + handle.toString())
}

function watch(stream: Stream): void {
  if (sidecarReady(handle, stream) != Status.Ok) fail("ready")
}

function pump(): void {
  while (sent < data.length) {
    const count = sidecarWrite(handle, data.subarray(sent))
    if (count == Status.WouldBlock) return watch(Stream.Stdin)
    if (count <= 0 || count > 65536 || sent + count > data.length) return fail("write")
    sent += count
  }
  if (sidecarCloseInput(handle) != Status.Ok) return fail("close input")
}

function drain(stream: Stream): void {
  while (true) {
    const count = sidecarRead(handle, stream, probe)
    if (count == Status.WouldBlock) return watch(stream)
    if (count == Status.Closed) {
      closed |= stream
      return
    }
    if (count <= 0 || count > probe.length) return fail("read " + count.toString())
    for (let i = 0; i < count; i++) {
      if (stream == Stream.Stdout) {
        if (output >= data.length || probe[i] != data[output++]) return fail("payload")
      } else {
        if (errors >= diagnostic.length || probe[i] != diagnostic[errors++]) return fail("diagnostic")
      }
    }
  }
}

export function observe(id: i32, event: i32, status: i32, kind: i32, code: i32): void {
  if (id != handle || (status != Status.Ok && !(event == Event.Ready && status == Status.Closed)))
    return fail("event " + event.toString() + " status " + status.toString())
  if (event == Event.Started) {
    if (sidecarWait(id, 15000) != Status.Ok) return fail("wait")
    watch(Stream.Stdout)
    watch(Stream.Stderr)
    pump()
  } else if (event == Event.Ready) {
    if (kind == Stream.Stdin) pump()
    else drain(kind)
  } else if (event == Event.Waited) {
    if (kind != SidecarTermination.Exited || code != 17) return fail("termination")
    done = true
  } else if (event == Event.Released) {
    if (sidecarCancel(id) != Status.InvalidHandle) return fail("retirement")
    writeTextFile("result", "pass")
    return quit()
  } else return fail("unexpected notification")
  if (done && closed == 3) {
    if (sent != data.length || output != data.length || errors != diagnostic.length) return fail("length")
    if (sidecarRelease(id) != Status.Ok) fail("release")
  }
}
