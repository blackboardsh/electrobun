// A tiny pixel-art sketchbook. Bake each sprite once, then move its quad on the GPU.
import { Texture } from "electrobun/thunder"

export class Art {
  pixels: Uint8Array
  seed: u32 = 41
  constructor(public w: i32, public h: i32) {
    this.pixels = new Uint8Array(4 * w * h)
  }

  texture(): Texture { return new Texture(this.w, this.h, this.pixels) }

  rand(n: i32): i32 {
    this.seed = this.seed * 1664525 + 1013904223
    return i32(this.seed >> 8) % n
  }

  rect(x: i32, y: i32, w: i32, h: i32, color: u32, alpha: u8 = 255): void {
    // Clip once, then store one packed RGBA word per pixel.
    const left = max(0,x), right = min(this.w,x+w)
    if (left >= right) return
    const end = min(this.h,y+h), stride = this.w*4
    const rgba = u32(alpha)<<24 | (color&255)<<16 | (color&0xff00) | color>>16
    const rowBytes = (right-left)*4
    for (let row = max(0,y); row < end; row++) {
      const p = this.pixels.dataStart + row*stride + left*4
      for (let i = 0; i < min(rowBytes,32); i+=4) store<u32>(p+i,rgba)
      for (let i = 32; i < rowBytes; i*=2) memory.copy(p+i,p,min(i,rowBytes-i))
    }
  }

  oval(cx: i32, cy: i32, rx: i32, ry: i32, color: u32, alpha: u8 = 255): void {
    for (let y = -ry; y <= ry; ++y) {
      const dx = i32(Mathf.sqrt(1 - f32(y*y)/f32(ry*ry)) * f32(rx) + .4)
      this.rect(cx-dx, cy+y, 2*dx+1, 1, color, alpha)
    }
  }

  sparkle(x: i32, y: i32, size: i32, color: u32): void {
    this.rect(x-size, y, size*2+1, 1, color)
    this.rect(x, y-size, 1, size*2+1, color)
    if (size > 2) this.rect(x-1,y-1,3,3,color)
  }

  // Use the same small palette for all of the hand-drawn characters.
  stamp(rows: string[], x: i32 = 0, y: i32 = 0): void {
    for (let j=0; j<rows.length; j++) {
      const row = rows[j]
      for (let i=0; i<row.length; ++i) {
        const n = swatches.indexOf(row.charAt(i))
        if (n >= 0) this.rect(x+i,y+j,1,1,paint[n])
      }
    }
  }
}

const swatches = "KWSbPRroYyVlDgGH"
const paint: u32[] = [0x2b1947,0xfffef4,0xe6dffc,0xac99d7,0xffadbb,0xf44747,0xb02c49,0xff9242,
  0xffd242,0xfff58a,0x8c57cf,0xd692fa,0x502682,0x13705d,0x68cf35,0xcffc48]

function mix(a: u32, b: u32, amt: i32): u32 {
  let c: u32 = 0
  for (let shift=0; shift<24; shift+=8) {
    const n = i32(a>>shift & 255), m = i32(b>>shift & 255)
    c |= u32(n+(m-n)*amt/256)<<shift
  }
  return c
}

export function sky(): Texture {
  const a = new Art(1,320)
  for(let y=0; y<320; ++y) {
    const c = y < 114 ? mix(0x2561cf,0x52d8ff,y*256/114) : mix(0x52d8ff,0xfff5d2,min(y-114,96)*256/96)
    a.rect(0,y,1,1,c)
  }
  return a.texture()
}

function puff(a: Art, x: i32, y: i32, radius: i32): void {
  a.oval(x,y,radius,radius,0xaad7ff)
  a.oval(x-1,y-radius/5,radius-1,radius-1,0xfffef0)
  a.oval(x+radius/3,y+radius/3,radius*3/4,radius*3/4,0xe3f5ff)
}

// Each plane wraps seamlessly. Different scrolling speeds give the valley depth.
export const PERIOD = 864
export const MILL = 389

