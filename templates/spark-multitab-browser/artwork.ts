// Evening coast. The panorama is drawn once into small RGBA textures, then
// animated by moving those layers. All artwork coordinates are in art pixels.
import { IndexedGeometry, RenderPass, Texture } from "electrobun/thunder"

const W = 640, H = 320, SEA = 194
const SUN = 394, RADIUS = 41
const DUSK = 0x211939, NIGHT = 0x13122e

// Keep texture generation repeatable and independent of the browser's random tab.
let seed:u32 = 701
function pick(n:i32):i32 {
  seed = seed * 1664525 + 1013904223
  return i32(seed >> 8) % n
}

function mix(a:u32, b:u32, t:i32):u32 {
  const k = min(256,max(0,t))
  const rb = (((a & 0xff00ff) * (256-k) + (b & 0xff00ff) * k) >> 8) & 0xff00ff
  const g = (((a & 0xff00) * (256-k) + (b & 0xff00) * k) >> 8) & 0xff00
  return rb | g
}

function rgba(color:u32, alpha:i32):u32 {
  return (color >> 16) | (color & 0xff00) | ((color & 255) << 16) | (u32(alpha) << 24)
}

class Canvas {
  pixels:Uint32Array
  constructor(public w:i32, public h:i32) {
    this.pixels = new Uint32Array(w*h)
  }
  bake():Texture { return new Texture(this.w,this.h,Uint8Array.wrap(this.pixels.buffer)) }

  dot(x:i32,y:i32,color:u32,alpha:i32=255):void {
    if (u32(x)<u32(this.w) && u32(y)<u32(this.h)) this.pixels[y*this.w+x] = rgba(color,alpha)
  }
  stripe(x:i32,y:i32,w:i32,color:u32,alpha:i32=255):void {
    if (u32(y)>=u32(this.h)) return
    const row=y*this.w, end=row+min(this.w,x+w), ink=rgba(color,alpha)
    const pixels=this.pixels
    for(let i=row+max(0,x);i<end;i++) unchecked(pixels[i]=ink)
  }
  rect(x:i32,y:i32,w:i32,h:i32,color:u32,alpha:i32=255):void {
    const pixels=this.pixels, step=this.w
    const left=max(0,x), right=min(this.w,x+w)
    const ink=rgba(color,alpha), end=min(this.h,y+h)*step
    if(left>=right) return
    if(right-left==1) {
      for(let i=max(0,y)*step+left;i<end;i+=step) unchecked(pixels[i]=ink)
    } else {
      for(let row=max(0,y)*step;row<end;row+=step) {
        const last=row+right
        for(let i=row+left;i<last;i++) unchecked(pixels[i]=ink)
      }
    }
  }
  oval(x:i32,y:i32,rx:i32,ry:i32,color:u32,alpha:i32=255):void {
    for(let i=-ry;i<=ry;i++) {
      const k=i32(f32(rx)*Mathf.sqrt(1-f32(i*i)/f32(ry*ry+ry))+.35)
      this.stripe(x-k,y+i,k*2+1,color,alpha)
    }
  }

  // A tapered brush for branches, blades of grass and the edges of rocks.
  stroke(x:i32,y:i32,ex:i32,ey:i32,start:i32,end:i32,color:u32):void {
    const n=max(1,max(abs(ex-x),abs(ey-y)))
    const steep=abs(ey-y)>=abs(ex-x)
    if (start>0) this.oval(x,y,start,start,color)
    for(let i=0;i<=n;i++) {
      const r=(start*(n-i)+end*i)/n
      const cx=x+(ex-x)*i/n, cy=y+(ey-y)*i/n
      if(r<1) this.dot(cx,cy,color)
      else if (steep) this.stripe(cx-r,cy,2*r+1,color)
      else this.rect(cx,cy-r,1,2*r+1,color)
    }
  }
  path(points:i32[],color:u32):void {
    for(let i=3;i<points.length;i+=3) {
      this.stroke(points[i-3],points[i-2],points[i],points[i+1],points[i-1],points[i+2],color)
    }
  }
}

function gradient(stops:i32[],colors:u32[]):Texture {
  const a = new Canvas(1,stops[stops.length-1])
  for(let i=1;i<stops.length;i++) {
    const y0=stops[i-1], y1=stops[i]
    for(let y=y0;y<y1;y++) a.dot(0,y,mix(colors[i-1],colors[i],256*(y-y0)/(y1-y0)))
  }
  return a.bake()
}

