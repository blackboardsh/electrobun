import { window, size, signal, text } from "electrobun"
import { pointerX, pointerY, secondaryDown, RenderPass, IndexedGeometry, Texture } from "electrobun/thunder"
import { SIZE, beginSolve, stepSolve, setCell, red, green, blue } from "./artwork"

// Move the moon and its reflection together. Try 203 over the pavilion.
const MOON_X: i32 = 155  // Pixels from the left edge of the 256-pixel pond
const GLOW: f32 = 1.0    // Try 1.5 for brighter halos in every scene

// Paint at four times the lighting resolution. Little details (stars, pond
// ripples, lily petals) stay crisp while the GPU interpolates the light field.
const S = SIZE*4
const cells = new Uint8Array(S*S)
const undoStack: Uint8Array[] = []
const paint = new Uint8Array(S*S*4)
const pass = new RenderPass(0x090b15)
const tints: u32[] = [
  0x000000,0xffaf4a,0xff6caa,0x63ffe8,0x9371ff,0x13132a,0x8490bb,0xfff0ba,0x288e8b,0x225473,
  0x183855,0x0e233c,0x94f5d1,0xb04d84,0x462754,0x0d1022,0x48365b,0xf3c5fa,0xf6f0fc,
]
const tools: string[] = ["eraser","honey","blossom","turquoise","iris","wall","mist"]
let mode = 1, radius = 5, gallery = 0, seed: u32 = 1475
let dirty = true, solving = false, raw = false
let oldX = -1, oldY = -1, touched = false
const pixels = new Uint32Array(tints.length)
const grid = new Float32Array(SIZE * SIZE * 11)
const triangles = new Uint32Array((SIZE-1) * (SIZE-1) * 6)
const field = new IndexedGeometry(grid, triangles)
const paper = new IndexedGeometry(new Float32Array(44), new Uint32Array(6))
const ink = new Texture(S,S,paint)
const mvp = new Float32Array(16)
let queued = false, ready = false

function rand(n:i32): i32 {
  seed=seed*1664525+1013904223
  return i32(seed>>8)%n
}
function rect(x:i32,y:i32,w:i32,h:i32,id:u8):void {
  const left=max(0,x),right=min(S,x+w)
  if(right<=left)return
  for(let row=max(0,y);row<min(S,y+h);row++)
    memory.fill(cells.dataStart+row*S+left,id,right-left)
}
function oval(x:i32,y:i32,rx:i32,ry:i32,id:u8):void {
  for(let r=-ry;r<=ry;r++) {
    const dx=i32(Mathf.sqrt(1-f32(r*r)/f32(ry*ry))*f32(rx)+.5)
    rect(x-dx,y+r,dx*2+1,1,id)
  }
}
function line(ax:i32,ay:i32,bx:i32,by:i32,r:i32,id:u8):void {
  const n=max(1,max(abs(bx-ax),abs(by-ay)))
  for(let t=0;t<=n;t++) {
    const x=ax+(bx-ax)*t/n,y=ay+(by-ay)*t/n
    if(r==0)rect(x,y,1,1,id)
    else oval(x,y,r,r,id)
  }
}

function fireflies():void {
  for(let i=0;i<96;i++) {
    const x=rand(S),y=rand(S-8)
    rect(x,y,1,1,12)
    if(i%8==0) {
      rect(x-1,y,3,1,12)
      rect(x,y-1,1,3,12)
      rect(x,y,1,1,i%3==0?1:3)
    }
  }
}

