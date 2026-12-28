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
enum Cue { Coast, Climb, Brake, Empty }
let hint = Cue.Coast
let headline = ""
let reducedMotion = false

function message(s: string, warning: bool = false): void {
  text("status",s)
  signal("warning",i32(warning))
  signal("safe",i32(phase == Phase.Landed))
}

function reset(): void {
  const route=sites[site]
  phase=Phase.Ready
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
  if (phase==Phase.Landed) site=(site+1)%sites.length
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
    const last=site==sites.length-1
    const success=sites.length==3 ? "All three sites reached!" : "Mission complete!"
    finish(true,last ? "MISSION COMPLETE" : "TOUCHDOWN",
      (last ? success : "Pad "+siteNumber()+" secured!") +
      "  ·  "+percent().toString()+"% fuel left  ·  "+decimal(vy)+" m/s at contact")
    tilt=0
  }
}

function guidance(): void {
  // Warn a little before the last possible braking point. Leave the cue
  // up during the burn until the speed returns to a safe range.
  const stop = (vy*vy-SINK*SINK)/(2*(thrust-gravity))
  const brake = vy>SINK && (hint==Cue.Brake || altitude<stop+vy*.32)
  const cue = fuel<=0 ? Cue.Empty : brake ? Cue.Brake : vy < -1 ? Cue.Climb : Cue.Coast
  if (cue==hint) return
  hint=cue
  if (cue==Cue.Empty) message("Out of fuel. The engine and steering jets are off.",true)
  else if (cue==Cue.Brake) message("Hold thrust to slow your descent to 4 m/s or less.",true)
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

// Everything below is a view of the simulation. Resizing never changes
// the flight path. The pixel grid uses integer magnification where possible.
const pass=new RenderPass(0x050b18)
const vertices=new Float32Array(44), indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices), m=new Float32Array(16)
const sky=art.sky(), glow=art.glow(), star=art.star(), ship=art.lander()
const deck=art.deck(), flame=art.flame(), station=art.station(), mark=art.logo()
// Painting the globe and the terrain in separate calls keeps each
// invocation below the native guest's instruction budget.
let earth: Texture | null=null, veil: Texture | null=null
let land: Texture | null=null
const font: Texture[]=[]
const WHITE: u32=0xf1f6ff, MUTED: u32=0x9fbae0, MINT: u32=0x70ffce
const AMBER: u32=0xffb04c, CORAL: u32=0xff7551, INK: u32=0x070d1e
let w: f32=520, h: f32=295, scale: f32=1, floorY: f32=225
let controlsY: f32=0, keyGap: f32=0, travel: f32=0
let tiny=false, stacked=false

function view(aspect: f32): void {
  const sw=surfaceWidth(), sh=surfaceHeight()
  const zoom=Mathf.max(2,Mathf.floor(Mathf.min(sw/405,sh/242)))
  h=sh>0 ? sh/zoom : 295
  w=sw>0 ? sw/zoom : h*aspect
  const fit=Mathf.max(1,Mathf.max(172/w,163/h))
  w=Mathf.round(w*fit)
  h=Mathf.round(h*fit)
  tiny=w<447
  stacked=w<350 && h>=215
  const top=stacked ? f32(70) : tiny ? f32(44) : f32(52)
  scale=Mathf.min(w/340,(h-top)/231)
  floorY=h-Mathf.max(43,64*scale)
  travel=Mathf.max(32,floorY-top-43*scale)
  controlsY=h-22
  keyGap=Mathf.min(84,w*.32)
}

function sprite(tex: Texture | null, cx: f32, cy: f32, width: f32, height: f32,
    tint: u32=0xffffff, opacity: f32=1, angle: f32=0): void {
  const c=Mathf.cos(angle), s=Mathf.sin(angle)
  m[0]=c*width*2/w
  m[1]=-s*width*2/h
  m[4]=-s*height*2/w
  m[5]=-c*height*2/h
  m[12]=cx*2/w-1
  m[13]=1-cy*2/h
  pass.draw(quad,m,tint,true,null,null,tex,opacity,true)
}

function box(x: f32,y: f32,width: f32,height: f32,c: u32,opacity: f32=1): void {
  sprite(null,x+width*.5,y+height*.5,width,height,c,opacity)
}

function label(s: string, x: f32, y: f32, color: u32, k: f32=1, centered: bool=false): void {
  if (centered) x-=f32(s.length*6-1)*k*.5
  x=Mathf.round(x)
  y=Mathf.round(y)
  for (let i=0; i<s.length; i++) {
    const n=art.alphabet.indexOf(s.charAt(i))
    if (n>=0) sprite(font[n],x+k*2.5,y+k*3.5,5*k,7*k,color)
    x+=6*k
  }
}