function glow():Texture {
  const a=new Canvas(129,129)
  const pixels=a.pixels
  for(let y=-64;y<=64;y++) {
    for(let x=-64;x<=64;x++) {
      const v=4096-x*x-y*y
      if(v>0) unchecked(pixels[(y+64)*129+x+64]=0xffffff|(min(255,v*v>>16)<<24))
    }
  }
  return a.bake()
}

function disk():Texture {
  const a = new Canvas(RADIUS*2+1,RADIUS*2+1)
  for(let y=-RADIUS;y<=RADIUS;y++) {
    const d=i32(Mathf.sqrt(f32(RADIUS*RADIUS-y*y))+.45)
    const c=mix(0xfffef0,0xffed95,(RADIUS+y)*3)
    a.stripe(RADIUS-d,RADIUS+y,d*2+1,c)
  }
  return a.bake()
}

function stars():Texture {
  const a = new Canvas(W,92)
  for(let i=0;i<165;i++) {
    const x=pick(W), y=pick(77)
    a.dot(x,y,0xfff6cd,50+pick(174)-y/2)
  }
  for(let i=0;i<6;i++) {
    const x=118+i*86+pick(22), y=10+pick(34)
    a.rect(x,y-2,1,5,0xfffce3,122)
    a.stripe(x-1,y,3,0xfff5e6,142)
    a.dot(x,y,0xffffff)
  }
  return a.bake()
}

// Shape each cloud bank by its crests (center, half-width, height). Offset
// profiles put the last light along the edges facing the sun.
function bank(a:Canvas,y:i32,crests:i32[],shadow:u32,mid:u32,lit:u32,edge:u32):void {
  const peaks=new Int16Array(W)
  const dir=crests[0]>SUN?1:-1
  let left=W, right=0
  for(let k=0;k<crests.length;k+=3) {
    const cx=crests[k], r=crests[k+1], h=crests[k+2]
    left=min(left,max(0,cx-r))
    right=max(right,min(W-1,cx+r))
    for(let x=max(0,cx-r);x<=min(W-1,cx+r);x++) {
      const b=Mathf.sqrt(f32(r*r-(x-cx)*(x-cx)))
      const height=h-r+i32(b+.5)
      if(height>peaks[x]) peaks[x]=i16(height)
    }
  }
  for(let x=left;x<=right;x++) {
    const h=i32(peaks[x])
    if(h<=0) continue
    const h1=max(0,min(h-1,i32(peaks[max(0,min(W-1,x-dir*3))])))
    const h2=max(0,min(h1-2,i32(peaks[max(0,min(W-1,x-dir*6))])-2))
    const bottom=y+pick(2)
    a.rect(x,y-h,1,h+1,edge)
    a.rect(x,y-h1,1,h1,lit)
    a.rect(x,y-h2,1,h2-3,mid)
    const low=y-2-h/5+pick(2)
    a.rect(x,y-h2+2,1,low-y+h2-2,shadow)
    if(pick(4)==0) a.stripe(x,bottom,1+pick(6),lit)
  }
  for(let k=0;k<12;k++) {
    const w=right-left
    const x=left+pick(w+1)-w/6
    a.stripe(x,y+pick(4),w/8+pick(8),k%3==0?edge:lit)
  }
}

