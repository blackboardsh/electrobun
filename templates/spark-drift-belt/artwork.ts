// A small procedural art studio. Each image is painted once, at startup.
// All coordinates here are texture pixels. Transparent pixels use straight alpha.
import { Texture } from "electrobun/thunder"

// The desktop interpreter has an instruction cap per call. Sample fewer
// pixels there, while keeping the same composition and lighting model.
const native=isDefined(SPARK_NATIVE)

function sat(t:f32):f32 { return Mathf.min(1,Mathf.max(0,t)) }
function byte(t:f32):u8 { return u8(Mathf.min(255,Mathf.max(0,t))) }
function mix(a:u32,b:u32,s:f32):u32 {
  const t=u32(sat(s)*256),u:u32=256-t
  return ((((a&0xff00ff)*u+(b&0xff00ff)*t)>>8)&0xff00ff) |
    ((((a&0xff00)*u+(b&0xff00)*t)>>8)&0xff00)
}

let seed:u32=114
function random():f32 {
  seed=seed*1664525+1013904223
  return f32(seed>>8)/16777216
}

// A repeating grid of random values with smooth interpolation between cells.
const values=new Float32Array(256*256)
for(let i=0;i<values.length;i++) unchecked(values[i]=random()-.5)

function noise(x:f32,y:f32):f32 {
  const col=i32(Mathf.floor(x)), row=i32(Mathf.floor(y))
  const u=col&255,v=(row&255)<<8,s=(col+1)&255,t=((row+1)&255)<<8
  let a=x-f32(col), b=y-f32(row)
  a=a*a*(3-2*a); b=b*b*(3-2*b)
  return unchecked((1-b)*(values[u+v]*(1-a)+values[s+v]*a)+b*(values[u+t]*(1-a)+values[s+t]*a))
}

function clouds(x:f32,y:f32):f32 {
  const base=noise(x,y)+.52*noise(2*x+y,2*y-x)
  return native?base:base+.26*noise(5*x,5*y)+.13*noise(10*x,10*y)
}

// Store one RGBA pixel at a time in little-endian order.
function rgba(c:u32,alpha:u8=255):u32 {
  return (u32(alpha)<<24)|((c&255)<<16)|(c&0xff00)|(c>>16)
}
class Canvas {
  pixels:Uint32Array
  constructor(public w:i32,public h:i32) { this.pixels=new Uint32Array(w*h) }
  texture():Texture { return new Texture(this.w,this.h,Uint8Array.wrap(this.pixels.buffer)) }

  pixel(x:i32,y:i32,c:u32,alpha:u8=255):void {
    if(x<0||y<0||x>=this.w||y>=this.h)return
    this.pixels[x+y*this.w]=rgba(c,alpha)
  }

  light(x:i32,y:i32,r:f32,g:f32,b:f32):void {
    if(x<0||y<0||x>=this.w||y>=this.h)return
    const i=x+y*this.w,p=this.pixels[i]
    this.pixels[i]=u32(byte(f32(p&255)+r)) | (u32(byte(f32((p>>8)&255)+g))<<8) |
      (u32(byte(f32((p>>16)&255)+b))<<16) | (p&0xff000000)
  }

  // Fill a closed polygon. Used for the ship's panels and wordmark.
  shape(c:u32,points:i32[],sx:i32=0,sy:i32=0,mirror:bool=false):void {
    let low=this.h,high=0
    for(let i=1;i<points.length;i+=2) {
      low=min(low,points[i]);high=max(high,points[i])
    }
    const intersections=new Int32Array(points.length),color=rgba(c)
    for(let y=low;y<high;y++) {
      let n=0, last=points.length-2
      for(let i=0;i<points.length;i+=2) {
        const top=points[last+1], bottom=points[i+1]
        if((top>y)!=(bottom>y)) {
          const x=points[last]+(points[i]-points[last])*(y-top)/(bottom-top)
          let k=n++
          while(k>0 && intersections[k-1]>x) {
            intersections[k]=intersections[k-1]; k--
          }
          intersections[k]=x
        }
        last=i
      }
      for(let j=0;j<n;j+=2) {
        const offset=(sy+(mirror?-y:y))*this.w+sx
        this.pixels.fill(color,offset+intersections[j],offset+intersections[j+1])
      }
    }
  }
}

