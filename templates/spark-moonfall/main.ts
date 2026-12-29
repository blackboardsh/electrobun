import { window, size, text, signal } from "electrobun"
import { IndexedGeometry, Texture, RenderPass, Key, keyDown, pointerX, pointerY,
  surfaceWidth, surfaceHeight, prefersReducedMotion } from "electrobun/thunder"
import * as art from "./artwork"

// Remix the flight. Accelerations are in m/s². Try GRAVITY = 1.2
// for a slower descent, or raise ENGINE for a shorter braking burn.
const GRAVITY: f32 = 2.4
const ENGINE: f32 = 7.2
const STEERING: f32 = 4.2  // side jets, even with the main engine off

// Try padX: -24 on Dawn Sea to move the target to the left.
// X is metres from centre, positive drift moves right in m/s, width is
// metres and fuel is seconds of full thrust. Copy a row to add a site.
const sites: Approach[] = [
  { name: "DAWN SEA",  startX: -11, drift: 2,    padX: 10,  fuel: 7.5, width: 44 },
  { name: "WEST RIM",  startX: 19,  drift: -3.5, padX: -23, fuel: 6.4, width: 39 },
  { name: "ECHO BASE", startX: -27, drift: 1.5, padX: 23,  fuel: 5.7, width: 33 },
]

class Approach {
  name: string = ""
  startX: f32
  drift: f32
  padX: f32
  fuel: f32
  width: f32

  // Both feet span 16 metres. Leave a little clearance, keep the pad in
  // view and make sure an empty tank never causes division by zero.
  prepare(): void {
    this.name = this.name.toUpperCase().slice(0,9)
    this.startX = Mathf.max(-70,Mathf.min(70,this.startX))
    this.padX = Mathf.max(-44,Mathf.min(44,this.padX))
    this.width = Mathf.max(18,Mathf.min(80,this.width))
    this.fuel = Mathf.max(.1,this.fuel)
  }
}

// Keep brake guidance and gauges valid while experimenting.
const gravity = Mathf.max(.1, GRAVITY)
const thrust = Mathf.max(gravity+.1, ENGINE)
const STEP: f32 = 1.0/120
const START: f32 = 62
const SINK: f32 = 4, DRIFT: f32 = 3, TILT: f32 = 10
const RAD: f32 = Mathf.PI/180
const briefing = "Land on the lit pad  ·  Descent ≤ 4 m/s  ·  Drift ≤ 3 m/s  ·  Tilt ≤ 10°"
enum Phase { Ready, Approach, Landed, Crash }
let phase = Phase.Ready, site = 0
let x: f32 = 0, altitude: f32 = 0, vx: f32 = 0, vy: f32 = 0
let fuel: f32 = 0, tilt: f32 = 0, time: f32 = 0, accumulator: f32 = 0
let resultAge: f32 = 0, startX: f32 = 0
let throttle = false, steering = 0, pointerMode = 0
let wasDown = false, wasFlying = false
enum Cue { Coast, Climb, Brake, Release, Empty }
let hint = Cue.Coast
let headline = ""
let reducedMotion = false
let score = 0, award = 0

function message(s: string, warning: bool = false): void {
  text("status",s)
  signal("warning",i32(warning))
  signal("safe",i32(phase == Phase.Landed))
}

function reset(): void {
  const route=sites[site]
  phase=Phase.Ready
  award=0
  x=route.startX
  vx=route.drift
  vy=2
  altitude=START
  fuel=route.fuel
  tilt=accumulator=resultAge=0
  pointerMode=steering=0
  hint=Cue.Coast
  throttle=false
  message(briefing)
  text("button","Launch")
}

function begin(): void {
  phase=Phase.Approach
  text("button","Reset")
}

// The console launches an unpowered approach. An arrow or a press on
// the scene can also take over the controls directly from the hover.
export function action(): void {
  if (phase==Phase.Ready) {
    begin()
    return
  }
  // Commit a landing once. Retrying the same site cannot farm points.
  if (phase==Phase.Landed) {
    site=(site+1)%sites.length
    score=site==0 ? 0 : score+award
  }
  reset()
}