// Each petal opens into a leaf along a rotated local axis.
function petal(x:i32,y:i32,dx:i32,dy:i32,width:i32,id:u8):void {
  const len2=max(1,dx*dx+dy*dy)
  const len=Mathf.sqrt(f32(len2))
  // Scan the bounding box once so diagonal petals have no pinholes.
  for(let j=min(0,dy)-width;j<=max(0,dy)+width;j++) {
    for(let i=min(0,dx)-width;i<=max(0,dx)+width;i++) {
      const along=i*dx+j*dy
      if(along<0||along>len2)continue
      const f=f32(along)/f32(len2)
      const reach=len*(.55+4*f*(1-f)*f32(width))
      if(f32(abs(i*dy-j*dx))<=reach)rect(x+i,y+j,1,1,id)
    }
  }
}
function bloom(x:i32,y:i32,k:i32):void {
  oval(x,y+3,k+7,4,8)
  oval(x,y+4,k,3,9)
  for(let i=-1;i<=1;i+=2) {
    petal(x,y,i*k/2,-k*4/5,k/5,13)
    petal(x,y,i*k,-k/2,k/5,2)
    petal(x,y,i*(k+1),-k/6,k/6,13)
  }
  petal(x,y,0,-k,k/4,2)
  for(let d=-1;d<=1;d++)petal(x,y,d*k/2,-k/2,k/7,17)
  oval(x,y-2,k/4,2,7)
}
function lantern(x:i32,y:i32,t:i32):void {
  rect(x,y,1,t-y,10)
  rect(x-1,t+7,3,7,5)
  rect(x,t+8,1,5,1)
  oval(x,t,6,8,13)
  oval(x,t,5,7,1)
  oval(x,t-1,2,6,7)
  rect(x-4,t-8,9,2,5)
  rect(x-4,t+6,9,2,5)
}

function nightPond():void {
  fireflies()
  // Crescent and a small pavilion on a moonlit bank.
  oval(MOON_X,58,24,24,1)
  oval(MOON_X,58,22,22,7)
  oval(MOON_X+9,50,22,22,0)
  for(let x=0;x<S;x++) {
    const h=151+i32(10.0*Mathf.sin(f32(x)*.052)+6.0*Mathf.cos(f32(x)*.09))
    rect(x,h,1,6,9)
    rect(x,h+5,1,174-h-5,11)
  }
  for(let x=185;x<=221;x+=9) {
    rect(x,120,4,31,5)
    if(x<221)rect(x+4,123,5,16,1)
  }
  line(203,94,203,108,1,5)
  oval(203,94,2,2,1)
  for(let i=-30;i<=30;i++) {
    const k=abs(i)
    const top=102+k-k*k/52
    rect(203+i,top,1,124-top,5)
    rect(203+i,top,1,2,8)
    if(k<20)rect(203+i,101+top/10,1,2,10)
  }
  // Thin mullions break up the glowing windows.
  for(let x=185;x<221;x+=9) {
    rect(x+6,124,1,16,14)
    rect(x+4,129,5,1,14)
  }
  rect(179,142,49,3,5)
  rect(176,147,55,3,5)
  for(let i=0;i<80;i++) {
    const x=rand(S),y=175+rand(77)
    rect(x,y,rand(16)+1,1,y%3==0?8:10)
  }
  for(let i=0;i<16;i++)rect(MOON_X-12+rand(21),175+i*4,2+rand(9),1,i%4==0?1:13)
  // Silhouette of a curving tree with strings of lanterns.
  for(let i=0; i<151; i++) {
    const x = 33+i32(18.0*Mathf.sin(f32(i)*.039-1.2))-i/9
    const w = 3+i/14
    rect(x-w,25+i,w*2,1,5)
    rect(x+w-3,25+i,2,1,14)
  }
  line(24,56,86,21,4,5)
  line(28,88,72,69,3,5)
  line(67,30,121,26,2,5)
  line(66,71,99,58,1,5)
  for(let i=0;i<72;i++) {
    const low=i%5==0
    const x=rand(low?105:139)
    const y=(low?74:35)-x/6-rand(low?14:36)
    oval(x,y,4+rand(17),5+rand(9),u8(8+rand(4)))
  }
  for(let i=0;i<47;i++){
    const x=rand(132),y=2+rand(43)-x/8
    petal(x,y,4-rand(11),4+rand(8),2,i%9==0?12:9)
  }
  for(let i=0;i<44;i++) {
    const x=rand(114),y=rand(29)+26-x/6
    if(unchecked(cells[y*S+x])>=8) {
      rect(x,y,1,2,8)
      if(i%3==0)rect(x+2,y,1,1,12)
    }
  }
  lantern(57,76,113);lantern(92,59,96);lantern(119,26,59)
  oval(10,177,54,17,5)
  oval(29,169,26,6,9)
  for(let i=0;i<18;i++) {
    const x=rand(256),y=219+rand(40)
    oval(x,y,9+rand(16),4+rand(3),i%2==0?9:11)
  }
  // Reflections break into shorter streaks towards the viewer.
  for(let i=0;i<35;i++) {
    const x=183+rand(38),y=175+rand(51)
    rect(x,y,rand(8)+1,1,(y<190 && i%4==1)?1:14)
  }
  bloom(180,194,13);bloom(70,215,25);bloom(183,241,18)
  for(let i=0;i<24;i++) {
    const x=rand(59),sx=i%2==0?x:255-x
    petal(sx,259,rand(26)-15,-15-rand(43),3+rand(4),u8(8+rand(4)))
  }
  for(let i=0;i<11;i++) {
    const x=rand(42),sx=i%2==0?x:255-x
    const py=157+rand(78)
    line(sx,256,sx-2,py,0,9)
    oval(sx-2,py,2,3,3)
  }
}
function gates():void {
  fireflies()
  for(let i=0; i<6; ++i){
    const x=22+i*42
    const m=i%2==0
    const y=m?49:206
    const lit=u8(i%4+1)
    line(x,m?0:255,x,m?115:140,3,5)
    rect(x-8,m?88:162,17,6,10)
    rect(x-18,m?110:136,37,4,5)
    oval(x,y,11,11,lit)
    oval(x,y,8,8,7)
    oval(x,y,6,6,5)
    for(let k=0;k<9;k++)rect(x+18,11+k*29,1,3,10)
  }
  line(85,127,169,127,1,7)
}

