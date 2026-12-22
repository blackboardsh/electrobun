import { window, size, text } from "electrobun"
import { Frame, RayScene, RayBatch } from "electrobun/thunder"
import { shader } from "./shaders"

let batch: RayBatch | null = null
let scene: RayScene | null = null
const transforms = new Float32Array(24)
let angle: f32 = 0
const fallback = new Frame()

export function start(): void {
  window("Thunder · Inline shadows")
  size(896, 562)
  if (!RayBatch.supported()) {
    text("status", "Requires a Thunder desktop build.")
    return
  }
  setup(true)
}

function setup(inline:bool):void {
  const v = new Float32Array(9)
  v[0]=-0.7; v[1]=-0.5; v[3]=0.7; v[4]=-0.5; v[7]=0.7
  const indices = new Uint32Array(3)
  indices[1]=1; indices[2]=2
  if (inline && RayScene.supported()) scene = RayScene.create(v, indices, shader)
  if (scene) {
    text("status", "Inline shadows    /    Drag horizontally to rotate")
    return
  }
  batch = RayBatch.create(v, indices)
  if (!batch) {
    text("status", "Scene creation failed")
    return
  }
  prepareRays()
  text("status", "Ray shadows    /    Drag horizontally to rotate")
}

export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, pressed:i32):void {
  const s = scene
  if (s || batch) {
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
    if (s) {
      if (s.instances(transforms) && s.dispatch(128*72) && s.present(128*72*6)) return
      s.dispose()
      scene = null
      setup(false)
    }
    const b = batch
    if (b) {
      io.set(input)
      if (b.instances(transforms) && b.trace(io)) {
        drawTiles()
        return
      }
      b.dispose()
      batch = null
      text("status", "Ray query failed")
    }
  }
  fallback.present()
}

// Portable path for devices without inline Metal queries. Cache the lighting
// and ray inputs since only the occluders change. Keep under Frame's 49,152 vertices.
const cols = 112, rows = 63
const input = new Float32Array(cols*rows*8)
const io = new Float32Array(cols*rows*8)
const colors = new Uint32Array(cols*rows)
function channel(x:f32):u32 { return u32(Mathf.min(1,x)*255+0.5) }

function prepareRays():void {
  for (let i=0;i<cols*rows;i++) {
    const k=i*8
    const x:f32=((f32(i%cols)+0.5)/f32(cols)-0.5)*8
    const y:f32=((f32(i/cols)+0.5)/f32(rows)-0.5)*4.5
    const dx:f32=-1.2-x, dy:f32=0.9-y
    const d=Mathf.sqrt(dx*dx+dy*dy+9)
    input[k]=x; input[k+1]=y; input[k+3]=0.001
    input[k+4]=dx/d; input[k+5]=dy/d; input[k+6]=3/d; input[k+7]=d
    const light=Mathf.pow(3/d,3)
    colors[i]=(channel(0.08+light)<<16)|(channel(0.09+0.67*light)<<8)|channel(0.19+0.36*light)
  }
}

function drawTiles():void {
  for (let i=0;i<cols*rows;i++) {
    const x:f32=f32(i%cols)*2/f32(cols)-1, y:f32=f32(i/cols)*2/f32(rows)-1
    const u:f32=x+2.0/f32(cols), v:f32=y+2.0/f32(rows)
    const c:u32=io[i*8]!=0 ? 0x141730 : colors[i]
    fallback.vertex(x,y,0.5,1,c)
    fallback.vertex(u,y,0.5,1,c)
    fallback.vertex(u,v,0.5,1,c)
    fallback.vertex(x,y,0.5,1,c)
    fallback.vertex(u,v,0.5,1,c)
    fallback.vertex(x,v,0.5,1,c)
  }
  fallback.present()
}
