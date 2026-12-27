// A procedural postcard and a small set of reusable glass sprites.
// Each texture is drawn once. Motion, scale, tint and fading happen on the GPU.
import { Texture } from "electrobun/thunder"

export const colors: u32[] = [
  0xff487d, 0xff8a3e, 0xffd646, 0x4cf9ad, 0x31e2ff, 0x6981ff, 0xb266ff, 0xf95cdb,
]
const shades: u32[] = [
  0xb80054, 0xdb3030, 0xee7312, 0x008e87, 0x006fe7, 0x3727bc, 0x7111b6, 0xbe106d,
]
const white: u32 = 0xffffff

// Mix two RGB colors. A value of 1 takes the second color.
function mix(a: u32, b: u32, t: f32): u32 {
  const w = u32(Mathf.max(0, Mathf.min(1, t)) * 256)
  const rb: u32 = ((a & 0xff00ff) * (256-w) + (b & 0xff00ff) * w) >> 8
  const g: u32 = ((a & 0x00ff00) * (256-w) + (b & 0x00ff00) * w) >> 8
  return (rb & 0xff00ff) | (g & 0x00ff00)
}

class Paint {
  bytes: Uint8Array
  seed: u32 = 221

  constructor(public w: i32, public h: i32) {
    this.bytes = new Uint8Array(w*h*4)
  }
  finish(): Texture { return new Texture(this.w, this.h, this.bytes) }
  random(n: i32): i32 {
    this.seed = 1664525 * this.seed + 1013904223
    return i32(this.seed >> 8) % n
  }
  // The color palette is RGB. A WebAssembly word stores RGBA low byte first.
  swap(rgb: u32): u32 { return (rgb & 255)<<16 | (rgb & 0xff00) | ((rgb>>16) & 255) }
  set(x: i32, y: i32, rgb: u32, alpha: f32 = 1): void {
    const a=u32(Mathf.min(255,Mathf.max(0,alpha*255+.5)))
    store<u32>(this.bytes.dataStart+(y*this.w+x)*4, (a<<24) | this.swap(rgb))
  }
  get(x: i32, y: i32): u32 {
    return this.swap(load<u32>(this.bytes.dataStart+(y*this.w+x)*4))
  }
  line(x: i32, y: i32, len: i32, color: u32, opacity: f32 = 1): void {
    const left=max(0,x), right=min(x+len,this.w)
    if (y<0 || y>=this.h || left>=right) return
    if (opacity<1) {
      for (let i=left; i<right; ++i) this.set(i,y,mix(this.get(i,y),color,opacity))
      return
    }
    // Paint a few pixels and double the strip until the entire span is filled.
    const row=this.bytes.dataStart+(y*this.w+left)*4
    const rgba=0xff000000 | this.swap(color)
    const n=(right-left)*4
    for (let i=0; i<min(32,n); i+=4) store<u32>(row+i,rgba)
    for (let i=32; i<n; i*=2) memory.copy(row+i,row,min(i,n-i))
  }
}