// Thin streamers in the upper sky. Stagger the layers on tall screens.
export function cirrus(): Texture {
  const a = new Art(PERIOD,134)
  for(let i=0;i<32;i++) {
    const x=a.rand(PERIOD), y=8+a.rand(118)
    if(i%4==0) a.sparkle(x,y,1,0xe6faff)
    else a.rect(x,y,a.rand(12)+1,1,0xc4f6ff,132)
  }
  for(let i=0;i<6;i++) {
    const x=74+i*141, y=32+a.rand(72)
    for(let j=0;j<5;j++) {
      const r=6+a.rand(13)
      a.oval(x+j*8,y-r/3,r,r/2,0xd0f6ff,145)
    }
    a.rect(x-25,y,83,2,0xedfdff,182)
    a.rect(x-17,y+3,36,1,0xc3eeff,156)
    a.rect(x+39,y+2,26,1,0xc3eeff,156)
  }
  return a.texture()
}

// A pale disc with bands of translucent sunlight behind the passing clouds.
export function sun(): Texture {
  const a = new Art(128,128)
  for(let r=63;r>=18;r--) a.oval(64,64,r,r,0xfff9b1,u8((64-r)*2))
  a.oval(64,64,23,23,0xfff5a6,148)
  a.oval(64,64,21,21,0xfff8cc)
  a.oval(64,62,19,19,0xfffff1)
  a.rect(14,76,87,1,0xfff9cf,200)
  a.rect(58,80,57,2,0xfff9cf,182)
  return a.texture()
}

export function balloon(): Texture {
  const a = new Art(34,48)
  for(let j=0;j<34;j++) {
    const d=f32(j-14)/16
    const r=j<20 ? i32(16.0*Mathf.sqrt(1-d*d)) : 15-(j-20)*4/5
    a.rect(16-r,j,2*r+1,1,0xbc4667)
    a.rect(16-r+1,j,2*r-2,1,0xff7961)
    a.rect(16-r/2,j,r,1,0xfff4bd)
    a.rect(16+r/4,j,r/4,1,0xffc57e)
    if(j<16) a.rect(18-r,j,2,1,0xffb890)
  }
  a.rect(11,33,11,2,0xae4d6b)
  a.rect(12,35,1,6,0xa35c74)
  a.rect(20,35,1,6,0xa35c74)
  a.rect(12,40,9,6,0x985578)
  a.rect(11,40,11,2,0xffbf6e)
  a.rect(13,42,5,3,0xf18459)
  return a.texture()
}

// Turquoise shallows, deep blue reflections and glints of sunlight.
export function lake(): Texture {
  const a = new Art(PERIOD,96)
  for(let y=0;y<96;y++) {
    const c=y<24 ? mix(0x42e2f4,0x2272ce,y*256/24) : mix(0x2272ce,0x393791,(y-24)*256/72)
    a.rect(0,y,PERIOD,1,c)
  }
  a.rect(0,0,PERIOD,2,0xbefffa)
  for(let i=0;i<370;i++) {
    const x=a.rand(PERIOD), y=1+a.rand(94)
    a.rect(x,y,3+a.rand(21),1,y<14?0xc4fbff:0x6eb9ff,u8(172-y))
    if(i%22==0) a.sparkle(x,y,1,0xd2fbff)
  }
  return a.texture()
}

export function clouds(): Texture {
  const a = new Art(PERIOD,208)
  for (let i=0; i<10; i++) {
    const x = 42+i*86, y = 32+a.rand(65), k = 6+a.rand(9)
    puff(a,x+k,y-3,k)
    puff(a,x,y-k/2,k+2)
    puff(a,x-k,y,k-1)
    puff(a,x-2*k+3,y+1,k/2)
    a.oval(x,y,2*k+3,k/2,0xd1edff)
    a.oval(x-2,y-3,2*k+1,k/2,0xfffef0)
    a.oval(x+4,y,2*k-1,k/2-1,0xe3f5ff)
    a.rect(x-2*k-9,y+1,3*k+6,2,0xfffef0)
    a.rect(x-k,y+5,2*k,1,0xfffef0)
    a.rect(x+k,y+7,k,1,0xe3f5ff)
    a.rect(x+2*k+9,y+1,5,1,0xfffef0)
  }
  for (let i=0; i<36; i++) {
    const x=a.rand(PERIOD), y=16+a.rand(90)
    if (i%3 == 0) a.sparkle(x,y,1,0xf6ffff)
    else a.rect(x,y,1+a.rand(12),1,0xc2faff,145)
  }
  // A bank of bright, sunlit clouds at the horizon.
  for (let i=0; i<39; i++) puff(a,i*23,125+a.rand(12),18+a.rand(14))
  a.rect(0,145,PERIOD,63,0xbceafb)
  return a.texture()
}