function finish(ok: bool, title: string, detail: string): void {
  phase=ok ? Phase.Landed : Phase.Crash
  throttle=false
  steering=0
  headline=title
  message(detail,!ok)
  text("button",ok ? site==sites.length-1 ? "Replay" : "Next site" : "Retry")
}

function percent(): i32 {
  return i32(Mathf.ceil(fuel*100/sites[site].fuel))
}

function siteNumber(): string {
  return (site<9 ? "0" : "")+(site+1).toString()
}

function contact(): void {
  altitude=0
  const route=sites[site]
  if (Mathf.abs(x-route.padX)+8>route.width*.5)
    finish(false,"OFF TARGET","Both feet need to fit on the lit pad. Steer early to line up.")
  else if (vy>SINK)
    finish(false,"HARD LANDING","Hold thrust sooner. Touch down at 4 m/s or less.")
  else if (Mathf.abs(vx)>DRIFT)
    finish(false,"SIDE IMPACT","Steer against the drift to slow it below 3 m/s.")
  else if (Mathf.abs(tilt)>TILT)
    finish(false,"TIPPED OVER","Release the tilt controls before contact to level out.")
  else {
    // A perfect touchdown earns 1,000 points. Precision is measured
    // against the usable deck after subtracting both landing legs.
    const offset=Mathf.abs(x-route.padX)/(route.width*.5-8)
    const speed=(vy/SINK+Mathf.abs(vx)/DRIFT)*.5
    award=100+i32(Mathf.round(400*(1-offset)+300*(1-speed)+200*fuel/route.fuel))
    const last=site==sites.length-1
    const success=sites.length==3 ? "All three sites reached!" : "Mission complete!"
    finish(true,last ? "MISSION COMPLETE" : "TOUCHDOWN",
      (last ? success : "Pad "+siteNumber()+" secured!") +
      "  ·  "+(score+award).toString()+" pts  ·  "+percent().toString()+"% fuel  ·  "+decimal(vy)+" m/s")
    tilt=0
  }
}

function guidance(): void {
  // Leave time to react, then predict touchdown speed after cutting
  // the engine. A safe reading high above the deck can still be too fast.
  const braking = Mathf.max(.1,thrust*Mathf.cos(tilt*RAD)-gravity)
  const stop = (vy*vy-SINK*SINK)/(2*braking)
  const impactSquared = vy*vy+2*gravity*altitude
  const brake = hint==Cue.Brake ? vy>1 && impactSquared>SINK*SINK-.5 :
    vy>SINK && altitude<stop+vy*.43
  const release = throttle && (hint==Cue.Brake || hint==Cue.Release)
  const cue = fuel<=0 ? Cue.Empty : brake ? Cue.Brake : vy < -1 ? Cue.Climb :
    release ? Cue.Release : Cue.Coast
  if (cue==hint) return
  hint=cue
  if (cue==Cue.Empty) message("Out of fuel. The engine and steering jets are off.",true)
  else if (cue==Cue.Brake) message("Hold thrust to slow your descent to 4 m/s or less.",true)
  else if (cue==Cue.Release) message("Release thrust to coast toward the pad.")
  else if (cue==Cue.Climb) message("Climbing. Release thrust to coast back down.")
  else message(briefing)
}

function fly(dt: f32, burn: bool, turn: i32): void {
  // Reaction jets steer even when the main engine is off. Let go to
  // level the cabin. Momentum carries on until a reverse burn cancels it.
  steering=fuel>0 ? turn : 0
  const goal=f32(steering)*24
  tilt+=Mathf.max(-92*dt,Mathf.min(goal-tilt,92*dt))
  throttle=burn && fuel>0
  const power=throttle ? thrust : f32(0)
  const side=f32(steering)
  fuel=Mathf.max(0,fuel-dt*((throttle ? f32(1) : 0)+Mathf.abs(side)*.12))
  vx+=(side*STEERING+Mathf.sin(tilt*RAD)*power)*dt
  vy+=(gravity-Mathf.cos(tilt*RAD)*power)*dt
  altitude-=vy*dt
  x+=vx*dt
  if (Mathf.abs(x)>72) {
    finish(false,"SIGNAL LOST","Stay in the landing zone. Countersteer to slow your drift.")
  } else if (altitude<=0) contact()
  else guidance()
}

