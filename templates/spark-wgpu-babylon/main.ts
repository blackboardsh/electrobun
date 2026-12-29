import { window, size as windowSize, text } from "electrobun"
import { Key, keyDown, pointerX, pixelHeight, IndexedGeometry, Texture, RenderPass } from "electrobun/thunder"
import * as art from "./artwork"

// Try changing GRAVITY to 360 for a floaty jump, then press Run.
const GRAVITY: f32 = 605
const JUMP_SPEED: f32 = 288
const RUN_SPEED: f32 = 142
const SPROUT_SPEED: f32 = 32

// Edit the first hill here. Each column is 16 pixels. Smaller heights
// put things higher up. Try changing "#*#" to "** **" for two pairs of gifts.
function firstHill(): void {
  ground(0,20)          // first column, width
  trail(5,3,147,7)      // first column, number of coins, base, arc height
  row(8,107,"#*#")      // # brick, * gift, space for a gap
  trail(8,3,88,8)
  patrol(12,15)         // the sprout walks between these columns
  ledge(16,3,125)       // first column, width, height
  trail(18,5,108,22)
}

// The rest of the valley lives in level(). X grows right and Y grows down.
// Characters stand on their coordinates. Tile coordinates mark their top left.
const TILE = 16, FLOOR = 164, CHECKPOINT = 68*TILE, FINISH = 139*TILE
const WORLD = FINISH+112
// Thunder textures are up to 2048 pixels across. Split long islands at a tile seam.
const ISLAND_COLUMNS = 2048 / TILE
// Keep the same jumps and tile coordinates at every size. On phones, reveal
// more sky and water so there's still room to see the next landing.
const VIEW_HEIGHT: f32 = 320
const VIEW_COLUMNS = 19
const WATER = FLOOR+65
const STEP: f32 = 1.0/120
let width: f32 = 608, height: f32 = VIEW_HEIGHT, camera: f32 = 0
let pixels: f32 = 1, originY: f32 = 0
let x: f32 = 0, y: f32 = 0, vx: f32 = 0, vy: f32 = 0
let onGround = true, facing = 1, hearts = 3, coins = 0, total = 0
let checkpoint = false, won = false, out = false, ready = true
let time: f32 = 0, accumulator: f32 = 0, grace: f32 = 0, buffer: f32 = 0
let jumpButton: f32 = 0
let immunity: f32 = 0, land: f32 = 0, stride: f32 = 0, walk: f32 = 0
let message: f32 = 0, jumpHeld = false, resetHeld = false

class Island {
  rock: Texture
  grass: Texture
  constructor(public x: i32, public top: i32, public w: i32, public ledge: bool) {
    this.rock = art.island(w,ledge?18:WATER+6-top,x)
    this.grass = art.meadow(w,x)
  }
}
class Brick {
  bump: f32 = 0
  constructor(public x: i32, public top: i32, public kind: i32) {}
}
class Coin {
  taken: bool = false
  constructor(public x: i32,public y: i32) {}
}
class Bug {
  x: f32 = 0
  v: f32 = 0
  flat: f32 = 0
  constructor(public left: i32, public right: i32, public floor: i32) {}
  reset(): void { this.x=f32(this.right);this.v=-SPROUT_SPEED;this.flat=0 }
}
class Particle {
  life: f32 = 0
  x: f32 = 0
  y: f32 = 0
  vx: f32 = 0
  vy: f32 = 0
  color: u32 = 0
  star: bool = false
}
const islands: Island[] = []
const bricks: Brick[] = []
const rings: Coin[] = []
const bugs: Bug[] = []
const particles: Particle[] = []
let nextParticle = 0

