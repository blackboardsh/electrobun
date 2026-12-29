import { window, text, signal, size, value } from "electrobun"
import { IndexedGeometry, RenderPass, pointerX, pointerY } from "electrobun/thunder"

// One vertex per cell lets Thunder interpolate dye at display resolution.
// The interpreter has a per-call fuel budget. Both paths stay below the
// 65,536 vertex limit and reuse their storage when switching resolutions.
const levels: StaticArray<i32> = isDefined(SPARK_NATIVE)
  ? [72, 96, 128, 160, 176, 192, 216]
  : [120, 160, 192, 224, 264, 304, 352]
const largest = levels[levels.length-1]
const capacity = largest * largest / 2
let level = 3, automatic = true, shape: f32 = 2
let W = levels[level], H = W / 2
const vertices = new ArrayBuffer(capacity * 11 * 4)
const indices = new ArrayBuffer(capacity * 6 * 4)
const mvp = new Float32Array(16)
const pass = new RenderPass()
function makeMesh(): IndexedGeometry {
  return new IndexedGeometry(Float32Array.wrap(vertices, 0, W*H*11),
    Uint32Array.wrap(indices, 0, (W-1)*(H-1)*6))
}
let mesh = makeMesh()
function layout(): void {
  const points = mesh.vertices, triangles = mesh.indices
  let n = 0
  for (let j = 0; j < H; j++) for (let k = 0; k < W; k++) {
    const i = j*W+k, p = 11*i
    unchecked(points[p] = 2*f32(k)/f32(W-1)-1)
    unchecked(points[p+1] = 1-2*f32(j)/f32(H-1))
    unchecked(points[p+2] = .5)
    unchecked(points[p+8] = 1)
    if (j == H-1 || k == W-1) continue
    unchecked(triangles[n++] = i)
    unchecked(triangles[n++] = i+W)
    unchecked(triangles[n++] = i+1)
    unchecked(triangles[n++] = i+1)
    unchecked(triangles[n++] = i+W)
    unchecked(triangles[n++] = i+W+1)
  }
  signal("width", W); signal("height", H)
  signal("level", level)
}

// Contiguous six-float cells. Keep the owning arrays alive across frames.
@unmanaged class Cell {
  x: f32
  y: f32
  r: f32
  g: f32
  b: f32
  heat: f32
}
@inline
function cell(field: StaticArray<f32>, i: i32): Cell {
  return changetype<Cell>(changetype<usize>(field) + i*24)
}
let front = new StaticArray<f32>(capacity*6), back = new StaticArray<f32>(capacity*6)
const pressure = new StaticArray<f32>(capacity)
const divergence = new StaticArray<f32>(capacity)
const curl = new StaticArray<f32>(capacity)
let tool = 0, colors = 0, paused = false, frames = 0, elapsed: f32 = 0
let radius = 8, force = 68, swirl = 42, viscosity = 12, fade = 18, hue = 54
const palettes = ["Aurora", "Plasma", "Ember", "Ultraviolet"]
const names = ["Ink","Vortex","Heat","Erase"]

function controls(): void {
  signal("automatic", automatic ? 1 : 0)
  for (let i = 0; i < 4; i++) signal(names[i], i == tool ? 1 : 0)
  text("paletteLabel", palettes[colors])
  text("tool", names[tool])
  text("pauseLabel", paused ? "Resume" : "Pause")
  signal("radius", radius); signal("force", force); signal("swirl", swirl)
  signal("viscosity", viscosity); signal("fade", fade); signal("hue", hue)
}
export function ink(): void { tool=0; controls() }
export function vortex(): void { tool=1; controls() }
export function heat(): void { tool=2; controls() }
export function erase(): void { tool=3; controls() }
export function pause(): void { paused=!paused; dragging=false; restartSamples(); controls() }
export function palette(): void { colors=(colors+1)%4; controls() }
export function tune(): void {
  radius=clampField("radius",2,18,radius)
  force=clampField("force",5,100,force)
  swirl=clampField("swirl",0,100,swirl)
  viscosity=clampField("viscosity",0,100,viscosity)
  fade=clampField("fade",0,100,fade)
  hue=clampField("hue",0,100,hue)
  controls()
}