function decimal(n: f32): string {
  const tenths=i32(Mathf.round(Mathf.abs(n)*10))
  return (tenths/10).toString()+"."+(tenths%10).toString()
}

// All scene positions below are logical pixels. The camera adapts to the
// available space without changing metres, speeds or collision boundaries.
const INK: u32=0x040608, WHITE: u32=0xf7fbff, SILVER: u32=0xb7c1c9
const CYAN: u32=0x35fff5, PINK: u32=0xff368d, AMBER: u32=0xffb537
const pass=new RenderPass(INK), m=new Float32Array(16)
const brush=art.brush(), glow=art.glow(), quad=art.quad()
const sky=art.sky(), planet=art.planet(), station=art.station(), hills=art.landscape()
const ship=art.lander(), deck=art.deck(), flame=art.flame(), ring=art.ring()
const mark=art.logo(), font: IndexedGeometry[]=[]
let w: f32=1040, h: f32=590, scale: f32=4, floorY: f32=450
let controlsY: f32=0, keyGap: f32=0, top: f32=0, travel: f32=0
let centre: f32=520, magnification: f32=1
let stacked=false, small=false

function view(aspect: f32): void {
  const sw=surfaceWidth(), sh=surfaceHeight()
  const zoom=Mathf.max(1,Mathf.min(sw/960,sh/550))
  h=sh>0 ? sh/zoom : 590
  w=sw>0 ? sw/zoom : h*aspect
  const fit=Mathf.max(1,Mathf.max(320/w,240/h))
  w=Mathf.round(w*fit)
  h=Mathf.round(h*fit)
  small=w<730
  stacked=small && h>=360
  top=stacked ? 100 : small ? 56 : 76
  controlsY=h-(h>=360 ? 35 : 27)
  keyGap=Mathf.min(148,w*.32)
}

function camera(): void {
  const room=controlsY-top
  const base=Mathf.min(w/168,room/96)
  floorY=controlsY-Mathf.max(48,18*base)
  travel=floorY-top-27*base

  // Ease in around the ship during final approach. The ground and pad
  // share this transform, and the ship never moves out of the frame.
  const close=reducedMotion ? f32(0) : Mathf.min(1,Mathf.max(0,(34-altitude)/28))
  magnification=1+close*close*(3-2*close)*(stacked ? f32(.55) : .26)
  scale=base*magnification
  centre=w*.5-x*(scale-base)
}

function draw(mesh: IndexedGeometry,cx: f32,cy: f32,width: f32,height: f32,
    tint: u32=WHITE,opacity: f32=1,angle: f32=0,texture: Texture | null=brush): void {
  const c=Mathf.cos(angle), s=Mathf.sin(angle)
  m[0]=c*width*2/w
  m[1]=-s*width*2/h
  m[4]=-s*height*2/w
  m[5]=-c*height*2/h
  m[12]=cx*2/w-1
  m[13]=1-cy*2/h
  pass.draw(mesh,m,tint,true,null,null,texture,opacity,true)
}

function box(x: f32,y: f32,width: f32,height: f32,color: u32,opacity: f32=1): void {
  draw(quad,x+width*.5,y+height*.5,width,height,color,opacity,0,null)
}

function line(x: f32,y: f32,u: f32,v: f32,color: u32=WHITE,
    width: f32=1.5,opacity: f32=1): void {
  const a=u-x, b=v-y
  draw(quad,(x+u)*.5,(y+v)*.5,Mathf.sqrt(a*a+b*b)+.5,width*1.38,
    color,opacity,Mathf.atan2(b,a))
}

function spot(cx: f32,cy: f32,size: f32,color: u32,opacity: f32): void {
  draw(quad,cx,cy,size,size,color,opacity,0,glow)
}

function label(s: string,cx: f32,y: f32,height: f32,color: u32=WHITE): void {
  const advance=height*1.08
  let x=cx-f32(s.length-1)*advance*.5
  for (let i=0; i<s.length; i++) {
    const n=art.alphabet.indexOf(s.charAt(i))
    if (n>=0) draw(font[n],x,y,height*.75,height,color)
    x+=advance
  }
}