function ground(column:i32, length:i32, top:i32=FLOOR):void {
  platform(column,length,max(0,min(207,top)),false)
}
function ledge(column:i32, length:i32, top:i32):void {
  platform(column,length,top,true)
}
function platform(column:i32, length:i32, top:i32, floating:bool):void {
  length=min(length,WORLD/TILE-max(0,column))
  while(length>0) {
    const span=min(length,ISLAND_COLUMNS)
    islands.push(new Island(column*TILE,top,span*TILE,floating))
    column+=span
    length-=span
  }
}
function patrol(from:i32,to:i32,top:i32=FLOOR):void {
  bugs.push(new Bug(from*TILE+8,to*TILE+8,top))
}
function row(column:i32, height:i32, pattern:string):void {
  const length=min(pattern.length,WORLD/TILE-max(0,column))
  for(let i=0; i<length; i++) {
    const glyph=pattern.charAt(i)
    if(glyph!="#" && glyph!="*") continue
    const gift=glyph=="*"
    bricks.push(new Brick((column+i)*TILE,height,gift?1:0))
    if(gift) total++
  }
}
function trail(column:i32,count:i32,base:i32,rise:i32=0):void {
  count=min(count,WORLD/TILE-max(0,column))
  for(let i=0; i<count; i++) {
    const arc = count>1 ? i32(f32(rise)*Mathf.sin(Mathf.PI*f32(i)/f32(count-1))) : 0
    rings.push(new Coin((column+i)*TILE+8,base-arc))
    total++
  }
}

// Try changing the map! # is a breakable brick, * hides a coin. Grass
// ledges are pass-through from below, so both high and low routes work.
function level():void {
  firstHill()

  ground(23,12)
  patrol(25,30)
  row(26,106,"*##*")
  trail(27,2,85)
  trail(33,5,146,40)
  ground(37,9,153)
  trail(39,4,134)
  ledge(42,3,109)
  row(46,98,"#*")
  trail(46,2,80)

  ground(49,24)
  trail(49,3,142)
  patrol(53,57)
  row(53,106,"##*#")
  ledge(59,4,88)
  trail(59,4,70,8)
  patrol(59,63)
  trail(65,3,145)
  trail(71,6,145,44)

  ground(77,10,160)
  row(80,102,"*#*")
  patrol(79,83,160)
  ledge(85,3,118)
  trail(86,6,100,28)
  ground(91,18)
  trail(92,2,145)
  patrol(98,100)
  row(93,106,"#*##")
  trail(95,4,80,9)
  ledge(100,4,127)
  patrol(102,106)
  row(106,103,"#*#")
  trail(106,5,85,15)

  ground(112,8,143)
  trail(113,3,125)
  ledge(119,3,105)
  trail(119,5,89,14)
  ground(124,22)
  patrol(125,129)
  row(126,107,"*##*")
  trail(130,6,145,34)
  patrol(132,134)
  ledge(135,3,127)
  trail(136,3,106,6)

  // Leap from the brick rows to reach the five high coin trails.
  ledge(13,3,59)
  trail(13,3,41,5)
  ledge(31,3,56)
  trail(31,3,38,5)
  ledge(64,3,46)
  trail(64,3,28,5)
  ledge(83,3,56)
  trail(83,3,38,5)
  ledge(99,3,58)
  trail(99,3,40,5)
}

function say(s:string, seconds:f32=2.2):void { text("goal",s);message=seconds }
function hint():void { say("Arrows to run   ·   Space to jump",0) }

function respawn():void {
  x=checkpoint?f32(CHECKPOINT+10):46
  y=f32(FLOOR)
  vx=vy=land=walk=buffer=stride=0
  facing=1
  grace=.10
  onGround=true
  camera=Mathf.max(0,x-width*.33)
}

export function reset():void {
  coins=0; hearts=3; checkpoint=won=out=false
  time=immunity=accumulator=jumpButton=0
  jumpHeld=false
  for(let i=0;i<bugs.length;i++) bugs[i].reset()
  for(let i=0;i<rings.length;i++) rings[i].taken=false
  for(let i=0;i<bricks.length;i++) {
    const b=bricks[i]
    if(b.kind==2)b.kind=1
    if(b.kind<0)b.kind=0
    b.bump=0
  }
  for(let i=0;i<particles.length;i++) particles[i].life=0
  respawn()
  ready=true
  hint()
  text("restart","Reset")
}
export function left():void {facing=-1;walk=.19}
export function right():void {facing=1;walk=.19}
export function jump():void {
  triggerJump()
  jumpButton=.36
}
function triggerJump():void {
  if(won || out) reset()
  else buffer=.13
}