// Two crossing clouds of interstellar dust. Distort the sampling coordinates
// to curl each band around pockets of dark gas.
export function sky():Texture {
  const a=new Canvas(native?336:1024,native?208:640)
  // The nebula only needs a color sample every four pixels. Interpolate
  // between them before scattering the much sharper stars.
  const stride=a.w/4+1,cloud=new Uint32Array(stride*(a.h/4+1))
  for(let y=0;y<=a.h;y+=4) for(let x=0;x<=a.w;x+=4) {
    const u=f32(x)/f32(a.w),v=f32(y)/f32(a.h)
    const warp=clouds(u*4+11,v*3-8)
    const q=clouds(8*u+warp,6*v+warp*.6)
    const detail=clouds(38*u+q*2,27*v+warp)
    const bank=v+u*.88-1.24+warp*.24+q*.17
    const edge=sat(1-Mathf.abs(bank)*3.3)
    const dust=edge*edge*sat(.56+q*.8+detail*.48)
    const wisp=sat(1-Mathf.abs(bank+detail*.034)*19)*dust
    const blue=sat(1-Mathf.abs(v+u*.82-.49+warp*.37+q*.08)*2.7)*sat(.48+q+detail*.25)
    let c=mix(0x050a1e,0x182357,.24+warp*.42+edge*.62+blue)
    c=mix(c,0x34348d,dust*1.8)
    c=mix(c,0x9d548b,dust*dust+wisp*.36)
    c=mix(c,0xff927d,wisp*wisp*.72)
    c=mix(c,0x116e9a,blue*blue*1.1)
    cloud[y/4*stride+x/4]=c
  }
  for(let y=0;y<a.h;y++) for(let x=0;x<a.w;x++) {
    const i=(y>>2)*stride+(x>>2), t=f32(x&3)*.25
    const upper=mix(cloud[i],cloud[i+1],t),lower=mix(cloud[i+stride],cloud[i+stride+1],t)
    a.pixel(x,y,mix(upper,lower,f32(y&3)*.25))
    if(native) continue
    const grain=random()*4-2
    a.light(x,y,grain,grain,grain)
  }
  const stars=native?590:2100
  for(let i=0;i<stars;i++) {
    const x=i32(random()*f32(a.w)),y=i32(random()*f32(a.h))
    const r=random(), power:f32=12+r*r*r*r*141
    const warm=i%7==0
    a.light(x,y,warm?power:power*.76,power*.92,warm?power*.7:power)
    if(native||i%13!=0) continue
    for(let j=-7;j<=7;j++)for(let k=-7;k<=7;k++) {
      const d=f32(j*j+k*k)
      const f=power*2/(f32(1)+d*3)
      a.light(x+j,y+k,f*.7,f*.9,f*1.3)
    }
  }
  return a.texture()
}