// The sun sits to one side, leaving space for a quiet initial serve.
const W = 1152, H = 704, SUN = 368, HORIZON = 555
function sky(a: Paint, begin: i32, end: i32): void {
  for (let y=begin; y<end; y++) {
    const v = f32(y)/f32(HORIZON)
    const base = v<.53 ? mix(0x100d2c,0x241a5b,v*1.88)
      : v<.8 ? mix(0x241a5b,0x7640ae,(v-.53)*3.7) : mix(0x7640ae,0xf680a8,(v-.8)*5)
    a.line(0,y,W,base)
    if (y<129) continue
    const sun = mix(0xffedd1,0xff728c,(f32(y)-396)/139)
    for (let x=0; x<341; x++) {
      const dx = f32(x), dy = f32(y-470)
      const d = Mathf.sqrt(dx*dx+dy*dy)
      if (d>=341) break
      const flare: f32 = 1-d/341
      let rgb = mix(base,0xfe509a,flare*flare*.83)
      rgb = mix(rgb,0xffb774,Mathf.max(0,1-d/142)*.92)
      if (d<70) rgb = mix(rgb,sun,70-d)
      a.set(SUN-x,y,rgb)
      a.set(SUN+x,y,rgb)
    }
  }
  if (end<HORIZON) return
  for (let i=0; i<920; ++i) {
    const x=a.random(W), y=a.random(457)
    if (y>381 && abs(x-SUN)<96) continue
    const b=f32(a.random(70)+16)*.01
    a.line(x,y,1+i%2,0xfff5ff,b)
    if (i%19==0) {
      a.line(x-2,y,5,0xfad4ff,.3)
      a.line(x,y-2,1,0xfad4ff,.35)
      a.line(x,y+1,1,white,.65)
      a.line(x,y-1,1,white,.65)
    }
  }
  // Long, thin bands of sunlit mist.
  for (let i=0; i<56; ++i) {
    const cx=a.random(W), y=375+a.random(152), w=14+a.random(135)
    const color:u32 = abs(cx-SUN)<185 ? 0xffcfa3 : 0xeb9dde
    for (let j=0; j<5; ++j) {
      a.line(cx-a.random(w),y+a.random(8),10+a.random(w),color,.08+f32(j)*.026)
    }
  }
}

function pine(a: Paint, x: i32, y: i32, h: i32, ink: u32): void {
  for (let j=0; j<h; j++) {
    const k=j*6/h
    const spread = 1+j/9+(j*6%h)*(3+k)/(h/4+1)/4
    const left=a.random(spread/2+1), right=a.random(spread/2+1)
    a.line(x-spread+left,y-h+j,2*spread-left-right+1,ink)
  }
}

// Angular silhouettes with a lit eastern or western face. Varying the
// near and far palettes creates depth even when the ball is in motion.
function ridge(a: Paint, layer: i32, ink: u32, light: u32, begin: i32, end: i32): void {
  for (let x=begin; x<end; x++) {
    const distance=Mathf.abs(f32(x-SUN))
    const u=f32(x)*.013+f32(layer)*3.44
    const side = Mathf.min(1,distance/493)
    const bump = Mathf.abs(Mathf.sin(u))*60+Mathf.abs(Mathf.sin(u*2.45))*18+
      Mathf.abs(Mathf.cos(u*5.45))*6
    const height=(bump+side*91+18)*(0.49+side*.64)-f32(layer)*24
    const top = min(HORIZON-1,HORIZON-i32(height)-a.random(3))
    const slope=Mathf.cos(u)*Mathf.sign(Mathf.sin(u))+
      Mathf.cos(u*2.45)*Mathf.sign(Mathf.sin(u*2.45))*.62
    const face=Mathf.max(0,slope*(x>SUN ? .58 : -.58))
    const tint=mix(light,0xff9b9b,.57*Mathf.max(0,1-distance/340))
    const color=mix(ink,tint,layer>1 ? 0 : .23*(1-side))
    for (let y=top; y<HORIZON; ++y) {
      const s=f32(y-top)/f32(HORIZON-top)
      const snow: f32 = layer==0 ? (1-s)*(.14+face*.65) : s*.13+(1-s)*face*.085
      a.set(x,y,mix(color,tint,snow))
    }
    if (layer>0 && top<HORIZON-4 && x%layer==0) {
      pine(a,x,top+3,5+a.random(layer*5+3),color)
    }
  }
}

