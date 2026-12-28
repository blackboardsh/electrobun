import { window, size as windowSize, text } from "electrobun"
import { Key, keyDown, pointerX, pointerY, surfaceWidth, prefersReducedMotion, IndexedGeometry, Texture, RenderPass } from "electrobun/thunder"
import * as art from "./artwork"

// Remix the flight. Set THRUST to 730 to double the acceleration.
const THRUST: f32 = 365      // Acceleration in world units per second squared
const TURN: f32 = 4.15       // Radians per second when turning with the keys
const DRIFT_DRAG: f32 = 0.39 // Lower for a longer glide. Zero keeps momentum.
const FIRE_DELAY: f32 = 0.14 // Seconds between shots while holding fire

// Design wave one. Each line places one rock at (x, y) from 0 to 1,
// measured from the top left, then sets its size and speed. The optional
// final number turns its path away from the ship by that many radians.
const SMALL = 0, MEDIUM = 1, LARGE = 2
function firstWave(): void {
  openingRock(0.84,  0.42, LARGE,  47) // The ship starts facing this rock.
  openingRock(0.125, 0.38, LARGE,  39)
  openingRock(0.16,  0.81, LARGE,  30)
  openingRock(0.78,  0.84, MEDIUM, 42,  0.61)
  openingRock(0.63,  0.71, SMALL,  51, -1.95)
  openingRock(0.32,  0.50, SMALL,  47,  1.85)
  // Uncomment the next line to add a seventh rock on the lower right.
  // openingRock(0.90, 0.68, LARGE, 55)
}

// The short side of the arena is 560 world units. Speeds are in units per second.
const STEP:f32=1.0/120
const TOP_SPEED:f32=305, SHOT_SPEED:f32=790
const READY=0, PLAY=1, PAUSED=2, OVER=3
let width:f32=960, height:f32=560
let mode=READY, score=0, best=0, wave=1, hull=3
let time:f32=0, accumulator:f32=0, cooldown:f32=0, shield:f32=0, intro:f32=1
let intermission:f32=0, overTime:f32=0, hitFlash:f32=0
let thrusting=false, fireHeld=false, resetHeld=false, reduced=false
let pendingShot=false, pendingAim=false
let seed:u32=42

class Body {
  x:f32=0
  y:f32=0
  vx:f32=0
  vy:f32=0
  angle:f32=0
  move():void {
    this.x=wrap(this.x+this.vx*STEP,width)
    this.y=wrap(this.y+this.vy*STEP,height)
  }
}
class Rock extends Body {
  spin:f32=0
  radius:f32=0
  size:i32=0
  variant:i32=0
}
class Spark extends Body {
  life:f32=0
  length:f32=0
  color:u32=0
}
const ship=new Body()
const rocks:Rock[]=[], shots:Spark[]=[], sparks:Spark[]=[]
let nextShot=0,nextSpark=0
function random():f32 {
  seed=seed*1664525+1013904223
  return f32(seed>>8)/16777216
}
function wrap(v:f32,span:f32):f32 {
  return v<0?v+span:v>=span?v-span:v
}

// Use the nearest image across each seam, even when the ship and its target
// are on opposite sides of the screen.
function touches(a:Body,b:Body,r:f32):bool {
  let dx=Mathf.abs(a.x-b.x),dy=Mathf.abs(a.y-b.y)
  dx=Mathf.min(dx,width-dx); dy=Mathf.min(dy,height-dy)
  return dx*dx+dy*dy<r*r
}

function addRock(x:f32,y:f32,vx:f32,vy:f32,size:i32,variant:i32):void {
  const r=new Rock()
  r.x=wrap(x,width); r.y=wrap(y,height); r.vx=vx; r.vy=vy
  r.size=size; r.variant=variant
  r.radius=size==2?49:size==1?30:17
  r.spin=(random()-.5)*1.6/f32(size+1)
  rocks.push(r)
}