// A blue world seen grazing the limb. Foreshorten the clouds at the horizon
// by projecting the pixel onto a sphere, then add the glow of its atmosphere.
export function horizon():Texture {
  const a=new Canvas(native?204:680,native?156:520)
  const scale=f32(680)/f32(a.w)
  for(let y=0;y<a.h;y++)for(let x=0;x<a.w;x++) {
    const u=(f32(x)*scale-108)/448, v=(f32(y)*scale-593)/448
    const d=Mathf.sqrt(u*u+v*v), r:f32=1-d
    const sun=sat(1-3.3*Mathf.abs(u-.60))
    if(r<0) {
      const t=sat(1+r*4.1), glow=t*t*t*t
      const c=mix(0x349eff,0xffb399,sun*sun)
      a.pixel(x,y,c,byte(glow*142+glow*glow*glow*115))
      continue
    }
    const z=Mathf.sqrt(1-d*d)
    const s=u*6-z*3,t=v*8+z*6
    const q=clouds(s,t)
    const swirl=clouds(s*2+q*3,t*2-q)
    const vapor=clouds(s*8+swirl*4,t*10+q+swirl*2)+noise(s*142,t*169)*.22
    const cover=sat(.07+swirl+vapor*.9+q*.25)
    const day=sat(.83-z+u*.29)
    let c=mix(0x061029,0x10559b,day)
    c=mix(c,0x49bbdd,sat(.24+q*2+vapor*.22)*day*.72)
    c=mix(c,0xd5f6ff,cover*day*.92)
    c=mix(c,0x100f33,sat(.68-day))
    const rim=sat(1-r*7)
    c=mix(c,0x27beff,rim*rim*.9)
    c=mix(c,0xff9276,sun*sun*rim)
    c=mix(c,0xe4ffff,sat(1-r*44))
    a.pixel(x,y,c)
  }
  return a.texture()
}

// A distant ringed moon. Paint the far half of the rings behind the planet
// and the near half in front.
export function moon():Texture {
  const a=new Canvas(native?228:456,native?109:218)
  const scale=f32(456)/f32(a.w)
  for(let y=0;y<a.h;y++)for(let x=0;x<a.w;x++) {
    const u=(f32(x)*scale-228)/94,v=(f32(y)*scale-109)/94
    const d=Mathf.sqrt(u*u+v*v)
    const ring=Mathf.sqrt(u*u+v*v*32)
    let surface:u32=0
    if(d<=1) {
      const z=Mathf.sqrt(1-d*d)
      const band=v+z*.31
      const q=noise(u*2,band*27)+.45*noise(u*5,band*93)
      const day=sat(-.78*u+.57*v-z*.43+.07)
      let c=mix(0x101633,0x8575c7,(.13+day)*(.95+q*.49))
      c=mix(c,0xffacac,day*day)
      c=mix(c,0xffd6b8,sat(1-z*3)*day)
      surface=c
      a.pixel(x,y,c)
    }
    if((d>1||v>0)&&ring>1.23&&ring<2.36) {
      const grain=noise(ring*100,31)
      const stripe:f32=ring<1.38?.14:ring<1.86?.5:ring<1.92?.05:ring<2.1?.27:.07
      const alpha=byte((stripe+grain*.25)*(u>0?f32(130):f32(237)))
      if(d<=1)a.pixel(x,y,mix(surface,0xe6bad9,f32(alpha)/255))
      else a.pixel(x,y,0xe6bad9,alpha)
    }
  }
  return a.texture()
}