function ridge(a: Art, x: i32, base: i32, h: i32, dark: u32, mid: u32, light: u32): void {
  for (let i=0; i<h; ++i) {
    const w = i32(Mathf.sqrt(f32(i))*1.4) + i*2/5
    const split = i/4 + i32(Mathf.sin(f32(i)*.46)*1.6)
    a.rect(x-w,base-h+i,2*w+1,1,dark)
    a.rect(x-w,base-h+i,w+split+1,1,mid)
    a.rect(x-w,base-h+i,w/2+split/2+1,1,light)
    // Uneven snow line with ridges on the sunlit and shaded slopes.
    if (i<h/3) {
      for(let k=-w;k<=w;k++) {
        const edge=h/6+abs(k%11)-abs(k%5)+abs(k)/5
        if(i<=edge) a.rect(x+k,base-h+i,1,1,k<split ? 0xe3fffd : 0xbeecff)
      }
    }
    if (i>h/3 && a.rand(3)==0) a.rect(x-w+2+a.rand(w),base-h+i,3,1,light)
  }
}

export function peaks(): Texture {
  const a = new Art(PERIOD,208)
  for (let x=0; x<=PERIOD; x+=48) {
    const h = x==0||x==PERIOD ? 65 : 64+a.rand(41)
    ridge(a,x,171,h,0x6593da,0x81b4ed,0xa7d9fa)
  }
  for (let x=16; x<PERIOD; x+=72) {
    ridge(a,x,185,60+a.rand(41),0x5974c2,0x639edc,0x7ad8ee)
  }
  a.rect(0,161,PERIOD,47,0x59c1eb)
  for(let i=0; i<140; ++i) a.rect(a.rand(PERIOD),161+a.rand(32),4+a.rand(18),1,0x9ffbfb)
  return a.texture()
}

function fir(a: Art, x: i32, bottom: i32, height: i32, shade: u32, light: u32): void {
  const tip = bottom-height
  for (let y=0; y<height; y++) {
    const w = y/8+(y%7)/2
    a.rect(x-w,tip+y,2*w+1,1,shade)
    a.rect(x-w,tip+y,w+1,1,light)
  }
}

export function valley(): Texture {
  const a = new Art(PERIOD,244)
  for (let x=0; x<PERIOD; ++x) {
    const d = f32(x)*6.283185/f32(PERIOD)
    const y = 146+i32(Mathf.sin(d*3)*13+Mathf.sin(d*6)*4)
    a.rect(x,y,1,244-y,0x2d99bb)
    if(x%4 == 0) fir(a,x,y+3,10+a.rand(13),0x328bbb,0x3ebdc4)
  }
  for (let x=0; x<PERIOD; ++x) {
    const d = f32(x)*6.283185/f32(PERIOD)
    const y = 163+i32(Mathf.sin(d*4-2)*17+Mathf.sin(d*8)*3)
    a.rect(x,y,1,244-y,0x16689c)
    if (x%5 == 0) fir(a,x,y+3,10+a.rand(22),0x1b68a3,0x158d9a)
  }
  // The windmill on the sunny side of the valley.
  for (let x=MILL-69; x<MILL+76; ++x) {
    const y = 119+(x-MILL)*(x-MILL)/125
    a.rect(x,y,1,244-y,0x218fa5)
    a.rect(x,y,1,9,0x44bc80)
    a.rect(x,y,1,4,0xace658)
    if (a.rand(4)==0) a.rect(x,y-1,1,1,0xe6ff7b)
  }
  for(let i=0;i<16;i++) {
    const dx = (i%2==0?1:-1)*(34+i*2)
    fir(a,MILL+dx,122+dx*dx/125,11+a.rand(16),0x198299,0x28ada2)
  }
  for (let k=0; k<34; k++) {
    const w = 7+k/7
    a.rect(MILL-w,87+k,w*2,1,0xb48896)
    a.rect(MILL-w+1,87+k,w*2-5,1,0xf9ce9b)
    a.rect(MILL-w+1,87+k,w,1,0xfff6cd)
  }
  a.rect(MILL-12,90,24,2,0x985973)
  for (let i=0; i<14; i++) {
    a.rect(MILL-i,76+i,2*i+1,1,0xc74062)
    a.rect(MILL-i,76+i,i+1,1,0xff7551)
  }
  a.rect(MILL,71,1,6,0x6c446d)
  a.rect(MILL+1,71,8,3,0xf13953)
  a.rect(MILL+5,72,5,3,0xff7757)
  a.rect(MILL-3,111,6,9,0x81486b)
  a.oval(MILL,111,3,3,0x81486b)
  a.rect(MILL-2,98,4,6,0x68567c)
  for(let i=0; i<7; i++) {
    const x = MILL-32 + i*10, y = 119 + (x-MILL)*(x-MILL)/125
    a.rect(x,y-4,2,6,0xd58462)
    a.rect(x,y-4,2,1,0xfff2b3)
    if(i<6)a.rect(x,y-2,10,1,0xfbc080)
  }
  return a.texture()
}

