// Moonfall's sketchbook. All pixels are painted once, in the guest.
// The GPU only sees a handful of little RGBA textures and one shared quad.
import { Texture } from "electrobun/thunder"

class Canvas {
  ink: Uint32Array
  seed: u32 = 4129

  constructor(public w: i32, public h: i32) {
    this.ink = new Uint32Array(w * h)
  }

  done(): Texture {
    return new Texture(this.w, this.h, Uint8Array.wrap(this.ink.buffer))
  }

  rand(n: i32): i32 {
    this.seed = 1664525 * this.seed + 1013904223
    return i32(this.seed >> 8) % n
  }

  dot(x: i32, y: i32, color: u32, alpha: u32 = 255): void {
    if (u32(x) < u32(this.w) && u32(y) < u32(this.h))
      unchecked(this.ink[x + y*this.w] = rgba(color, alpha))
  }

  rect(x: i32, y: i32, w: i32, h: i32, color: u32, alpha: u32 = 255): void {
    const end = min(this.w, x+w)
    const c = rgba(color, alpha)
    for (let j = max(0,y); j < min(this.h,y+h); j++) {
      for (let i = max(0,x); i < end; i++) unchecked(this.ink[j*this.w+i] = c)
    }
  }

  line(x: i32, y: i32, u: i32, v: i32, color: u32): void {
    const n = max(1, max(abs(u-x), abs(v-y)))
    for (let i = 0; i <= n; i++) this.dot(x + (u-x)*i/n, y + (v-y)*i/n, color)
  }

  oval(x: i32, y: i32, w: i32, h: i32, color: u32): void {
    for (let i = -h; i <= h; i++) {
      const d = i32(Mathf.sqrt(1 - f32(i*i)/f32(h*h+1)) * f32(w))
      this.rect(x-d, y+i, d*2+1, 1, color)
    }
  }
}

// WebAssembly is little endian.
@inline function rgba(rgb: u32, alpha: u32): u32 {
  return (alpha << 24) | ((rgb & 255) << 16) | (rgb & 0xff00) | (rgb >> 16)
}

function mix(a: u32, b: u32, t: f32): u32 {
  const k = u32(Mathf.min(1, Mathf.max(0,t))*256)
  const m = (a & 0xff00ff)*(256-k) + (b & 0xff00ff)*k
  const n = (a & 0x00ff00)*(256-k) + (b & 0x00ff00)*k
  return ((m >> 8) & 0xff00ff) | ((n >> 8) & 0x00ff00)
}

@inline function hash(x: i32, y: i32): f32 {
  let s = u32(x)*0xb5297a4d + u32(y)*0x68e31da4
  s = (s ^ (s >> 11)) * 0x1b56c4e9
  return f32(s >> 16)/65536
}

// Smooth noise, reused for cloud bands, oceans and ridgelines.
function noise(x: f32, y: f32): f32 {
  const i = i32(Mathf.floor(x)), j = i32(Mathf.floor(y))
  let u = x-f32(i), v = y-f32(j)
  u *= u*(3-2*u)
  v *= v*(3-2*v)
  const a = hash(i,j)*(1-u) + hash(i+1,j)*u
  const b = hash(i,j+1)*(1-u) + hash(i+1,j+1)*u
  return a*(1-v)+b*v
}

export function glow(): Texture {
  const a = new Canvas(65,65)
  for (let j=-32; j<=32; j++) for (let i=-32; i<=32; i++) {
    const t = Mathf.max(0,1-Mathf.sqrt(f32(i*i+j*j))/32)
    a.dot(32+i,32+j,0xffffff,u32(t*t*255))
  }
  return a.done()
}

export function star(): Texture {
  const a = new Canvas(9,9)
  a.rect(1,4,7,1,0xffffff,90)
  a.rect(4,0,1,9,0xffffff,90)
  a.rect(3,3,3,3,0xffffff,150)
  a.rect(3,4,3,1,0xffffff)
  a.rect(4,3,1,3,0xffffff)
  return a.done()
}

