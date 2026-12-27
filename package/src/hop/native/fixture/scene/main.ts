import { window, size, setTitle, setTimeout, quit, requestSceneFrame, waitForSceneInput } from "electrobun"
import { Pass, Key, keyDown } from "electrobun/thunder"
import { shader } from "./shader"

// The observer advances each transition only after seeing the exact window title.
let calls = 0, saved = 0, stage = 0

export function start(): void {
  window("Scene boot")
  size(360, 240)
}

export function sample(): void {
  saved = calls
  if (setTimeout("verify", 400) <= 0) unreachable()
}

export function verify(): void {
  if (calls != saved) setTitle("Failed idle")
  else if (waitForSceneInput()) setTitle("Failed timer accepted yield")
  else if (requestSceneFrame(99)) setTitle("Failed missing owner")
  else {
    stage = 1
    if (!requestSceneFrame()) {
      stage = 0
      setTitle("Failed explicit resume")
    }
  }
}

export function finish(): void { quit() }

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  calls++
  if (calls < 3) return // A silent startup tick must keep going.
  if (calls == 3) {
    Pass.program(0, shader)
    if (setTimeout("sample", 900) <= 0) unreachable()
  }
  const held = keyDown(Key.W)
  Pass.draw(0)
  Pass.present()
  if (!waitForSceneInput()) {
    setTitle("Failed yield")
    return
  }
  if (stage == 1) {
    stage = 2
    setTitle("Scene ready")
  } else if (stage == 2 && held) {
    stage = 3
    setTitle("Scene press")
  } else if (stage == 3 && !held) {
    stage = 4
    setTitle("Scene release")
  } else if (stage == 4 && held) {
    stage = 5
    setTitle("Scene blur armed")
  } else if (stage == 5 && !held) {
    stage = 6
    setTitle("Scene blur cleared")
    if (setTimeout("finish", 1200) <= 0) unreachable()
  }
}
