// Moonfall's vector artwork. Sketches become immutable Thunder meshes once.
// A single feathered brush softens the edges of every stroke, even in motion.
import { IndexedGeometry, Texture } from "electrobun/thunder"

export function brush(): Texture {
  const p = new Uint8Array(64 * 4)
  for (let y = 0; y < 64; y++) {
    const d = Mathf.abs((f32(y)-31.5)/32)
    p[y*4] = p[y*4+1] = p[y*4+2] = 255
    p[y*4+3] = u8(Mathf.min(1,(1-d)*1.8)*255)
  }
  return new Texture(1,64,p)
}

export function glow(): Texture {
  const p = new Uint8Array(65*65*4)
  for (let y=-32; y<=32; y++) for (let x=-32; x<=32; x++) {
    const n = ((y+32)*65 + x+32)*4
    const t = Mathf.max(0,1-Mathf.sqrt(f32(x*x+y*y))/32)
    p[n] = p[n+1] = p[n+2] = 255
    p[n+3] = u8(t*t*255)
  }
  return new Texture(65,65,p)
}

// Scratch storage is shared by the drawings, including the letterforms.
// In each vertex, RGB is a brightness that can be tinted at draw time.
class Sketch {
  vertices: Float32Array = new Float32Array(11*8192)
  indices: Uint32Array = new Uint32Array(12288)
  nv: i32 = 0
  ni: i32 = 0

  point(x: f32, y: f32, brightness: f32, v: f32=.5): void {
    const j = 11*this.nv++
    this.vertices[j] = x
    this.vertices[j+1] = y
    this.vertices[j+3] = this.vertices[j+4] = this.vertices[j+5] = brightness
    this.vertices[j+8] = 1
    this.vertices[j+10] = v
  }

  tri(a: i32, b: i32, c: i32): void {
    this.indices[this.ni++] = a
    this.indices[this.ni++] = b
    this.indices[this.ni++] = c
  }

  // A flat triangle fan masks the drawing behind a closed, convex shape.
  fill(path: f32[], brightness: f32=0): void {
    const first=this.nv
    for (let i=0; i<path.length; i+=2) {
      this.point(path[i],path[i+1],brightness)
      if (i>=4) this.tri(first,this.nv-2,this.nv-1)
    }
  }

  line(x: f32,y: f32,u: f32,v: f32,width: f32=1.5,ink: f32=1): void {
    const a=u-x, b=v-y
    const r=width*.69/Mathf.sqrt(a*a+b*b+.0001)
    const dx=r*a, dy=r*b
    // Slightly overlapping end caps close the joints between strokes.
    x-=dx*.54; y-=dy*.54
    u+=dx*.54; v+=dy*.54
    const i=this.nv
    this.point(x-dy,y+dx,ink,0)
    this.point(x+dy,y-dx,ink,1)
    this.point(u-dy,v+dx,ink,0)
    this.point(u+dy,v-dx,ink,1)
    this.tri(i,i+1,i+2)
    this.tri(i+2,i+1,i+3)
  }

  path(points: f32[], width: f32=1.5, ink: f32=1): void {
    for (let i=2; i<points.length; i+=2)
      this.line(points[i-2],points[i-1],points[i],points[i+1],width,ink)
  }

  arc(x: f32,y: f32,rx: f32,ry: f32,from: f32,to: f32,
      width: f32,ink: f32,steps: i32=32): void {
    let u=x+Mathf.cos(from)*rx, v=y+Mathf.sin(from)*ry
    for (let i=1; i<=steps; i++) {
      const a=from+(to-from)*f32(i)/f32(steps)
      const nx=x+Mathf.cos(a)*rx, ny=y+Mathf.sin(a)*ry
      this.line(u,v,nx,ny,width,ink)
      u=nx; v=ny
    }
  }

  // Give the caller a unit square to position, scale and rotate.
  done(w: f32, h: f32): IndexedGeometry {
    const v=this.vertices.slice(0,this.nv*11), e=this.indices.slice(0,this.ni)
    for (let j=0; j<v.length; j+=11) {
      v[j]/=w
      v[j+1]/=h
    }
    this.nv=this.ni=0
    return new IndexedGeometry(v,e)
  }
}

const pen=new Sketch()
const PI=Mathf.PI

export function quad(): IndexedGeometry {
  pen.fill([-.5,-.5,.5,-.5,.5,.5,-.5,.5],1)
  const q=pen.done(1,1)
  for (let i=0;i<4;i++) {
    q.vertices[i*11+9]=q.vertices[i*11]+.5
    q.vertices[i*11+10]=q.vertices[i*11+1]+.5
  }
  return q
}