function burst(cx:f32,cy:f32,count:i32,color:u32,star:bool=false):void {
  for(let i=0;i<count;i++) {
    const p=particles[nextParticle++ % particles.length]
    const t = time+f32(i)*2.4
    p.life = .22 + f32(i%4)*.065
    p.x=cx;p.y=cy;p.vx=Mathf.cos(t)*49
    p.vy = -42 + Mathf.sin(t)*43
    p.color=color;p.star=star
  }
}

function hit(b:Brick):void {
  if(b.kind==2) return
  if(b.kind==1) {
    b.kind=2;b.bump=.15
    coins++
    burst(f32(b.x+8),f32(b.top-7),8,0xffd546,true)
  } else {
    b.kind=-1
    burst(f32(b.x+8),f32(b.top),9,0xff7748)
  }
  for(let i=0;i<bugs.length;i++) {
    const e=bugs[i]
    if(e.floor==b.top && Mathf.abs(e.x-f32(b.x+8))<14) e.flat=.28
  }
}

function hurt(fall:bool,away:i32):void {
  hearts--
  if(hearts==0) {
    out=true
    say("Out of hearts!   ·   Jump to retry",0)
    text("restart","Retry")
    return
  }
  if(fall) {
    respawn()
    say(checkpoint?"Back at the flag":"One more leap!")
  } else {
    onGround=false;grace=0
    vx=112*f32(away)
    vy=-170
  }
  immunity=1.25
  burst(x,y-8,7,0xff5052)
}

function finish():void {
  won=true
  burst(x,y-25,24,0xffff77,true)
  say("Valley clear!   "+coins.toString()+" / "+total.toString()+" coins   ·   Jump to replay",0)
  text("restart","Replay")
}

function floorAt(top:f32,oldY:f32):void {
  if (oldY>top || y<top || vy<0) return
  if(vy>90) {land=.085;burst(x,y-2,4,0xfff4c2)}
  onGround=true
  vy=0;y=top
}

function move(dt:f32,dir:i32,holding:bool):void {
  // Allow late jumps just after leaving a ledge and slightly early presses
  // before landing. Releasing jump early cuts the arc.
  grace=onGround?.10:grace-dt
  if(buffer>0 && grace>0) {
    vy=-JUMP_SPEED
    onGround=false
    buffer=grace=0
    burst(x,y-2,4,0xffebbb)
  }
  buffer-=dt
  if(dir!=0) facing=dir
  const target=f32(dir)*RUN_SPEED
  const delta=f32(onGround?(dir==0?1420:1100):780)*dt
  if(immunity<1.12) vx+=Mathf.max(-delta,Mathf.min(target-vx,delta))
  if(onGround) stride+=Mathf.abs(vx)*dt
  const before=x
  x=Mathf.max(6,Mathf.min(f32(WORLD-8),x+vx*dt))
  // Only full blocks stop you from the side. A narrow head box and a
  // forgiving corner make it possible to jump beside the last brick.
  for(let i=0;i<bricks.length;i++) {
    const b=bricks[i]
    if(b.kind<0 || y<=f32(b.top+1) || y-16>=f32(b.top+16)) continue
    if(before+5<=f32(b.x) && x+5>f32(b.x)) {x=f32(b.x-5);vx=0}
    if(before-5>=f32(b.x+16) && x-5<f32(b.x+16)) {x=f32(b.x+21);vx=0}
  }
  const old=y
  vy=Mathf.min(395,vy+(vy<0 && !holding?GRAVITY+925:GRAVITY)*dt)
  y+=vy*dt
  onGround=false
  for(let i=0;i<islands.length;i++) {
    const a=islands[i]
    if(x+5>f32(a.x) && x-5<f32(a.x+a.w)) floorAt(f32(a.top),old)
  }
  for(let i=0;i<bricks.length;i++) {
    const b=bricks[i]
    if(b.kind<0 || x+5<=f32(b.x) || x-5>=f32(b.x+16)) continue
    const bottom=f32(b.top+16)
    if(old-17>=bottom && y-17<bottom && vy<0) {
      y=bottom+17;vy=14;hit(b)
    } else floorAt(f32(b.top),old)
  }
  if(y>f32(WATER+2)) {hurt(true,0);return}
  for(let i=0;i<rings.length;i++) {
    const r=rings[i]
    if(r.taken || Mathf.abs(x-f32(r.x))>11 || Mathf.abs(y-9-f32(r.y))>15) continue
    r.taken=true
    coins++
    burst(f32(r.x),f32(r.y),5,0xffe955,true)
  }
  for(let i=0;i<bugs.length;i++) {
    const e=bugs[i]
    if(e.flat>0) {e.flat+=dt;continue}
    e.x+=e.v*dt
    if(e.x<=f32(e.left) || e.x>=f32(e.right)) {
      e.x=Mathf.max(f32(e.left),Mathf.min(f32(e.right),e.x))
      e.v=-e.v
    }
    if(Mathf.abs(x-e.x)>12 || y<f32(e.floor-15) || y-16>f32(e.floor)) continue
    if(vy>0 && old<=f32(e.floor-9)) {
      e.flat=dt
      y=f32(e.floor-15)
      vy=holding?-244:-153
      onGround=false
      burst(e.x,y,6,0xd79fff,true)
    } else if(immunity<=0) hurt(false,x>e.x?1:-1)
  }
  if(x>=f32(CHECKPOINT) && !checkpoint) {
    checkpoint=true
    burst(f32(CHECKPOINT+7),f32(FLOOR-46),12,0xfffa61,true)
    say("Checkpoint!   ·   Windmill ridge")
  }
  if(x>=f32(FINISH)) finish()
}