function spot(cx: f32, cy: f32, r: f32, c: u32, opacity: f32=1): void {
  sprite(glow,cx,cy,r,r,c,opacity)
}

function background(t: f32): void {
  const skyH=floorY-5*scale
  sprite(sky,w*.5,skyH*.5,w,skyH)
  sprite(veil,w*.62+Mathf.sin(t*.05)*4,skyH*.53,w*.9,skyH*.9)
  for (let i=0; i<13; i++) {
    const u=f32(i*271%467+19)/510, v=f32(i*29%113+51)/181
    const k=f32((i%3)*2+5)
    sprite(star,w*u,skyH*v,k,k,0xdbfaff,.62+.33*Mathf.sin(t*1.7+f32(i)))
  }
  const backdrop=site%3
  const ex=w*(backdrop==1 ? f32(.76) : .21)
  const ey=Mathf.max(53*scale+(stacked ? 51 : tiny ? 34 : 40),skyH*.475)
  const z=scale*(backdrop==2 ? f32(.69) : .91)
  spot(ex,ey,z*238,0x2355cd,.64)
  sprite(earth,ex,ey,113*z,113*z)

  const baseY=floorY+9*scale
  box(0,baseY,w,h-baseY,0x192342)
  const landW=Mathf.max(w,f32(art.TERRAIN_W)*scale)
  const shift=(w-landW)*(.5+f32(backdrop)*.14)
  if (land===null) land=art.landscape()
  sprite(land,shift+landW*.5,baseY-8.5*scale,landW,151*scale)
  const sx=w*(backdrop==1 ? f32(.15) : .85)
  sprite(station,sx,baseY-34*scale,87*scale,44*scale)
  spot(sx-12*scale,baseY-39*scale,9*scale,0xff3519,.67+.33*Mathf.cos(t*4))
}

function platform(cx: f32, t: f32): void {
  const half=sites[site].width*scale
  sprite(glow,cx,floorY+10*scale,half*3,19*scale,INK,.9)
  sprite(deck,cx,floorY+6.5*scale,half*2,13*scale)
  for (let side=-1; side<=1; side+=2) {
    const px=cx+f32(side)*(half+1)
    box(px-1,floorY-9*scale,2,17*scale,INK)
    box(px-1,floorY-8*scale,2,4*scale,MINT)
    spot(px,floorY-8*scale,27*scale,0x00ffd9,.80+Mathf.sin(t*5)*.19)
    sprite(star,px,floorY-9*scale,7,7,MINT)
  }
  if (phase==Phase.Ready || (altitude>18 && phase==Phase.Approach)) {
    const y=floorY-(18+2*Mathf.sin(t*4))*scale
    spot(cx,y,50*scale,INK,.85)
    for (let j=0; j<2; j++) for (let i=-6; i<=6; i++) {
      box(cx+f32(i)*scale,y-f32(j*6+abs(i))*scale,1.3*scale,3*scale,MINT)
    }
  }
}

function dust(px: f32, age: f32, explosion: bool): void {
  if (age>=1.6 || reducedMotion) return
  for (let i=0; i<48; i++) {
    const a=f32(i)*5.8
    const v=f32((i*31)%57+19)
    const dx=Mathf.cos(a)*v*age
    const dy=age*(f32(explosion ? 1.5 : .45)*v - age*52)
    if (dy<0) continue
    const k=f32(i%3+1)
    sprite(null,px+dx*scale,floorY-dy*scale,k*scale,k*scale,
      explosion ? i%2==0 ? AMBER : CORAL : 0xdde9ff, 1-age*.66,a+age*5)
  }
  if (explosion) {
    spot(px,floorY-12*scale,137*scale,0xff703f,1.3-age*1.4)
    spot(px,floorY-12*scale,82*scale,0xffe393,1.2-age*2)
  }
}

function flag(px: f32): void {
  const direction=px>w*.5+sites[site].padX*scale*2 ? f32(-1) : 1
  const base=w*.5+(sites[site].padX*2+direction*(sites[site].width+8))*scale
  const rise=reducedMotion ? f32(1) : Mathf.min(1,resultAge*1.7)
  const tip=floorY+(7-37*rise)*scale
  box(base,tip,2*scale,floorY+7*scale-tip,WHITE)
  box(base,tip,18*direction*scale,11*scale,CORAL)
  box(base,tip+3*scale,18*direction*scale,5*scale,WHITE)
  box(base,tip+4*scale,18*direction*scale,3*scale,AMBER)
  sprite(star,base,tip,8,8,WHITE)
}