let seed: u32=4129
function rand(): f32 {
  seed=1664525*seed+1013904223
  return f32(seed>>8)/16777216
}

export function sky(): IndexedGeometry {
  for (let i=0;i<238;i++) {
    const x=rand()*1000-500, y=rand()*500-250
    const radius: f32=.65+rand()*.96
    const ink: f32=.2+rand()*.68
    pen.fill([x-radius,y,x,y-radius,x+radius,y,x,y+radius],ink)
  }
  return pen.done(1000,500)
}

// The far half of the rings is occluded by the globe. Latitude lines
// follow its curvature and a second arc traces the illuminated limb.
export function planet(): IndexedGeometry {
  for(let i=0;i<3;i++)
    pen.arc(0,0,115+f32(i)*7,16+f32(i)*1.3,PI,2*PI,1.5,i==2 ? .81 : .38,48)
  const disc=new Array<f32>()
  for(let i=0;i<64;i++) {
    const t=f32(i)*PI/32
    disc.push(66*Mathf.cos(t))
    disc.push(66*Mathf.sin(t))
  }
  pen.fill(disc)
  pen.arc(0,0,66,66,0,2*PI,2,.95,72)
  pen.arc(0,0,62,62,-2.04,-.09,1.2,.83)
  pen.arc(0,0,45,66,PI*.5,PI*1.5,1.5,.77)
  for(let i=-4;i<=4;i++) {
    const v=f32(i)*14
    const rx=Mathf.sqrt(66*66-v*v)
    pen.arc(0,v,rx,rx*.10,0,PI,1.5,i==-2 || i==3 ? .66 : .37,20)
    if (i==-2 || i==3)
      pen.arc(0,v+4,rx-2,rx*.10,0,PI*.61,1.4,.4,16)
  }
  for (let i=0;i<3;i++)
    pen.arc(0,0,115+f32(i)*7,16+f32(i)*1.3,0,PI,i==2 ? 2 : 1.5,i==2 ? .97 : .65,48)
  // A small shepherd moon.
  pen.arc(104,-31,4,4,0,2*PI,1.5,.9,12)
  return pen.done(260,132)
}

// Two overlapping ridge lines. Each mountain has its own broken creases,
// lit edge and sections of scree. Leave the valley clear around the pad.
function ridge(crest: f32[], far: bool): void {
  const ink=far ? f32(.41) : .93
  for(let i=2;i<crest.length;i+=2) {
    const x=crest[i-2], y=crest[i-1], u=crest[i], v=crest[i+1]
    pen.fill([x,y,u,v,u,1,x,1])
  }
  for(let i=2;i<crest.length;i+=2) {
    const x=crest[i-2], y=crest[i-1], u=crest[i], v=crest[i+1]
    const width=far ? f32(1.7) : 2.3
    const lit=v>y
    pen.line(x,y,u,v,width,ink*(lit ? f32(1) : .81))
    if (u-x<24 || y> -38) continue
    const dx=(u-x)*.47
    const k=lit ? f32(-1) : 1
    const a=(x+u)*.5, b=(y+v)*.5
    const low=b+Mathf.min(-b-16,14+rand()*22)
    pen.path([a,b,a+k*dx*.26,low-11,a+k*dx*.69,low-4,a+k*dx,low],1.45,ink*.64)
    if (lit) {
      for (let j=0;j<4;j++) {
        const f=f32(j)*.071+.12
        const px=x+(u-x)*f, py=y+(v-y)*f
        pen.line(px,py+3,px-dx*.34,py+7+rand()*8,1.4,ink*.58)
      }
    }
  }
}