// Weathered ore. Build a heightfield, then light its slopes. The distance
// between the two nearest mineral grains makes a network of hot fissures.
export function rock(index:i32):Texture {
  const size=native?88:160
  const scale=f32(160)/f32(size)
  const a=new Canvas(size,size)
  const height=new Float32Array(size*size)
  const cracks=new Float32Array(size*size)
  const salt=f32(index)*13.67
  for(let y=1;y<size-1;y++)for(let x=1;x<size-1;x++) {
    const u=(f32(x)*scale-80)/68,v=(f32(y)*scale-80)/68
    const p=u*3.2+salt,q=v*3.2-salt
    const grain=clouds(p,q)
    const d=Mathf.sqrt(u*u+v*v)+grain*.28+.11*noise(p*2,q*2)+Mathf.abs(v)*.14
    if(d>=1)continue
    const s=p+.09*clouds(p*3,q*3),t=q+.09*clouds(p*3+11,q*3)
    let near:f32=4,next:f32=4
    for(let j=-1;j<=1;j++)for(let k=-1;k<=1;k++) {
      const cx=i32(Mathf.floor(s))+k,cy=i32(Mathf.floor(t))+j
      const row=(cy&255)*256
      const dx=f32(cx)+.5+values[row+(cx&255)]-s
      const dy=f32(cy)+.5+values[row+((cx+60)&255)]-t
      const cell=dx*dx+dy*dy
      if(cell<near) { next=near; near=cell }
      else if(cell<next)next=cell
    }
    const i=x+y*size
    const edge=Mathf.sqrt(next)-Mathf.sqrt(near)
    const grit=noise(s*5,t*5)*.048+noise(s*12,t*12)*.016
    height[i]=Mathf.sqrt(1-d*d)*.63+grain*.21+grit+.09*sat(edge*3)
    const heat=clouds(p*.64+23,q*.64)-grit*3
    cracks[i]=sat((.15+heat*.42-edge)*6)*sat(heat*3.5+.20)
  }
  for(let y=1;y<size-1;y++)for(let x=1;x<size-1;x++) {
    const i=x+y*size,h=height[i]
    if(h<=0)continue
    const dx=(height[i-1]-height[i+1])*20/scale
    const dy=(height[i-size]-height[i+size])*20/scale
    const n:f32=1/Mathf.sqrt(1+dx*dx+dy*dy)
    const light=sat((.29-dx*.64-dy*.71)*n+.2-f32(x+y)*scale/820)
    const bounce=sat((.72*dx+.68*dy)*n-.18)
    const rim=sat(1-h*3.8)
    let c=mix(0x100f23,0x555674,light)
    c=mix(c,0xc5cbdd,light*light*light)
    c=mix(c,0x986370,bounce*(.46+rim))
    c=mix(c,0x9eefff,rim*light)
    const fire=cracks[i]
    c=mix(c,0xff581c,sat(fire*2))
    c=mix(c,0xffda84,sat(fire*2-1))
    a.pixel(x,y,c)
    if(fire>.1) a.light(x,y,fire*150,fire*19,0)
  }
  return a.texture()
}

// The skiff faces right. Mirror the swept wings and armor plates across
// the centerline before fitting the orange cowl and turquoise canopy.
export function skiff():Texture {
  const a=new Canvas(240,200)
  for(let i=0;i<2;i++) {
    const flip=i==1
    a.shape(0x092041,[16,0, 12,30, 39,31, 19,78, 23,98, 71,85, 136,36, 230,8, 237,0],0,100,flip)
    a.shape(0x5c77ac,[25,82, 92,24, 158,24, 76,81, 20,95],0,100,flip)
    a.shape(0xe5f5ff,[20,83, 59,26, 150,27, 70,74, 20,92],0,100,flip)
    a.shape(0xff5228,[19,82, 44,47, 66,56, 46,82, 19,93],0,100,flip)
    a.shape(0xff9651,[19,82, 45,47, 50,50, 21,90],0,100,flip)
    a.shape(0x526386,[53,66, 80,32, 103,34],0,100,flip)
    a.shape(0x172b4b,[27,8, 51,48, 122,40, 181,18, 195,1],0,100,flip)
    a.shape(0x5990b6,[31,35, 54,46, 113,36, 113,26],0,100,flip)
    a.shape(0xeffcff,[25,25, 43,42, 138,29, 178,12],0,100,flip)
    a.shape(0xff5437,[33,21, 47,40, 84,35, 67,20],0,100,flip)
    a.shape(0x141d37,[19,0, 16,24, 114,27, 230,7, 235,0],0,100,flip)
    a.shape(0x8fb6d9,[41,0, 52,21, 124,24, 219,8, 235,0],0,100,flip)
    a.shape(0xf8ffff,[58,0, 88,22, 151,20, 235,0],0,100,flip)
    a.shape(0xff7037,[84,0, 100,21, 160,18, 233,1],0,100,flip)
    a.shape(0x053454,[84,0, 115,14, 142,12, 166,0],0,100,flip)
    a.shape(0x19ceef,[106,0, 122,10, 143,8, 157,0],0,100,flip)
    a.shape(0x52faff,[13,3, 13,18, 26,19, 34,3],0,100,flip)
    a.shape(0xffffff,[13,4, 13,15, 22,15, 22,4],0,100,flip)
  }
  a.shape(0xd7ffff,[117,96, 126,91, 146,94, 139,98])
  a.shape(0xffffff,[172,100, 220,95, 237,100])
  return a.texture()
}

