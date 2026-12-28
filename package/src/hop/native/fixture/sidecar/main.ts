// Packaged desktop guest for test-sidecars.mjs. No access to host process APIs.
import {
  BrowserWindow, WindowOptions, onQuitRequested, quit, requestQuit, setTimeout, writeTextFile,
  NativeImage, ImageFormat, ImageStatus,
  SidecarEvent as Event, SidecarStatus as Status, SidecarStream as Stream, SidecarTermination,
  sidecarStart, sidecarWait, sidecarRelease, sidecarReady, sidecarCloseInput, sidecarCancel,
  sidecarRead, sidecarWrite,
} from "electrobun"

let missing = 0
let denied = 0
let echo = 0
let linger = 0
let witness = 0
const input = new Uint8Array(65537)
const output = new Uint8Array(16381)
const stderr = Uint8Array.wrap(String.UTF8.encode("probe 雪"))
const total = 8 * 65537
let sent = 0
let received = 0
let errors = 0
let eof = 0
let exited = false
let blocked = false
let vetoed = false
const reply = new Uint8Array(5)
let used = 0

function fail(reason: string): void {
  writeTextFile("failure", reason)
  quit()
}

export function deadline(): void { fail("deadline") }

// Reuse the signed guest in both optimization modes to exercise the actual
// image bridge and platform codec without another app build or display.
function checkImages(): string {
  const pixel = new Uint8Array(4)
  pixel.set([23, 47, 89, 255])
  const source = NativeImage.fromRGBA(pixel, 1, 1)
  if (source.status) return "image create " + source.status.toString()
  const scaled = source.withScale(2000)
  if (source.close() || scaled.status) return "image scale " + scaled.status.toString()
  const info = scaled.info()
  if (!info || info.width != 2 || info.height != 2 || info.scale != 2000) return "image metadata"
  const out = new Uint8Array(16384)
  if (scaled.copyTo(out, ImageFormat.RGBA) != 16) return "image byte count"
  if (scaled.copyTo(out.subarray(0, 8), ImageFormat.PNG) != ImageStatus.BufferTooSmall) return "image short buffer"
  for (let i = 0; i < 16; i++) {
    if (out[i] != pixel[i % 4]) return "image pixels"
  }
  const size = scaled.copyTo(out, ImageFormat.PNG)
  if (scaled.close() || size <= 8 || size > out.length) return "image PNG " + size.toString()
  const decoded = NativeImage.decode(out.subarray(0, size))
  const dimensions = decoded.info()
  if (!dimensions || dimensions.width != 2 || dimensions.height != 2 || decoded.close()) return "image decode"
  return ""
}

export function start(): void {
  const opts = new WindowOptions()
  opts.hidden = true
  opts.activate = false
  new BrowserWindow("Sidecars", 300, 200, "", opts)
  const problem = checkImages()
  if (problem.length) return fail(problem)
  setTimeout("deadline", 20000)
  if (sidecarCancel(0) != Status.InvalidHandle) return fail("zero handle")
  missing = sidecarStart('{"name":"missing"}', "changed")
  if (missing <= 0) fail("start missing " + missing.toString())
}

function arm(id: i32, stream: Stream): void {
  if (sidecarReady(id, stream) != Status.Ok ||
      sidecarReady(id, stream) != Status.WouldBlock) fail("duplicate readiness")
}

function pump(): void {
  while (sent < total) {
    const n = sidecarWrite(echo, input.subarray(sent % input.length))
    if (n == Status.WouldBlock) {
      blocked = true
      return arm(echo, Stream.Stdin)
    }
    if (n <= 0 || n > 65536) return fail("write " + n.toString())
    sent += n
  }
  if (sidecarCloseInput(echo) != Status.Ok) fail("close stdin")
}

function drain(stream: Stream): void {
  while (true) {
    const n = sidecarRead(echo, stream, output)
    if (n == Status.WouldBlock) return arm(echo, stream)
    if (n == Status.Closed) {
      eof |= stream
      return
    }
    if (n <= 0) return fail("read " + n.toString())
    for (let i = 0; i < n; i++) {
      if (stream == Stream.Stdout) {
        if (output[i] != input[received++ % input.length]) return fail("stdout")
      } else {
        if (errors >= stderr.length || output[i] != stderr[errors++]) return fail("stderr")
      }
    }
  }
}

export function veto(): void {
  vetoed = true
  const ping = new Uint8Array(1)
  ping[0] = 42
  if (sidecarWrite(witness, ping) != 1) return fail("stdin after veto")
  arm(witness, Stream.Stdout)
}

function readWitness(): void {
  const n = sidecarRead(witness, Stream.Stdout, reply.subarray(used))
  if (n <= 0) return fail("witness read")
  used += n
  if (used < 4) return arm(witness, Stream.Stdout)
  if (used == 4) {
    writeTextFile("pid", load<u32>(reply.dataStart).toString())
    onQuitRequested("veto")
    requestQuit()
    return
  }
  if (!vetoed || reply[4] != 42) return fail("veto")
  // Leave a readiness worker, an exit wait and a live helper for teardown.
  arm(witness, Stream.Stderr)
  if (sidecarWait(witness, 15000) != Status.Ok) return fail("pending wait")
  onQuitRequested("")
  writeTextFile("result", "pass")
  quit()
}

