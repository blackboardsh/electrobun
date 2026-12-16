const W = 840, H = 480
import { window, size, signal } from "electrobun"
import { IndexedGeometry, Texture, RenderPass, pointerX, pointerY } from "electrobun/thunder"

// One retained quad. Keep geometry fixed and update the RGBA pixels.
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

const sky = new Uint32Array(W*H)
const field = new Uint32Array(W*H)
let seed:u32 = 741
function random(n:i32):i32 {
  seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
  return i32(seed % u32(n))
}
function mix(a:u32,b:u32,t:f32):u32 {
  const k = u32(Mathf.max(0,Mathf.min(1,t))*256)
  return ((((a&0xff00ff)*(256-k)+(b&0xff00ff)*k)>>8)&0xff00ff) |
    ((((a&0xff00)*(256-k)+(b&0xff00)*k)>>8)&0xff00)
}
function rgba(c:u32):u32 { return 0xff000000 | (c<<16) | (c&0xff00) | (c>>16) }
function oval(x:i32,y:i32,w:i32,h:i32,c:u32):void {
  const color = rgba(c)
  for (let j = max(-h,-y); j <= min(h,H-1-y); j++) {
    const r = i32(f32(w)*Mathf.sqrt(1-f32(j*j)/f32(h*h)))
    const a = max(0,x-r), b = min(W,x+r+1)
    if (b > a) words.fill(color,(y+j)*W+a,(y+j)*W+b)
  }
}

// Build a bank from overlapping soft spheres, each lit from the upper left.
function puff(x:i32,y:i32,r:i32):void {
  for (let j = max(-r,-y); j <= min(r,H-1-y); j++) {
    for (let i = -r; i <= r; i++) {
      const z = f32(1) - f32(i*i+j*j)/f32(r*r)
      if (z <= 0) continue
      const k = (y+j)*W+(W+x+i)%W
      const light = -f32(i+j*2)/f32(r*3) + Mathf.sqrt(z)*.22
      const tint = mix(0xab7e9b,0xffb48b,light+.45)
      const color = mix(tint,0xfff5c7,(light-.32)*2)
      sky[k] = 0xff000000 | mix(sky[k],rgba(color),z*1.7)
    }
  }
}
function landscape():void {
  for (let y = 0; y < H; y++) {
    const t = f32(y)/300
    const tint = t < .6 ? mix(0x5274a1,0xf6a197,t/.6) : mix(0xf6a197,0xffde90,(t-.6)*2.5)
    sky.fill(rgba(tint),y*W,(y+1)*W)
  }
  oval(620,224,42,42,0xfff9c9)
  const horizon = new Int32Array(W)
  horizon.fill(H)
  for (let l = 4; l >= 0; l--) {
    const shades = new Uint32Array(256)
    const c:u32 = l == 0 ? 0xc2828a : l == 1 ? 0xa16d75 : l == 2 ? 0x67646a : l == 3 ? 0x888451 : 0xb6a149
    for (let k = 0; k < 256; k++) shades[k] = rgba(mix(c,0x304b3d,f32(k)/110))
    for (let x = 0; x < W; x++) {
      const y = 265+l*26+i32(f32(19)*Mathf.sin(f32(x)*.012+f32(l)*2)+f32(9)*Mathf.cos(f32(x)*.021))
      for (let j = y; j < horizon[x]; j++) words[j*W+x] = shades[j-y]
      horizon[x] = min(y,horizon[x])
    }
  }
  for (let i = 0; i < 1800; i++) {
    const x = random(W), y = 357+random(123)
    oval(x,y,1,random(4)+1,i%2 ? 0x77904a : 0xbbaa56)
    if (i%12 == 0) oval(x,y-4,2,1,i%24 ? 0xffdb8c : 0xffeca5)
  }
  field.set(words)
  // Record the sun and hill spans so only bulk copies are needed during flight.
  for (let y = 175; y < 300; y++) {
    let x = 0
    while (x < W) {
      if (!field[y*W+x]) { x++; continue }
      const start = x
      while (x < W && field[y*W+x]) x++
      spans.push((y*W+start)*4)
      spans.push((x-start)*4)
    }
  }
}

const spans:i32[] = []
let layer = 0
function clouds():void {
  // Only build one cluster per frame. Completed clouds stay in the sky texture.
  if (layer >= 12) return
  const x = random(W), y = 40 + random(185)
  const r = 25+random(36)
  for (let i = 0; i < 16; i++) {
    const dx = random(4*r)-2*r
    const h = r - abs(dx)/3
    puff(x+dx,y-random(h),h/2+random(h/2))
  }
  for (let i = 0; i < 32; i++) {
    const dx = random(4*r)-2*r
    puff(x+dx,y+random(14)-7,6+random(15))
  }
  layer++
}