function clampField(key:string, low:i32, high:i32, fallback:i32):i32 {
  const v=value(key)
  return v.length ? max(low,min(high,I32.parseInt(v))) : fallback
}

let slow = 0, fast = 0, settle = 0, cooldown: f32 = 0
function restartSamples(): void {
  elapsed = 0; frames = 0; slow = 0; fast = 0; settle = 3
}
export function resolution(): void {
  level = clampField("resolution", 0, levels.length-1, level)
  automatic = false
  restartSamples()
  signal("automatic", 0); signal("level", level)
}
export function auto(): void {
  automatic = !automatic
  cooldown = 0
  restartSamples()
  signal("automatic", automatic ? 1 : 0)
}

// Use the interval between accepted frames, before clamping simulation dt.
// Some hosts cap this at 50 ms. A single missed frame or wake-up should
// never change the grid. Require sustained headroom before trying more work.
function measure(dt: f32): void {
  if (!(dt > 0 && dt < .15)) { restartSamples(); return }
  if (settle > 0) { settle--; return }
  elapsed += dt; frames++
  if (elapsed < .55) return
  const fps = f32(frames)/elapsed
  text("fps", fps <= 20.01 ? "≤20" : i32(Mathf.round(fps)).toString())
  cooldown = Mathf.max(0, cooldown - elapsed)
  elapsed = 0; frames = 0
  if (!automatic) return
  slow = fps < 23.99 ? slow+1 : 0
  fast = fps >= 36 && cooldown <= 0 ? fast+1 : 0
  if ((slow >= 2 || fps <= 20.01) && level > 0) {
    // A whole window at the host's cap can mean a much slower interpreter.
    level = max(0, level - (isDefined(SPARK_NATIVE) && fps <= 20.01 ? 2 : 1))
    cooldown = 8
    restartSamples()
  } else if (fast >= 2 && level < levels.length-1) {
    level++
    restartSamples()
  }
}

// Shared bilinear interpolation for semi-Lagrangian transport and resizes.
@inline
function sample(src: StaticArray<f32>, dst: Cell, x: f32, y: f32): void {
  const p = i32(x)+W*i32(y), u = x-f32(i32(x)), v = y-f32(i32(y))
  const a = cell(src,p), b = cell(src,p+1), c = cell(src,p+W), d = cell(src,p+W+1)
  const wa:f32 = (1-u)*(1-v), wb = u*(1-v), wc:f32 = (1-u)*v, wd = u*v
  dst.x = a.x*wa+b.x*wb+c.x*wc+d.x*wd
  dst.y = a.y*wa+b.y*wb+c.y*wc+d.y*wd
  dst.r = a.r*wa+b.r*wb+c.r*wc+d.r*wd
  dst.g = a.g*wa+b.g*wb+c.g*wc+d.g*wd
  dst.b = a.b*wa+b.b*wb+c.b*wc+d.b*wd
  dst.heat = a.heat*wa+b.heat*wb+c.heat*wc+d.heat*wd
}

function resize(w: i32, h: i32): void {
  const sx = f32(W-1)/f32(w-1), sy = f32(H-1)/f32(h-1)
  back.fill(0)
  for (let j = 1; j < h-1; j++) for (let k = 1; k < w-1; k++) {
    const dst = cell(back,j*w+k)
    sample(front,dst,f32(k)*sx,f32(j)*sy)
    dst.x /= sx; dst.y /= sy
  }
  const old = front; front = back; back = old
  back.fill(0); pressure.fill(0); curl.fill(0)
  W = w; H = h
  mesh.dispose()
  mesh = makeMesh()
  layout()
  restartSamples()
}

