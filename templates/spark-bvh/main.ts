import { window, size, text } from "electrobun"
import { Frame, RayScene } from "electrobun/thunder"
import { shader } from "./shaders"

let scene: RayScene | null = null
const transforms = new Float32Array(24)
let angle: f32 = 0
const fallback = new Frame()

export function start(): void {
  window("Thunder · Inline shadows")
  size(896, 562)
  if (!RayScene.supported()) {
    text("status", "Requires a Thunder build on an M3 or newer Mac.")
    return
  }
  const v = new Float32Array(9)
  v[0]=-0.7; v[1]=-0.5; v[3]=0.7; v[4]=-0.5; v[7]=0.7
  const indices = new Uint32Array(3)
  indices[1]=1; indices[2]=2
  scene = RayScene.create(v, indices, shader)
  text("status", scene ? "Inline shadows    /    Drag horizontally to rotate" : "Shader or mesh creation failed")
}

export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, pressed:i32):void {
  const s = scene
  if (s) {
    angle += pressed ? dx * 0.012 : dt * 0.7
    for (let i=0; i<2; i++) {
      const k = 12*i
      const theta = i ? -angle : angle
      transforms[k] = transforms[k+4] = Mathf.cos(theta)
      transforms[k+1] = Mathf.sin(theta)
      transforms[k+3] = -transforms[k+1]
      transforms[k+8] = 1
      transforms[k+9] = i ? 0.95 : -1.3
      transforms[k+11] = i ? 0.45 : 0.8
    }
    if (s.instances(transforms) && s.dispatch(128*72) && s.present(128*72*6)) return
    s.dispose()
    scene = null
    text("status", "Ray presentation failed")
  }
  fallback.present()
}