function background(t: f32): void {
  const height=floorY-top
  draw(sky,w*.5,top+height*.5,Mathf.max(w,710),height)
  for (let i=0;i<11;i++) {
    const x=w*f32(i*37%107+3)/112, y=top+height*f32(i*17%71+10)/100
    const k: f32=1.5+f32(i%3), a: f32=.69+.3*Mathf.cos(t*1.4+f32(i))
    line(x-k,y,x+k,y,WHITE,1.2,a)
    line(x,y-k*1.5,x,y+k*1.5,WHITE,1.2,a)
  }
  const base=site%3
  const z=Mathf.min(w/676,height/306)*(base==2 ? f32(.63) : .86)
  const ex=w*(base==1 ? f32(.81) : .21)
  draw(planet,ex,top+height*.29,260*z,132*z,WHITE,.76,-.34)
  // Compress the horizon vertically in wide windows. Taller phones get
  // a deeper valley and the same uninterrupted view of the descent.
  const landH=Mathf.min(height*.99,Mathf.min(380,w*.58))
  draw(hills,centre,floorY,w*magnification,landH*magnification)
  const sx=centre+w*magnification*(base==1 ? f32(-.38) : .37)
  const k=scale*.25
  const sy=floorY+3*k
  draw(station,sx,sy,92*k,68*k,SILVER)
  spot(sx-42*k,sy-39*k,14*k,PINK,.55+.4*Mathf.cos(3.8*t))
  box(sx-42*k-1,sy-39*k-1,2,2,WHITE)
}

function platform(cx: f32,t: f32): void {
  const half=sites[site].width*scale*.5, k=scale*.25
  draw(deck,cx,floorY,2*half,22*k)
  draw(quad,cx,floorY,half*3,22*k,CYAN,.26,0,glow)
  line(cx-half,floorY,cx+half,floorY,CYAN,2.2)
  for (let side=-1;side<=1;side+=2) {
    const px=cx+f32(side)*half
    const lamp=floorY-14*k
    line(px,floorY+4*k,px,lamp,WHITE,2)
    spot(px,lamp,44*k,CYAN,.86+.14*Mathf.sin(t*6))
    line(px-6*k,lamp,px+6*k,lamp,CYAN,2.5)
    box(px-1.5,lamp-1.5,3,3,WHITE)
    if (phase==Phase.Ready || (phase==Phase.Approach && altitude>16)) {
      const y=floorY-(30+3*Mathf.sin(t*4))*k
      line(cx+f32(side)*10*k,y-8*k,cx,y,CYAN,2.7)
      line(cx+f32(side)*10*k,y-18*k,cx,y-10*k,CYAN,2.7)
    }
  }
}

// A short shower of radial sparks. Each streak follows its own ballistic
// arc. A miss beyond the edge of the valley bursts at the ship's height.
function burst(px: f32,cy: f32,crash: bool): void {
  const age=resultAge
  if (age>=1.6 || reducedMotion) return
  const k=scale*.25
  if (crash && age<.68) {
    const diameter=(f32(58)+age*342)*k
    spot(px,cy,diameter*1.45,PINK,.92-age)
    spot(px,cy,diameter,AMBER,1.24-age*2)
    draw(ring,px,cy,diameter,diameter,PINK,1-age*1.5)
    draw(ring,px,cy,diameter*.71,diameter*.71,CYAN,1-age*1.5)
    draw(quad,px,cy,k*295,k*13,WHITE,1-age*3,0,glow)
  }
  const count=crash ? 61 : 24
  for(let i=0;i<count;i++) {
    const a=f32(i)*2.4
    const v=f32((i*31)%139+92)*(crash ? f32(1.22) : .52)
    const dx=Mathf.cos(a)*v, dy=Mathf.sin(a)*v
    const x=px+dx*age*k, y=cy+(dy+age*142)*age*k
    if (y>floorY+5*k) continue
    const tail=Mathf.min(age,f32(.036)+.01*f32(i%5))
    const c=crash ? (i%3==0 ? CYAN : i%3==1 ? PINK : AMBER) : CYAN
    const brightness=f32(1)-age*.62
    if (i%3!=0) spot(x,y,24*k,c,brightness*.69)
    line(x,y,x-dx*tail*k,y-(dy+age*284)*tail*k,c,2.5*k,brightness)
    box(x-1,y-1,2,2,WHITE,brightness)
  }
}