function remember():void {
  if(undoStack.length==12)undoStack.shift()
  undoStack.push(cells.slice())
  signal("noUndo",0)
}
function selectScene(next:i32):void {
  gallery=next
  seed=1475
  undoStack.length=0
  cells.fill(0)
  if(next==0)nightPond()
  if(next==1)gates()
  signal("pond",i32(next==0));signal("hall",i32(next==1));signal("blank",i32(next==2))
  signal("noUndo",1)
  touched=false
  oldX=-1
  solving=false
  ready=false
  dirty=true
}
export function pond():void {selectScene(0)}
export function hall():void {selectScene(1)}
export function blank():void {selectScene(2)}
export function reset():void {selectScene(gallery)}
export function undo():void {
  if(undoStack.length==0)return
  cells.set(undoStack.pop())
  signal("noUndo",i32(undoStack.length==0))
  dirty=true
}
function tool(n:i32):void {
  mode=n
  for(let i=0;i<tools.length;i++)signal(tools[i],i32(n==i))
  text("hint",n==5?"Draw a wall to cast a shadow.":n==6?"Paint mist to soften the light.":n==0?"Drag to erase.":"Drag to paint light.")
}
export function honey():void {tool(1)}
export function blossom():void {tool(2)}
export function turquoise():void {tool(3)}
export function iris():void {tool(4)}
export function wall():void {tool(5)}
export function mist():void {tool(6)}
export function eraser():void {tool(0)}
function sizeBrush(n:i32):void {
  radius=n
  signal("fine",i32(n==2));signal("medium",i32(n==5));signal("wide",i32(n==10))
}
export function fine():void {sizeBrush(2)}
export function medium():void {sizeBrush(5)}
export function wide():void {sizeBrush(10)}
export function toggle():void {
  raw=!raw
  text("display",raw?"Show lighting":"Hide lighting")
  signal("raw",i32(raw))
}

// Store the art and light separately. Each stroke replaces only the ink
// texture. The GPU draws the last complete field until its replacement
// has been solved on both axes.
function initMesh(mesh:IndexedGeometry,n:i32):void {
  const v=mesh.vertices,t=mesh.indices
  let j=0
  for(let y=0;y<n;y++)for(let x=0;x<n;x++) {
    const a=y*n+x,i=a*11
    const u=f32(x)/f32(n-1),w=f32(y)/f32(n-1)
    v[i]=u*2-1
    v[i+1]=1-w*2
    v[i+3]=v[i+4]=v[i+5]=v[i+8]=1
    v[i+9]=u;v[i+10]=w
    if(x<n-1 && y<n-1) {
      t[j++]=a;t[j++]=a+n;t[j++]=a+1
      t[j++]=a+1;t[j++]=a+n;t[j++]=a+n+1
    }
  }
}
function photograph():void {
  ink.dispose()
  for(let i=0;i<S*S;i++){
    store<u32>(paint.dataStart+(i<<2),unchecked(pixels[unchecked(cells[i])]))
  }
  dirty=false
  queued=true
}