function openingRock(u:f32,v:f32,size:i32,speed:f32,offset:f32=0):void {
  // Reserve enough draw calls for every large rock to split twice.
  if(rocks.length>=24)return
  const x=Mathf.max(0,Mathf.min(1,u))*width
  const y=Mathf.max(0,Mathf.min(1,v))*height
  const angle=Mathf.atan2(ship.y-y,ship.x-x)+offset
  speed=Mathf.max(0,Mathf.min(480,speed))
  addRock(x,y,Mathf.cos(angle)*speed,Mathf.sin(angle)*speed,
    max(SMALL,min(LARGE,size)),rocks.length%6)
}

function aimAtFirstRock():void {
  ship.angle=rocks.length==0?0:Mathf.atan2(rocks[0].y-ship.y,rocks[0].x-ship.x)
}

function report():void {
  text("status","Drift Belt. Wave "+wave.toString()+". Hull "+hull.toString()+
    ". Score "+score.toString()+". Rocks remaining "+rocks.length.toString()+".")
}

function setup():void {
  seed=42
  score=0; wave=1; hull=3
  time=accumulator=shield=cooldown=intermission=overTime=hitFlash=0
  nextShot=nextSpark=0
  thrusting=pendingShot=pendingAim=false
  ship.x=width*.50; ship.y=height*.56; ship.vx=ship.vy=0
  rocks.length=0
  for(let i=0;i<shots.length;i++) shots[i].life=0
  for(let i=0;i<sparks.length;i++) sparks[i].life=0
  firstWave()
  aimAtFirstRock()
  report()
}

export function reset():void {
  setup()
  mode=PLAY;intro=0
  text("action","Pause")
}
export function toggle():void {
  if(mode==OVER) { reset(); return }
  mode=mode==PLAY?PAUSED:PLAY
  text("action",mode==PLAY?"Pause":"Resume")
}

// Later waves arrive on an ellipse around the player. Increase both the
// count and speed, keeping a ceiling so even a late wave has room to dodge.
function nextWave():void {
  wave++
  hull=min(3,hull+1)
  const count=min(10,3+wave),phase=random()*6.2832
  for(let i=0;i<count;i++) {
    const a=phase+6.2832*f32(i)/f32(count)
    const x=Mathf.cos(a)*width*.43,y=Mathf.sin(a)*height*.43
    const dir=Mathf.atan2(-y,-x)+(random()-.5)*1.24
    const speed:f32=39+random()*27+f32(min(12,wave))*6
    addRock(ship.x+x,ship.y+y,Mathf.cos(dir)*speed,Mathf.sin(dir)*speed,
      i<2?1:2,i32(random()*6))
  }
  report()
}

function burst(x:f32,y:f32,count:i32,hot:bool):void {
  for(let i=0;i<count;i++) {
    const p=sparks[nextSpark]
    nextSpark=(nextSpark+1)%sparks.length
    const a=random()*6.2832,speed:f32=44+random()*265
    p.x=x;p.y=y;p.angle=a
    p.vx=Mathf.cos(a)*speed;p.vy=Mathf.sin(a)*speed
    p.life=.24+random()*.47
    p.length=i==0?0:10+random()*35
    if(i==0) { p.life=.38;p.vx=p.vy=0 }
    p.color=hot?(i%3==1?0xffddb0:0xff6426):0x66f4ff
  }
}

function shatter(index:i32,shot:bool):void {
  const r=rocks[index]
  const last=rocks.pop()
  if(index<rocks.length) rocks[index]=last
  burst(r.x,r.y,16+r.size*9,true)
  if(shot) {
    score+=r.size==2?100:r.size==1?150:250
    best=max(score,best)
  }
  if(r.size>0) {
    // Separate the two fragments across the old flight path.
    const a=Mathf.atan2(r.vy,r.vx)+Mathf.PI*.5+(random()-.5)*.65
    for(let side=-1;side<=1;side+=2) {
      const nx=Mathf.cos(a)*f32(side),ny=Mathf.sin(a)*f32(side)
      const kick:f32=48+random()*41
      addRock(r.x+nx*r.radius*.52,r.y+ny*r.radius*.52,
        r.vx+nx*kick,r.vy+ny*kick,r.size-1,(r.variant+2+side)%6)
    }
  }
  report()
}

