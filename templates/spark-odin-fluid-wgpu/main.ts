const W = 144, H = 72
import { window, text, signal, size, value } from "electrobun"
import { IndexedGeometry, Texture, RenderPass, pointerX, pointerY } from "electrobun/thunder"

// One retained quad. Only the RGBA texture changes with the simulation.
const positions = new Float32Array(4 * 11)
const indices = new Uint32Array(6)
const quad = new IndexedGeometry(positions, indices)
const mvp = new Float32Array(16)
const pass = new RenderPass()
const pixels = new Uint8Array(W * H * 4)
const texture = new Texture(W, H, pixels)

function setupQuad(): void {
  for (let i = 0; i < 4; i++) {
    const p = i * 11
    const u = f32(i % 2), v = f32(i / 2)
    positions[p] = 2 * u - 1
    positions[p + 1] = 1 - 2 * v
    positions[p + 2] = .5
    positions[p + 3] = positions[p + 4] = positions[p + 5] = positions[p + 8] = 1
    positions[p + 9] = u
    positions[p + 10] = v
    mvp[i * 5] = 1
  }
  indices[0] = 0; indices[1] = 2; indices[2] = 1
  indices[3] = 1; indices[4] = 2; indices[5] = 3
}

const words = Uint32Array.wrap(pixels.buffer)

function present(changed: bool): void {
  if (changed) texture.dispose()
  pass.draw(quad, mvp, 0xffffffff, true, null, null, texture)
  pass.present()
}

const N = W*H
class Field {
  x: Float32Array = new Float32Array(N)
  y: Float32Array = new Float32Array(N)
  r: Float32Array = new Float32Array(N)
  g: Float32Array = new Float32Array(N)
  b: Float32Array = new Float32Array(N)
  heat: Float32Array = new Float32Array(N)
  clear(): void {
    this.x.fill(0); this.y.fill(0); this.r.fill(0); this.g.fill(0); this.b.fill(0); this.heat.fill(0)
  }
}
let front = new Field(), back = new Field()
const pressure = new Float32Array(N), divergence = new Float32Array(N), curl = new Float32Array(N)
let tool = 0, colors = 0, paused = false, frames = 0, elapsed: f32 = 0
let radius = 8, force = 68, swirl = 42, viscosity = 12, fade = 18, hue = 54
const palettes = ["Aurora", "Plasma", "Ember", "Ultraviolet"]
const names = ["Ink","Vortex","Heat","Erase"]

function controls(): void {
  text("palette", palettes[colors])
  text("tool", names[tool])
  text("pause", paused ? "Resume" : "Pause")
  signal("radius", radius); signal("force", force); signal("swirl", swirl)
  signal("viscosity", viscosity); signal("fade", fade); signal("hue", hue)
}
export function ink(): void { tool=0; controls() }
export function vortex(): void { tool=1; controls() }
export function heat(): void { tool=2; controls() }
export function erase(): void { tool=3; controls() }
export function pause(): void { paused=!paused; controls() }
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

// The original Fluid Lab uses normalized input. Here velocities are in
// cells per second and the texture's Y axis points down.
function component(h:f32, offset:f32, saturation:f32):f32 {
  const k = (h*6+offset)%6
  return 1-saturation*Mathf.max(0,Mathf.min(1,Mathf.min(k,4-k)))
}
function stroke(x:f32, y:f32, dx:f32, dy:f32, kind:i32, h:f32, r:f32, power:f32): void {
  let sat:f32=.76
  if(colors==0) h=h*.58+.36
  else if(colors==1) { h=h*.34+.80; sat=.88 }
  else if(colors==2) { h=h*.16+.01; sat=.92 }
  else { h=h*.24+.68; sat=.80 }
  const cr=component(h,5,sat), cg=component(h,3,sat), cb=component(h,1,sat)
  const steps = min(32,max(1,i32(Mathf.ceil(Mathf.sqrt(dx*dx*144*144+dy*dy*72*72)))))
  for (let step=1; step<=steps; step++) {
    const t=f32(step)/f32(steps)-1
    const px:f32=1+(x+t*dx)*141, py:f32=1+(y+t*dy)*69
    for(let j=max(1,i32(py-r));j<=min(H-2,i32(py+r));j++)
      for(let i=max(1,i32(px-r));i<=min(W-2,i32(px+r));i++) {
        const u=f32(i)-px, v=f32(j)-py, d=Mathf.sqrt(u*u+v*v)
        if(d>=r) continue
        const id=j*W+i, f:f32=(1-d/r)*(1-d/r)
        if(kind==3) {
          const keep:f32=1-f*.92
          front.x[id]*=keep; front.y[id]*=keep; front.heat[id]*=keep
          front.r[id]*=keep; front.g[id]*=keep; front.b[id]*=keep
          continue
        }
        let ax=dx*power*52, ay=dy*power*52, dye:f32=.5+power*1.7
        if(kind==1) {
          const spin:f32=(.7+power*2.2)/Mathf.max(.7,d)
          ax=ax*.25+spin*v; ay=ay*.25-spin*u; dye=.8
        } else if(kind==2) {
          ax*=.2; ay=-.55-power*1.8; front.heat[id]+=f
        }
        front.x[id]=Mathf.max(-432,Mathf.min(432,front.x[id]+ax*f*144))
        front.y[id]=Mathf.max(-216,Mathf.min(216,front.y[id]+ay*f*72))
        front.r[id]=Mathf.min(8,front.r[id]+f*(kind==2?1+cr*.3:dye*cr))
        front.g[id]=Mathf.min(8,front.g[id]+f*(kind==2 ? .1+cg*.25:dye*cg))
        front.b[id]=Mathf.min(8,front.b[id]+f*cb*(kind==2 ? .12:dye))
      }
  }
}
let clock:f32=0, prevX:f32=0, prevY:f32=0, dragging=false
export function reset(): void {
  front.clear(); back.clear(); pressure.fill(0)
  paused=false; clock=0; frames=0; elapsed=0; controls()
  signal("fps",0); signal("active",0)
  stroke(.34,.74,.012,-.018,0,.10,7,.42)
  stroke(.48,.68,-.015,-.012,1,.48,10,.46)
  stroke(.61,.78,.008,-.024,2,.82,8,.38)
  stroke(.70,.63,-.014,.008,0,.66,6,.34)
}
export function start(): void {
  window("Neon Fluid Lab")
  size(1180,760)
  setupQuad()
  reset()
}