export function sails(): Texture {
  const a = new Art(54,54)
  for(let i=0; i<4; i++) {
    const c = i%2==0
    const x = i==2 ? -1 : 1, y = i==3 ? -1 : 1
    for(let k=1; k<=26; k++) {
      const w = k<8 ? 1 : 6
      for(let j=0; j<w; j++) {
        const color = j==0 || (k>7 && (k%8==0 || j==5)) ? 0x95596c : k>22 ? 0xf65d4e : 0xfff8ca
        a.rect(27+(c?k*x:-j*y),27+(c?j*x:k*y),1,1,color)
      }
    }
  }
  a.oval(27,27,4,4,0x854674)
  a.oval(27,26,3,3,0xf99147)
  a.oval(26,25,1,1,0xfff6a4)
  return a.texture()
}

export function island(width: i32, height: i32, seed: i32): Texture {
  const a = new Art(width,height)
  a.seed = u32(seed+1)
  const floating = height < 32
  // Cut stones, cool purple crevices, moss and a sunlit turf edge.
  const rows = (height+7)/8
  for(let j=0; j<rows; j++) {
    const y = j*8
    const trim = j==0 ? 2 : floating ? j*3 : 0
    a.rect(trim,y,width-trim*2,8,0x351f51)
    for(let x=trim+1; x<width-trim-2;) {
      const w = min(width-trim-x-1,8+a.rand(14))
      const c = a.rand(3)
      a.rect(x,y,w-1,7,c==0 ? 0x784163 : c==1 ? 0x673b65 : 0x59305b)
      a.rect(x+1,y,w-3,2,c==0 ? 0xab5966 : 0x8f4a68)
      a.rect(x+1,y+1,3,1,0xc76d64)
      a.rect(x+w-4,y+5,3,2,0x432756)
      x+=w
    }
  }
  if(!floating && height>54) viaduct(a)
  for(let x=1; x<width-3; x+=5) {
    const dip = a.rand(6)
    a.rect(x,3,4,6+dip,0x402554)
    a.rect(x,1,4,7+dip,0x15664e)
    a.rect(x,1,4,5+dip,0x29a448)
    a.rect(x,1,4,3+dip,0x88d524)
    a.rect(x,1,2,2+dip,0xbdf53a)
    if(!floating && dip==5) {
      const length = 6+a.rand(20)
      a.rect(x,10,1,length,0x14715e)
      for(let k=0; k<length; k+=3) a.rect(x-1+a.rand(2),10+k,2,2,0x48ad47)
    }
  }
  a.rect(1,1,width-2,4,0xc4f336)
  a.rect(2,0,width-4,2,0xf2ff89)
  for(let x=3; x<width-6; x+=6) a.rect(x,2+a.rand(2),1+a.rand(4),1,0x97d62e)
  return a.texture()
}