function lake(a: Paint, begin: i32, end: i32): void {
  // Reflect the ridgeline and the disk with horizontal wavelets.
  for (let y=begin; y<end; y++) {
    const depth=y-HORIZON
    const k=f32(depth)/f32(H-HORIZON)
    for (let x=0; x<W;) {
      const w=1+a.random(3+depth/7)
      const sx=max(0,min(W-1,x+a.random(11+depth)-5-depth/2))
      const sy=HORIZON-1-depth-a.random(3+depth/6)
      const under=mix(0x4f3095,0x0e0c2a,k)
      let color=mix(under,a.get(sx,sy),(.66-k*.59))
      const glitter=Mathf.max(0,1-Mathf.abs(f32(sx-SUN))/(54+69*k))
      color=mix(color,0xff778f,glitter*(.17+f32(a.random(44))*.01)*(1-k))
      a.line(x,y,w,color)
      x+=w
    }
  }
  if (end<H) return
  for (let i=0; i<340; i++) {
    const x=a.random(W), y=HORIZON+a.random(131)
    const warm=abs(x-SUN)<83
    a.line(x,y,3+a.random(38),warm?0xffd697:0xa27fff,warm?.6:.25)
  }
}

// Two banks nest in the lower corners of the scene.
function bank(a: Paint, i: i32): void {
  const color:u32 = i==0 ? 0x15113e : 0x0c0a23
  for (let x=0; x<W; x++) {
    const dist=min(x,W-x)
    const y=551+i*49+dist/3+i32(Mathf.sin(f32(x)*.03)*13)+a.random(3)
    for (let j=y; j<H; ++j) a.set(x,j,color)
    if (x%5==0 && y<H) pine(a,x,y+4,6+a.random(58)*(358-dist)/328,color)
    if (dist<203 && a.random(38)==0) pine(a,x,y+12,68+a.random(114),color)
  }
}

// Divide startup work into small slices for the desktop interpreter.
const scene=new Paint(W,H)
export const SLICES=15
export function landscape(i: i32): void {
  if (i<4) sky(scene,i*HORIZON/4,(i+1)*HORIZON/4)
  else if (i<10) {
    const begin=i%2*(W/2), end=begin+(W/2)
    if (i<6) ridge(scene,0,0x63368d,0xe584de,begin,end)
    else if (i<8) ridge(scene,1,0x3b2570,0x916ad6,begin,end)
    else ridge(scene,2,0x211852,0x7953cc,begin,end)
  } else if (i<13) lake(scene,HORIZON+(i-10)*(H-HORIZON)/3,HORIZON+(i-9)*(H-HORIZON)/3)
  else bank(scene,i-13)
}
export function postcard(): Texture { return scene.finish() }

// Rounded box signed distance. Negative values lie inside the glass.
function box(x: f32, y: f32, w: f32, h: f32, radius: f32): f32 {
  const u=Mathf.abs(x)-w+radius, v=Mathf.abs(y)-h+radius
  const dx=Mathf.max(0,u), dy=Mathf.max(0,v)
  return Mathf.min(Mathf.max(u,v),0)+Mathf.sqrt(dx*dx+dy*dy)-radius
}

export function brick(index: i32): Texture {
  const a=new Paint(160,92), color=colors[index], shade=shades[index]
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=f32(i)-79.5, y=f32(j)-45.5
    const d=box(x,y,58,26,10)
    if (d>0) {
      const glow=Mathf.max(0,1-d/19)
      a.set(i,j,color,.24*glow*glow)
      continue
    }
    // Light caught in a thick bevel, a few angular inner facets and
    // a slender highlight give each candy its own refractive edges.
    const u=x/58, v=y/26
    let base=mix(color,shade,.16+v*.32)
    if (y>3) base=mix(base,shade,.15)
    if (y<-8+x*.078) base=mix(base,white,.21)
    if (x+y*.8 < -28 || x+y*.8>43) base=mix(base,white,.12)
    if (x+y*.8 > 26 && x+y*.8<31) base=mix(base,white,.14)
    if (d> -7) {
      base = Mathf.abs(x)-58 > Mathf.abs(y)-26
        ? mix(color,shade,.4+u*.35) : y<0 ? mix(color,white,.63) : shade
    }
    if (d> -3) base=mix(color,white,.46-v*.43)
    if (d> -1.5) base=mix(color,white,.84)
    const shine=box(x+18,y+18,28,2.1,2)
    base=mix(base,white,Mathf.min(1,1-shine)*.91)
    if (box(x+47,y+14,2.8,3.2,2.8)<0) base=white
    if (box(x-22,y-17,22,1.15,1)<0) base=mix(base,white,.52)
    a.set(i,j,base)
  }
  return a.finish()
}