function flag(px: f32): void {
  const cx=centre+sites[site].padX*scale
  const side=px>cx ? f32(-1) : 1
  const base=cx+side*(sites[site].width*.5+5)*scale
  const rise=reducedMotion ? f32(1) : Mathf.min(1,resultAge*1.7)
  const tip=floorY+(1-15*rise)*scale, end=base+9*side*scale
  line(base,tip,base,floorY+scale,WHITE,2)
  line(base,tip,end,tip,CYAN,2)
  line(base,tip+5*scale,end,tip,CYAN,2)
  spot(base,tip,21,CYAN,.7)
}

// The dashed plumb line shows the current horizontal position. The arrow
// above the cabin grows with drift and shrinks as you countersteer.
function sight(px: f32,feet: f32): void {
  const d=floorY-feet
  const spacing=Mathf.max(9,d/30)
  for(let y=feet+9*scale;y<floorY-6;y+=spacing)
    box(px-.65,y,1.3,3,SILVER,.74)
  if (d>7*scale) line(px-6,floorY-3,px+6,floorY-3,WHITE,2)
  if (Mathf.abs(vx)<.22 || phase!=Phase.Approach) return
  const side=vx<0 ? f32(-1) : 1
  const start=px+side*9*scale
  const end=start+side*Mathf.min(60,6+Mathf.abs(vx)*5)
  const y=feet-15*scale
  const color=Mathf.abs(vx)>DRIFT ? AMBER : SILVER
  line(start,y,end,y,color)
  line(end-side*5,y-4,end,y,color)
  line(end-side*5,y+4,end,y,color)
}

function vehicle(px: f32,feet: f32,t: f32): void {
  const k=scale*.25, cy=feet-43*k
  const angle=tilt*RAD, sn=Mathf.sin(angle), cs=Mathf.cos(angle)
  if (phase==Phase.Crash) {
    burst(px,cy,true)
    return
  }
  if (phase==Phase.Landed) {
    flag(px)
    burst(px,feet,false)
  } else sight(px,feet)
  if (phase==Phase.Ready || throttle) {
    const length=Mathf.min(floorY-feet+14*k,(49+4*Mathf.sin(32*t)+3*Mathf.cos(t*51))*k)
    const nozzleX=px-sn*k*29, nozzleY=cy+cs*k*29
    const fx=nozzleX-sn*length*.5, fy=nozzleY+cs*length*.5
    spot(fx,fy,114*k,PINK,.79)
    spot(fx,fy,64*k,AMBER,.92)
    draw(flame,nozzleX,nozzleY,24*k,length,AMBER,1,angle)
    draw(flame,nozzleX,nozzleY,14*k,length*.54,WHITE,1,angle)
    for(let i=0;i<9;i++) {
      const f=(f32(i)*.37+t*2.7)%1
      const side=(f32(i%2)*2-1)*(6+8*f)*k
      const x=fx+side*cs-sn*f*length, y=fy+side*sn+cs*f*length
      if (y<floorY) line(x,y,x-sn*k*6,y+cs*k*6,i%3==0 ? PINK : AMBER,1.5,1-f)
    }
    if (altitude<10) {
      const intensity=f32(1)-altitude/10
      draw(quad,px,floorY,188*k,41*k,AMBER,intensity,0,glow)
      for(let i=0;i<18;i++) {
        const f=(f32(i)*.323+t*2.8)%1
        const x=px+f*f32(i%2==1 ? 92 : -92)*k
        const y=floorY-f*f32(i%5+4)*k
        line(x,y,x+6*k,y,i%3==0 ? WHITE : AMBER,1.7,intensity*(1-f))
      }
    }
  }
  if (steering!=0) {
    const side=-f32(steering)
    const u=px+(36*side*cs+6*sn)*k, v=cy+(36*side*sn-6*cs)*k
    spot(u,v,46*k,CYAN,.81)
    draw(flame,u,v,10*k,21*k,CYAN,1,angle-side*1.5708)
  }
  draw(ship,px,cy,90*k,86*k,WHITE,1,angle)
  const sx=px-(15*cs-39*sn)*k, sy=cy-(39*cs+15*sn)*k
  spot(sx,sy,18*k,PINK,.7+.29*Mathf.cos(t*5))
  box(sx-1,sy-1,2,2,WHITE)
}