function clouds():Texture {
  const a = new Canvas(W,SEA)
  // A few high, windswept cirrus trails stretch away from the sunset.
  for(let i=0;i<24;i++) {
    const x=pick(700)-56,y=24+pick(83)
    const w=14+pick(94), angle=(x-SUN)/30
    const c=mix(0xd274bc,0xff8579,y*2)
    for(let k=0;k<w;k++) {
      const h=1+k*(w-k)*10/(w*w)
      a.rect(x+k,y-k*angle/w,1,h,c,49+k*47/w)
    }
  }
  bank(a,78,[510,8,3,518,10,6,530,12,10,537,7,11,551,11,21,566,20,35,
    582,14,39,601,23,54,617,34,58,641,21,48],0x593e87,0x854485,0xe25980,0xff947c)
  bank(a,64,[572,11,5,584,13,11,601,11,17,616,24,32,640,15,30],
    0x42336e,0x70418a,0xb34f86,0xec6b89)
  bank(a,90,[565,7,3,576,9,5,594,15,10,606,9,13,627,24,31,646,15,33],
    0x763c75,0x884177,0xf15f78,0xff9382)
  bank(a,90,[463,7,3,476,12,8,481,9,8,494,8,4],0xc65780,0xd95074,0xf8726c,0xffad72)

  bank(a,118,[493,9,3,501,8,5,516,13,12,530,11,15,544,8,13,553,10,10,577,17,19,
    590,13,18,603,10,13,629,23,27,646,17,28],0xbd4874,0xd15271,0xfd7269,0xffb670)
  bank(a,112,[587,12,7,604,16,14,615,14,15,632,17,20,651,22,30],
    0x913969,0xbe4567,0xea5a62,0xff966d)

  bank(a,102,[44,61,51,107,36,27,132,16,19,150,17,15,165,10,17,176,11,11,194,22,12,
    217,12,5],0xa94279,0xd74a77,0xee616c,0xffb170)
  bank(a,119,[61,20,37,118,41,26,155,23,24,178,16,20,198,28,13,230,12,10,250,18,13,
    269,9,7,285,9,4],0xc6446e,0xe05070,0xff6f5d,0xffae61)
  bank(a,126,[59,49,41,116,41,20,157,23,19,174,16,13,198,19,11,217,11,6],
    0xa33764,0xc74661,0xfb5a5c,0xff8868)
  for(let i=0;i<39;i++) {
    const y=85+pick(78), x=pick(675)-53
    if(abs(x-SUN)<85 && y<140) continue
    const w=7+pick(65)
    const c=mix(0xfa6682,0xffc16b,(y-95)*3)
    a.stripe(x,y,w,c,184)
    a.stripe(x+pick(w/2),y-1,w/2,c,149)
    if(pick(2)==0) a.stripe(x+pick(w/2),y+1,w/2,0xffdc85,167)
  }
  a.stripe(344,155,31,0xffb961,152)
  a.stripe(381,161,67,0xffa962,151)
  a.stripe(399,162,44,0xffb173,120)
  a.stripe(339,170,83,0xffae63,177)
  return a.bake()
}

// Piecewise profiles give each range its own silhouette. A little local
// roughness breaks up the facets, strongest on the two closest headlands.
function ridge(a:Canvas, line:i32[], base:i32, shade:u32, haze:u32, light:u32, pines:i32=0):void {
  const tones=new Uint32Array(161)
  const brush=a.pixels
  for(let i=0;i<=160;i++) tones[i]=rgba(mix(haze,shade,min(i*6,256)),255)
  let grain=0
  for(let i=2;i<line.length;i+=2) {
    const ax=line[i-2], ay=line[i-1], bx=line[i], by=line[i+1]
    const sunward=(ax<SUN)==(by>ay)
    for(let x=ax;x<bx;x++) {
      grain=(grain*2+pick(7)-3)/3
      const y=ay+(by-ay)*(x-ax)/(bx-ax)+grain+pick(2)
      const height=base-y
      if(height<0 || height>160 || y<0 || base>=a.h || x<0 || x>=a.w) continue
      const c=mix(shade,haze,256-min(256,height*5))
      const step=a.w
      let index=base*step+x
      for(let i=0;i<=height;i++) {
        unchecked(brush[index]=tones[i])
        index-=step
      }
      if(sunward && height>2) {
        const width=height*(bx-x)/(bx-ax)/3
        a.rect(x,y,1,min(height,1+width+pick(2)),mix(c,light,48))
      }
      if(pines>0 && height>6 && pick(4)==0) {
        const h=3+pick(pines)
        a.rect(x,y-h,1,h+4,c)
        for(let k=2;k<h;k++) {
          const w=(k+k%3)/5
          a.stripe(x-w,y-h+k,1+2*w,c)
        }
      }
    }
  }
}