// Pointer positions are normalized. Velocities are in cells per second,
// and the brush radius scales with the grid's shorter dimension.
function component(h:f32, offset:f32, saturation:f32):f32 {
  const k = (h*6+offset)%6
  return 1-saturation*Mathf.max(0,Mathf.min(1,Mathf.min(k,4-k)))
}
function stroke(x:f32, y:f32, dx:f32, dy:f32, kind:i32, h:f32, r:f32, power:f32): void {
  let sat:f32=.88
  if(colors==0) h=h*.58+.36
  else if(colors==1) { h=h*.34+.80; sat=.88 }
  else if(colors==2) { h=h*.16+.01; sat=.92 }
  else { h=h*.24+.68; sat=.80 }
  const cr=component(h,5,sat), cg=component(h,3,sat), cb=component(h,1,sat)
  const w = f32(W-3), hgt = f32(H-3)
  r *= f32(min(W,H))/72
  const distance = Mathf.sqrt(dx*dx*w*w + dy*dy*hgt*hgt)
  const steps = min(32, max(1, i32(Mathf.ceil(distance/Mathf.max(1,r*.45)))))
  for (let step = 1; step <= steps; step++) {
    const t = f32(step)/f32(steps)-1
    const px:f32 = 1+(x+t*dx)*w, py:f32 = 1+(y+t*dy)*hgt
    for(let j=max(1,i32(py-r));j<=min(H-2,i32(py+r));j++)
      for(let i=max(1,i32(px-r));i<=min(W-2,i32(px+r));i++) {
        const u=f32(i)-px, v=f32(j)-py, d=Mathf.sqrt(u*u+v*v)
        if(d>=r) continue
        const a = cell(front,j*W+i), f:f32=(1-d/r)*(1-d/r)
        if(kind==3) {
          const keep:f32=1-f*.92
          a.x*=keep; a.y*=keep; a.heat*=keep
          a.r*=keep; a.g*=keep; a.b*=keep
          continue
        }
        let ax=dx*power*52, ay=dy*power*52, dye:f32=.5+power*1.7
        if(kind==1) {
          const spin:f32=(.7+power*2.2)/Mathf.max(.7,d)
          ax=ax*.25+spin*v; ay=ay*.25-spin*u; dye=.8
        } else if(kind==2) {
          ax*=.2; ay=-.55-power*1.8; a.heat+=f
        }
        a.x=Mathf.max(-3*w,Mathf.min(3*w,a.x+ax*f*w))
        a.y=Mathf.max(-3*hgt,Mathf.min(3*hgt,a.y+ay*f*hgt))
        a.r=Mathf.min(8,a.r+f*(kind==2?1+cr*.3:dye*cr))
        a.g=Mathf.min(8,a.g+f*(kind==2 ? .1+cg*.25:dye*cg))
        a.b=Mathf.min(8,a.b+f*cb*(kind==2 ? .12:dye))
      }
  }
}
let clock:f32=0, prevX:f32=0, prevY:f32=0, dragging=false, dirty=true
export function reset(): void {
  front.fill(0); back.fill(0); pressure.fill(0)
  paused=false; dragging=false; dirty=true; clock=0; restartSamples(); controls()
  text("fps","--"); signal("active",0)
  stroke(.25,.58,.024,-.018,0,.10,13,.42)
  stroke(.43,.43,-.015,-.012,1,.48,16,.34)
  stroke(.59,.72,.008,-.024,2,.82,12,.38)
  stroke(.73,.42,-.024,.018,0,.78,13,.34)
}
export function start(): void {
  window("Neon Fluid Lab")
  size(1180,760)
  for (let i=0; i<4; i++) mvp[i*5] = 1
  layout()
  reset()
}

