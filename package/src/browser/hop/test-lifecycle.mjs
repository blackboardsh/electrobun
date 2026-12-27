import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { fullSDK } from './sdk-files.js'

const sdk = Object.fromEntries(fullSDK.map(name => [
  name, readFileSync(new URL('../../sdks/hop/' + name, import.meta.url), 'utf8'),
]))
const lifecycle = await WebAssembly.compile(await compile(`
  import { LoginItemState, LifecycleStatus, getLoginItem, setLoginItem, relaunch, deferRelaunch, cancelRelaunch } from "electrobun/lifecycle"
  export function preview(): void {
    const login = getLoginItem()
    if (login.state != LoginItemState.Unknown || login.status != LifecycleStatus.Unavailable ||
        setLoginItem(true).status != LifecycleStatus.Unavailable ||
        relaunch(["雪"], "failed") != LifecycleStatus.Unavailable ||
        deferRelaunch() != LifecycleStatus.Unavailable || cancelRelaunch() != LifecycleStatus.Unavailable) unreachable()
  }
  export function nativeApp(): void {
    const next = setLoginItem(true)
    if (next.status != LifecycleStatus.Denied || next.state != LoginItemState.RequiresApproval) unreachable()
    if (relaunch(["a\\0b"], "failed") != LifecycleStatus.InvalidArgument ||
        relaunch(["雪".repeat(22000)], "failed") != LifecycleStatus.InvalidArgument ||
        relaunch(["--", "雪", "", "--", "two words"], "failed") != LifecycleStatus.Ok) unreachable()
  }
  export function failed(status:i32): void {}
`, sdk))
assert.throws(() => launch(lifecycle), /Unsupported import: hop.appLifecycle/)
assert.deepEqual(launch(lifecycle, { assets: new Map() })('preview'), [])
let calls = []
const guest = new WebAssembly.Instance(lifecycle, {
  hop: {
    appLifecycle(op, p, length) {
      calls.push(op)
      const memory = guest.memory.buffer
      if (op === 2) {
        new DataView(memory).setInt32(p, 2, true)
        return -2
      }
      assert.equal(op, 3)
      assert.deepEqual(JSON.parse(Buffer.from(memory, p, length).toString()), ['--', '雪', '', '--', 'two words'])
      return 0
    },
  },
  env: { abort() { assert.fail('lifecycle guest aborted') } },
}).exports
guest.nativeApp()
assert.deepEqual(calls, [2, 3])

const state = await WebAssembly.compile(await compile(`
  import { BrowserWindow, Rect, Display } from "electrobun"
  import { WindowState, WindowMode, WindowPlacement } from "electrobun/window-state"
  export function apply(maximized: bool): bool {
    const placement = new WindowPlacement(new Rect(0,32,800,500), maximized)
    return placement.apply(BrowserWindow.primary())
  }
  export function fill(count: i32): void {
    const window = BrowserWindow.primary()
    for (let i = 0; i < count; i++) window.maximize()
  }
  export function check(): void {
    const label = "editor/雪"
    const normal = new Rect(-1010.5, -120, 900, 600)
    const state = WindowState.create(label, normal)!
    normal.x = 0
    state.observe(WindowMode.Maximized, normal)
    state.observe(WindowMode.Minimized, normal)
    state.observe(WindowMode.Fullscreen, normal)
    if (state.observe(WindowMode.Normal, new Rect(0, 0, NaN, 10))) unreachable()
    const json = state.encode()
    if (WindowState.decode("other", json) ||
        WindowState.decode(label, json.replace('"schemaVersion":1','"schemaVersion":2')) ||
        WindowState.decode(label, json.replace('"width"', '"missing"')) ||
        WindowState.create("雪".repeat(86), normal)) unreachable()
    const restored = WindowState.decode(label, json)!
    if (!restored.maximized || restored.normalBounds.x != -1010.5) unreachable()
    const bounds = new Rect(0,0,800,532)
    const placement = restored.restore([new Display(1, bounds, new Rect(0,32,800,500), 2, true)])!
    if (!placement.maximized || placement.frame.x != 0 || placement.frame.y != 32 ||
        placement.frame.width != 800 || placement.frame.height != 500 ||
        !placement.apply(BrowserWindow.primary())) unreachable()
    if (!restored.observe(WindowMode.Normal, normal) || restored.maximized) unreachable()
  }
`, sdk))
calls = []
const queue = []
const windows = new WebAssembly.Instance(state, {
  hop: {
    windowCommand(op, id, p, x, y) {
      calls.push(op)
      if (op === 18 || op === 7) {
        if (queue.length >= 1024) return 0
        queue.push(op)
      }
      if (op === 18) {
        const memory = windows.memory.buffer
        const dimensions = Buffer.from(memory, p, new DataView(memory).getUint32(p - 4, true)).toString('utf16le')
        assert.deepEqual([id, dimensions, x, y], [0, '800,500', 0, 32])
      }
      return 1
    },
  },
  env: { abort() { assert.fail('window state guest aborted') } },
}).exports
windows.check()
assert.deepEqual(calls, [29, 18, 7])
queue.length = 0
windows.fill(1023)
assert.equal(windows.apply(true), 0) // frame accepted, maximize rejected
assert.equal(queue.length, 1024)
assert.equal(queue.at(-1), 18)
calls.length = 0
assert.equal(windows.apply(true), 0) // no room even for frame
assert.deepEqual(calls, [18])
queue.length = 0
assert.equal(windows.apply(false), 1)
assert.equal(windows.apply(true), 1)
assert.deepEqual(queue, [18, 18, 7])

