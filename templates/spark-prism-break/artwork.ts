// Static vector strokes are rasterized once, then batched and tinted by Thunder.
import { Texture } from "electrobun/thunder"

// The level letters select a cut of glass and the color of its debris.
export const colors: u32[] = [
  0xff305c, 0xff782f, 0xffc12d, 0x21ffa5, 0x00eaff, 0x479aff, 0xb570ff, 0xff32bc,
]

class Plate {
  bytes: Uint8Array
  constructor(public w: i32, public h: i32) {
    this.bytes = new Uint8Array(w*h*4)
  }

  finish(): Texture { return new Texture(this.w,this.h,this.bytes) }

  // Keep the brightest coverage where two strokes meet.
  dot(x: i32, y: i32, alpha: f32): void {
    if (x<0 || y<0 || x>=this.w || y>=this.h || alpha<=0) return
    const p=this.bytes.dataStart+(y*this.w+x)*4
    const a=u32(Mathf.min(1,alpha)*255+.5)
    if (a>load<u8>(p+3)) store<u32>(p,(a<<24) | 0xffffff)
  }

  // Walk the long axis so even a diagonal across the entire plate is cheap.
  line(x: i32,y: i32,u: i32,v: i32,width: f32=2,light: f32=1): void {
    const steep=abs(v-y)>abs(u-x)
    const length=max(abs(u-x),abs(v-y))
    if (length==0) return
    const slope=f32(steep ? u-x : v-y)/f32(length)
    const radius=width*.5*Mathf.sqrt(1+slope*slope)+.5
    const step=(steep ? v<y : u<x) ? -1 : 1
    for (let i=0; i<=length; ++i) {
      const a=(steep ? y : x)+i*step
      const b=f32(steep ? x : y)+slope*f32(i)
      for (let j=i32(b-radius); j<=i32(b+radius); j++) {
        const ink=light*Mathf.min(1,radius-Mathf.abs(f32(j)-b))
        this.dot(steep ? j : a,steep ? a : j,ink)
      }
    }
  }

  path(points: i32[], width: f32=2, light: f32=1): void {
    for (let i=2; i<points.length; i+=2)
      this.line(points[i-2],points[i-1],points[i],points[i+1],width,light)
  }
}

// All eight cuts share a precise collision outline. The incandescent star
// and pink beacon get a clear center for their light, added in the scene.
export function brick(cut: i32): Texture {
  const a=new Plate(160,92)
  const bezel=[22,32, 34,20, 126,20, 138,32, 138,60, 126,72, 34,72, 22,60, 22,32]
  a.path(bezel,8,.15)
  a.path(bezel,4)
  for (let side=-1; side<=1; side+=2) {
    const tip=80+side*56, inset=80+side*39
    a.line(tip,33,inset,34,2.6,.78)
    a.line(tip,59,inset,58,2.6,.78)
    if (cut>=7) {
      a.path([inset,34, inset-side*10,46, inset,58],3,.95)
      a.line(tip-side*6,39,tip-side*6,53,3,.85)
    } else {
      a.line(inset,34,inset,58,2.2,.8)
      a.line(inset,34,80+side*46,21,2.3,.75)
      a.line(inset,58,80+side*46,71,2.3,.75)
    }
  }
  if (cut<7) {
    a.path([41,34, 119,34, 119,58, 41,58, 41,34],2.5,.57)
    if (cut==0 || cut==4) {
      a.line(42,34,69,21,2.5,.65)
      a.line(91,71,118,58,2.5,.65)
    } else if (cut==1 || cut==5) {
      a.line(55,56,68,36,3,.62)
      a.line(66,56,79,36,2,.58)
    } else if (cut==3 || cut==6) {
      a.path([62,21, 80,34, 98,21],2.5,.69)
      a.path([62,71, 80,58, 98,71],2.5,.69)
    }
  }
  return a.finish()
}