function coast():Texture {
  const a=new Canvas(W,239)
  ridge(a,[0,137,105,133,158,149,202,153,242,139,253,145,264,142,288,158,311,163,325,159,
    346,172,375,184,390,187,423,183,438,175,449,177,488,154,510,161,543,139,585,145,640,122],
    SEA,0xbe597e,0xff9b68,0xffcc85)
  ridge(a,[0,120,61,128,80,125,140,158,185,167,198,165,216,173,247,164,253,166,269,155,
    279,162,292,162,307,176,325,178,355,187,367,194,419,195,441,181,455,184,476,169,
    508,164,544,153,579,165,635,140,640,141], SEA,0x794573,0xe37773,0xff786c)
  ridge(a,[0,106,76,124,130,155,158,153,176,171,208,176,223,171,245,180,259,177,282,181,309,192,
    338,196],SEA+1,0x493468,0xb45779,0xec6a74,4)
  ridge(a,[444,195,462,187,481,186,501,177,518,180,525,175,569,169,591,151,607,159,640,128],
    SEA+1,0x48316a,0xad4c76,0xed6677,4)

  // Darker islands sit in front of the distant ranges. The water repeats their
  // colors in broken horizontal strips, even through the narrow strait.
  ridge(a,[0,133,111,147,147,179,166,177,185,186,198,184,220,193,234,194,251,206],
    204,0x2e2459,0x532958,0xce5270,11)
  ridge(a,[468,202,481,197,491,197,499,190,510,187,517,178,520,168,532,167,537,162,
    551,163,555,168,567,168,581,182,604,186,622,196,638,202],
    200,0x36265d,0x602c54,0xd45663,7)
  ridge(a,[583,209,595,204,604,202,614,188,625,185,640,166],209,0x261c4d,0x452553,0xaa4060,13)
  for(let row=0;row<26;row++) {
    for(let x=0;x<W;x+=5) {
      const shore=x<255?204:x>606?209:200
      const p=a.pixels[(shore-row)*W+x]
      if((p>>24)==0 || pick(3)==0) continue
      const c=((p & 255)<<16)|(p & 0xff00)|((p>>16)&255)
      a.stripe(x+pick(12)-6,shore+row+1,6+pick(11),c,136-row*5)
    }
  }

  // A tiny inhabited point of light on the eastern bluff.
  const x=542
  for(let y=135;y<165;y++) {
    const r=2+(y-135)/11
    a.stripe(x-r,y,r*2+1,0x462448)
    a.stripe(x-r,y,r,0xffaa6e)
    a.dot(x-r,y,0xffdd87)
  }
  a.rect(x-3,129,7,6,0x301f46)
  a.rect(x-2,130,4,4,0xfffaac)
  a.rect(x-5,134,11,2,0x291e42)
  a.rect(x,122,1,7,0x291e42)
  for(let i=0;i<4;i++) a.stripe(x-i-1,125+i,i*2+3,0x301d42)
  a.stripe(x-2,149,6,2,0xb45157)
  a.rect(x+1,155,1,3,0xf09461)
  a.dot(x,122,0xff8b4c)
  for(let k=0;k<22;k++) {
    a.stripe(514+pick(49),169+pick(10),1+pick(2),k%3==0?0xffd485:0xe56a5c)
  }
  return a.bake()
}

// Each set of wavelets has a slightly different speed and wavelength. The
// crests get longer and more widely spaced toward the viewer.
function ripples():Texture {
  const a=new Canvas(W+80,H-SEA)
  for(let i=0;i<550;i++) {
    const x=pick(a.w), y=pick(a.h)
    const c=mix(0xffdf97,0xa478df,y*2)
    const width=2+pick(12+y/3)
    const opacity=42+pick(138)
    a.stripe(x,y,width,c,opacity)
    if(y<22) continue
    a.stripe(x-width/4,y+1,1+width/2,0x34215c,opacity/2)
    if(i%4==0) {
      a.stripe(x+width-2,y+1,width/2,c,opacity)
      a.stripe(x+width,y+2,width/2,c,opacity/2)
    }
  }
  return a.bake()
}

function reflection():Texture {
  const a=new Canvas(240,H-SEA)
  for(let y=0;y<a.h;y++) {
    const r=24+(y*y>>8)
    const x=120+pick(11)-5
    const light=mix(0xfffec3,0xff8d5b,y*2)
    const strong=pick(3)==0
    if(y<36 || strong) {
      const w=pick(31)+(y<36?17:4)
      a.stripe(x-w,y,2*w,light,strong?244:171)
      a.stripe(x-w/2,y,w,0xffffc6,strong?248:179)
    }
    for(let n=0;n<4;n++) {
      const x0=x+pick(r*2)-r
      const len=pick(9+y/6)+1
      a.stripe(x0-len/2,y,len,n==0?0xfff8a7:light,100+pick(155))
    }
  }
  return a.bake()
}