function fire():void {
  const shot=shots[nextShot]
  nextShot=(nextShot+1)%shots.length
  const c=Mathf.cos(ship.angle),s=Mathf.sin(ship.angle)
  shot.angle=ship.angle
  shot.x=wrap(ship.x+c*24,width); shot.y=wrap(ship.y+s*24,height)
  shot.vx=c*SHOT_SPEED+ship.vx*.22; shot.vy=s*SHOT_SPEED+ship.vy*.22
  shot.life=1.18
  cooldown=Mathf.max(.04,FIRE_DELAY)
}

function steer(turn:i32,thrust:bool,brake:bool,aim:bool):void {
  let engine:f32=thrust?1:0
  if(aim) {
    const dx=(pointerX()+1)*width*.5-ship.x,dy:f32=(1-pointerY())*height*.5-ship.y
    const distance=Mathf.sqrt(dx*dx+dy*dy)
    if(distance>5)ship.angle=Mathf.atan2(dy,dx)
    // A distant pointer gently tows the ship. Close targets let it coast.
    if(!thrust) engine=Mathf.min(.47,Mathf.max(0,(distance-160)/260))
  } else ship.angle+=f32(turn)*TURN*STEP
  thrusting=!brake&&engine>0
  if(thrusting) {
    ship.vx+=Mathf.cos(ship.angle)*THRUST*engine*STEP
    ship.vy+=Mathf.sin(ship.angle)*THRUST*engine*STEP
  }
  const speed=Mathf.sqrt(ship.vx*ship.vx+ship.vy*ship.vy)
  const drag:f32=brake?5.4:aim&&!thrust?1.42:Mathf.min(20,Mathf.max(0,DRIFT_DRAG))
  const scale:f32=(1-drag*STEP)*Mathf.min(1,TOP_SPEED/Mathf.max(1,speed))
  ship.vx*=scale; ship.vy*=scale
  ship.move()
}

function tick(turn:i32,thrust:bool,brake:bool,aim:bool,firing:bool):void {
  time+=STEP;hitFlash-=STEP
  for(let i=0;i<sparks.length;i++) {
    const p=sparks[i]
    if(p.life<=0)continue
    p.life-=STEP;p.move()
  }
  if(mode==OVER) { overTime+=STEP; return }
  if(mode==READY) {
    if(!reduced) for(let i=0;i<rocks.length;i++) rocks[i].angle+=rocks[i].spin*STEP
    return
  }
  intro=reduced?0:Mathf.max(0,intro-STEP*5)
  cooldown-=STEP; shield-=STEP
  steer(turn,thrust,brake,aim)
  if(intermission>0) {
    intermission-=STEP
    if(intermission<=0)nextWave()
    return
  }
  if(firing&&cooldown<=0)fire()
  for(let i=0;i<rocks.length;i++) {
    const r=rocks[i]
    r.move();r.angle+=r.spin*STEP
  }
  for(let i=0;i<shots.length;i++) {
    const p=shots[i]
    if(p.life<=0) continue
    p.move(); p.life-=STEP
    for(let j=rocks.length-1;j>=0;j--) {
      if(!touches(p,rocks[j],rocks[j].radius+4)) continue
      p.life=0;shatter(j,true);break
    }
  }
  if(shield<=0)for(let i=0;i<rocks.length;i++) {
    if(!touches(ship,rocks[i],rocks[i].radius+13)) continue
    hull--;shield=2;hitFlash=.22
    burst(ship.x,ship.y,hull==0?72:30,false)
    shatter(i,false)
    if(hull==0) {
      mode=OVER
      text("action","Replay")
      return
    }
    break
  }
  if(rocks.length==0) {
    intermission=1.6
    for(let i=0;i<shots.length;i++)shots[i].life=0
  }
}