function gauge(name: string,value: string,unit: string,x: f32,color: u32): void {
  const h=small ? (value.length>=5 ? f32(10) : 13) : (w<830 ? f32(15) : 19)
  const suffix=f32(unit.length)*10
  label(name,x,top-(small ? 41 : 55),small ? 9 : 11,SILVER)
  label(value,x-suffix*.5,top-(small ? 17 : 25),h,color)
  if(unit.length) label(unit,x+f32(value.length)*h*.54+2,top-21,9,SILVER)
}

function instruments(): void {
  const showTitle=stacked || !small
  if (showTitle) {
    const cx=stacked ? f32(86) : 112
    draw(mark,cx,stacked ? 22 : 24,stacked ? 137 : 178,stacked ? 19 : 24)
    label(siteNumber()+" / "+sites[site].name,stacked ? w-84 : cx,stacked ? 22 : 55,
      stacked ? 9 : 10,SILVER)
  }
  const left=small ? f32(4) : 224, col=(w-left-4)/5
  const ok=phase==Phase.Landed
  gauge(small ? "ALT" : "ALTITUDE",i32(Mathf.ceil(altitude)).toString(),small ? "" : "M",left+col*.5,WHITE)
  const unit=small ? "" : "M/S"
  gauge(vy<0 && !ok ? "RISE" : small ? "SINK" : "DESCENT",decimal(ok ? 0 : vy),unit,
    left+col*1.5,vy>SINK && !ok ? AMBER : WHITE)
  const sign=ok || Mathf.abs(vx)<.1 ? "" : vx<0 ? "<" : ">"
  gauge("DRIFT",sign+decimal(ok ? 0 : vx),unit,left+col*2.5,Mathf.abs(vx)>DRIFT ? AMBER : WHITE)
  gauge("TILT",(Mathf.abs(tilt)<1 ? "" : tilt<0 ? "<" : ">")+i32(Mathf.round(Mathf.abs(tilt))).toString(),
    small ? "" : "DEG",left+col*3.5,Mathf.abs(tilt)>TILT ? AMBER : WHITE)
  const right=left+col*4.5
  label("FUEL",right,top-(small ? 41 : 55),small ? 9 : 11,SILVER)
  const bar=Mathf.min(9,Mathf.floor((col-10)/10)), n=percent()
  for(let i=0;i<10;i++)
    box(right+f32(i-5)*bar,top-(small ? 24 : 35),bar-1.5,small ? 14 : 20,
      n>i*10 ? n>20 ? WHITE : PINK : 0x343b40)
  line(14,top,w-14,top,SILVER,1,.5)
}

function key(cx: f32,name: string,on: bool,dir: i32): void {
  const cy=controlsY, half=keyGap*.5-5
  const l=cx-half,r=cx+half,y=cy-20,b=cy+20
  const color=on ? WHITE : dir==0 ? WHITE : SILVER
  box(l,y,r-l,40,on ? WHITE : INK)
  line(l,y+6,l+6,y,color)
  line(l+6,y,r,y,color)
  line(r,y,r,b-6,color)
  line(r,b-6,r-6,b,color)
  line(r-6,b,l,b,color)
  line(l,b,l,y+6,color)
  const h=small ? f32(10) : 12
  label(name,cx+9,cy,h,on ? INK : color)
  const ax=cx-f32(name.length)*h*.54-3
  const dx=f32(dir)*5, dy=dir==0 ? f32(-5) : 0
  for (let i=-1;i<=1;i+=2)
    line(ax-dx*.6-f32(i)*dy,cy-dy*.6+f32(i)*dx,ax+dx,cy+dy,on ? INK : color,2)
}