export function sky(): Texture {
  const a = new Canvas(576,208)
  for (let y=0; y<a.h; y++) {
    const t = f32(y)/208
    const c = mix(0x030713,0x163369,t*t)
    a.rect(0,y,a.w,1,mix(c,0x587ec1,t*t*t*t*t*t))
  }
  for (let i=0; i<910; i++) {
    const x = a.rand(a.w), y = a.rand(192)
    const c = i%7 == 0 ? 0xffceae : i%3 == 0 ? 0xbadffc : 0x6e99df
    a.dot(x,y,c,u32(36+a.rand(203)))
    if (i%41 == 0) {
      a.rect(x-1,y,3,1,c,92)
      a.rect(x,y-1,1,3,c,92)
      a.dot(x,y,0xf6feff)
    }
  }
  return a.done()
}

// A diagonal band of fine star dust. Two independent scales of noise
// give it large dark lanes and smaller wisps of starlight.
export function nebula(): Texture {
  const a = new Canvas(264,112)
  for (let y=0; y<a.h; y++) for (let x=0; x<a.w; x++) {
    const d = Mathf.abs(f32(y)+f32(x)*.51-124)
    if (d>47 || y<5) continue
    const u=f32(x)*.037, v=f32(y)*.066
    const t=noise(u,v)*.63 + noise(u*3,v*3)*.37
    const fade=Mathf.min(1-d/47,f32(y-5)/37)
    const c=mix(0x463d9d,0x5b98e6,t)
    a.dot(x,y,c,u32(t*t*fade*115))
  }
  return a.done()
}

// Orthographic projection. Wrap a warped noise field over the visible
// hemisphere, then apply the day/night boundary and thin atmosphere.
export function earth(): Texture {
  const a = new Canvas(113,113)
  for (let j=-56; j<=56; j++) for (let i=-56; i<=56; i++) {
    const x=f32(i)/51, y=f32(j)/51
    const r=Mathf.sqrt(x*x+y*y)
    const sun=x*.72 - y*.63
    if (r>1) {
      const haze = Mathf.max(0,1-(r-1)*10)
      a.dot(i+56,j+56,0x569eff,u32(haze*haze*(90+70*sun)))
      continue
    }
    const z=Mathf.sqrt(1-r*r)
    const u=x*4+z*1.4, v=y*4-z*.6
    const warp=noise(u*1.3,v*1.3)
    const rock=noise(u*.89+warp*.65,v+4)*.73 + noise(u*3,v*3)*.21 + hash(i,j)*.06
    const swirl=v+warp*.64+noise(2*u,2*v)*.44
    const clouds=noise(u*1.4,swirl*3)*.62 + noise(u*4,swirl*8)*.28+hash(j,i)*.1
    let c=mix(0x1246a3,0x35c7eb,(rock-.22)*3)
    if (rock>.54) c=mix(0x4f9083,0xe0c394,(rock-.54)*3)
    c=mix(c,0xfafffe,Mathf.max((clouds-.46)*4,(Mathf.abs(y)-.80)*8))
    const light=Mathf.min(1,(sun+z*.23+.22)*1.45)
    c=mix(0x091435,c,light)
    c=mix(c,0x3689ff,(1-z)*(1-z)*.85)
    c=mix(c,0xdefcff,(.29-z)*(3+sun*3))
    if (sun+z*.23<-.1 && rock>.59 && rock<.66 && clouds<.52)
      c=mix(c,0xffb456,hash(i+j,i)*.62)
    a.dot(i+56,j+56,c)
  }
  return a.done()
}

// Cut the crags from successive silhouettes. A sunward ridge casts a
// long shadow, so the colour depends on more than the local slope.
function ridge(a: Canvas, level: i32, height: i32, palette: u32[], seed: i32): void {
  const profile = new Int32Array(a.w+64)
  for (let i=0; i<profile.length; i++) {
    const x=f32(i+seed*131)
    const v=noise(x*.016,3)*.74 + noise(x*.043,1)*.19 + hash(i,seed)*.07
    profile[i]=level-i32(v*f32(height))
  }
  for (let x=0; x<a.w; x++) {
    const k=x+31
    const crest=profile[k]
    const foothill=level+3-crest
    const slope=profile[k+6]-profile[k-6]
    for (let j=0; j<foothill; j++) {
      const i=k-j/3+(a.rand(5)==0 ? 1 : 0)
      const rim=profile[i+2]-profile[i-3]
      const lit=profile[i+13]+8>profile[i]
      const tone=lit ? rim+slope/2+a.rand(5)-3 : -7
      let shade=tone>6 ? 4 : tone>3 ? 3 : tone>0 ? 2 : tone>-3 ? 1 : 0
      if (j>foothill*2/3) shade=max(0,shade-1)
      if (j==0 && lit) shade=4
      a.dot(x,crest+j,palette[shade])
    }
  }
}