// Linger never reads stdin. Stop at the first full queue, with at most 64
// writes of 64 KiB even if the host unexpectedly keeps accepting data.
function fillStdin(): bool {
  for (let i = 0; i < 64; i++) {
    const n = sidecarWrite(linger, input)
    if (n == Status.WouldBlock) return i > 0
    if (n <= 0 || n > 65536) return false
  }
  return false
}

let cancelledRead = false
let cancelledExit = false

// Exercise cancellation independently of closing stdin or approving quit.
// Require startup evidence first so a missing runtime cannot pass as a kill.
function cancelling(event: i32, status: i32, kind: i32, code: i32): void {
  if (event == Event.Ready && kind == Stream.Stdout && used == reply.length) {
    if (cancelledRead || status != Status.Cancelled) return fail("cancel readiness")
    cancelledRead = true
  } else if (status != Status.Ok) return fail("cancel status " + status.toString())
  else if (event == Event.Started) return arm(linger, Stream.Stdout)
  else if (event == Event.Ready && kind == Stream.Stdout) {
    const n = sidecarRead(linger, Stream.Stdout, reply.subarray(used))
    if (n <= 0) return fail("Bun startup")
    used += n
    if (used < reply.length) return arm(linger, Stream.Stdout)
    if (reply[0] != 0x42) return fail("Bun marker")
    writeTextFile("cancelled", load<u32>(reply.dataStart + 1).toString())
    if (!fillStdin()) return fail("cancel backpressure")
    // The PID marker is the only stdout. The pending read cannot become
    // ready just because the OS moved some stdin into the child's pipe.
    arm(linger, Stream.Stdout)
    if (sidecarWait(linger, 5000) != Status.Ok || sidecarCancel(linger) != Status.Ok)
      return fail("cancel")
    if (sidecarWrite(linger, input) != Status.Cancelled) return fail("write after cancel")
    return
  } else if (event == Event.Waited) {
    if (cancelledExit || (kind != SidecarTermination.Signal && kind != SidecarTermination.Exited) || code == 0)
      return fail("cancel termination")
    cancelledExit = true
  } else if (event == Event.Released) {
    if (!cancelledRead || !cancelledExit || sidecarCancel(linger) != Status.InvalidHandle)
      return fail("cancelled handle")
    used = 0
    witness = sidecarStart('{"name":"witness"}', "changed")
    if (witness <= 0 || witness == linger || sidecarCancel(linger) != Status.InvalidHandle)
      fail("reused cancelled ID")
    return
  } else return fail("unexpected cancel event")
  // Stream wakeup and child exit can arrive in either order. Keep the
  // handle live until both arrive so release cannot masquerade as cancel.
  if (cancelledRead && cancelledExit && sidecarRelease(linger) != Status.Ok) fail("cancel release")
}

export function changed(id: i32, event: i32, status: i32, kind: i32, code: i32): void {
  if (id == missing || id == denied) {
    if (event != Event.Started || status != Status.Denied ||
        sidecarCancel(id) != Status.InvalidHandle) return fail("denial " + status.toString())
    if (id == missing) {
      denied = sidecarStart('{"name":"witness","args":["forbidden"]}', "changed")
      if (denied <= 0 || denied == missing) fail("invalid denied ID")
      return
    }
    echo = sidecarStart('{"name":"echo","args":["probe 雪"]}', "changed")
    if (echo <= 0 || echo == denied || sidecarCancel(denied) != Status.InvalidHandle)
      fail("reused denied ID")
    return
  }
  if (id == linger) return cancelling(event, status, kind, code)
  if (status != Status.Ok && !(event == Event.Ready && status == Status.Closed))
    return fail("event " + event.toString() + " status " + status.toString())
  if (id == witness) {
    if (event == Event.Started) return arm(witness, Stream.Stdout)
    if (event == Event.Ready && kind == Stream.Stdout) return readWitness()
    return fail("unexpected witness event")
  }
  if (id != echo) return fail("unknown ID")
  if (event == Event.Started) {
    if (sidecarWait(id, 15000) != Status.Ok || sidecarWait(id, 0) != Status.WouldBlock)
      return fail("duplicate wait")
    arm(id, Stream.Stdout)
    arm(id, Stream.Stderr)
    for (let i = 0; i < input.length; i++) input[i] = <u8>(i % 251)
    pump()
  } else if (event == Event.Ready) {
    if (kind == Stream.Stdin) pump()
    else drain(kind)
  } else if (event == Event.Waited) {
    if (kind != SidecarTermination.Exited || code != 0) return fail("worker exit")
    exited = true
  } else if (event == Event.Released) {
    if (sidecarCancel(id) != Status.InvalidHandle) return fail("released handle")
    linger = sidecarStart('{"name":"linger"}', "changed")
    if (linger <= 0 || linger == echo || sidecarCancel(echo) != Status.InvalidHandle)
      fail("reused released ID")
    return
  } else return fail("unknown event")
  if (exited && eof == 3) {
    if (!blocked || received != total || errors != stderr.length) return fail("queue or counts")
    if (sidecarRelease(id) != Status.Ok) fail("release")
  }
}