// The same falloff serves as a round glow, a stretched engine jet or a spark.
export function flare(ring:bool=false):Texture {
  const a=new Canvas(128,128)
  for(let y=0;y<128;y++)for(let x=0;x<128;x++) {
    const dx=f32(x)-63.5,dy=f32(y)-63.5
    const d=Mathf.sqrt(dx*dx+dy*dy)/64
    const t=ring?sat(1-Mathf.abs(d-.86)*8):sat(1-d)
    a.pixel(x,y,0xffffff,byte(255*t*t*t))
  }
  return a.texture()
}

// Cut the letters from one plate, then shear and shade the whole mark.
export function title():Texture {
  const plate=new Canvas(860,100), a=new Canvas(900,120)
  const ink:u32=0xffffff
  plate.shape(ink,[0,0, 78,0, 101,22, 101,77, 78,100, 0,100])
  plate.shape(0,[29,24, 63,24, 72,33, 72,67, 63,76, 29,76])
  plate.shape(ink,[111,0, 194,0, 211,17, 211,53, 195,69, 219,100, 183,100, 162,71, 140,71, 140,100, 111,100])
  plate.shape(0,[140,24, 177,24, 182,29, 182,43, 177,48, 140,48])
  plate.shape(ink,[225,0, 255,0, 255,100, 225,100])
  plate.shape(ink,[266,0, 353,0, 353,25, 295,25, 295,43, 342,43, 342,67, 295,67, 295,100, 266,100])
  const tee:i32[]=[0,0, 96,0, 96,25, 63,25, 63,100, 33,100, 33,25, 0,25]
  plate.shape(ink,tee,360)
  plate.shape(ink,[487,0, 569,0, 585,16, 585,40, 574,50, 587,60, 587,83, 570,100, 487,100])
  plate.shape(0,[515,23, 554,23, 558,27, 558,37, 554,41, 515,41])
  plate.shape(0,[515,59, 554,59, 558,63, 558,73, 554,77, 515,77])
  plate.shape(ink,[598,0, 685,0, 685,24, 627,24, 627,39, 677,39, 677,61, 627,61, 627,76, 685,76, 685,100, 598,100])
  plate.shape(ink,[696,0, 725,0, 725,75, 780,75, 780,100, 696,100])
  plate.shape(ink,tee,760)
  for(let y=0;y<100;y++) {
    const t=f32(y)/100
    const ice=rgba(mix(0xffffff,0xa2dcff,t*t)),fire=rgba(mix(0xffdb70,0xff4826,t))
    for(let x=0;x<860;x++) {
      if(!(plate.pixels[x+860*y]&255))continue
      const px=x+31-y/4
      a.pixels[px-2+(y+14)*a.w]=x<480?rgba(0x254288):rgba(0xa01f36)
      a.pixels[px+(y+6)*a.w]=x<480?ice:fire
    }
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
  const a=new Canvas(s.length*32,36)
  for(let i=0;i<s.length;i++) {
    const id=alphabet.indexOf(s.charAt(i))
    if(id<0) continue
    const p=strokes[id]
    for(let j=2;j<p.length;j+=2) {
      if(p[j-2]<0||p[j]<0) continue
      const x=2*p[j-2]+6+i*32,y=2*p[j-1]+4
      const dx=2*(p[j]-p[j-2]),dy=2*(p[j+1]-p[j-1])
      const steps=max(abs(dx),abs(dy))
      for(let k=0;k<=steps;k++) {
        const cx=x+dx*k/steps,cy=y+dy*k/steps
        for(let v=-2;v<=2;v++) {
          const center=cx+(cy+v)*a.w
          a.pixels.fill(0xffffffff,center-2,center+3)
        }
      }
    }
  }
  return a.texture()
}

export function block():Texture {
  const a=new Canvas(1,1)
  a.pixel(0,0,0xffffff)
  return a.texture()
}