function step(dt:f32):void {
  clock+=dt
  const t=clock*.55
  stroke(.43+Mathf.sin(t*1.7)*.16,.88,Mathf.cos(t*1.3)*.006,-.011,0,f32(hue)/100+Mathf.sin(t)*.25,5,.14)
  stroke(.65+Mathf.cos(t*1.4)*.15,.14,Mathf.sin(t*1.8)*.007,.009,0,f32(hue)/100-Mathf.cos(t)*.42,5,.13)
  const a=front,b=back, loss:f32=Mathf.exp(-dt*f32(fade)*.028), mu:f32=f32(viscosity)*.002
  const w = W, h = H, buoyancy = dt*f32(h)*.75
  for(let j=1;j<h-1;j++) for(let k=1;k<w-1;k++) {
    const i=j*w+k, here=cell(a,i), next=cell(b,i)
    const x=Mathf.max(0,Mathf.min(f32(w)-1.001,f32(k)-here.x*dt))
    const y=Mathf.max(0,Mathf.min(f32(h)-1.001,f32(j)-here.y*dt))
    sample(a,next,x,y)
    next.r*=loss; next.g*=loss; next.b*=loss; next.heat*=.978
    const left=cell(a,i-1), right=cell(a,i+1), up=cell(a,i-w), down=cell(a,i+w)
    next.x=next.x*(.998-4*mu)+mu*(left.x+right.x+up.x+down.x)
    next.y=next.y*(.998-4*mu)+mu*(left.y+right.y+up.y+down.y)-next.heat*buoyancy
  }
  for(let j=1;j<h-1;j++) for(let i=j*w+1;i<(j+1)*w-1;i++) {
    const left=cell(b,i-1), right=cell(b,i+1), up=cell(b,i-w), down=cell(b,i+w)
    unchecked(divergence[i]=.5*(right.x-left.x+down.y-up.y))
    unchecked(curl[i]=.5*(right.y-left.y-down.x+up.x))
  }
  for(let n=0;n<6;n++) for(let j=1;j<h-1;j++) {
    for(let i=j*w+1;i<(j+1)*w-1;i++)
      unchecked(pressure[i]=(pressure[i-1]+pressure[i+1]+pressure[i-w]+pressure[i+w]-divergence[i])*.25)
  }
  for(let j=1;j<h-1;j++) for(let i=j*w+1;i<(j+1)*w-1;i++){
    const x=unchecked(Mathf.abs(curl[i+1])-Mathf.abs(curl[i-1]))
    const y=unchecked(Mathf.abs(curl[i+w])-Mathf.abs(curl[i-w]))
    const f=unchecked(dt*f32(swirl)*.18*curl[i]/Mathf.sqrt(x*x+y*y+.00001))
    const next = cell(b,i)
    unchecked(next.x+=f*y-.5*(pressure[i+1]-pressure[i-1]))
    unchecked(next.y-=f*x+.5*(pressure[i+w]-pressure[i-w]))
  }
  front=b; back=a
}

function present(): void {
  if (dirty) {
    let active = 0
    const points = mesh.vertices
    for(let i=0;i<W*H;i++){
      const a = cell(front,i), p = i*11
      if (a.r+a.g+a.b>.06) active++
      // A common exposure preserves the hue in bright, overlapping plumes.
      const gain:f32 = 1.2/(.11+Mathf.max(a.r,Mathf.max(a.g,a.b)))
      unchecked(points[p+3]=Mathf.max(.020,a.r*gain))
      unchecked(points[p+4]=Mathf.max(.027,a.g*gain))
      unchecked(points[p+5]=Mathf.max(.043,a.b*gain))
    }
    if (!frames || paused) signal("active",active)
    mesh.dispose()
    dirty = false
  }
  pass.draw(mesh,mvp,0xffffff,true)
  pass.present()
}

export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, down:i32):void {
  if (!paused) measure(dt)
  // Keep round brushes on portrait and landscape surfaces without
  // rebuilding on every pixel of a live window resize.
  if (aspect > 0 && (aspect < shape*.85 || aspect > shape*1.18))
    shape = Mathf.max(.32,Mathf.min(4,aspect))
  const cells = levels[level]*levels[level]/2
  const w = i32(Mathf.sqrt(f32(cells)*shape)), h = cells/w
  const resized = w!=W || h!=H
  if (resized) {
    resize(w,h)
    if (!clock && !paused) reset()
    dirty = true
  }
  if (!paused && dt > 0 && dt < .15) {
    const x:f32=(1+pointerX())*.5, y:f32=(1-pointerY())*.5
    if (down) stroke(x,y,dragging?x-prevX:0,dragging?y-prevY:0,tool,f32(hue)/100,f32(radius),f32(force)/100)
    prevX=x; prevY=y; dragging=down!=0
    if (!resized) step(Mathf.min(.04,dt))
    dirty = true
  } else dragging = false
  present()
}