function crater(a: Canvas, x: i32, y: i32, w: i32, h: i32, dark: u32, light: u32): void {
  const mid=mix(dark,light,.35)
  a.oval(x+2,y+1,w+3,h+1,mid)
  a.oval(x,y,w+2,h,light)
  a.oval(x-1,y-1,w+1,h,dark)
  a.oval(x-w/4,y,max(1,w*3/4),max(1,h-1),mid)
  a.rect(x-w,y,max(1,w/4),1,light)
  a.rect(x+w+1,y+1,w/3,1,light)
}

function rock(a: Canvas, x: i32, y: i32, size: i32): void {
  const h = max(1, size*3/5)
  a.oval(x-size,y,size*2,max(1,h/4),0x111830)
  for (let i=0; i<h; i++) {
    const edge=size/2+i/2
    a.rect(x-edge,y-h+i,2*edge,1,0x192647)
    a.rect(x+edge/4-i/3,y-h+i,edge*3/4+i/3,1,i==0 ? 0xd5e8ff : 0x657ca8)
    if (a.rand(3)==0) a.dot(x+edge-1,y-h+i,0xabbfde)
  }
}

export const TERRAIN_W = 640
export function landscape(): Texture {
  const a = new Canvas(TERRAIN_W,151)
  ridge(a,53,52,[0x3c5585,0x536da9,0x6f90c7,0x8daee1,0xbed8ff],3)
  ridge(a,65,35,[0x1b2b50,0x283d6d,0x4c6499,0x728ec0,0xbacdf0],1)

  // Low sunlight skims a bluish plain. Craters grow towards the camera.
  for (let j=62; j<a.h; j++) {
    const t=f32(j-62)/88
    const c=mix(0x899fcb,0x202d4d,Mathf.sqrt(t))
    a.rect(0,j,a.w,1,c)
    for (let i=0; i<124; i++) {
      const w=1+a.rand(2+i32(t*6))
      const shade=a.rand(4)==1 ? 0xf3f2ff : 0x0c1938
      a.rect(a.rand(a.w),j,w,1,mix(c,shade,f32(a.rand(38))*.01))
    }
  }
  for (let i=0; i<24; i++) {
    const y=64+a.rand(14)
    crater(a,a.rand(a.w),y,3+a.rand(11),1,0x394f7b,0xadc0e2)
  }
  for (let i=0; i<17; i++) {
    const y=90+a.rand(55)
    crater(a,a.rand(a.w),y,6+a.rand(26),1+(y-89)/12,0x152444,0x6c84b3)
  }
  crater(a,95,103,49,8,0x131e3b,0x94a9d4)
  crater(a,496,128,65,12,0x131e3b,0x718bbf)
  for (let i=0; i<97; i++) {
    const x=a.rand(a.w), y=69+a.rand(72)
    if (y<77 || y>91) rock(a,x,y,1+a.rand(2+(y-69)/9))
  }
  for (let i=0; i<35; i++) rock(a,a.rand(a.w),140+a.rand(13),3+a.rand(21))
  return a.done()
}

// A little communications station with a tilted parabolic dish.
export function station(): Texture {
  const a = new Canvas(87,44)
  const dark:u32=0x152445, steel:u32=0x546997, lit:u32=0xbbd3ee
  a.oval(35,42,49,2,dark)
  for (let i=0; i<3; i++) {
    const x=24+i*14, y=i==1?33:35
    a.oval(x,y,8,7,lit)
    a.rect(x-8,y,17,7,lit)
    a.oval(x-2,y,7,7,steel)
    a.rect(x-9,y,14,7,steel)
    a.rect(x-8,y,15,2,dark)
    a.rect(x+2,y,4,1,0xffd57d)
    a.rect(x-2,y,2,1,0xd3f5ff)
    a.rect(x-1,y+3,1,5,dark)
    a.rect(x+7,y+1,2,6,dark)
  }
  a.rect(17,40,51,2,dark)
  a.rect(31,18,1,11,lit)
  a.rect(32,24,1,5,dark)
  a.dot(31,17,0xff6140)
  a.rect(44,19,1,8,steel)
  a.rect(42,22,6,1,lit)
  a.rect(70,17,2,24,dark)
  for (let i=0; i<3; i++) {
    const y=20+i*7
    a.line(70,y,63,y+7,dark)
    a.line(72,y,79,y+7,lit)
    a.rect(64,y+7,15,1,steel)
  }
  a.line(69,20,64,41,dark)
  a.line(72,20,78,41,lit)
  for (let i=-13; i<=13; i++) {
    const y=14+i*4/7 - i*i/35
    a.rect(69+i,y,1,5-i*i/49,i>0?lit:steel)
    a.dot(69+i,y,0xebf4ff)
    a.dot(69+i,y+5-i*i/49,dark)
  }
  a.line(63,3,69,14,lit)
  a.line(63,3,57,5,lit)
  a.rect(62,2,3,2,0xff9142)
  return a.done()
}

