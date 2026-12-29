// Vector artwork in texture space. Thunder caches each finished drawing.
// Paths are x,y pairs. A negative x lifts the pen between strokes.
import { Texture } from "electrobun/thunder"

function sat(t:f32):f32 { return Mathf.min(1,Mathf.max(0,t)) }

class Plate {
  pixels:Uint32Array
  constructor(public w:i32, public h:i32) { this.pixels=new Uint32Array(w*h) }
  texture():Texture { return new Texture(this.w,this.h,Uint8Array.wrap(this.pixels.buffer)) }

  // Follow the longer axis of a stroke, visiting only the pixels near it.
  // Fade the edges and keep the brighter coverage at joins.
  line(x:i32,y:i32,u:i32,v:i32,r:f32,light:f32=255):void {
    const swap=abs(v-y)>abs(u-x)
    if(swap) { const a=x,b=u;x=y;u=v;y=a;v=b }
    if(x>u) { const a=x,b=y;x=u;y=v;u=a;v=b }
    const dx=f32(u-x),dy=f32(v-y),step=dy/Mathf.max(1,dx)
    const margin=i32((r+1)*1.42)+1,scale:f32=1/Mathf.max(1,dx*dx+dy*dy)
    for(let i=x-margin;i<=u+margin;i++) {
      const center=y+i32(step*f32(max(0,min(u,i)-x)))
      for(let j=center-margin;j<=center+margin;j++) {
        const a=swap?j:i,b=swap?i:j
        if(a<0||b<0||a>=this.w||b>=this.h)continue
        const s=f32(i-x),t=f32(j-y),k=sat((s*dx+t*dy)*scale)
        const h=s-k*dx,l=t-k*dy
        const alpha=u32(light*sat(.5+(r-Mathf.sqrt(h*h+l*l))*.55))
        const at=a+b*this.w
        // Both coordinates were clipped to the plate above.
        if(alpha>(unchecked(this.pixels[at])>>24))unchecked(this.pixels[at]=(alpha<<24)|0xffffff)
      }
    }
  }
  path(p:i32[],radius:f32,light:f32=255):void {
    for(let i=2;i<p.length;i+=2) {
      if(p[i-2]>=0&&p[i]>=0)this.line(p[i-2],p[i-1],p[i],p[i+1],radius,light)
    }
  }
}

// Each silhouette has a few long faces, short chipped edges and an
// occasional deep bite. The last point closes the silhouette.
const edges:i32[][]=[
  [8,75, 39,30, 89,14, 120,30, 137,27, 170,74, 150,99, 165,121, 127,160, 84,164, 60,141, 35,149, 14,115, 8,75],
  [10,69, 28,37, 77,12, 130,20, 158,54, 136,75, 173,100, 154,135, 117,163, 58,159, 48,139, 19,124, 10,69],
  [7,95, 30,54, 33,33, 85,13, 114,41, 148,30, 172,86, 155,129, 105,165, 71,148, 37,157, 17,126, 7,95],
  [13,66, 62,16, 120,15, 127,39, 151,45, 170,87, 153,119, 140,148, 79,170, 29,141, 44,107, 13,96, 13,66],
  [9,81, 48,21, 96,29, 122,17, 161,63, 154,96, 170,117, 124,166, 56,155, 20,132, 31,112, 9,81],
  [17,55, 67,13, 126,19, 168,65, 143,90, 161,135, 126,148, 98,168, 39,142, 10,99, 17,55]
]
const facets:i32[][]=[
  [8,75, 43,77, 78,43, 89,14, -1,0, 78,43, 124,62, 137,27, -1,0, 124,62, 150,99, 111,127, 127,160, -1,0, 111,127, 80,115, 60,141, -1,0, 80,115, 43,77, 35,149, -1,0, 103,77, 85,88, 93,99],
  [28,37, 59,57, 103,42, 130,20, -1,0, 103,42, 136,75, 108,125, 117,163, -1,0, 108,125, 65,112, 48,139, -1,0, 65,112, 39,89, 10,69, -1,0, 39,89, 59,57, -1,0, 154,135, 121,129],
  [30,54, 69,67, 85,13, -1,0, 69,67, 114,41, 137,88, 172,86, -1,0, 137,88, 107,124, 105,165, -1,0, 107,124, 58,112, 37,157, -1,0, 58,112, 69,67, -1,0, 58,112, 7,95, -1,0, 92,89, 102,91, 110,82],
  [62,16, 69,58, 127,39, 143,89, 153,119, -1,0, 69,58, 44,107, 94,131, 79,170, -1,0, 94,131, 143,89, -1,0, 13,66, 69,58],
  [9,81, 56,70, 48,21, -1,0, 56,70, 96,29, 121,80, 161,63, -1,0, 121,80, 94,124, 124,166, -1,0, 94,124, 31,112, -1,0, 56,70, 63,94],
  [17,55, 58,64, 67,13, -1,0, 58,64, 109,37, 126,19, -1,0, 109,37, 143,90, 97,130, 98,168, -1,0, 97,130, 51,111, 39,142, -1,0, 51,111, 58,64]
]