function controls(): void {
  const mid=w*.5
  const complete=phase==Phase.Landed
  box(0,controlsY-26,w,h-controlsY+26,INK,.93)
  if (phase==Phase.Crash || complete) {
    const c=complete ? CYAN : PINK
    const size=Mathf.min(32,(w-24)/f32(headline.length)*.9)
    const cy=top+(floorY-top)*.31
    box(0,cy-32,w,76,INK,.91)
    label(headline,mid,cy-9,size,c)
    const prompt=complete ? "+"+award.toString()+"   SCORE "+(score+award).toString() :
      "TAP OR SPACE TO RETRY"
    label(prompt,mid,cy+25,small ? 10 : 13,WHITE)
  } else if (phase==Phase.Approach && hint!=Cue.Coast && (hint!=Cue.Climb || throttle)) {
    const y=altitude>START-8 ? controlsY-50 : top+20
    const cut=hint==Cue.Release || hint==Cue.Climb
    box(mid-82,y-13,164,26,INK,.94)
    label(cut ? "RELEASE" : hint==Cue.Empty ? "EMPTY TANK" : "^ BRAKE",mid,y,13,cut ? CYAN : AMBER)
  }
  if (phase==Phase.Crash || complete) {
    const name=complete ? site==sites.length-1 ? "REPLAY" : "NEXT SITE" : "RETRY"
    box(mid-86,controlsY-21,172,42,WHITE)
    label(name,mid,controlsY,13,INK)
    return
  }
  key(mid-keyGap,"LEFT",steering<0,-1)
  key(mid,"THRUST",throttle,0)
  key(mid+keyGap,"RIGHT",steering>0,1)
}

function paint(): void {
  camera()
  const t=reducedMotion ? f32(0) : time
  const px=centre+x*scale
  const feet=floorY-travel*Mathf.min(1,altitude/START)
  background(t)
  platform(centre+sites[site].padX*scale,t)
  vehicle(px,feet,t)
  instruments()
  controls()
  pass.present()
}

export function start(): void {
  window("Moonfall")
  size(1040,648)
  for (let i=0; i<sites.length; i++) sites[i].prepare()
  m[10]=m[15]=1
  m[14]=.5
  for (let i=0; i<art.alphabet.length; i++) font.push(art.glyph(i))
  reset()
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  reducedMotion=prefersReducedMotion()
  view(aspect)
  const down=keyDown(Key.Down) || keyDown(Key.R)
  if (down && !wasDown) reset()
  wasDown=down

  // Press anywhere to fire. Drag from the point of contact to steer,
  // or use either side button for a correction without the main engine.
  let turn=i32(keyDown(Key.Right) || keyDown(Key.D))-i32(keyDown(Key.Left) || keyDown(Key.A))
  const px=(pointerX()+1)*w*.5, py=(f32(1)-pointerY())*h*.5
  if (!pressed) pointerMode=0
  else if (pointerMode==0) {
    startX=px
    pointerMode=Mathf.abs(py-controlsY)<32 && Mathf.abs(px-w*.5)>keyGap*.5 &&
      Mathf.abs(px-w*.5)<keyGap*1.5 ? 2 : 1
  }
  if (pointerMode==2) turn=px<w*.5 ? -1 : 1
  if (pointerMode==1 && Mathf.abs(px-startX)>18) turn=px<startX ? -1 : 1

  const burn=keyDown(Key.Space) || keyDown(Key.Up) || keyDown(Key.W) || pointerMode==1
  const active=burn || turn!=0
  if (active && !wasFlying) {
    if (phase==Phase.Ready) begin()
    else if ((phase==Phase.Landed || phase==Phase.Crash) && resultAge>.35) action()
  }
  wasFlying=active

  // Cap catch-up work after a long frame, then integrate at 120 Hz.
  accumulator+=Mathf.min(.08,Mathf.max(0,dt))
  while (accumulator>=STEP) {
    time+=STEP
    if (phase==Phase.Approach) fly(STEP,burn,turn)
    if (phase==Phase.Crash || phase==Phase.Landed) resultAge+=STEP
    accumulator-=STEP
  }
  paint()
}