export function landscape(): IndexedGeometry {
  ridge([-520,-122,-478,-174,-456,-159,-411,-169,-372,-143,-359,-144,-316,-87,
    -305,-97,-278,-92,-234,-129,-211,-113,-194,-117,-154,-84,-123,-75,
    -97,-51,-76,-59,-53,-49,-22,-58,18,-38,55,-62,69,-60,117,-97,161,-76,
    197,-110,219,-104,232,-126,271,-143,295,-133,349,-89,387,-103,440,-98,
    476,-147,490,-142,520,-162],true)
  ridge([-520,-85,-497,-98,-473,-95,-432,-126,-403,-152,-363,-113,-345,-108,
    -330,-84,-305,-77,-273,-47,-251,-50,-201,-68,-173,-53,-149,-54,-110,-33,
    -94,-38,-63,-31,-21,-26,42,-32,76,-28,125,-47,139,-42,186,-63,209,-57,
    226,-70,248,-71,277,-93,317,-110,351,-142,361,-141,379,-158,408,-116,
    444,-112,461,-94,485,-67,520,-76],false)
  // A low shelf of broken rock runs behind the landing pad.
  const rim: f32[]=[-520,-31,-493,-46,-437,-38,-409,-55,-390,-49,-376,-35,
    -345,-31,-321,-17,-276,-14,-247,-24,-199,-12,-161,-13,-125,-8,-68,-11,
    62,-12,95,-8,177,-19,232,-15,287,-34,321,-29,368,-63,401,-55,423,-60,
    452,-47,471,-51,520,-28]
  for(let i=2;i<rim.length;i+=2) {
    const x=rim[i-2], y=rim[i-1], u=rim[i], v=rim[i+1]
    pen.fill([x,y,u,v,u,1,x,1])
  }
  pen.path(rim,2.8)
  for(let i=0;i<105;i++) {
    const x=rand()*1040-520, y=rand()*125+3
    pen.line(x,y,x+rand()*15+3,y-rand()*2,1.35,.2+.43*rand())
  }
  for(let i=0;i<7;i++) {
    const x=f32(i-3)*160+rand()*34, y=f32(i%2)*33+41
    const r=rand()*35+28
    pen.arc(x,y,r,r*.18,-.2,PI*1.13,2,.55,18)
    pen.arc(x,y,r,r*.18,-2.8,-1.1,1.7,.35,9)
    pen.arc(x,y+2,r*.74,r*.11,-3,-.9,1.5,.42,9)
  }
  pen.path([-520,42,-499,24,-470,16,-447,27,-429,27,-383,43,-360,41,-322,68,
    -300,61,-242,77,-215,70,-167,103,-145,106],2.7,.95)
  pen.path([520,25,493,34,457,29,428,44,412,45,381,62,332,58,298,79,256,71,
    219,97,147,110],2.7,.95)
  pen.path([-470,16,-459,33,-449,32,-423,49],2,.62)
  pen.path([457,29,469,45,452,63,444,62],2,.62)
  return pen.done(1040,300)
}

// A remote radio telescope and its lattice tower.
export function station(): IndexedGeometry {
  pen.fill([-28,-1,-25,-15,-15,-18,-10,-30,9,-30,14,-17,24,-14,30,-1])
  pen.path([-31,0,-19,-7,-9,-33,7,-33,18,-7,31,0,-31,0],2,.86)
  pen.path([-17,-10,13,-17,-8,-28,7,-28,-13,-17,17,-10,-17,-10],1.7,.64)
  pen.fill([-38,-51,29,-29,12,-25,-8,-27,-25,-37])
  pen.path([-38,-51,-27,-36,-12,-28,7,-25,29,-29,-38,-51],2)
  pen.path([-38,-51,-1,-30,29,-29],1.5,.74)
  pen.path([-27,-48,3,-63,15,-34],1.5,.8)
  pen.line(3,-63,-4,-40,2)
  pen.line(-42,0,-42,-39,2,.85)
  pen.line(-46,-28,-38,-28,2,.85)
  return pen.done(92,68)
}

export function deck(): IndexedGeometry {
  pen.fill([-88,0,88,0,88,13,76,21,-76,21,-88,13])
  pen.path([-88,0,88,0,88,13,76,21,-76,21,-88,13,-88,0],2.4)
  pen.line(-86,6,86,6,1.6,.83)
  for (let i=0;i<17;i++) {
    const x=f32(i-8)*9
    pen.line(x-4,17,x+3,9,2.3,.86)
  }
  return pen.done(176,22)
}