export function rock(index:i32,chip:bool):Texture {
  const a=new Plate(180,180)
  a.path(facets[index],chip?2.8:1.45,chip?157:167)
  a.path(edges[index],chip?4.35:2.05)
  return a.texture()
}

// The skiff faces right. A swept delta wing frames its canopy and twin fins.
export function skiff():Texture {
  const a=new Plate(240,200)
  a.path([12,15, 229,100, 12,185, 46,124, 46,76, 12,15],4.4)
  a.path([12,15, 92,82, 184,100, 92,118, 12,185, -1,0, 46,76, 92,82, 75,100, 92,118, 46,124],3.1,240)
  a.path([107,100, 121,96, 143,100, 121,104, 107,100, -1,0, 29,86, 29,114],3.5)
  return a.texture()
}

export function life():Texture {
  const a=new Plate(52,52)
  a.path([26,4, 47,47, 26,37, 5,47, 26,4],2.9)
  return a.texture()
}

// An inline, forward-leaning marquee. Offset the secondary stroke to
// suggest depth without filling the counters or the space between letters.
export function title():Texture {
  const a=new Plate(924,128)
  const mark:i32[][]=[
    [0,0, 78,0, 100,22, 100,78, 78,100, 0,100, 0,0, -1,0, 28,24, 62,24, 72,34, 72,66, 62,76, 28,76, 28,24],
    [114,0, 196,0, 214,18, 214,52, 196,70, 220,100, 185,100, 162,71, 142,71, 142,100, 114,100, 114,0, -1,0, 142,24, 180,24, 186,30, 186,42, 180,48, 142,48, 142,24],
    [232,0, 260,0, 260,100, 232,100, 232,0],
    [274,0, 358,0, 358,24, 302,24, 302,43, 350,43, 350,66, 302,66, 302,100, 274,100, 274,0],
    [371,0, 467,0, 467,24, 433,24, 433,100, 405,100, 405,24, 371,24, 371,0],
    [517,0, 597,0, 614,17, 614,40, 604,50, 616,62, 616,83, 599,100, 517,100, 517,0, -1,0, 545,22, 582,22, 587,27, 587,35, 582,40, 545,40, 545,22, -1,0, 545,60, 583,60, 588,65, 588,73, 583,78, 545,78, 545,60],
    [630,0, 716,0, 716,24, 658,24, 658,39, 707,39, 707,61, 658,61, 658,76, 716,76, 716,100, 630,100, 630,0],
    [730,0, 758,0, 758,76, 812,76, 812,100, 730,100, 730,0],
    [784,0, 880,0, 880,24, 846,24, 846,100, 818,100, 818,24, 784,24, 784,0]
  ]
  for(let i=0;i<mark.length;i++) {
    const p=mark[i]
    for(let j=0;j<p.length;j+=2) {
      if(p[j]>=0)p[j]+=36-p[j+1]/4
      p[j+1]+=10
    }
    a.path(p,2.75)
    for(let j=1;j<p.length;j+=2)p[j]+=7
    a.path(p,1.55,92)
  }
  return a.texture()
}