export function paddle(): Texture {
  const a=new Plate(384,96)
  const shell=[36,41, 48,30, 336,30, 348,41, 348,55, 336,66, 48,66, 36,55, 36,41]
  a.path(shell,10,.2)
  a.path(shell,5)
  a.line(54,35,330,35,7)
  a.line(110,49,163,49,3,.8)
  a.line(221,49,274,49,3,.8)
  a.path([171,63, 192,44, 213,63],4)
  for (let side=-1; side<=1; side+=2) {
    const cap=192+side*126
    a.line(cap,32,cap+side*14,64,5)
    for (let i=0; i<3; i++) {
      const u=cap-side*(13+i*11)
      a.line(u,40,u+side*9,59,5,.89)
    }
  }
  return a.finish()
}

export function orb(): Texture {
  const a=new Plate(72,72)
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=f32(i)-35.5, y=f32(j)-35.5
    a.dot(i,j,34-Mathf.sqrt(x*x+y*y))
  }
  return a.finish()
}

export function flare(star: bool=false, ring: bool=false): Texture {
  const a=new Plate(96,96)
  for (let j=0; j<a.h; j++) for (let i=0; i<a.w; i++) {
    const x=Mathf.abs(f32(i)-47.5)/48, y=Mathf.abs(f32(j)-47.5)/48
    const r=Mathf.sqrt(x*x+y*y)
    const g=Mathf.max(0,1-r)
    const v: f32=star ? (1-Mathf.sqrt(x)-Mathf.sqrt(y))*20 :
      ring ? (.033-Mathf.abs(.91-r))*35 : g*g*g
    a.dot(i,j,v)
  }
  return a.finish()
}

// A vanishing grid in the bottom of the cabinet, below two cut-glass peaks.
// The distant outlines are intentionally faint behind a moving ball.
export function horizon(): Texture {
  const a=new Plate(900,228)
  for (let k=-14; k<=14; k++) {
    a.line(450+k*32,140,450+k*160,228,1.3,.24)
  }
  for (let i=1; i<=6; ++i) {
    const y=140+i*i*2
    a.line(0,y,900,y,1.2,.2)
  }
  a.line(0,140,900,140,2,.43)
  a.path([0,70, 72,23, 122,77, 167,54, 215,96, 249,90, 293,111, 316,100, 385,140],2,.55)
  a.path([0,105, 36,92, 72,23, 97,105, 122,77, 157,117, 167,54, 193,113, 215,96, 246,126, 249,90, 270,122, 293,111, 328,140],1.7,.39)
  a.path([0,106, 85,140, 36,92, 97,105, 137,140, 157,117, 193,113, 246,126, 285,140, 316,100, 322,117, 385,140],1.5,.34)
  a.path([0,140, 36,92, 0,70],1.5,.31)
  a.path([88,140, 97,105, 157,117, 177,140, 193,113, 221,140, 246,126],1.5,.32)
  a.path([515,140, 581,110, 639,71, 672,90, 721,39, 758,77, 814,15, 841,39, 865,33, 900,59],2,.55)
  a.path([567,140, 581,110, 612,123, 639,71, 646,113, 672,90, 693,119, 721,39, 746,101, 758,77, 784,93, 814,15, 834,81, 865,33, 878,64, 900,59],1.7,.4)
  a.path([515,140, 612,123, 647,140, 646,113, 693,119, 732,140, 746,101, 784,93, 831,140, 834,81, 878,64, 900,94],1.5,.35)
  a.path([581,110, 646,113, 612,123, 594,140],1.5,.34)
  a.path([676,140, 693,119, 746,101, 797,140, 784,93, 834,81, 900,140, 878,64],1.5,.34)
  return a.finish()
}

// A compact pixel alphabet for the in-field prompts. Each row is five bits.
const letters = "ACDEGILMNOPRSTUVWYBK"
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
  [30,17,17,30,17,17,30], [17,18,20,24,20,18,17],
]

export function banner(label: string): Texture {
  const a=new Plate(label.length*28-8,28)
  for (let n=0; n<label.length; n++) {
    const glyph=letters.indexOf(label.charAt(n))
    if (glyph<0) continue
    for (let y=0; y<7; y++) for (let x=0; x<5; x++) {
      if ((glyphs[glyph][y] & (16>>x))==0) continue
      for (let j=0; j<4; j++) for (let i=0; i<4; i++)
        a.dot(n*28+x*4+i,y*4+j,1)
    }
  }
  return a.finish()
}