// Round stone arches under the turf. The valley shows through each opening.
function viaduct(a:Art):void {
  const n = a.w/96
  for(let i=0;i<n;i++) {
    const cx = (i*2+1)*a.w/(n*2)
    const cy = a.h-10
    a.oval(cx,cy,34,34,0x361f51)
    a.oval(cx,cy,32,32,0x99506d)
    a.oval(cx,cy+2,32,32,0x793e66)
    a.oval(cx,cy,25,25,0x362258)
    a.oval(cx,cy,22,22,0,0)
    a.rect(cx-22,cy,45,10,0,0)
    for(let k=-5;k<=5;k++) {
      const angle=f32(k)*.28
      for(let r=26;r<=32;r++) {
        a.rect(cx+i32(Mathf.sin(angle)*f32(r)),cy-i32(Mathf.cos(angle)*f32(r)),1,2,0x42254f)
      }
    }
    a.rect(cx-4,cy-35,9,11,0x412851)
    a.rect(cx-3,cy-34,7,9,0xac5762)
    a.rect(cx-3,cy-34,7,2,0xeb836d)
  }
}

export function meadow(w: i32, seed: i32): Texture {
  const a = new Art(w,24)
  a.seed = u32(seed+97)
  for(let i=0; i<w/42; ++i) {
    const x = 5+a.rand(w-10)
    for(let k=-1; k<=1; ++k) {
      const h = 5+a.rand(4)+(k==0?2:0)
      a.oval(x+k*6,24-h/2,h,h+1,0x117469)
      a.oval(x+k*6-1,23-h/2,h-1,h-2,0x44b344)
      a.oval(x+k*6-1,22-h/2,h-2,h-3,0x8bd42b)
      a.rect(x+k*6-4,25-h*3/2,3,1,0xf3fb72)
    }
  }
  for(let x=2; x<w-4; x+=3) {
    a.rect(x,22-a.rand(3),1,5,0x6ec531)
    a.rect(x+1,22,1,2,0xeeff78)
    if(a.rand(8)==0) {
      const y = 15+a.rand(5)
      a.rect(x+1,y,1,11,0x24884d)
      a.rect(x-1,y+3,2,2,0x51b738)
      a.sparkle(x+1,y,2,a.rand(2)==0 ? 0xfffcdb : 0xff5174)
      a.rect(x+1,y,1,1,0xffb733)
    }
  }
  return a.texture()
}

export function block(kind: i32): Texture {
  const a = new Art(16,16)
  if (kind==0) {
    a.rect(0,0,16,16,0x612147)
    for (let j=0; j<3; ++j) {
      for (let x=1; x<15;) {
        const w = x==1 && j==1 ? 4 : min(16-x,8)
        a.rect(x,1+j*5,w-1,4,0xc63d38)
        a.rect(x,1+j*5,w-1,3,0xf47341)
        a.rect(x,1+j*5,w-2,1,0xffb760)
        a.rect(x,1+j*5,1,2,0xffd779)
        x+=w
      }
    }
  } else {
    a.rect(1,0,14,16,0x6c2543)
    a.rect(0,1,16,14,0x6c2543)
    a.rect(1,1,14,14,kind==1 ? 0xda500f : 0x7c4454)
    a.rect(1,1,14,12,kind==1 ? 0xffb614 : 0xa67364)
    a.rect(2,1,12,2,kind==1 ? 0xfff67e : 0xd99670)
    a.rect(2,13,12,1,kind==1 ? 0xff8011 : 0x915862)
    if(kind==1) a.stamp(["...oo...","..oyyo..",".oyWWyo.","oyWWWWyo","oyWWWWyo",".oyWWyo.","..oyyo..","...oo..."],4,3)
    for(let i=0; i<4; i++) a.rect(2+(i%2)*11,3+(i/2)*8,1,1,0xa14b36)
  }
  return a.texture()
}

export function coin(frame: i32): Texture {
  const a = new Art(12,14)
  const r = 5-abs(frame-3)
  a.oval(5,7,r,6,0x8b3e2c)
  a.oval(5,6,r,6,0xc86415)
  a.oval(5,6,r,5,0xffdb22)
  a.oval(5,4,max(1,r-1),3,0xfff377)
  a.oval(5,6,max(1,r-2),4,0xf9960e)
  a.oval(5,7,max(1,r-2),3,0xffc519)
  a.rect(5,4,1,5,0xffffa0)
  a.rect(5-r,4,1,4,0xfffbab)
  a.rect(6-r,2,2,2,0xfffee9)
  return a.texture()
}

