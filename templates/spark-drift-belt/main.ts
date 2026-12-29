import { window, size as windowSize, text } from "electrobun"
import { Key, keyDown, pointerX, pointerY, surfaceWidth, prefersReducedMotion, IndexedGeometry, Texture, RenderPass } from "electrobun/thunder"
import * as art from "./artwork"

// Remix the flight. Set THRUST to 730 to double the acceleration.
const THRUST: f32 = 365      // Acceleration in world units per second squared
const TURN: f32 = 4.65       // Radians per second when turning with the keys
const DRIFT_DRAG: f32 = 0.16 // Lower for a longer glide. Zero keeps momentum.
const FIRE_DELAY: f32 = 0.14 // Seconds between shots while holding fire

// Design wave one. Each line places one rock at (x, y) from 0 to 1,
// measured from the top left, then sets its size and speed. The optional
// final number turns its path away from the ship by that many radians.
const SMALL = 0, MEDIUM = 1, LARGE = 2
function firstWave(): void {
  openingRock(0.865, 0.445, LARGE,  47) // The ship starts facing this rock.
  openingRock(0.125, 0.445, LARGE,  39)
  openingRock(0.16,  0.81, LARGE,  30)
  openingRock(0.825, 0.81, MEDIUM, 42,  0.61)
  openingRock(0.63,  0.71, SMALL,  51, -1.95)
  openingRock(0.292, 0.54, SMALL,  47,  1.85)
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
let targetX:f32=0, targetY:f32=0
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
  points:i32=0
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

// The first spark of a burst carries its expanding ring and score.
const ION:u32=0x20edff, ROSE:u32=0xff269f, GOLD:u32=0xffb024
function burst(x:f32,y:f32,count:i32,hot:bool,points:i32=0):void {
  for(let i=0;i<count;i++) {
    const p=sparks[nextSpark]
    nextSpark=(nextSpark+1)%sparks.length
    const a=random()*6.2832,speed:f32=44+random()*265
    p.x=x;p.y=y;p.angle=a
    p.vx=Mathf.cos(a)*speed;p.vy=Mathf.sin(a)*speed
    p.life=.24+random()*.47
    p.length=i==0?0:10+random()*35
    if(i==0) { p.life=.38;p.vx=p.vy=0 }
    p.color=hot?(i%3==0?ROSE:i%3==1?GOLD:ION):(i%2==0?ION:ROSE)
    p.points=i==0?points:0
  }
}

function shatter(index:i32,shot:bool):void {
  const r=rocks[index]
  const last=rocks.pop()
  if(index<rocks.length) rocks[index]=last
  const points=shot?(r.size==2?100:r.size==1?150:250):0
  burst(r.x,r.y,16+r.size*9,true,points)
  if(shot) {
    score+=points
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
  shot.x=wrap(ship.x+c*24,width); shot.y=wrap(ship.y+s*24,height)
  // Bolts carry the ship's momentum. Lead a target when drifting sideways.
  shot.vx=c*SHOT_SPEED+ship.vx; shot.vy=s*SHOT_SPEED+ship.vy
  shot.angle=Mathf.atan2(shot.vy,shot.vx)
  shot.life=1.18
  cooldown=Mathf.max(.04,FIRE_DELAY)
}

function steer(turn:i32,thrust:bool,brake:bool,aim:bool):void {
  let engine:f32=thrust?1:0
  if(aim) {
    const dx=targetX*width-ship.x,dy=targetY*height-ship.y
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

// All sprites share one retained quad. Only transforms and tints change.
const INK:u32=0x030508
const pass=new RenderPass(INK)
const vertices=new Float32Array(44),indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices)
const matrix=new Float32Array(16)
const skiff=art.skiff(),life=art.life()
const glow=art.flare(),ring=art.flare(true),white=art.block()
let title=white
const ore:Texture[]=[],chips:Texture[]=[],digits:Texture[]=[]
const hullLabel=art.label("HULL"),waveLabel=art.label("WAVE"),scoreLabel=art.label("SCORE")
const clear=art.label("WAVE CLEAR"),paused=art.label("PAUSED"),lost=art.label("SHIP LOST")
const launch=art.label("PRESS TO START"),record=art.label("BEST")
const replay=art.label("PRESS TO REPLAY"),resume=art.label("PRESS TO RESUME")

// Use heavier strokes on small fragments. Stagger the uploads on the
// desktop interpreter so a frame always stays within the instruction cap.
function prepare():void {
  if(ore.length>=6)return
  ore.push(art.rock(ore.length,false))
  chips.push(art.rock(chips.length,true))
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
  // A fixed star map makes changes in the ship's heading easy to track.
  for(let i=0;i<119;i++) {
    const x=f32((i*271+109)%997)*width/997
    const y=f32((i*i*79+11)%499)*height/499
    if(y<67*uiScale)continue
    const d:f32=i%5==0?2.1:1.45
    draw(white,x,y,d,d,0,0xcad3e0,.29+f32(i%4)*.14)
    if(i%13==0) {
      const t:f32=reduced?.7:.65+.25*Mathf.sin(f32(i)+time*1.6)
      draw(glow,x,y,4,16,0,0xffffff,t)
      draw(glow,x,y,14,4,0,0xffffff,t)
    }
  }
}

function drawShip():void {
  const c=Mathf.cos(ship.angle),s=Mathf.sin(ship.angle)
  const w:f32=51+45*intro
  const power:f32=(mode==READY||thrusting?1:.18)*(reduced?1:1+.12*Mathf.sin(time*27))
  const x=ship.x-c*w*.37,y=ship.y-s*w*.37
  const tail=w*power
  wrapped(glow,x-c*tail*.37,y-s*tail*.37,tail*2.1,w*.81,ship.angle,0x1266ff,.56)
  wrapped(glow,x-c*tail*.27,y-s*tail*.27,tail*1.39,w*.33,ship.angle,ION)
  wrapped(glow,x-c*tail*.12,y-s*tail*.12,tail*.82,w*.17,ship.angle)
  wrapped(skiff,ship.x,ship.y,w,w*.833,ship.angle)
  if(shield>0) {
    const pulse:f32=reduced?.7:.65+.28*Mathf.sin(time*19)
    wrapped(glow,ship.x,ship.y,118,118,0,ION,pulse*.34)
    wrapped(ring,ship.x,ship.y,82,82,0,ION,pulse)
  }
  if(cooldown>.08)wrapped(glow,ship.x+c*24,ship.y+s*24,48,30,ship.angle,ION)
}

function bolt(x:f32,y:f32,a:f32):void {
  draw(glow,x,y,80,26,a,ION,.88)
  draw(glow,x,y,56,10,a)
  wrapped(white,x,y,14,2,a)
}

function number(n:i32,places:i32,right:f32,y:f32,size:f32,color:u32=0xffffff):void {
  for(let i=0;i<places;i++) {
    draw(digits[n%10],right-size*.78*(f32(i)+.5),y,size*.8,size,0,color)
    n/=10
  }
}

function flare(x:f32,y:f32,t:f32,color:u32):void {
  draw(glow,x,y,200,165,0,color,t*.91)
  draw(glow,x,y,155,10,0,GOLD,t)
  draw(glow,x,y,12,121,0,ION,t*.65)
  draw(glow,x,y,50,50,0,0xffffff,t)
}

function trail(x:f32,y:f32,d:f32,a:f32,c:u32,t:f32):void {
  draw(glow,x,y,d*2.4,11,a,c,t*.84)
  draw(white,x,y,d,1.9,a,c,t)
}

// The attract screen previews a shot and its impact on the opening rock.
// No gameplay objects or random numbers are consumed until launch.
function preview():void {
  if(!rocks.length)return
  const r=rocks[0],dx=r.x-ship.x,dy=r.y-ship.y
  const dist=Mathf.sqrt(dx*dx+dy*dy)-r.radius*1.12
  if(dist<105)return
  const c=Mathf.cos(ship.angle),s=Mathf.sin(ship.angle)
  const x=ship.x+c*dist,y=ship.y+s*dist
  const pulse:f32=reduced?.9:.91+.09*Mathf.sin(time*5)
  if(dist>162)bolt(ship.x+c*dist*.54,ship.y+s*dist*.54,ship.angle)
  flare(x,y,pulse,ROSE)
  for(let i=0;i<37;i++) {
    const a=f32(i)*2.4,j=f32((i*23)%17)
    const span:f32=(14+j*3.65+f32(i%4)*6)*pulse
    trail(x+Mathf.cos(a)*span,y+Mathf.sin(a)*span,i%4==0?4:7+j*1.3,a,i%3==0?ROSE:i%3==1?GOLD:ION,pulse)
  }
}

function drawBurst(p:Spark):void {
  const t=Mathf.min(1,p.life*2.6)
  if(p.length>0) {
    trail(p.x,p.y,p.length*t,p.angle,p.color,t)
    return
  }
  const d:f32=186-p.life*420
  if(!reduced) {
    flare(p.x,p.y,t,p.color)
    draw(ring,p.x,p.y,d,d,0,p.color,t*.74)
  }
  if(p.points>0) {
    const size:f32=15*uiScale
    const x=Mathf.max(size*1.4,Mathf.min(width-size*1.4,p.x))
    const y=p.y<105+size*4?p.y+92:p.y-92
    number(p.points,3,x+size*1.17,y+(reduced?0:24*t-12),size)
  }
}

let uiScale:f32=1
function prompt(label:Texture,y:f32):void {
  const x=width*.5,h=Mathf.min(uiScale*18,width*.038),w=f32(label.width)/36*h
  const v:f32=reduced?1:.89+.11*Mathf.sin(time*4)
  draw(label,x,y,w,h,0,0xffffff,v)
  for(let side=-1;side<=1;side+=2) {
    const dx=f32(side)*(w*.5+15*uiScale)
    draw(white,x+dx,y,6*uiScale,6*uiScale,.785,0xffffff,v)
    draw(white,x+dx+f32(side)*24*uiScale,y,24*uiScale,1.6*uiScale,0,0xffffff,v*.65)
  }
}

function hud():void {
  const x=width*.5,y=height*.5,z=uiScale
  const side=z*22,row=z*24,low=z*47
  const faint:u32=0xb6bfcf
  const compact=z>1.23&&height<690
  const line=compact?row+4:low
  if(!compact) {
    draw(scoreLabel,side+28*z,row,58*z,13*z,0,faint)
    draw(hullLabel,width-side-23*z,row,49*z,13*z,0,faint)
  }
  draw(waveLabel,compact?x-21*z:x,compact?line:row,49*z,13*z,0,faint)
  number(score,7,side+110*z,line,20*z)
  number(wave,wave>=100?3:2,x+(wave>=100?23:16)*z+(compact?28*z:0),line,20*z)
  for(let i=0;i<3;i++) {
    const px=width-side-(f32(i)*27+11)*z
    draw(life,px,line,22*z,22*z,0,0xffffff,i<hull?1:.22)
  }
  if(mode==READY) {
    const w=Mathf.min(625,width*.77)
    draw(title,x,height*.227,w,w*.1385)
    prompt(launch,height*(width<735*uiScale?.927:.858))
  }
  if(intermission>0&&mode==PLAY) {
    draw(glow,x,y-90,610,160,0,INK)
    draw(clear,x,y-90,267,30)
  }
  if(mode==OVER||mode==PAUSED) {
    draw(white,x,y,width,height,0,INK,.74)
    if(mode==PAUSED) {
      draw(paused,x,y-31,231,45)
      prompt(resume,y+46)
    } else {
      draw(lost,x,y-82,340,44)
      draw(scoreLabel,x-64*z,y-14*z,76*z,18*z,0,faint)
      number(score,7,x+103*z,y-14*z,19*z)
      draw(record,x-71*z,y+14*z,61*z,18*z,0,faint)
      number(best,7,x+103*z,y+14*z,19*z)
      prompt(replay,y+85)
    }
  }
}

function paint():void {
  backdrop()
  for(let i=0;i<rocks.length;i++) {
    const r=rocks[i],index=r.variant<ore.length?r.variant:0
    const d=r.radius*(2.3+.44*intro)
    wrapped(r.size==SMALL?chips[index]:ore[index],r.x,r.y,d,d,r.angle)
  }
  if(mode==READY)preview()
  for(let i=0;i<shots.length;i++) {
    const b=shots[i]
    if(b.life>0)bolt(b.x,b.y,b.angle)
  }
  for(let i=0;i<sparks.length;i++) {
    const p=sparks[i]
    if(p.life>0)drawBurst(p)
  }
  if(mode!=OVER)drawShip()
  if(hitFlash>0&&!reduced)draw(white,width*.5,height*.5,width,height,0,ROSE,hitFlash*.57)
  hud()
  pass.present()
}

export function start():void {
  window("Drift Belt")
  windowSize(960,616)
  title=art.title()
  for(let i=0;i<4;i++) {
    const u=f32(i%2),v=f32(i/2),k=i*11
    vertices[k]=u-.5;vertices[k+1]=v-.5
    vertices[k+3]=vertices[k+4]=vertices[k+5]=vertices[k+8]=1
    vertices[k+9]=u;vertices[k+10]=v
  }
  indices[0]=0;indices[1]=2;indices[2]=1;indices[3]=1;indices[4]=2;indices[5]=3
  matrix[10]=matrix[15]=1;matrix[14]=.5
  while(ore.length<(isDefined(SPARK_NATIVE)?1:6))prepare()
  for(let i=0;i<10;i++)digits.push(art.label(i.toString()))
  // A bolt lives 1.18 seconds, so even a 0.04 second delay fits 30 slots.
  for(let i=0;i<30;i++)shots.push(new Spark())
  // Even if every fragment and bolt straddles a corner, the 24-rock
  // remix, 30 bolts, 108 sparks and HUD fit Thunder's 1024 draws.
  for(let i=0;i<108;i++)sparks.push(new Spark())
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
  uiScale=sw>0?Mathf.min(Mathf.min(width/435,1.83),Mathf.max(1,.91*width/sw)):1
  reduced=prefersReducedMotion()
  const turn=i32(keyDown(Key.Right)||keyDown(Key.D))-i32(keyDown(Key.Left)||keyDown(Key.A))
  const thrust=keyDown(Key.Up)||keyDown(Key.W),brake=keyDown(Key.Down)||keyDown(Key.S)
  const firing=keyDown(Key.Space)||pressed!=0,restart=keyDown(Key.R)
  if(restart&&!resetHeld) reset()
  else if(mode==READY&&(turn!=0||thrust||firing))toggle()
  else if(firing&&!fireHeld&&(mode==PAUSED||mode==OVER&&overTime>.45))toggle()
  // Capture both the tap and its position. The pointer can move or lift
  // between physics steps, even before a single step has elapsed.
  if(pressed!=0) {
    targetX=(pointerX()+1)*.5
    targetY=(1-pointerY())*.5
  }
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