// Browser previews never show a native panel or receive file grants.
const saveModule = await WebAssembly.compile(await compile(`
  import { BrowserWindow } from "electrobun"
  import { SaveAsOptions, SaveStatus, saveAs, writeSaveAs, finishSaveAs, cancelSaveAs, saveChunkLimit } from "electrobun/save-as"
  export function choose(): i32 {
    return saveAs(BrowserWindow.primary(), new SaveAsOptions("雪.md", "txt,md"), "event")
  }
  export function preview(): void {
    if (choose() != SaveStatus.Unavailable) unreachable()
  }
  export function event(id: i32, status: i32): void {
    if (status != SaveStatus.Ready) return
    if (writeSaveAs(id, new Uint8Array(saveChunkLimit + 1)) != SaveStatus.InvalidArgument) unreachable()
    if (writeSaveAs(id, Uint8Array.wrap(String.UTF8.encode("text"))) != SaveStatus.Ok) unreachable()
  }
  export function finish(id: i32): i32 { return finishSaveAs(id) }
  export function cancel(id: i32): i32 { return cancelSaveAs(id) }
`, sdk))
assert.throws(() => launch(saveModule), /Unsupported import: hop\.(saveAs|windowCommand)/)
assert.deepEqual(launch(saveModule, { assets: new Map() })('preview'), [])
calls = []
const save = new WebAssembly.Instance(saveModule, {
  hop: {
    windowCommand() { assert.fail("primary window needs no creation") },
    saveAs(op, id, p, len) {
      calls.push([op, id])
      const data = Buffer.from(save.memory.buffer, p, len).toString()
      if (!op) {
        assert.deepEqual(JSON.parse(data), { filename: '雪.md', folder: '', extensions: 'txt,md' })
        return 42
      }
      if (op === 1) assert.equal(data, 'text')
      return 0
    },
  },
  env: { abort() { assert.fail('save guest aborted') } },
}).exports
assert.equal(save.choose(), 42)
save.event(42, 1)
assert.equal(save.finish(42), 0)
assert.equal(save.cancel(43), 0)
assert.deepEqual(calls, [[0, 0], [1, 42], [2, 42], [3, 43]])

const dragModule = await WebAssembly.compile(await compile(`
  import { BrowserWindow } from "electrobun"
  import { FileDragActions, FileDragStatus, setFileDrop, dragFiles, getDroppedFile, readDroppedFile,
           readDroppedChunk, releaseDroppedFile } from "electrobun/file-drag"
  export function preview(): void {
    if (setFileDrop(BrowserWindow.primary(), FileDragActions.Copy, "event") != FileDragStatus.Unavailable) unreachable()
  }
  export function check(): void {
    const w = BrowserWindow.primary()
    if (setFileDrop(w, FileDragActions.CopyOrLink, "event")) unreachable()
    if (dragFiles(w, [], FileDragActions.Copy, "event") != FileDragStatus.InvalidArgument) unreachable()
    if (dragFiles(w, ["雪.md"], FileDragActions.Link, "event")) unreachable()
    const file = getDroppedFile(17)!
    if (file.name != "雪.md" || file.action != FileDragActions.Copy || file.x != 1.5 || file.y != 23 || file.size != 424242) unreachable()
    if (readDroppedFile(17, 2, 262145, "event") != FileDragStatus.InvalidArgument) unreachable()
    if (readDroppedFile(17, 2, 42, "event")) unreachable()
    const bytes = readDroppedChunk(17)!
    if (bytes.length != 1 || bytes[0] != 99 || releaseDroppedFile(17)) unreachable()
  }
`, sdk))
assert.throws(() => launch(dragModule), /Unsupported import: hop\.(fileDrag|windowCommand)/)
assert.deepEqual(launch(dragModule, { assets: new Map() })('preview'), [])
calls = []
const drag = new WebAssembly.Instance(dragModule, {
  hop: {
    windowCommand() { assert.fail('primary window needs no creation') },
    fileDrag(op, id, p, len) {
      calls.push(op)
      assert.equal(id, op < 8 ? 0 : 17)
      const data = Buffer.from(drag.memory.buffer, p, len)
      if (op === 6) assert.deepEqual(JSON.parse(data), ['雪.md'])
      if (op === 8) [1.5, 23, 1, 424242].forEach((v, i) => data.writeDoubleLE(v, i * 8))
      if (op === 9 || op === 11) {
        const value = Buffer.from(op === 9 ? '雪.md' : 'c')
        if (len) value.copy(data)
        return value.length
      }
      if (op === 10) assert.deepEqual([data.readBigUInt64LE(), data.readUInt32LE(8)], [2n, 42])
      return 0
    },
  },
  env: { abort() { assert.fail('drag guest aborted') } },
}).exports
drag.check()
assert.deepEqual(calls, [3, 6, 8, 9, 9, 10, 11, 11, 12])