export function paddle(): Texture {
  const a=new Paint(384,96)
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=f32(i)-191.5, y=f32(j)-47.5
    const d=box(x,y,156,18,17)
    const end=Mathf.abs(x)+y*.37
    const tint:u32=end>124 ? 0xff52be : 0x50efff
    if (d>0) {
      const glow=Mathf.max(0,1-d/30)
      a.set(i,j,tint,.55*glow*glow)
      continue
    }
    let rgb=mix(tint,end>124?0xa21c91:0x3561ff,.44+y*.042)
    rgb=mix(rgb,white,.22+Mathf.max(0,1-Mathf.abs(x)*.01)*.34)
    if (y<-6) rgb=mix(rgb,white,.44)
    if (end>110 && end<124) rgb=mix(0x483489,0x9d87ff,.39-y*.035)
    if (end>113 && end<118) rgb=white
    if (d> -3 || box(x,y+11,132,1.5,1.5)<0) rgb=white
    a.set(i,j,rgb)
  }
  return a.finish()
}

export function orb(): Texture {
  const a=new Paint(72,72)
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=f32(i)-35.5, y=f32(j)-35.5
    const r=Mathf.sqrt(x*x+y*y)
    const color=mix(0xfff8fc,0x71dffe,(r+y-10)/30)
    a.set(i,j,r>31?white:color,34-r)
  }
  return a.finish()
}

export function flare(star: bool = false, ring: bool = false): Texture {
  const a=new Paint(128,128)
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=Mathf.abs(f32(i)-63.5)/64, y=Mathf.abs(f32(j)-63.5)/64
    const r=Mathf.sqrt(x*x+y*y)
    const g=Mathf.max(0,1-r)
    const v: f32=star ? (1-Mathf.sqrt(x)-Mathf.sqrt(y))*20 :
      ring ? (0.04-Mathf.abs(.90-r))*25 : g*g*g
    a.set(i,j,white,v)
  }
  return a.finish()
}

// A tiny arcade alphabet for the four in-game banners. Each number is a
// five-bit row, read left to right from the most significant bit.
const letters = "ACDEGILMNOPRSTUVWY"
const glyphs: i32[][] = [
  [14,17,17,31,17,17,17], [15,16,16,16,16,16,15],
  [30,17,17,17,17,17,30], [31,16,16,30,16,16,31],
  [15,16,16,23,17,17,15], [31,4,4,4,4,4,31],
  [16,16,16,16,16,16,31], [17,27,21,21,17,17,17],
  [17,17,25,21,19,17,17], [14,17,17,17,17,17,14],
  [30,17,17,30,16,16,16], [30,17,17,30,20,18,17],
  [15,16,16,14,1,1,30], [31,4,4,4,4,4,4],
  [17,17,17,17,17,17,14], [17,17,17,17,17,10,4],
  [17,17,17,21,21,27,17], [17,17,10,4,4,4,4],
]

export function banner(label: string, tint: u32): Texture {
  const a=new Paint(label.length*30-5,39)
  for (let n=0; n<label.length; n++) {
    const glyph=letters.indexOf(label.charAt(n))
    if (glyph<0) continue
    for (let y=0; y<7; y++) for (let x=0; x<5; x++) {
      if ((glyphs[glyph][y] & (16>>x))==0) continue
      const left=n*30+x*5
      for (let j=0; j<9; j++) {
        const color=j>=5 ? 0x451c75 : mix(white,tint,f32(y)*.16)
        a.line(left,y*5+j,5,color)
      }
    }
  }
  return a.finish()
}