function tick(dt:f32,dir:i32,held:bool):void {
  time+=dt
  walk-=dt;land-=dt;immunity-=dt;jumpButton-=dt
  if(message>0 && (message-=dt)<=0) hint()
  for(let i=0;i<bricks.length;i++) bricks[i].bump-=dt
  for(let i=0;i<particles.length;i++) {
    const p=particles[i]
    if(p.life<=0) continue
    p.life-=dt
    p.vy+=221*dt
    p.x+=p.vx*dt;p.y+=p.vy*dt
  }
  if(!out && !won) {
    if(ready && (dir!=0 || buffer>0)) {
      say("Stomp sprouts   ·   Hit bricks from below",4)
      ready=false
    }
    move(dt,dir,held)
  } else if (won) {
    // Carry the leap through to a landing even if we crossed the flag in mid-air.
    vy+=GRAVITY*dt
    y+=vy*dt
    vx=0
    if (y>=f32(FLOOR)) {
      if (!onGround) {land=.085;burst(x,y-2,9,0xffec79,true)}
      y=f32(FLOOR)
      vy=0
      onGround=true
    }
  }
  const goal=Mathf.max(0,Mathf.min(f32(WORLD)-width,x-width*.34))
  camera+=(goal-camera)*Mathf.min(1,dt*9)
}


// Draw in painter's order. The GPU reuses one quad and the immutable textures.
// Snap the camera once per layer to preserve shared edges between tiles.
const pass = new RenderPass(0x75cbea)
const vertices=new Float32Array(44), indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices)
const m=new Float32Array(16)
const title=art.title()
const sky=art.sky(), clouds=art.clouds(), peaks=art.peaks(), valley=art.valley(), sails=art.sails()
const highClouds=art.cirrus(), sun=art.sun(), balloon=art.balloon(), lake=art.lake()
const spark=art.fleck(true), dust=art.fleck(false), shadow=art.shadow()
const tiles:Texture[]=[],buns:Texture[]=[],enemies:Texture[]=[],gold:Texture[]=[],digits:Texture[]=[]
const flags:Texture[]=[art.pennant(false),art.pennant(true)]
const heartsArt:Texture[]=[art.heart(false),art.heart(true)]

function snap(v:f32):f32 { return Mathf.round(v*pixels)/pixels }