function vehicle(px: f32, feet: f32, t: f32): void {
  const hover=phase==Phase.Ready
  const k=scale
  const angle=tilt*RAD
  const sn=Mathf.sin(angle), cs=Mathf.cos(angle)
  const cy=feet-21.5*k
  const firing=hover || (phase==Phase.Approach && throttle)
  sprite(glow,px,floorY+5*k,k*70,k*13,0x040718,.75)
  if (phase==Phase.Crash) {
    dust(px,resultAge,true)
    return
  }
  if (phase==Phase.Landed) {
    flag(px)
    dust(px,resultAge,false)
  }
  if ((phase==Phase.Approach && altitude>14) || hover) {
    const dots=i32((floorY-feet)/k/7)
    for (let i=4; i<min(dots,100); i++) {
      box(px-.5,feet+f32(i*7)*k,1,3*k,0xbce6ff,.78)
    }
    box(px-5*k,floorY-k,10*k,2*k,WHITE,.85)
  }
  if (firing) {
    const length=Mathf.min(floorY-feet+12*k,(23+2*Mathf.sin(32*t)+Mathf.cos(t*51))*k)
    const offset=k*14+length*.5
    spot(px-sn*offset,cy+cs*offset,3*length,0xff631d,.74)
    sprite(flame,px-sn*offset,cy+cs*offset,14*k,length,0xffffff,1,angle)
    if (altitude<9) {
      const intensity=f32(1)-altitude/9
      sprite(glow,px,floorY+1,95*k,22*k,0xff9441,intensity)
      for (let i=0; i<13; i++) {
        const f: f32=(f32(i)*.323+t*2.8)%1
        box(px+f*f32(i%2==1?43:-43)*k,floorY-5*f*k,3,1,WHITE,intensity*(f32(1)-f))
      }
    }
  }
  if (steering!=0) {
    const side=-f32(steering)
    sprite(flame,px+22*k*side*cs,cy+22*k*side*sn,5*k,11*k,
      0xffffff,.9,angle-side*1.5708)
  }
  sprite(ship,px,cy,45*k,43*k,0xffffff,1,angle)
  // A blinking navigation light on the VHF whip.
  spot(px-(8*cs-18*sn)*k,cy-(18*cs+8*sn)*k,11*k,CORAL,.7+.29*Mathf.cos(t*5))
}

function gauge(title: string, value: string, unit: string, cx: f32, color: u32,
  arrow: string=""): void {
  const y=stacked ? f32(28) : 13
  label(title,cx,y,MUTED,1,true)
  const n=tiny ? f32(1) : 2
  const wide=f32(value.length*6-1)*n
  const left=cx-(wide+(unit.length>0 ? f32(unit.length*6+2) : 0))*.5
  label(value,left,y+12,color,n)
  label(unit,left+wide+3,y+12+7*(n-1),MUTED)
  label(arrow,left-8,y+12+4*(n-1),color)
}

function instruments(): void {
  const logo=w>=350
  if (stacked || logo) {
    const offset=stacked ? Mathf.max(7,Mathf.round((w-168)*.5)) : f32(14)
    sprite(mark,offset+50,stacked ? 12 : 18,102,19)
    label(siteNumber()+(stacked ? " " : " / ")+sites[site].name,
      stacked ? offset+100 : offset,stacked ? 9 : 31,AMBER)
  }
  const left=logo ? f32(119) : 4
  const col=(w-left-4)/5
  const ok=phase==Phase.Landed
  gauge(tiny ? "ALT" : "ALTITUDE",i32(Mathf.ceil(altitude)).toString(),"M",left+col*.5,WHITE)
  gauge(vy<0 && !ok ? "RISE" : tiny ? "SINK" : "DESCENT",decimal(ok ? 0 : vy),tiny ? "" : "M/S",
    left+col*1.5,vy>SINK ? CORAL : MINT)
  gauge("DRIFT",decimal(ok ? 0 : vx),tiny ? "" : "M/S",left+col*2.5,
    Mathf.abs(vx)>DRIFT ? CORAL : MINT,ok || Mathf.abs(vx)<.1 ? "" : vx<0 ? "<" : ">")
  gauge("TILT",i32(Mathf.round(Mathf.abs(tilt))).toString(),tiny ? "" : "DEG",left+col*3.5,
    Mathf.abs(tilt)>TILT ? CORAL : MINT,Mathf.abs(tilt)<1 ? "" : tilt<0 ? "<" : ">")
  const right=w-(tiny ? 4 : 10)-col*.5
  const y=stacked ? f32(28) : 13
  label("FUEL",right,y,MUTED,1,true)
  const bar=Mathf.min(5,Mathf.floor((col-4)/10))
  const n=percent()
  for (let i=0;i<10;i++) {
    box(right+f32(i-5)*bar,y+12,bar-1,tiny ? 7 : 14,
      n>i*10 ? n>20 ? AMBER : CORAL : 0x2d3b58)
  }
}