// Downsample 4 x 4 pixels into one emitting and absorbing cell.
// Coverage matters for beams shining around thin walls.
function collect():void {
  const lightPerPixel = Mathf.max(0,GLOW)/16
  for(let y=0;y<SIZE;y++)for(let x=0;x<SIZE;x++) {
    let r:f32=0,g:f32=0,b:f32=0,alpha:f32=0
    const first=(y*S+x)*4
    for(let dy=0;dy<4;dy++)for(let dx=0;dx<4;dx++) {
      const k=unchecked(cells[first+dy*S+dx])
      if(k==0)continue
      alpha+=k==6?.28:k>=8&&k<=12?.16:1.0
      if(k==1){r+=6;g+=1.35;b+=.12}
      if(k==2){r+=5;g+=.12;b+=1.1}
      if(k==3){r+=.03;g+=4;b+=3.35}
      if(k==4){r+=1.15;g+=.26;b+=6}
      if(k==7){r+=8;g+=3.9;b+=1.25}
      if(k==17){r+=6;g+=1.4;b+=3.3}
      if(k==12){r+=.3;g+=.8;b+=.9}
    }
    setCell(x,y,r*lightPerPixel,g*lightPerPixel,b*lightPerPixel,alpha/16)
  }
  beginSolve()
  solving=true
  queued=false
}
function expose(c:f32):f32 {
  return c/(c+1.0)
}
function shade():void {
  field.dispose()
  for(let y=0;y<SIZE;y++)for(let x=0;x<SIZE;x++) {
    const i=(y*SIZE+x)*11
    const horizon:f32=1-Mathf.abs(f32(y)-39)/39
    const d:f32=horizon*horizon
    grid[i+3]=expose(.045+d*.16+red(x,y)*.63)
    grid[i+4]=expose(.055+d*.09+green(x,y)*.54)
    grid[i+5]=expose(.19+d*.36+blue(x,y)*.6)
  }
  ready=true
}

export function start():void {
  window("Light Garden")
  size(888,788)
  initMesh(field,SIZE)
  initMesh(paper,2)
  mvp[10]=mvp[15]=1
  for(let i=0;i<tints.length;i++){
    const rgb=tints[i]
    const a:u32=i==0?0:i==6?94:i==11?160:255
    pixels[i]=(a<<24)|((rgb&255)<<16)|(rgb&0xff00)|(rgb>>16)
  }
  pond()
  honey()
  medium()
  text("display","Hide lighting")
}

export function frame(dt:f32,aspect:f32,dx:f32,dy:f32,pressed:i32):void {
  const sx=Mathf.min(1,1/aspect),sy=Mathf.min(1,aspect)
  mvp[0]=sx;mvp[5]=sy
  const right=secondaryDown()
  if(pressed!=0||right) {
    const x=i32(Mathf.floor((1+pointerX()/sx)*f32(S/2)))
    const y=i32(Mathf.floor((1-pointerY()/sy)*f32(S/2)))
    if(u32(x)<u32(S)&&u32(y)<u32(S)) {
      const id=right?u8(0):u8(mode)
      if(!touched) {
        remember()
        touched=true
      }
      if(x!=oldX||y!=oldY) {
        if(oldX<0)oval(x,y,radius,radius,id)
        else line(oldX,oldY,x,y,radius,id)
        dirty=true
        oldX=x;oldY=y
      }
    } else oldX=-1
  } else {
    touched=false
    oldX=-1
  }
  if(dirty)photograph()
  if(!raw) {
    if(queued&&!solving)collect()
    if(solving&&stepSolve()){
      solving=false
      shade()
    }
  }
  mvp[14]=.6
  if(!raw && ready)pass.draw(field,mvp,0xffffff,true)
  else pass.draw(paper,mvp,0x101227,true)
  mvp[14]=.5
  pass.draw(paper,mvp,0xffffff,true,null,null,ink,1,true)
  pass.present()
}