// Tinted by the caller. Stretched flares make the engine plume and
// the white-hot cores of bursts. A ring marks the shock front.
export function flare(ring:bool=false):Texture {
  const a=new Plate(128,128)
  for(let y=0;y<128;y++)for(let x=0;x<128;x++) {
    const dx=f32(x)-63.5,dy=f32(y)-63.5
    const d=Mathf.sqrt(dx*dx+dy*dy)/64
    const t=ring?sat(1-Mathf.abs(d-.86)*13):sat(1-d)
    a.pixels[x+y*128]=(u32(t*t*255)<<24)|0xffffff
  }
  return a.texture()
}

// A single-line display alphabet. Each pair is a point on a 10 × 14 grid.
// A negative x lifts the pen between strokes.
const alphabet="0123456789ABCDEFGHIKLMNOPRSTUVWXY"
const strokes:i32[][]=[
  [0,2,2,0,8,0,10,2,10,12,8,14,2,14,0,12,0,2],
  [1,4,5,0,5,14,-1,0,1,14,9,14],
  [0,2,2,0,8,0,10,2,10,5,0,12,0,14,10,14],
  [0,0,8,0,10,2,10,5,8,7,3,7,-1,0,8,7,10,9,10,12,8,14,0,14],
  [8,14,8,0,6,0,0,8,0,10,10,10],
  [10,0,0,0,0,6,8,6,10,8,10,12,8,14,0,14],
  [10,0,2,0,0,2,0,12,2,14,8,14,10,12,10,8,8,6,0,6],
  [0,0,10,0,10,2,3,14],
  [2,7,0,5,0,2,2,0,8,0,10,2,10,5,8,7,2,7,0,9,0,12,2,14,8,14,10,12,10,9,8,7],
  [0,14,8,14,10,12,10,2,8,0,2,0,0,2,0,6,2,8,10,8],
  [0,14,0,4,4,0,6,0,10,4,10,14,-1,0,0,9,10,9],
  [0,0,8,0,10,2,10,5,8,7,0,7,8,7,10,9,10,12,8,14,0,14,0,0],
  [10,0,2,0,0,2,0,12,2,14,10,14],
  [0,0,7,0,10,3,10,11,7,14,0,14,0,0],
  [10,0,0,0,0,14,10,14,-1,0,0,7,8,7],
  [10,0,0,0,0,14,-1,0,0,7,8,7],
  [10,0,2,0,0,2,0,12,2,14,10,14,10,7,6,7],
  [0,0,0,14,-1,0,0,7,10,7,-1,0,10,0,10,14],
  [1,0,9,0,-1,0,5,0,5,14,-1,0,1,14,9,14],
  [0,0,0,14,-1,0,10,0,0,8,-1,0,4,5,10,14],
  [0,0,0,14,10,14],
  [0,14,0,0,5,8,10,0,10,14],
  [0,14,0,0,10,14,10,0],
  [0,2,2,0,8,0,10,2,10,12,8,14,2,14,0,12,0,2],
  [0,14,0,0,8,0,10,2,10,6,8,8,0,8],
  [0,14,0,0,8,0,10,2,10,6,8,8,0,8,5,8,10,14],
  [10,0,2,0,0,2,0,5,2,7,8,7,10,9,10,12,8,14,0,14],
  [0,0,10,0,-1,0,5,0,5,14],
  [0,0,0,12,2,14,8,14,10,12,10,0],
  [0,0,5,14,10,0],
  [0,0,1,14,5,8,9,14,10,0],
  [0,0,10,14,-1,0,0,14,10,0],
  [0,0,5,7,10,0,-1,0,5,7,5,14]
]

export function label(s:string):Texture {
  const a=new Plate(s.length*32,36)
  for(let i=0;i<s.length;i++) {
    const id=alphabet.indexOf(s.charAt(i))
    if(id<0)continue
    const p=strokes[id]
    for(let j=2;j<p.length;j+=2) {
      if(p[j-2]<0||p[j]<0)continue
      const x=i*32+6
      a.line(x+2*p[j-2],4+2*p[j-1],x+2*p[j],4+2*p[j+1],2.4)
    }
  }
  return a.texture()
}

export function block():Texture {
  const a=new Plate(1,1)
  a.pixels[0]=0xffffffff
  return a.texture()
}