// The feet sit at ±32 drawing units, or ±8 m from the engine axis.
export function lander(): IndexedGeometry {
  const hull: f32[]=[-24,-3,-24,-14,-12,-28,11,-28,24,-15,24,-3,18,4,-18,4,-24,-3]
  pen.fill(hull)
  pen.path(hull,2.6)
  pen.path([-15,-24,-15,-39,-17,-39,-13,-39],2.2)
  pen.path([9,-28,9,-38,17,-33,21,-37],2)
  pen.line(5,-34,14,-42,2)
  pen.path([-9,-27,-5,-20,5,-20,9,-27],1.8,.83)
  pen.path([-5,-2,-5,-10,5,-10,5,-2,-5,-2],2)
  pen.line(-2,-6,2,-6,1.7,.72)
  pen.fill([-9,15,9,15,14,29,-14,29])
  pen.path([-8,16,-14,29,14,29,8,16],2.2)
  pen.line(-11,24,11,24,1.6,.8)
  for (let i=-1;i<=1;i+=2) {
    const k=f32(i)
    pen.path([8*k,-6,8*k,-17,15*k,-19,21*k,-12,8*k,-6],2.2)
    pen.line(20*k,-4,14*k,-4,2,.9)
    pen.path([25*k,-11,31*k,-10,31*k,-1,22*k,-1],2)
    pen.path([31*k,-8,36*k,-10,36*k,-2,31*k,-4],2)
    pen.path([23*k,15,33*k,39,36*k,39,39*k,42,25*k,42,28*k,39,33*k,39],2.4)
    pen.path([13*k,17,31*k,35,34*k,22,26*k,12],1.8,.86)
    pen.line(25*k,29,32*k,27,2.2)
  }
  pen.fill([-28,4,28,4,28,16,-28,16])
  pen.path([-28,4,28,4,28,16,-28,16,-28,4],2.6)
  for(let i=-2;i<=2;i++) pen.line(f32(i)*10,5,f32(i)*10,15,1.9)
  pen.line(-7,10,7,10,2.4)
  pen.line(14,8,17,8,2.4)
  return pen.done(90,86)
}

export function flame(): IndexedGeometry {
  pen.path([-11,0,-8,17,-5,13,0,42,6,15,9,19,11,0],2.5)
  pen.fill([-8,0,0,25,8,0],1)
  return pen.done(24,42)
}

export function ring(): IndexedGeometry {
  pen.arc(0,0,50,50,0,2*PI,2.3,1,48)
  return pen.done(100,100)
}

// A hand-lettered single-stroke face. Each pair is an x,y position on
// a 6 by 8 grid. A space lifts the pen between separate strokes.
export const alphabet="0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ.-+%/<>^!:"
const letters=[
  "105061675818070110 0662","123038 1858","01105061635414050868",
  "005061635424 5465675808","5058 500565","6000045465675808",
  "60100107185867655404","006028","105061635414030110 145465675818070514",
  "6454140301105061675808",
  "080310506368 0464","0008586765540414 0050616354","601001071868",
  "00084867615000","60000868 0454","600008 0454","601001071858676434",
  "0008 6068 0464","0060 3038 0868","606758180705","0008 600468",
  "000868","0800346068","08006860","105061675818070110","08005061635404",
  "105061675818070110 3568","08005061635404 3468","60100103145465675808",
  "0060 3038","000718586760","003860","0008346860","0068 6008",
  "003460 3438","00600868",
  "2838","0454","0454 3137","0860 0020220200 4666684846","0860",
  "500458","106418","033063 3038","3035 3738","3132 3637"
]

export function glyph(index: i32): IndexedGeometry {
  const path=letters[index]
  let x: f32=0, y: f32=0, move=true
  for (let i=0;i<path.length;) {
    if (path.charCodeAt(i)==32) { move=true; i++; continue }
    const u=f32(path.charCodeAt(i++)-48)-3, v=f32(path.charCodeAt(i++)-48)-4
    if (!move) pen.line(x,y,u,v,1.08)
    move=false
    x=u; y=v
  }
  return pen.done(6,8)
}

// A slanted title with two intersecting orbital tracks.
export function logo(): IndexedGeometry {
  pen.path([-92,11,-92,-11,-81,1,-70,-11,-70,11],3.6)
  for (let i=0;i<2;i++) pen.arc(f32(i)*25-54,0,10,11,0,2*PI,3.6,1,24)
  pen.path([-13,11,-13,-11,6,11,6,-11],3.6)
  pen.path([13,11,13,-11,30,-11],3.6)
  pen.line(13,0,26,0,3.6)
  pen.path([31,11,40,-11,45,-11,53,11],3.6)
  pen.line(35,4,50,4,3.6)
  pen.path([59,-11,59,11,74,11],3.6)
  pen.path([79,-11,79,11,94,11],3.6)
  pen.line(-66,16,-17,-16,1.7)
  const g=pen.done(192,26)
  for(let j=0;j<g.vertices.length;j+=11) g.vertices[j]-=g.vertices[j+1]*.023
  return g
}