// All sprites share this unit quad. The GPU retains its mesh and the original
// textures, so movement only changes a transform and tint.
const pass=new RenderPass(0x050a1e)
const vertices=new Float32Array(44),indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices)
const matrix=new Float32Array(16)
const skiff=art.skiff()
const glow=art.flare(),ring=art.flare(true),white=art.block(),title=art.title()
const ore:Texture[]=[],digits:Texture[]=[]
const hullLabel=art.label("HULL"),waveLabel=art.label("WAVE"),scoreLabel=art.label("SCORE")
const clear=art.label("WAVE CLEAR"),paused=art.label("PAUSED"),lost=art.label("SHIP LOST")
const launch=art.label("HOLD TO LAUNCH"),record=art.label("BEST")
const replay=art.label("HOLD TO REPLAY"),resume=art.label("HOLD TO RESUME")

// On desktop, spread the expensive paintings over several frames. One
// working ore sprite is enough to play while the other variations arrive.
let sky=white,horizon=white,moon=white
function prepare():void {
  if(sky===white)sky=art.sky()
  else if(horizon===white)horizon=art.horizon()
  else if(ore.length<6)ore.push(art.rock(ore.length))
}

function draw(tex:Texture,x:f32,y:f32,w:f32,h:f32,angle:f32=0,color:u32=0xffffff,alpha:f32=1):void {
  const c=Mathf.cos(angle),s=Mathf.sin(angle)
  matrix[0]=c*w*2/width; matrix[1]=-s*w*2/height
  matrix[4]=-s*h*2/width; matrix[5]=-c*h*2/height
  matrix[12]=2*x/width-1; matrix[13]=1-2*y/height
  pass.draw(quad,matrix,color,true,null,null,tex,alpha,true)
}

function wrapped(tex:Texture,x:f32,y:f32,w:f32,h:f32,angle:f32,color:u32=0xffffff,alpha:f32=1):void {
  const r=Mathf.max(w,h)*.54
  const dx:f32=x<r?width:x>width-r?-width:0,dy:f32=y<r?height:y>height-r?-height:0
  draw(tex,x,y,w,h,angle,color,alpha)
  if(dx!=0)draw(tex,x+dx,y,w,h,angle,color,alpha)
  if(dy!=0)draw(tex,x,y+dy,w,h,angle,color,alpha)
  if(dx!=0&&dy!=0)draw(tex,x+dx,y+dy,w,h,angle,color,alpha)
}

function backdrop():void {
  draw(sky,width*.5,height*.5,Mathf.max(width,height*1.12),Mathf.max(height,width*.47))
  const size=Mathf.min(204,width*.238)
  draw(moon,width*.875,height*.105,size,size*.478,-.33)
  if(horizon===white)return
  draw(horizon,215,height-143,580,444)
  const x:f32=273,y=height-142
  draw(glow,x,y,310,233,0,0xff6f5c,.58)
  draw(glow,x,y,395,9,0,0xffb989,.74)
  draw(glow,x,y,102,90,0,0xffcd87,.98)
  draw(glow,x,y,47,43)
  // Slowly moving pinpoints add a second layer of depth.
  for(let i=0;i<28;i++) {
    const px=(f32((i*271+109)%997)*width/997+(reduced?0:time*f32(i%3+1)*1.5))%width
    const py=f32((i*i*79+11)%499)*height/499
    const t:f32=reduced?.8:.65+.32*Mathf.sin(f32(i*11)+time*1.6)
    draw(glow,px,py,29,29,0,0x46baff,t*.4)
    draw(glow,px,py,4,16,0,0xdcfaff,t)
    draw(glow,px,py,14,4,0,0xdcfaff,t)
  }
}