@inline
function sample(f:Float32Array, i:i32, s:f32, t:f32):f32 {
  return unchecked((f[i]*(1-s)+f[i+1]*s)*(1-t)+(f[i+W]*(1-s)+f[i+W+1]*s)*t)
}
@inline
function channel(x:f32):u32 { return u32(x*255/(.52+x)) }

function step(dt:f32):void {
  clock+=dt
  const t=clock*.16
  stroke(.5+Mathf.sin(t*1.7)*.12,.92,Mathf.cos(t*1.3)*.0008,-.0025,0,f32(hue)/100+Mathf.sin(t)*.09,3.5,.13)
  const a=front,b=back, loss:f32=Mathf.exp(-dt*f32(fade)*.028), mu:f32=f32(viscosity)*.002
  for(let j=1;j<H-1;j++) for(let k=1;k<W-1;k++){
    const i=j*W+k
    const x=Mathf.max(0,Mathf.min(f32(W)-1.001,f32(k)-unchecked(a.x[i])*dt))
    const y=Mathf.max(0,Mathf.min(f32(H)-1.001,f32(j)-unchecked(a.y[i])*dt))
    const p=i32(x)+W*i32(y), s=x-f32(i32(x)), v=y-f32(i32(y))
    unchecked(b.r[i]=sample(a.r,p,s,v)*loss)
    unchecked(b.g[i]=sample(a.g,p,s,v)*loss)
    unchecked(b.b[i]=sample(a.b,p,s,v)*loss)
    unchecked(b.heat[i]=sample(a.heat,p,s,v)*.978)
    unchecked(b.x[i]=sample(a.x,p,s,v)*(.998-4*mu)+mu*(a.x[i-1]+a.x[i+1]+a.x[i-W]+a.x[i+W]))
    unchecked(b.y[i]=sample(a.y,p,s,v)*(.998-4*mu)+mu*(a.y[i-1]+a.y[i+1]+a.y[i-W]+a.y[i+W])-b.heat[i]*dt*54)
  }
  for(let i=W+1;i<N-W-1;i++) {
    unchecked(divergence[i]=.5*(b.x[i+1]-b.x[i-1]+b.y[i+W]-b.y[i-W]))
    unchecked(curl[i]=.5*(b.y[i+1]-b.y[i-1]-b.x[i+W]+b.x[i-W]))
  }
  for(let n=0;n<8;n++) for(let j=1;j<H-1;j++) {
    for(let i=j*W+1;i<(j+1)*W-1;i++)
      unchecked(pressure[i]=(pressure[i-1]+pressure[i+1]+pressure[i-W]+pressure[i+W]-divergence[i])*.25)
  }
  let active=0
  for(let j=1;j<H-1;j++) for(let i=j*W+1;i<(j+1)*W-1;i++){
    const x=unchecked(Mathf.abs(curl[i+1])-Mathf.abs(curl[i-1]))
    const y=unchecked(Mathf.abs(curl[i+W])-Mathf.abs(curl[i-W]))
    const f=unchecked(dt*f32(swirl)*.18*curl[i]/Mathf.sqrt(x*x+y*y+.00001))
    unchecked(b.x[i]+=f*y-.5*(pressure[i+1]-pressure[i-1]))
    unchecked(b.y[i]-=f*x+.5*(pressure[i+W]-pressure[i-W]))
    const r=unchecked(b.r[i]),g=unchecked(b.g[i]),blue=unchecked(b.b[i])
    if (r+g+blue>.06) active++
    unchecked(words[i]=0xff000000 | max(5,channel(r)) | (max(7,channel(g))<<8) | (max(11,channel(blue))<<16))
  }
  front=b; back=a
  if(elapsed>=.5){
    signal("fps",Mathf.round(f32(frames)/elapsed)); signal("active",active)
    elapsed=0; frames=0
  }
}
export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, down:i32):void {
  if (!paused) {
    const x:f32=(1+pointerX())*.5, y:f32=(1-pointerY())*.5
    if (down) stroke(x,y,dragging?x-prevX:0,dragging?y-prevY:0,tool,f32(hue)/100,f32(radius),f32(force)/100)
    prevX=x; prevY=y; dragging=down!=0
    elapsed+=dt; frames++
    step(Mathf.min(.04,dt))
  }
  present(!paused)
}