export function bunny(pose: i32): Texture {
  const a = new Art(28,28)
  const bob = pose==2 ? 1 : 0
  const air = pose>=3 && pose<=4
  if (pose==3) a.stamp([
    "KKKKKK....KKKKK",
    "KWWWWWKKKKWWWWWK",
    ".KSPPPPWWWKPPPWWK",
    "..KKKSSPPPWWKPPWWK",
    ".....KKKSSWWKKPWWK",
    "........KKKWWWWWWK"],0,5)
  else a.stamp([
    "..KKK....KKK", ".KWWWK..KWWWK", ".KWPWK..KWPWK", ".KWPWK..KWPWK",
    ".KWPWK..KWPWK", "..KWPWK.KWPWK", "..KWPWK.KWPWK", "...KWSWWWWWWK",
    "...KWWWWWWWWK", "...KWWWWWWWWK"],8,1+bob)
  // Scarf tails and little cotton tail.
  a.stamp(air || pose==1 ? [
    "KKKKKKKKK","KRRoorRRoKK",".KRRRRRRRRK","..KKKKKKK"] : [
    "....KKKKKK","..KKRRRRRK",".KRRoRRKKK","KRRrKKK","KKKK"],0,16+bob)
  a.stamp([".KKK.","KWWWK","KWSWK","KSSSK",".KKK."],3,21)
  a.stamp([
    "....KKKKKKKKK...", "..KKWWWWWWWWWK..", ".KWWWWWWWWWWWWK.", "KSWWWWWWWWWWWWK.",
    "KSWWWWWWKWWWWKWK","KSWWWWWWKWWWWKWK", "KSWWWWPPWWWRWWKK",
    ".KSWWWWWWWWWWK..","..KSSSWWWWWKK...", "..KrRRRRRRRK....","..KRRooRRrRK....",
    ".KSWSWWWKWWK....",".KSWWSSKWWWK....", ".KbSSSSSWWK.....","..KKKKKKKK......"],7,9+bob)
  if (pose==5) a.rect(14,12,8,2,0xfffef4)
  if (pose==1 || pose==3) {
    a.stamp([".KKKK.....KKKK.","KWSWK....KWWWWK","KSSK......KSSSK",".KK........KKK."],5,23)
  } else if (pose==4) {
    a.stamp(["KKK....KKK.","KWSK..KWWWK","KSSK..KSSSK",".KK....KKK."],8,24)
  } else a.stamp([".KKKK.KKKK.","KWWWKKWWWWK","KSSSKKSSSSK",".KKKK.KKKK."],8+bob*2,24)
  return a.texture()
}

export function sprout(pose: i32): Texture {
  const a = new Art(20,20)
  if(pose==2) {
    a.stamp(["...KKKKKKKKKKKK..",".KKllVVVVVVVVVVKK","KDDDDDDDDDDDDDDDDK",".KKKKKKKKKKKKKKKK"],1,16)
    return a.texture()
  }
  a.stamp([
    "....gggg....gggg..","....gHHGg..gGHHg..",".....gGGGggGGGg...","......gggGgggg....",
    ".......KKgKK......", ".....KKlllllKK....", "....KllVVVVVVVK...", "...KlVVVVVVVVVVK..",
    "..KlVVVVVVVVVVVVK.",".KlVKKVVVVVVKKVVK.",".KVVVKKVVVVKKVVVVK","KVVVWWKKVVKKWWVVVK",
    "KVVVWWKKVVKKWWVVVK","KDVVWWKKVVKKWWVVDK","KDDVVVVVKKVVVVVDDK",".KDDDDDVVVVDDDDDK.",
    "..KKDDDDDDDDDDKK..","....KKKKKKKKKK...."],1,pose)
  a.stamp(["KKKKK","KoooK","KKKKK"],2+pose,17)
  a.stamp(["KKKKK","KoooK","KKKKK"],12-pose,17)
  return a.texture()
}