function drawShip():void {
  const c=Mathf.cos(ship.angle),s=Mathf.sin(ship.angle)
  const w:f32=54+37*intro
  const power:f32=(mode==READY||thrusting?1:.31)*(reduced?1:1+.09*Mathf.sin(time*32))
  const gap=w*.43
  const x=ship.x-c*gap,y=ship.y-s*gap
  wrapped(glow,x,y,w*2,w*1.5,ship.angle,0x136dff,.42+power*.32)
  wrapped(glow,x-c*power*10,y-s*power*10,w*1.8*power,w*.42,ship.angle,0x00eaff)
  wrapped(glow,x,y,w*1.12*power,w*.23,ship.angle)
  wrapped(skiff,ship.x,ship.y,w,w*.833,ship.angle)
  if(shield>0) {
    const pulse:f32=reduced?.7:.65+.28*Mathf.sin(time*19)
    wrapped(glow,ship.x,ship.y,118,118,0,0x1fccff,pulse*.58)
    wrapped(ring,ship.x,ship.y,82,82,0,0x9dfaff,pulse)
  }
  if(cooldown>.08) wrapped(glow,ship.x+c*27,ship.y+s*27,60,35,ship.angle,0xa6ffff)
}

function number(n:i32,places:i32,right:f32,y:f32,size:f32,color:u32=0xffffff):void {
  for(let i=0;i<places;i++) {
    draw(digits[n%10],right-size*.78*(f32(i)+.5),y,size*.8,size,0,color)
    n/=10
  }
}
function prompt(label:Texture,y:f32,w:f32):void {
  const x=width*.5
  w*=uiScale
  draw(glow,x,y,w*2,110,0,0x030819,.9)
  draw(label,x,y,w,13*uiScale)
  const l=w*.5+28
  draw(white,x-l,y,32,2,0,0x71eaff)
  draw(white,x+l,y,32,2,0,0x71eaff)
}
let uiScale:f32=1
function hud():void {
  const x=width*.5,y=height*.5
  if(mode==READY) {
    const w=Mathf.min(602,width*.64)
    draw(title,x,height*.247,w,w*.1333)
    prompt(launch,height*(width<780?.935:.836),153)
    return
  }
  draw(glow,64,15,520,220,0,0x030819,.9)
  draw(glow,width-64,15,520,220,0,0x030819,.9)
  draw(glow,x,15,476,180,0,0x030819,.9)
  draw(hullLabel,22+24*uiScale,24,46*uiScale,12*uiScale,0,0x9fdbff)
  for(let i=0;i<3;i++) {
    const px=f32(i)*31+37
    draw(white,px,44,26,11,0,i>=hull?0x3c4662:hull==1?0xff7056:0x6ef3ff)
  }
  draw(waveLabel,x-17*uiScale,32,57*uiScale,14*uiScale,0,0xb6e6ff)
  number(wave,wave>=100?3:2,x+49*uiScale,32,19*uiScale)
  draw(scoreLabel,width-22-30*uiScale,24,57*uiScale,12*uiScale,0,0x9fdbff)
  number(score,7,width-22,50,21*uiScale)
  if(intermission>0&&mode==PLAY) {
    draw(glow,x,y-90,610,180,0,0x030819)
    draw(clear,x,y-90,244,30,0,0x88f6ff)
  }
  if(mode==OVER||mode==PAUSED) {
    draw(white,x,y,width,height,0,0x030819,.66)
    if(mode==PAUSED) {
      draw(paused,x,y-24,231,45)
      prompt(resume,y+43,166)
    } else {
      draw(lost,x,y-58,340,44,0,0xffad6f)
      draw(record,x-58,y+3,65,18,0,0xb6e6ff)
      number(best,7,x+91,y+3,19)
      prompt(replay,y+70,166)
    }
  }
}

// Give each ore texture its own title-screen zoom. Scaling by radius lets
// edits to a rock's size show up before launch as well as during play.
const previewZoom:f32[]=[2.776,2.347,2.959,2.667,2.529,3.412]
function paint():void {
  backdrop()
  for(let i=0;i<rocks.length;i++) {
    const r=rocks[i]
    const d=r.radius*(2.58*(f32(1)-intro)+previewZoom[r.variant]*intro)
    wrapped(ore[r.variant<ore.length?r.variant:0],r.x,r.y,d,d,r.angle)
  }
  for(let i=0;i<shots.length;i++) {
    const b=shots[i]
    if(b.life<=0) continue
    wrapped(glow,b.x,b.y,93,31,b.angle,0x17ccff)
    wrapped(glow,b.x,b.y,54,10,b.angle)
  }
  for(let i=0;i<sparks.length;i++) {
    const p=sparks[i]
    if(p.life<=0) continue
    const t=Mathf.min(1,p.life*2.6)
    if(p.length==0) {
      const d:f32=186-p.life*420
      draw(glow,p.x,p.y,205,205,0,p.color,t)
      draw(ring,p.x,p.y,d,d,0,p.color,t*.74)
    } else draw(glow,p.x,p.y,p.length*t,6,p.angle,p.color,t)
  }
  if(mode!=OVER)drawShip()
  if(hitFlash>0&&!reduced)draw(white,width*.5,height*.5,width,height,0,0xff3a29,hitFlash)
  hud()
  pass.present()
}