// The maple follows the prevailing wind. Its two main forks and the roots
// are continuous curves of tapered strokes. The shaded bark catches a thin
// edge of orange on the side facing the sun.
function wood():Texture {
  const a=new Canvas(250,260)
  const bark:u32=0x1b132e
  a.path([69,247,16,76,224,11,73,205,10,57,185,9,53,173,8,59,153,7,84,132,6,
    96,113,5,95,91,4,110,70,4,132,62,2,156,42,0],bark)
  a.path([67,226,9,55,235,5,32,240,3,12,249,1],bark)
  a.path([77,227,8,89,237,4,107,240,1,122,245,0],bark)
  a.path([56,178,6,41,161,4,17,153,3,2,130,2,-4,105,1],bark)
  a.path([45,163,3,32,154,3,29,124,2,19,101,0],bark)
  a.path([67,148,6,69,126,4,60,110,3,39,101,2,36,84,0],bark)
  a.path([85,134,5,97,108,4,121,91,3,141,89,2,165,70,0],bark)
  a.path([73,141,6,103,135,4,123,123,4,141,124,3,154,119,3,166,105,2,
    192,102,1,207,92,0],bark)
  a.path([114,129,3,139,132,2,153,124,1,170,124,0],bark)
  a.path([150,120,2,149,107,1,154,98,0],bark)
  a.path([114,129,2,126,112,1,122,102,0],bark)
  a.path([67,125,3,68,94,2,59,69,1,75,44,0],bark)
  a.path([34,153,2,50,128,1,48,110,0],bark)
  a.path([96,95,3,84,71,2,51,63,1,29,47,0],bark)
  a.path([93,80,3,86,55,2,99,28,0],bark)
  a.path([49,172,4,52,154,4,65,121,2,65,93,0],bark)

  a.path([71,228,4,79,218,4,74,202,3,57,182,3,56,169,3,61,153,2,81,135,1],0x472143)
  a.path([85,234,1,85,216,1,81,202,1,65,181,1,63,168,1,66,154,1,86,136,0],0xac3c4f)
  a.path([87,225,0,85,211,0,81,202,0,65,181,0,63,172,0,67,156,0,77,146,0],0xff8054)
  a.path([60,223,1,63,206,1,55,194,0],0x362045)
  a.path([72,232,1,78,219,0,73,201,0,57,184,0],0x281630)
  a.path([80,143,1,104,138,0,121,128,0,143,128,0,153,121,0,167,106,0],0xb14152)
  a.path([88,135,0,101,111,0,119,94,0,143,90,0],0xb94756)
  a.path([41,165,0,25,156,0,13,155,0],0x853050)
  a.path([87,237,1,109,241,0,119,245,0],0xc85554)
  return a.bake()
}

// Serrated clusters, with backlit tips and pinholes between leaves.
function spray(a:Canvas,x:i32,y:i32,r:i32,colors:u32[]):void {
  let edge=0, tip=0
  const span=r*3/2
  for(let i=-span;i<=span;i++) {
    const h=i32(f32(r)*Mathf.sqrt(1-f32(i*i)/f32(span*span))*.77)
    const cx=x+i
    edge=max(-5,min(5,edge+pick(5)-2))
    tip=max(-5,min(5,tip+pick(5)-2))
    const start=y+i/8-h+edge, end=y+i/8+h+tip
    const rim=max(0,(i+r)/6+pick(5))
    a.rect(cx,start,1,end-start,colors[0])
    a.rect(cx,end-rim,1,rim,colors[1])
    if(i>0) a.rect(cx,end-rim/2+pick(3),1,rim/2,colors[2])
    if(pick(2)==0) a.stripe(cx,end+pick(7)-4,1+pick(5),colors[1+pick(3)])
    if(pick(3)==0) a.stripe(cx,start-pick(4),1+pick(3),colors[pick(2)])
  }
  for(let i=0;i<r*3;i++) {
    const dx=pick(2*r)-r,dy=pick(r)-r/2
    const cx=x+dx,cy=y+dy+dx/5
    const c=colors[dx+dy>r/2?pick(3)+1:pick(2)]
    a.stripe(cx,cy,2+pick(4),c)
    if(pick(2)==0) a.stripe(cx+1,cy-1,1+pick(3),c)
  }
}