function draw(tex:Texture,px:f32,py:f32,flip:bool=false,angle:f32=0,tint:u32=0xffffff,w:f32=0,h:f32=0):void {
  if(w==0) w=f32(tex.width)
  if(h==0) h=f32(tex.height)
  if(px < -w || px > width) return
  const c=angle==0?f32(1):Mathf.cos(angle),s=angle==0?f32(0):Mathf.sin(angle)
  const sx:f32=(flip?-w:w)
  m[0]=c*sx*2/width;m[1]=-s*sx*2/height
  m[4]=-s*h*2/width;m[5]=-c*h*2/height
  m[12]=(px*2+w)/width-1
  m[13]=1-((py+originY)*2+h)/height
  pass.draw(quad,m, tint, true, null, null, tex, 1, true)
}

function repeat(tex:Texture,at:f32,top:f32=0):void {
  for(let px=-snap(at%f32(art.PERIOD));px<width;px+=f32(art.PERIOD)) {
    draw(tex,px,top)
    if(tex===valley)draw(sails,px+f32(art.MILL)-27,62,false,time*.77)
  }
}
function paint():void {
  const offset=snap(camera)
  // Follow unusually high jumps when a remix lowers gravity.
  const baseline=snap(Mathf.max(height*.73,f32(FLOOR)+42-y))
  originY=0
  draw(sky,0,0,false,0,0xffffff,width,height)
  draw(sun,width*.88-64,baseline*.65-144)
  for(let top:f32=0;top<baseline-132;top+=134) repeat(highClouds,camera*.06+time*1.8+top*.6,top)
  draw(balloon,width*.09-camera*.075,height*.26+Mathf.sin(time*.8)*4)
  originY=baseline-f32(FLOOR)
  repeat(clouds,camera*.10+time*2.8,-26)
  repeat(peaks,camera*.21,-15)
  repeat(valley,camera*.40)
  for(let i=0;i<islands.length;i++) {
    const a=islands[i]
    draw(a.grass,f32(a.x)-offset,f32(a.top-24))
    draw(a.rock,f32(a.x)-offset,f32(a.top))
  }
  draw(flags[checkpoint?1:0],f32(CHECKPOINT)-offset,f32(FLOOR-57))
  draw(flags[won?1:0],f32(FINISH)-offset,f32(FLOOR-57))
  for(let i=0;i<bricks.length;i++) {
    const b=bricks[i]
    if(b.kind<0) continue
    const py=f32(b.top)-(b.bump>0?Mathf.sin(b.bump*21)*5:0)
    draw(tiles[b.kind],f32(b.x)-offset,py)
    if(b.bump>0)draw(gold[3],f32(b.x+2)-offset,py-14-(.15-b.bump)*140)
  }
  for(let i=0;i<rings.length;i++) {
    const r=rings[i]
    const px=f32(r.x)-offset
    if(r.taken || px < -8 || px>width+8)continue
    const t=time*3 + f32(i)*.75
    const py=f32(r.y)-7+2*Mathf.sin(t)
    draw(gold[3-abs(i32(t*3)%6-3)],px-6,py)
    if(Mathf.sin(2*t)>.90)draw(spark,px-7,py-3)
  }
  for(let i=0;i<bugs.length;i++) {
    const e=bugs[i]
    if(e.flat>.25) continue
    const feet=snap(e.x)-offset
    draw(shadow,feet-8,f32(e.floor-2))
    draw(enemies[e.flat>0?2:i32(time*8)%2],feet-10,f32(e.floor-20),e.v>0)
  }
  const hero=snap(x)-offset
  if(onGround)draw(shadow,hero-8,y-2)
  if(immunity<=0 || i32(immunity*14)%2==0) {
    const pose=!onGround?(vy<0?3:4):Mathf.abs(vx)>10?1+i32(stride/11)%2:time%3.1>3.0?5:0
    const squash=Mathf.max(0,land)*46
    draw(buns[pose],hero-14-squash*.5,snap(y)-28+squash,facing<0,0,0xffffff,28+squash,28-squash)
  }
  for(let i=0;i<particles.length;i++) {
    const p=particles[i]
    if(p.life>0) draw(p.star?spark:dust,p.x-offset-3,p.y-3,false,0,p.color)
  }
  const waterHeight=height-originY-f32(WATER)
  for(let px=-snap((camera*.55+time*5)%f32(art.PERIOD));px<width;px+=f32(art.PERIOD)) {
    draw(lake,px,f32(WATER),false,0,0xffffff,f32(art.PERIOD),Mathf.max(78,waterHeight))
  }
  originY=0
  if (ready) {
    const scale = Mathf.min(1.32,width/300)
    draw(title,width*.5-96*scale,snap(height*.095+Mathf.sin(time*2)*2),false,0,0xffffff,192*scale,42*scale)
  }
  // Keep the counters readable independently of the world zoom.
  const hud=Mathf.min(1.5,Mathf.max(1.2,width/410))
  for(let i=0;i<3;i++) draw(heartsArt[hearts>i?1:0],(10+f32(i)*16)*hud,10*hud,false,0,0xffffff,14*hud,13*hud)
  // Make room for a third digit on a perfect run.
  let divisor=10
  let px:f32=width-30*hud
  while(coins/divisor>=10) { divisor*=10; px-=9*hud }
  draw(gold[3],px-15*hud,10*hud,false,0,0xffffff,12*hud,14*hud)
  while(divisor>0) {
    draw(digits[(coins/divisor)%10],px,9*hud,false,0,0xffffff,10*hud,15*hud)
    divisor/=10
    px+=9*hud
  }
  pass.present()
}