const count = 5
const xs = new Float32Array(count), ys = new Float32Array(count)
const face = new Int32Array(count), chew = new Float32Array(count)
const apples = new Float32Array(8), heights = new Float32Array(8)
let elapsed:f32 = 0, held = -1, next = 0, eaten = 0
let down = false
export function start():void {
  window("Clouds")
  size(980,600)
  setupQuad()
  landscape()
  signal("fed",0)
  apples.fill(-1)
  for (let i = 0; i < count; i++) {
    xs[i] = 105+150*f32(i)
    ys[i] = ground(i)
    face[i] = i%2 ? -1 : 1
  }
}
function ground(i:i32):f32 { return 363+f32(i)*17 }
function sheep(x:i32,y:i32,d:i32,stride:i32,eating:bool):void {
  const black:u32 = 0x3a3041
  for (let j = -1; j <= 1; j += 2) oval(x+j*12,y+13+j*stride,3,10,black)
  oval(x-d*25,y-2,6,6,0xffdfa8)
  oval(x,y,24,16,0xe9a47f)
  for (let i = -2; i <= 2; i++) {
    oval(x+i*8,y-11+i*i*2,10,10,0xfff2cd)
    oval(x+i*8,y+5-i*i,9,9,0xffd6a0)
  }
  oval(x,y-4,20,12,0xffeac0)
  x += d*21
  y += eating ? 9 : -3
  oval(x-d*7,y-6,9,4,black)
  oval(x,y,10,12,black)
  oval(x,y-10,9,5,0xfff2cd)
  oval(x+d*4,y-2,2,2,0xfffaf5)
  oval(x+d*5,y+4,3,1,0xf6a299)
}

export function frame(dt:f32,aspect:f32,dx:f32,dy:f32,pressed:i32):void {
  elapsed += dt
  const x = Mathf.max(25,Mathf.min(f32(W)-25,(pointerX()+1)*420))
  const y = Mathf.max(20,Mathf.min(f32(H)-24,(f32(1)-pointerY())*240))
  if (pressed && !down) {
    for (let i = count-1; i >= 0; i--) {
      if (Mathf.abs(xs[i]-x)<33 && Mathf.abs(ys[i]-y)<25) { held = i; break }
    }
    if (held < 0) {
      apples[next] = x; heights[next] = Mathf.min(y,418)
      next = (next+1)%8
    }
  }
  down = pressed != 0
  if (!down) held = -1
  clouds()
  const wind = i32(elapsed*7)%W
  for (let j = 0; j < 300; j++) {
    const start = j*W
    memory.copy(words.dataStart+(start+wind)*4,sky.dataStart+start*4,(W-wind)*4)
    memory.copy(words.dataStart+start*4,sky.dataStart+(start+W-wind)*4,wind*4)

  }
  for (let k = 0; k < spans.length; k+=2)
    memory.copy(words.dataStart+spans[k],field.dataStart+spans[k],spans[k+1])
  memory.copy(words.dataStart+300*W*4,field.dataStart+300*W*4,(H-300)*W*4)
  for (let k = 0; k < 8; k++) if (apples[k] >= 0) {
    heights[k] = Mathf.min(418,heights[k]+dt*330)
    const ax = i32(apples[k]), ay = i32(heights[k])
    oval(ax,ay,8,8,0xc63741)
    oval(ax-3,ay-3,3,3,0xff9766)
    oval(ax+3,ay-9,4,2,0x464d22)
  }
  for (let i = 0; i < count; i++) {
    let closest = -1, dist:f32 = f32(W)
    for (let k = 0; k < 8; k++) if (apples[k] >= 0 && heights[k] >= 410) {
      const gap = Mathf.abs(apples[k]-xs[i])
      if (gap < dist) { closest = k; dist = gap }
    }
    chew[i] = Mathf.max(0,chew[i]-dt)
    let speed:f32 = 0
    if (i == held) { xs[i] = x; ys[i] = y }
    else {
      const target:f32 = closest >= 0 ? 403 : ground(i)
      ys[i] += Mathf.max(-90*dt,Mathf.min(350*dt,target-ys[i]))
      if (closest >= 0 && chew[i] <= 0) {
        face[i] = apples[closest] < xs[i] ? -1 : 1
        if (dist > 22) speed = 96
        else if (Mathf.abs(ys[i]-target)<5) {
          apples[closest] = -1
          signal("fed",++eaten)
          chew[i] = .9
        }
      } else if (!chew[i]) speed = 9+6*Mathf.sin(elapsed+f32(i))
      if (xs[i] < 29 && face[i] < 0 || xs[i] > f32(W)-29 && face[i] > 0) face[i] = -face[i]
      xs[i] += f32(face[i])*speed*dt
    }
    const step = Mathf.sin(elapsed*(speed>20 ? 15 : 5)+f32(i))
    oval(i32(xs[i]),i32(ground(i))+21,23,4,0x425438)
    sheep(i32(xs[i]),i32(ys[i]+Mathf.abs(step)*2),face[i],i32(step*3),chew[i]>0)
  }
  present(true)
}