export function deck(): Texture {
  const a = new Canvas(88,13)
  a.rect(0,2,88,8,0x0c1526)
  a.rect(0,3,88,2,0x647393)
  a.rect(2,5,84,1,0x34435e)
  a.rect(0,0,88,3,0x1fcba7)
  a.rect(0,0,88,1,0xc5ffef)
  for (let i=0; i<14; i++) {
    const x=5+i*6
    a.line(x,6,x-3,9,0xd89039)
    a.line(x+1,6,x-2,9,0xffc462)
    if (i%3==0) a.rect(x-1,10,8,3,0x152239)
  }
  a.rect(34,3,20,7,0x132341)
  a.rect(36,5,16,2,0x45ffca)
  return a.done()
}

// The contact points are 16 pixels to either side of the nozzle.
// Dark outlines keep the pale cabin legible against bright ridges.
export function lander(): Texture {
  const a=new Canvas(45,43)
  const ink:u32=0x080d20, steel:u32=0x7586a9, pearl:u32=0xf3f7ff
  const honey:u32=0xffbd38, copper:u32=0xb45a18, gold:u32=0xffe490
  a.rect(14,4,1,10,steel)
  a.rect(13,3,3,2,0xfe6439)
  a.rect(27,5,2,7,pearl)
  a.line(25,6,32,2,steel)
  a.line(25,7,32,3,pearl)
  a.line(28,5,26,1,pearl)
  a.dot(26,1,honey)
  // Nozzle and braced struts.
  for (let j=0; j<7; j++) {
    const k=3+j/2
    a.rect(22-k,29+j,2*k+1,1,ink)
    a.rect(22+k-3,29+j,2,1,steel)
  }
  a.rect(16,35,13,1,pearl)
  for (let side=-1; side<=1; side+=2) {
    const foot=22+side*16, hip=22+side*10
    a.rect(foot-4,40,9,3,ink)
    a.rect(foot-3,40,7,1,honey)
    a.rect(foot-4,41,9,1,copper)
    for (let i=-1; i<=1; i++) {
      a.line(hip+i,25,foot+i,40,i==0 ? pearl : ink)
      a.line(hip+i-side*2,29,foot+i,37,i==1 ? honey : ink)
    }
    a.rect(foot-1,36,3,2,gold)
    a.rect(foot-1,23,3,5,steel)
    a.rect(foot-1,23,3,1,pearl)
    a.rect(hip-3,14,7,10,ink)
    a.rect(hip-2,15,5,8,steel)
    a.rect(hip+1,15,2,6,pearl)
    a.rect(hip-2,17,5,2,0xf16736)
  }
  // Pressurised cabin, two faceted blue windshields and hatch.
  for (let j=0; j<15; j++) {
    const half=11-max(0,6-j)
    a.rect(22-half,8+j,2*half+1,1,ink)
    if (j>0) {
      a.rect(23-half,8+j,2*half-1,1,steel)
      a.rect(27-half,8+j,2*half-6,1,pearl)
      a.dot(21+half,8+j,0xc3dbfa)
    }
  }
  a.rect(17,9,10,1,0xffffff)
  a.rect(20,12,5,10,0xbecee5)
  a.rect(21,13,3,8,pearl)
  for (let j=0; j<6; j++) {
    const w=min(6,j+3)
    for (let side=-1; side<=1; side+=2) {
      const x=side<0?20-w:25
      a.rect(x,13+j,w,1,ink)
      if (j>0 && j<5) a.rect(x+1,13+j,w-2,1,j==1?0x88f8ff:j==2?0x179aca:0x123775)
    }
  }
  a.rect(21,18,3,2,0xe85324)
  a.rect(14,21,17,1,steel)
  // Foil catches the light in patches.
  a.rect(8,22,29,9,ink)
  for (let j=0; j<7; j++) for (let i=0; i<27; i++) {
    const n=a.rand(7)+i/8
    a.dot(i+9,j+23,n<3?copper:n<7?honey:gold)
  }
  for (let i=0; i<4; i++) a.rect(10+i*8,23,1,7,0x7d421a)
  a.rect(9,23,27,1,gold)
  a.rect(10,29,25,1,copper)
  a.rect(19,23,7,7,ink)
  a.rect(20,24,5,5,0x50627e)
  a.rect(21,25,3,2,pearl)
  a.rect(29,26,4,1,0xfff5d1)
  return a.done()
}

