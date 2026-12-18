import { BrowserWindow, WindowEvent, currentUIWindowId, setTimeout, quit } from "electrobun"
import { Frame } from "electrobun/thunder"

const html = '<main><gpuview id="scene"></gpuview></main>'
const css = 'body {margin:0} gpuview {display:block;width:200px;height:160px}'
const batch = new Frame()
let a!: BrowserWindow
let b!: BrowserWindow
let red = 0
let green = 0
let closed = false
let closing = false
let before = 0
let polls = 0

export function start(): void {
  a = new BrowserWindow("Red", 260, 220, "changed")
  b = new BrowserWindow("Green", 260, 220, "changed")
  if (!setTimeout("check", 100)) unreachable()
}
export function changed(id: i32, event: i32): void {
  if (event == WindowEvent.Ready) {
    const win = id == a.id ? a : b
    win.move(id == a.id ? 40 : 340, 80)
    if (!win.mountUI(html, css)) unreachable()
  }
  if (event == WindowEvent.Closed && id == a.id) {
    closed = true
    before = green
  }
}
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  const id = currentUIWindowId()
  if (id == a.id && !closed) red++
  else if (id == b.id) green++
  else unreachable()
  const color: u32 = id == a.id ? 0xff0000 : 0x00ff00
  batch.vertex(-1,-1,.5,1,color)
  batch.vertex(1,-1,.5,1,color)
  batch.vertex(0,1,.5,1,color)
  batch.present()
}
export function check(): void {
  if (currentUIWindowId() != 0 || ++polls > 200) unreachable()
  if (closed && green > before + 2) { quit(); return }
  if (!closing && red >= 3 && green >= 3) {
    closing = true
    a.close()
  }
  if (!setTimeout("check", 100)) unreachable()
}
