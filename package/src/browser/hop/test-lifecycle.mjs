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
  import { WindowState, WindowMode } from "electrobun/window-state"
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
const windows = new WebAssembly.Instance(state, {
  hop: {
    windowCommand(op, id, p, x, y) {
      calls.push(op)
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