function leaves(near:bool):Texture {
  const a=new Canvas(264,172)
  const ember:u32[]=[0x892047,0xc63846,0xff6040,0xffb34e]
  const red:u32[]=[0x521743,0x852046,0xe23e41,0xff7c3d]
  const wine:u32[]=[0x2e153a,0x511538,0x9c1f40,0xea4540]
  if(!near) {
    spray(a,155,46,32,ember)
    spray(a,206,55,18,ember)
    spray(a,192,67,17,red)
    spray(a,123,61,28,red)
    spray(a,92,31,36,red)
    spray(a,143,33,23,red)
    spray(a,48,76,30,red)
    spray(a,5,106,28,red)
    spray(a,191,97,21,ember)
    spray(a,166,98,15,red)
    spray(a,212,105,10,ember)
    spray(a,146,118,11,red)
  } else {
    spray(a,33,17,47,wine)
    spray(a,90,30,30,wine)
    spray(a,21,64,39,wine)
    spray(a,82,73,24,wine)
    spray(a,128,65,19,red)
    spray(a,36,105,19,wine)
    spray(a,1,129,18,wine)
    spray(a,175,98,15,wine)
  }
  return a.bake()
}

function cliff():Texture {
  const a=new Canvas(286,H-200)
  // Basalt shelves, cut across at different angles by the last light.
  ridge(a,[0,28,36,34,83,35,101,40,129,42,144,51,159,50,178,56,184,70,210,76,
    219,86,223,100,249,111,269,121],119,NIGHT,DUSK,0x5b274b)
  a.path([77,50,5,121,57,7,137,65,5,149,79,2],0x302048)
  a.path([148,56,4,169,59,3,180,76,3,200,81,1],0x502249)
  a.path([166,62,1,181,76,0,192,80,0],0xa04251)
  a.path([125,70,7,159,90,7,179,120,8],NIGHT)
  a.path([0,57,20,63,61,9,86,80,9,110,96,6,162,120,3],NIGHT)
  a.path([189,83,6,205,88,6,216,92,2,223,116,1],0x30204a)
  for(let i=0;i<272;i++) {
    const x=pick(187)
    const y=32+x*x/1250+pick(9)
    const h=1+pick(9)
    const c:u32=i<57?0xb33a4d:i<133?0x502147:0x17122f
    a.stroke(x,y,x+h/2,y-h,0,0,c)
    a.stripe(x,y,2+pick(5),c)
  }
  for(let i=0;i<53;i++) {
    const x=pick(150),y=37+x*x/1200+pick(12)
    const h=4+pick(15)
    a.stroke(x,y,x+h/3,y-h,0,0,0x1c1438)
    if(i%4==0) {
      a.stripe(x+h/3,y-h,2+pick(3),0xff7042)
      a.dot(x+h/3+2,y-h-1,0xffbd61)
    }
  }
  return a.bake()
}

function lantern():Texture {
  const a=new Canvas(34,65)
  for(let i=0;i<24;i++) {
    const y=i*2+pick(7)
    const x=10+pick(11)-y/10
    a.stripe(x,y,1+pick(3+y/6),0xffb665,95+pick(160))
  }
  return a.bake()
}

function gull():Texture {
  const a=new Canvas(17,6)
  a.stripe(0,0,4,0x3e1f47)
  a.stripe(3,1,3,0x3e1f47)
  a.stripe(5,2,3,0x3e1f47)
  a.stripe(6,3,5,0x3e1f47)
  a.stripe(7,4,3,0x3e1f47)
  a.stripe(9,2,3,0x3e1f47)
  a.stripe(10,1,4,0x3e1f47)
  a.stripe(13,0,4,0x3e1f47)
  return a.bake()
}

function glint():Texture {
  const a=new Canvas(9,9)
  a.rect(4,0,1,9,0xffffe2,133)
  a.stripe(0,4,9,0xffffae,128)
  a.oval(4,4,1,1,0xffffdf)
  return a.bake()
}

function petal():Texture {
  const a=new Canvas(5,3)
  a.stripe(0,0,2,0xffe2b1)
  a.stripe(1,1,3,0xff7643)
  a.stripe(2,2,3,0xff5545)
  return a.bake()
}