export function flame(): Texture {
  const a = new Canvas(17,29)
  for (let i=0; i<17; i++) {
    const h = 28-abs(i-8)*3+a.rand(4)
    a.rect(i,0,1,h,0xff5717,172)
    if (h>9) a.rect(i,0,1,h-6,0xffac22)
    if (h>12) a.rect(i,0,1,h-10,0xffee76)
    if (h>19) a.rect(i,0,1,h-16,0xfffce1)
  }
  return a.done()
}

// Seven rows of five bits per character. The instrument panel uses the
// same type for tiny stencils and large, high-contrast flight readings.
export const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ.-+%/<>^!:"
const letters = [
  "0e11131519110e","040c040404040e","0e11010204081f","1e01010e01011e","02060a121f0202",
  "1f10101e01011e","0e10101e11110e","1f010204080808","0e11110e11110e","0e11110f01010e",
  "0e11111f111111","1e11111e11111e","0f10101010100f","1e11111111111e","1f10101e10101f",
  "1f10101e101010","0f10101711110e","1111111f111111","0e04040404040e","0101010111110e",
  "11121418141211","1010101010101f","111b1515111111","11191515131111","0e11111111110e",
  "1e11111e101010","0e11111115120d","1e11111e141211","0f10100e01011e","1f040404040404",
  "1111111111110e","111111110a0a04","11111115151b11","11110a040a1111","11110a04040404",
  "1f01020408101f","00000000000c0c","0000000e000000","0004041f040400","19190204081313",
  "01010204081010","02040810080402","08040201020408","040e1504040404","04040404040004","00040000000400"
]

export function glyph(index: i32): Texture {
  const a=new Canvas(5,7)
  const stamp=letters[index], digits="0123456789abcdef"
  for (let y=0; y<7; y++) {
    const bits=digits.indexOf(stamp.charAt(y*2))*16 + digits.indexOf(stamp.charAt(y*2+1))
    for (let x=0; x<5; x++) if ((bits & (16 >> x)) != 0) a.dot(x,y,0xffffff)
  }
  return a.done()
}

// A custom flight patch. The two round windows share the orange orbital arc.
export function logo(): Texture {
  const a=new Canvas(102,19)
  const rows = [
    "110000011 011111110 011111110 111000011 111111111 001111100 110000000 110000000",
    "111000111 111111111 111111111 111100011 111111111 011111110 110000000 110000000",
    "111101111 110000011 110000011 111110011 110000000 111000111 110000000 110000000",
    "110111011 110000011 110000011 110111011 111111110 110000011 110000000 110000000",
    "110010011 110000011 110000011 110011111 111111110 111111111 110000000 110000000",
    "110000011 110000011 110000011 110001111 110000000 111111111 110000000 110000000",
    "110000011 111111111 111111111 110000111 110000000 110000011 111111111 111111111",
    "110000011 011111110 011111110 110000011 110000000 110000011 111111111 111111111"
  ]
  for (let y=0; y<rows.length; y++) for (let x=0; x<rows[y].length; x++) {
    if (rows[y].charAt(x)=="1") a.dot(x+x/10+(7-y)/3,5+y,0xf1f6ff)
  }
  a.line(8,17,35,1,0xff8440)
  a.line(11,16,31,4,0xffbb69)
  a.rect(34,1,2,2,0xffffd1)
  return a.done()
}