export function start():void {
  window("Drift Belt")
  windowSize(960,616)
  for(let i=0;i<4;i++) {
    const u=f32(i%2),v=f32(i/2),k=i*11
    vertices[k]=u-.5;vertices[k+1]=v-.5
    vertices[k+3]=vertices[k+4]=vertices[k+5]=vertices[k+8]=1
    vertices[k+9]=u;vertices[k+10]=v
  }
  indices[0]=0;indices[1]=2;indices[2]=1;indices[3]=1;indices[4]=2;indices[5]=3
  matrix[10]=matrix[15]=1;matrix[14]=.5
  moon=art.moon()
  ore.push(art.rock(0))
  if(!isDefined(SPARK_NATIVE))while(ore.length<6)prepare()
  for(let i=0;i<10;i++)digits.push(art.label(i.toString()))
  // A bolt lives 1.18 seconds, so even a 0.04 second delay fits 30 slots.
  for(let i=0;i<30;i++)shots.push(new Spark())
  for(let i=0;i<180;i++)sparks.push(new Spark())
  setup()
  text("action","Play")
}

function resize(b:Body,w:f32,h:f32):void {
  b.x*=w/width;b.y*=h/height
}
function fit(aspect:f32):void {
  const w=Mathf.max(560,560*aspect),h=w/aspect
  if(width==w&&height==h)return
  resize(ship,w,h)
  for(let i=0;i<rocks.length;i++)resize(rocks[i],w,h)
  for(let i=0;i<shots.length;i++)resize(shots[i],w,h)
  for(let i=0;i<sparks.length;i++)resize(sparks[i],w,h)
  width=w;height=h
  if(mode==READY)aimAtFirstRock()
}

export function frame(dt:f32,aspect:f32,dx:f32,dy:f32,pressed:i32):void {
  prepare()
  fit(Mathf.max(.1,aspect))
  const sw=surfaceWidth()
  uiScale=sw>0?Mathf.min(1.37,Mathf.max(1,.8*width/sw)):1
  reduced=prefersReducedMotion()
  const turn=i32(keyDown(Key.Right)||keyDown(Key.D))-i32(keyDown(Key.Left)||keyDown(Key.A))
  const thrust=keyDown(Key.Up)||keyDown(Key.W),brake=keyDown(Key.Down)||keyDown(Key.S)
  const firing=keyDown(Key.Space)||pressed!=0,restart=keyDown(Key.R)
  if(restart&&!resetHeld) reset()
  else if(mode==READY&&(turn!=0||thrust||firing))toggle()
  else if(firing&&!fireHeld&&(mode==PAUSED||mode==OVER&&overTime>.45))toggle()
  // A quick tap can start and finish between two physics steps on a fast
  // display. Keep it until the next step has sampled the controls.
  if(mode==PLAY&&firing&&!fireHeld) {
    pendingShot=true;pendingAim=pressed!=0
  }
  fireHeld=firing;resetHeld=restart
  if(mode!=PAUSED) {
    // Limit catch-up after stalls. A 120 Hz fixed step keeps even the fastest
    // bolt from passing straight through a small rock.
    accumulator+=Mathf.min(.08,Mathf.max(0,dt))
    while(accumulator>=STEP) {
      tick(turn,thrust,brake,pressed!=0||pendingAim,firing||pendingShot)
      pendingShot=pendingAim=false
      accumulator-=STEP
    }
  }
  paint()
}