export function pennant(raised: bool): Texture {
  const a = new Art(28,57)
  a.rect(3,5,4,52,0x673857)
  a.rect(4,4,2,53,0xffc467)
  a.rect(4,4,1,53,0xfff7c5)
  a.oval(5,4,4,4,0xab4c41)
  a.oval(5,3,3,3,0xffd93b)
  a.rect(3,1,3,2,0xffffd1)
  for(let x=0; x<20; x++) {
    const y = (raised?7:31)+i32(1.4*Mathf.sin(f32(x)*.37))
    a.rect(7+x,y,1,14,0x9f2747)
    a.rect(7+x,y,1,12,raised?0x149477:0xfa424d)
    a.rect(7+x,y,1,2,raised?0x79f58b:0xff9868)
  }
  a.sparkle(16,raised?12:36,3,0xfffdda)
  return a.texture()
}

export function heart(on: bool): Texture {
  const a = new Art(14,13)
  a.stamp(["..KKKK..KKKK..",".KWWRRKKRRRRK.","KWWRRRRRRRRRRK","KWRRRRRRRRRRRK",
      "KRRRRRRRRRRRrK","KRRRRRRRRRRrrK",".KRRRRRRRRrrK.","..KRRRRRRrrK..",
      "...KRRRRrrK...","....KRRrrK....",".....KRrK.....","......KK......"])
  if(!on) for(let i=0; i<a.pixels.length; i+=4) {
    if(a.pixels[i]>64) { a.pixels[i]=81;a.pixels[i+1]=72;a.pixels[i+2]=121 }
  }
  return a.texture()
}

const numbers = ["75557","26227","71747","71717","55711","74717","74757","71111","75757","75717"]
export function digit(n: i32): Texture {
  const a=new Art(10,15)
  for(let p=0; p<2; p++) for(let row=0; row<5; row++) {
    const bits=numbers[n].charCodeAt(row)-48
    for(let x=0; x<3; x++) if((bits&(4>>x))!=0) {
      a.rect(2*x+2*p,row*2+2*p,6-4*p,7-5*p,p==0?0x32204b:0xfff3c6)
    }
  }
  return a.texture()
}

export function shadow(): Texture {
  const a=new Art(16,4)
  a.oval(7,2,7,1,0x4f2350,102)
  return a.texture()
}
export function fleck(star: bool): Texture {
  const a=new Art(7,7)
  if (star) a.sparkle(3,3,3,0xfffcae)
  else a.oval(3,3,2,2,0xffffff)
  return a.texture()
}

// Six hand-lettered glyphs. Each hex digit pair encodes one row.
export function title(): Texture {
  const a=new Art(192,42)
  const letters: i32[]=[
    62,127,99,112,62,7,99,127,62,
    99,102,108,120,124,110,103,99,99,
    99,99,99,54,28,28,28,28,28,
    99,99,99,127,127,99,99,99,99,
    62,127,99,99,99,99,99,127,62,
    126,127,99,99,127,126,96,96,96,
  ]
  for(let side=0;side<2;side++) {
    for(let i=0;i<3;i++) {
      const w=10-i*3
      const cx=side==0?13+3*i:a.w-14-3*i
      const cy=13+i*5
      for(let x=-w;x<=w;x++) {
        const y=cy+(side==0?x:-x)/3
        a.rect(cx+x,y-4,1,9,0x372158)
        a.rect(cx+x,y-2,1,5,0xcda0e4)
        if(abs(x)<w) a.rect(cx+x,y-2,1,3,0xfffcec)
      }
    }
  }
  for(let p=0;p<5;p++)for(let l=0;l<6;l++)for(let j=0;j<9;j++) {
    const bits=letters[l*9+j]
    const k=l<3?l:l-3
    for(let i=0;i<7;i++) {
      if((bits & (64>>i))==0) continue
      const x=18+l*25+(l>2?10:0)+i*3+(8-j)/2
      const y=5+j*3+(k==1?0:2)
      if(p==0) a.rect(x-3,y-3,9,13,0x34205b)
      if(p==1) a.rect(x-1,y+2,5,6,0x6b3266)
      if(p==2) a.rect(x-1,y-1,5,7,0xa84448)
      if(p==3) a.rect(x,y,3,5,l<3?0xff9a37:0xf85527)
      if(p==4) a.rect(x,y,3,3,l<3?(j<5?0xffffef:0xffef96):(j<5?0xffef68:0xffaa21))
    }
  }
  a.sparkle(14,4,3,0xffffa3)
  a.sparkle(177,6,2,0xffffdd)
  a.sparkle(91,33,3,0xffffff)
  return a.texture()
}