function key(cx: f32, symbol: string, name: string, on: bool, thrust: bool): void {
  const width=keyGap-6, top=controlsY-13+(on ? 2 : 0)
  const color=thrust ? AMBER : MUTED
  const fg=on || thrust ? INK : WHITE
  const edge=cx-width*.5
  // A stepped bevel and a shorter travel when pressed.
  box(edge+1,top+2,width-2,on ? 23 : 25,INK)
  box(edge+2,top,width-4,24,on ? WHITE : color)
  box(edge,top+2,width,20,on ? WHITE : color)
  box(edge+1,top+2,width-2,20,on ? WHITE : thrust ? AMBER : 0x111d34)
  box(edge+2,top+1,width-4,1,on ? WHITE : thrust ? 0xffdb88 : 0x43587a)
  box(edge+2,top+22,width-4,1,on ? MUTED : thrust ? 0xcb7224 : INK)
  const x=cx-f32(name.length*6+9)*.5
  label(symbol,x,top+9,fg)
  label(name,x+11,top+9,fg)
}

function controls(): void {
  const mid=w*.5
  const complete=phase==Phase.Landed
  if (phase==Phase.Crash || complete) {
    const c=complete ? MINT : CORAL
    const size=Mathf.min(3,Mathf.floor((w-24)/f32(headline.length*6)))
    const top=h*.29
    box(0,top-11,w,32+7*size,INK,.9)
    label(headline,mid,top,c,size,true)
    label(complete ? site==sites.length-1 ? "SPACE TO REPLAY" : "SPACE FOR NEXT SITE" :
      "SPACE TO RETRY",mid,top+7*size+7,WHITE,1,true)
  } else if (phase==Phase.Approach && (hint==Cue.Brake || hint==Cue.Empty)) {
    const y=hint==Cue.Empty ? controlsY-34 : stacked ? f32(53) : 46
    box(mid-36,y,72,15,INK,.89)
    label(hint==Cue.Empty ? "EMPTY TANK" : "^ BRAKE",mid,y+4,CORAL,1,true)
  }
  key(mid-keyGap,"<","LEFT",steering<0,false)
  key(mid,"^","THRUST",throttle,true)
  key(mid+keyGap,">","RIGHT",steering>0,false)
}

function paint(): void {
  const t=reducedMotion ? f32(0) : time
  const px=w*.5+x*scale*2
  const feet=floorY-travel*Mathf.min(1.04,altitude/START)
  background(t)
  box(0,0,w,stacked ? 50 : tiny ? 37 : 43,INK,.63)
  platform(w*.5+sites[site].padX*scale*2,t)
  vehicle(px,feet,t)
  instruments()
  controls()
  pass.present()
}

export function start(): void {
  window("Moonfall")
  size(1040,648)
  for (let i=0; i<sites.length; i++) sites[i].prepare()
  earth=art.earth()
  veil=art.nebula()
  for (let i=0; i<4; i++) {
    const u=f32(i%2), v=f32(i/2), k=i*11
    vertices[k]=u-.5
    vertices[k+1]=v-.5
    vertices[k+3]=vertices[k+4]=vertices[k+5]=vertices[k+8]=1
    vertices[k+9]=u
    vertices[k+10]=v
  }
  indices[0]=0; indices[1]=2; indices[2]=1
  indices[3]=1; indices[4]=2; indices[5]=3
  m[10]=m[15]=1
  m[14]=.5
  for (let i=0; i<art.alphabet.length; i++) font.push(art.glyph(i))
  reset()
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  view(aspect)
  reducedMotion=prefersReducedMotion()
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
    pointerMode=Mathf.abs(py-controlsY)<17 && Mathf.abs(px-w*.5)>keyGap*.5 &&
      Mathf.abs(px-w*.5)<keyGap*1.5 ? 2 : 1
  }
  if (pointerMode==2) turn=px<w*.5 ? -1 : 1
  if (pointerMode==1 && Mathf.abs(px-startX)>11) turn=px<startX ? -1 : 1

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