// Shared unit quad. Moving the upper edge alone lets the crown sway while
// the trunk stays rooted and the wave field stays still at the horizon.
const pass = new RenderPass(NIGHT)
const vertices = new Float32Array(44)
const indices = new Uint32Array(6)
const quad = new IndexedGeometry(vertices,indices)
const m = new Float32Array(16)
function initQuad():void {
  for(let i=0;i<4;i++) {
    const u=f32(i%2),v=f32(i/2),k=i*11
    vertices[k]=u
    vertices[k+1]=v
    vertices[k+3]=vertices[k+4]=vertices[k+5]=vertices[k+8]=1
    vertices[k+9]=u
    vertices[k+10]=v
  }
  indices[0]=0; indices[1]=2; indices[2]=1
  indices[3]=1; indices[4]=2; indices[5]=3
  m[10]=m[15]=1
  m[14]=.5
}

function draw(texture:Texture,x:f32,y:f32,w:f32=0,h:f32=0,tint:u32=0xffffff,
              opacity:f32=1,shear:f32=0):void {
  if(w==0) w=f32(texture.width)
  if(h==0) h=f32(texture.height)
  m[0]=w*2/f32(W); m[5]=-h*2/f32(H); m[4]=shear*2/f32(W)
  m[12]=x*2/f32(W)-1; m[13]=1-y*2/f32(H)
  pass.draw(quad,m,tint,true,null,null,texture,opacity,true)
}

// No texture uploads outside a frame. Reuse these even when switching back
// to a new tab, after a pause, or after resizing the viewport.
class Panorama {
  sky:Texture = gradient([0,47,90,132,169,SEA],
    [0x131c4b,0x514598,0xb34f9b,0xff5864,0xff9e48,0xffd672])
  sea:Texture = gradient([0,9,35,74,H-SEA],
    [0xff936b,0xd25874,0x904380,0x463373,0x151a49])
  bloom:Texture = glow()
  sun:Texture = disk()
  night:Texture = stars()
  clouds:Texture = clouds()
  islands:Texture = coast()
  swell:Texture = ripples()
  chop:Texture = ripples()
  gold:Texture = reflection()
  glitter:Texture = reflection()
  trunk:Texture = wood()
  far:Texture = leaves(false)
  near:Texture = leaves(true)
  rock:Texture = cliff()
  gull:Texture = gull()
  flash:Texture = glint()
  leaf:Texture = petal()
  light:Texture = lantern()
}

// A loose flock climbs out of the bay and glides across the light.
const birds:i32[]=[2,102,11, 21,109,13, 35,97,9, 52,108,14, 70,114,16, 90,110,8]
function flight(p:Panorama,t:f32,ratio:f32):void {
  const x:f32=(t*8.8+373)%778-128
  for(let i=0;i<birds.length;i+=3) {
    const phase=t*3.8+f32(i)*1.43
    const y=f32(birds[i+1])+Mathf.sin(phase*.26)*2+Mathf.sin(x*.016)*11
    const w=f32(birds[i+2])
    const h=w*(.30+.086*Mathf.sin(phase))+.55
    draw(p.gull,x+f32(birds[i]),y-h,w*ratio,h)
  }
}

// Broken points of light on the longer waves and windblown leaves over
// the edge of the bluff. Positions are analytic so a pause costs no state.
function breezes(p:Panorama,t:f32,ratio:f32):void {
  for(let i=0;i<14;i++) {
    const k=f32(i)
    const y:f32=205+f32(i*53%111)
    const x:f32=f32(SUN)+Mathf.sin(k*33)*((y-200)*.5+19)
    const v=Mathf.max(0,Mathf.sin(t*(1.6+k*.065)+k*13.45))
    const h:f32=2+v*6
    draw(p.flash,x-5*ratio,y-h*.5,10*ratio,h,0xfffbc9,v*v*v*v)
  }
  for(let i=0;i<11;i++) {
    const k=f32(i)
    const phase:f32=(t*(.059+k*.002)+k*.427)%1
    const x:f32=75+f32((i*49)%125)+phase*(100+k*8)+12*Mathf.sin(phase*13+k)
    const y:f32=81+f32(i*23%39)+phase*157+8*Mathf.sin(phase*17)
    const h:f32=1.9+1.1*Mathf.sin(k+t*3.7)
    const fade=Mathf.min(1,Mathf.min(phase,1-phase)*8)
    draw(p.leaf,x,y,ratio*(2+f32(i%4)),h,i%3==0?0xffe98c:0xff7969,fade,2*Mathf.sin(k+t*3))
  }
}