export function start():void {
  window("Sky Hop")
  windowSize(960,540)
  for(let i=0;i<4;i++) {
    const u=f32(i%2),v=f32(i/2),k=i*11
    vertices[k]=u-.5;vertices[k+1]=v-.5
    vertices[k+3]=vertices[k+4]=vertices[k+5]=vertices[k+8]=1
    vertices[k+9]=u;vertices[k+10]=v
  }
  indices[0]=0;indices[1]=2;indices[2]=1;indices[3]=1;indices[4]=2;indices[5]=3
  m[10]=m[15]=1;m[14]=.5
  for(let i=0;i<3;i++) {
    tiles.push(art.block(i))
    enemies.push(art.sprout(i))
  }
  for(let i=0;i<6;i++) {
    buns.push(art.bunny(i))
    gold.push(art.coin(i))
  }
  for(let i=0;i<10;i++) digits.push(art.digit(i))
  for(let i=0;i<48;i++) particles.push(new Particle())
  level()
  reset()
}

export function frame(dt:f32,aspect:f32,dx:f32,dy:f32,pressed:i32):void {
  aspect=Mathf.max(.25,aspect)
  height=Mathf.max(VIEW_HEIGHT, f32(VIEW_COLUMNS*TILE)/aspect)
  // Prefer whole physical pixels per texel when this needs only a small zoom.
  const backing=pixelHeight()
  pixels=backing>0?backing/height:1
  const whole=Mathf.round(pixels)
  if(whole>0 && Mathf.abs(whole-pixels)<pixels*.08) {
    pixels=whole
    if(backing>0) height=backing/pixels
  }
  const nextWidth=height*aspect
  // Keep the hero in the frame when rotating a phone or resizing a window.
  if(width!=nextWidth) {
    width=nextWidth
    camera=Mathf.max(0,Mathf.min(f32(WORLD)-width,x-width*.34))
  }
  const r=keyDown(Key.R)
  if(r&&!resetHeld)reset()
  resetHeld=r
  const held=keyDown(Key.Space)||keyDown(Key.Up)||keyDown(Key.W)||pressed!=0
  if(held&&!jumpHeld) triggerJump()
  jumpHeld=held
  const keys=i32(keyDown(Key.Right)||keyDown(Key.D))-i32(keyDown(Key.Left)||keyDown(Key.A))
  const dir=keys!=0?keys:pressed && Mathf.abs(pointerX())>.12?(pointerX()<0?-1:1):walk>0?facing:0
  accumulator+=Mathf.min(dt,.08)
  while(accumulator>=STEP) {
    tick(STEP,dir,held||jumpButton>0)
    accumulator-=STEP
  }
  paint()
}