let panorama:Panorama|null=null
let elapsed:f32=0
export function drawSunset(width:i32,height:i32,timeMs:f64,reducedMotion:bool):void {
  if(width<=0 || height<=0) return
  if(!panorama) {
    initQuad()
    panorama=new Panorama()
  }
  const p=panorama!
  if(!reducedMotion) elapsed=f32(timeMs*.001)
  const t=elapsed
  // Keep the disc circular. The distant shoreline stays on the horizon
  // while the left-hand tree can crop naturally in a narrow window.
  const aspectScale=f32(height)*2/f32(width)
  const ratio=Mathf.min(1.85,Mathf.max(.76,aspectScale))
  const hill=Mathf.min(1.18,Mathf.max(.58,1/Mathf.sqrt(aspectScale)))
  const sh=Mathf.min(f32(RADIUS)*2+1,134/aspectScale)
  const sw=sh*aspectScale
  const sea=f32(SEA), sun=f32(SUN)

  draw(p.sky,0,0,f32(W),sea)
  draw(p.bloom,sun-328,-16,656,404,0xff8250,.58)
  draw(p.night,0,0)
  draw(p.bloom,sun-165,40,330,270,0xffa440,.82)
  draw(p.bloom,sun-sw,sea-sh*1.52,sw*2,sh*2,0xffdd64,.86)
  draw(p.sun,sun-sw*.5,sea-sh-2,sw,sh)
  const mist=Mathf.min(1,Mathf.max(.71,hill))
  draw(p.clouds,3*Mathf.sin(t*.11)-4,sea*(1-mist),f32(W)+8,sea*mist)
  draw(p.sea,0,sea,f32(W),f32(H-SEA))
  draw(p.bloom,sun-212,sea-37,424,206,0xff6f49,.76)
  draw(p.bloom,sun-99,sea-12,198,113,0xffc661,.84)
  const tide=Mathf.sin(t*.83)
  const half=Mathf.min(150,120*ratio)
  draw(p.swell,-40+3*tide,sea,0,0,0xffffff,.90,11*Mathf.sin(t*.53))
  draw(p.gold,sun-half+tide*2,sea,half*2,0,0xffffff,.82,9*Mathf.sin(t*.83))
  draw(p.chop,-40-4*tide,sea,0,0,0xffffff,.81,-16*Mathf.sin(t*.66))
  draw(p.glitter,sun-half-tide*2,sea+.8*Mathf.sin(t*1.24),half*2,0,0xffffff,.84,-10*Mathf.sin(t*.87))
  draw(p.islands,0,sea*(1-hill),f32(W),239*hill)
  draw(p.bloom,sun-78,sea-47,156,75,0xff9d4e,.33)
  const beam:f32=.47+.17*Mathf.sin(t*1.3)
  draw(p.bloom,527,sea-63*hill-15,30,30,0xffda63,beam)
  draw(p.light,525+tide,sea+21,0,0,0xffdeaa,beam,3*Mathf.sin(t*1.6))
  flight(p,t,ratio)

  const wind:f32=3.6*Mathf.sin(t*1.17)+1.7*Mathf.sin(t*2.24)
  const gust:f32=1.8*Mathf.sin(t*1.81)
  const treeX=wind-7-Mathf.max(0,ratio-1)*88
  draw(p.far,treeX+gust,Mathf.sin(t*1.36)-4,272*ratio,176,0xffffff,1,-wind*.68)
  draw(p.trunk,treeX+1,0,258*ratio,260,0xffffff,1,-wind)
  draw(p.near,treeX+gust*.5,.9*Mathf.sin(t*1.44)-4,272*ratio,176,0xffffff,1,-wind*.68)
  breezes(p,t,ratio)
  draw(p.rock,0,200)
  for(let i=0;i<9;i++) {
    const k=f32(i)
    const x:f32=12+f32(i*67%187)+Mathf.sin(t*.52+k)*6
    const y:f32=212+x*.19+13*Mathf.sin(t*.31+k*4.3)
    const pulse:f32=.44+.43*Mathf.sin(t*(1.42+k*.1)+k*2.7)
    draw(p.bloom,x-9,y-9,18,18,0xff742c,pulse*.24)
    draw(p.bloom,x-2,y-2,4,4,0xffc561,pulse)
  }
  pass.present()
}
