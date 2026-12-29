import { signal, size, text, window } from "electrobun"
import { IndexedGeometry, Key, RenderPass, Texture, keyDown, pointerX, pointerY, prefersReducedMotion, surfaceWidth } from "electrobun/thunder"
import * as art from "./artwork"

// Draw the first stage here. A dot leaves a gap and * makes a gold star.
// Blast colors: r red, o orange, y yellow, g green, c cyan, b blue, v violet, p pink.
// Use capital letters for stars in those colors.
const firstLevel: string[] = [
  "...rrrrrrr...",
  ".rooooooooor.",
  "rooYyyyyyYoor",
  "oyyggGgGggyyo",
  ".ygcccccccgy.",
  "..gcBbbbBcg..",
  "....BvvvB....",
  "......p......",
]

// Try "*************" instead of the bottom tip for a chain reaction.
const PADDLE_WIDTH: f32 = 156  // Try 312 for an easier catch.
const LAUNCH_SPEED: f32 = 448  // Try 224 for a slower first serve.

const levels: string[][] = [
  firstLevel,
  [
    "..cc.....cc..",
    ".cCbc...cbCc.",
    "cbbvbc.cbvbbc",
    "bbvvVbcbVvvbb",
    ".vvppvbvppvv.",
    "..ppPpvpPpp..",
    "...rrppprr...",
    "....ooroo....",
  ],
  [
    "r....ccc....r",
    "roy..gGg..yor",
    "oOygcgygcgyOo",
    ".ygcbByBbcgy.",
    "...bvpopvb...",
    "..vVpprppVv..",
    ".vpp..R..ppv.",
    ".pp...r...pp.",
  ],
  [
    "bbccgg.ggccbb",
    ".bCcg...gcCb.",
    "..bc..y..cb..",
    "b..c.yYy.c..b",
    "vb..yoOoy..bv",
    "pVb..oro..bVp",
    ".pvb..r..bvp.",
    "..pvVb.bVvp..",
  ],
  [
    "..vv..p..vv..",
    ".vVbpprppbVv.",
    ".vbcprorpcbv.",
    "..cgPoyoPgc..",
    ".bcgyoOoygcb.",
    "vbCgYoroYgCbv",
    ".bc..prp..cb.",
    ".v...vVv...v.",
  ],
]

const CYAN: u32 = 0x09eeff, PINK: u32 = 0xff32bc, GOLD: u32 = 0xffc12d
const W: f32 = 900
const R: f32 = 9
const halfPad = clamp(PADDLE_WIDTH, 60, 360) * .5
const STEP: f32 = 1.0/120
const READY = 0, PLAY = 1, PAUSED = 2, CLEAR = 3, OVER = 4, WON = 5
let state = READY, level = 0, lives = 3, score = 0, combo = 0, remaining = 0
let bestScore=0, charged=false, scoreChanged=false
let height: f32 = 550, viewWidth: f32 = W, rowGap: f32 = 33
let pad: f32 = 450, target: f32 = 450, padY: f32 = 506, bounce: f32 = 0
let x: f32 = 450, y: f32 = 480, vx: f32 = 0, vy: f32 = 0, speed: f32 = 0
let time: f32 = 0, accumulator: f32 = 0, lastMouse: f32 = 0
let ink: f32 = 1
let keyHeld = false, pointerHeld = false, reduced = false

class Brick {
  gone: bool = false
  fuse: f32 = 0
  constructor(public col: i32, public row: i32, public color: i32, public star: bool) {}
  get x(): f32 { return 450 + f32(this.col-6)*65 }
  get y(): f32 { return (1.32+f32(this.row))*rowGap }
}

class Spark {
  x: f32 = 0
  y: f32 = 0
  vx: f32 = 0
  vy: f32 = 0
  life: f32 = 0
  color: u32 = 0
  ring: bool = false
  angle: f32 = 0
}
const bricks: Brick[] = [], sparks: Spark[] = []
const trailX = new Float32Array(18), trailY = new Float32Array(18)
let nextSpark = 0, trail = 0

function clamp(v: f32, low: f32, high: f32): f32 {
  return Mathf.max(low, Mathf.min(high,v))
}

function padded(n: i32): string {
  const s=n.toString()
  return "000000".slice(s.length)+s
}

function showScore(): void {
  text("points",padded(score))
  text("best",padded(bestScore))
  scoreChanged=false
}

function showLives(): void {
  signal("one", lives>0 ? 1 : 0)
  signal("two", lives>1 ? 1 : 0)
  signal("three", lives>2 ? 1 : 0)
  text("livesLabel", lives.toString() + (lives==1 ? " life" : " lives"))
}

function hint(): void {
  const streak = state==PLAY && combo>1
  const plain = state==READY || (state==PLAY && !streak && !charged)
  signal("emphasis", plain ? 0 : 1)
  text("message", state==READY ? "Stars blast nearby bricks" :
    plain ? "Hit the ceiling to charge" :
    state==PLAY && charged ? "Blast charged" :
    streak ? combo.toString() + " in a row" :
    state==OVER ? "Game over" : state==WON ? "All stages clear!" :
    state==CLEAR ? "Stage clear!" : "Paused")
}

function setState(mode: i32): void {
  state=mode
  signal("playing", mode==PLAY ? 1 : 0)
  text("button", mode==READY ? "Launch" : mode==PLAY ? "Pause" :
    mode==PAUSED ? "Resume" : mode==CLEAR ? "Next stage" : "Play again")
  hint()
}

function catchBall(): void {
  charged=false
  x=pad
  y=padY-9-R
  trail=0
}

// Keep each row on the board. Center shorter ones and ignore unknown marks.
function addRow(row: string, y: i32): void {
  const count = min(13, row.length)
  const start = (13 - count) / 2
  for (let x = 0; x < count; x++) {
    const mark = row.charAt(x)
    const tile = "roygcbvpROYGCBVP".indexOf(mark == "*" ? "Y" : mark)
    if (tile >= 0) bricks.push(new Brick(start + x, y, tile % 8, tile >= 8))
  }
}

function stageNumber(n: i32): string { return (n < 10 ? "0" : "") + n.toString() }

function setup(index: i32): void {
  level = index
  text("stage", stageNumber(level + 1) + " / " + stageNumber(max(1, levels.length)))
  bricks.length = 0
  if (level < levels.length) {
    const rows = levels[level]
    for (let j = 0; j < min(8, rows.length); ++j) addRow(rows[j], j)
  }
  // Even a blank map has a playable target while you're editing.
  if (!bricks.length) addRow("*******", 3)
  remaining=bricks.length
  combo=0
  bounce=0
  pad=target=450
  for (let i=0; i<sparks.length; i++) sparks[i].life=0
  catchBall()
  showScore()
  showLives()
  setState(READY)
}

export function reset(): void {
  lives=3
  score=0
  accumulator=0
  setup(0)
}

// Center serves alternate after a loss. Move toward either rail to bank
// the opening shot inward, using the dots to line up a particular target.
function serveAngle(): f32 {
  const bias=clamp((pad-450)/300,-1,1)
  return (lives==2 ? -.46 : .46)*(1-Mathf.abs(bias))-.68*bias
}

export function action(): void {
  if (state==OVER || state==WON) reset()
  else if (state==CLEAR) {
    lives=min(3,lives+1)
    setup(level+1)
  } else if (state==READY) {
    speed=clamp(LAUNCH_SPEED+f32(level)*22,120,604)
    vx=speed*Mathf.sin(serveAngle())
    vy=-speed*Mathf.cos(serveAngle())
    setState(PLAY)
  } else setState(state==PLAY ? PAUSED : PLAY)
}

function burst(cx: f32, cy: f32, color: u32, count: i32): void {
  if (reduced) count=0
  for (let i=0; i<=count; i++) {
    const s=sparks[nextSpark++ % sparks.length]
    const angle=f32(i)*2.4+time
    const force: f32=72+f32((i*71)%204)
    s.angle=angle
    s.x=cx; s.y=cy
    s.ring=i==0
    s.vx=Mathf.cos(angle)*force
    s.vy=Mathf.sin(angle)*force-32
    s.life=reduced ? .12 : i==0 ? .34 : .39+f32(i%4)*.075
    s.color=i%6==2 ? 0xffffff : i%6==4 ? GOLD : i%6==5 ? PINK : i%6==3 ? CYAN : color
  }
}

// Fuse neighboring tiles instead of removing them immediately. A second
// star starts a new wave when its fuse burns down.
function shatter(b: Brick, boost: bool=false): void {
  b.gone=true
  remaining--
  combo++
  score+=100*min(9,combo)
  bestScore=max(bestScore,score)
  scoreChanged=true
  burst(b.x,b.y,boost ? PINK : art.colors[b.color],b.star || boost ? 23 : 13)
  if (b.star || boost) {
    for (let i=0; i<bricks.length; i++) {
      const next=bricks[i]
      if (!next.gone && next.fuse==0 && abs(next.row-b.row)<=1 && abs(next.col-b.col)<=1) {
        next.fuse=.07+f32(abs(next.col-b.col))*.04
      }
    }
  }
  if (remaining==0) {
    setState(level+1>=levels.length ? WON : CLEAR)
    for (let i=0; i<7; i++) burst(120+f32(i)*110,height*(.24+f32(i%3)*.08),art.colors[i],19)
  }
}

function strikeBrick(): void {
  // The closest point on the box gives a flat normal on its face and
  // a radial one at its corners. Reflect once, then push out of contact.
  for (let i=0; i<bricks.length; i++) {
    const b=bricks[i]
    if (b.gone) continue
    const dx=x-b.x, dy=y-b.y
    const halfH=rowGap*.39
    if (Mathf.abs(dx)>29+R || Mathf.abs(dy)>halfH+R) continue
    const nx=dx-clamp(dx,-29,29), ny=dy-clamp(dy,-halfH,halfH)
    const d2=nx*nx+ny*ny, approach=vx*nx+vy*ny
    if (d2>R*R || approach>=0) continue
    const shift=R/Mathf.sqrt(d2)-1
    x+=nx*shift
    y+=ny*shift
    vx-=2*approach*nx/d2
    vy-=2*approach*ny/d2
    // Avoid long horizontal rallies after clipping a corner.
    if (Mathf.abs(vy)<speed*.4) {
      vy=vy<0 ? -speed*.4 : speed*.4
      vx=(vx<0 ? -.916515 : .916515)*speed
    }
    shatter(b,charged)
    charged=false
    return
  }
}

function rebound(): void {
  const impact=clamp((x-pad)/halfPad,-1,1)
  let angle=impact*1.12
  if (Mathf.abs(angle)<.12) angle=vx<0 ? -.12 : .12
  // The last three tiles have a little magnetism. Reward aiming near one.
  if (remaining<=3) {
    let best: f32=.36
    for (let i=0; i<bricks.length; ++i) {
      const b=bricks[i]
      if (b.gone) continue
      const aim=Mathf.atan2(b.x-x,y-b.y)
      const diff=Mathf.abs(aim-impact*1.12)
      if (diff<best && Mathf.abs(aim)<1.22) { best=diff; angle=aim }
    }
  }
  combo=0
  speed=Mathf.min(604,speed+6)
  vx=speed*Mathf.sin(angle)
  vy=-speed*Mathf.cos(angle)
  bounce=.16
  hint()
  burst(x,y+7,CYAN,7)
}

function moveBall(dt: f32): void {
  for (let i=0; i<bricks.length; i++) {
    const b=bricks[i]
    if (!b.gone && b.fuse>0 && (b.fuse-=dt)<=0) shatter(b)
  }
  if (state!=PLAY) return
  trailX[trail%18]=x
  trailY[trail%18]=y
  trail++
  const oldY=y
  // Tall touch screens have much longer rallies. Shorten the flight while
  // keeping every physics step smaller than the collision radius.
  const flight=dt*clamp(1+(height-600)*.0007,1,1.68)
  x+=vx*flight
  y+=vy*flight
  if (x<R || x>W-R) {
    x=x<R ? R*2-x : 2*(W-R)-x
    vx=-vx
    burst(x,y,CYAN,4)
  }
  if (y<R) {
    y=2*R-y
    vy=-vy
    // Shoot through a gap to energize the next hit, even on plain glass.
    charged=true
    burst(x,y,PINK,16)
    hint()
  }
  const line=padY-9-R
  if (vy>0 && oldY<=line && y>=line && Mathf.abs(x-pad)<halfPad+R*.7) {
    y=2*line-y
    rebound()
  } else if (y>height+R) {
    burst(x,height-10,PINK,15)
    lives--
    combo=0
    showLives()
    if (lives==0) setState(OVER)
    else { catchBall(); setState(READY) }
  } else strikeBrick()
}

function tick(dir: i32): void {
  if (state==PAUSED) return
  time+=STEP
  bounce-=STEP
  for (let i=0; i<sparks.length; i++) {
    const s=sparks[i]
    if (s.life<=0) continue
    s.life-=STEP
    if (!s.ring && !reduced) {
      s.vy+=330*STEP
      s.x+=s.vx*STEP
      s.y+=s.vy*STEP
    }
  }
  if (state!=READY && state!=PLAY) return
  if (dir!=0) target=clamp(pad+f32(dir)*795*STEP,halfPad,W-halfPad)
  pad+=clamp(target-pad,-2400*STEP,2400*STEP)
  if (state==PLAY) moveBall(STEP)
  else catchBall()
}

// Every draw uses the same quad, centered at (0,0). The matrix translates
// from world coordinates (origin at the top left) into clip space.
const pass=new RenderPass(0x020305)
const vertices=new Float32Array(44), indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices)
const m=new Float32Array(16)
const horizon=art.horizon(), paddle=art.paddle(), ball=art.orb()
const star=art.flare(true), glow=art.flare(), ring=art.flare(false,true)
const glass: Texture[] = []
const ready=art.banner("READY"), title=art.banner("PRISM BREAK"), drag=art.banner("DRAG TO STEER")
const banners: Texture[] = [
  art.banner("PAUSED"), art.banner("STAGE CLEAR"),
  art.banner("GAME OVER"), art.banner("YOU WIN"),
]

function draw(sprite: Texture | null, cx: f32, cy: f32, w: f32, h: f32,
              color: u32=0xffffff, opacity: f32=1, angle: f32=0): void {
  const c=angle==0 ? f32(1) : Mathf.cos(angle)
  const s=angle==0 ? f32(0) : Mathf.sin(angle)
  m[0]=c*w*2/viewWidth; m[1]=-s*w*2/height
  m[4]=-s*h*2/viewWidth; m[5]=-c*h*2/height
  m[12]=(cx-W*.5)*2/viewWidth
  m[13]=1-cy*2/height
  pass.draw(quad,m,color,true,null,null,sprite,opacity,true)
}

function scenery(): void {
  const depth=clamp(height*.39,170,385)
  const stroke=Mathf.max(2,ink*1.1)
  draw(horizon,450,height-depth*.5,W,depth,0xebf5ff,.59)
  // Leave the top and sides closed. The open rail at the bottom is a drain.
  const rail: u32=0xc7cfd6
  draw(null,450,3,W,stroke,rail,.71)
  for (let side=0; side<=1; ++side) {
    const u=f32(side)*W, dir: f32=side==0 ? 1 : -1
    draw(null,u+dir*3,height*.5,stroke,height,rail,.7)
    draw(null,u+dir*13,4,24,5)
    draw(null,u+dir*4,14,5,24)
    for (let j=1; j<=7; ++j) {
      draw(null,u+dir*7,height*f32(j)*.125,j==4 ? 14 : 8,stroke,rail,.73)
    }
    draw(null,u+dir*5,padY,7,23)
  }
  for (let i=0; i<28; ++i) {
    const u=f32((i*181)%863)+23, v=f32((i*43)%73+4)*.01
    const sy=v*height
    if (sy<rowGap*9 || (state==READY && Mathf.abs(u-450)<320)) continue
    const k=reduced ? f32(.5) : .5+.5*Mathf.sin(time*1.4+u)
    draw(star,u,sy,8*ink,10*ink,0xffffff,.16+.39*k)
  }
}

function gems(): void {
  for (let i=0; i<bricks.length; i++) {
    const b=bricks[i]
    if (b.gone) continue
    draw(glass[b.star ? 7 : b.color],b.x,b.y,80,rowGap*1.39)
    if (b.star || b.color==7) {
      // A narrow beam lights the center of each star and pink beacon.
      const color=b.star ? art.colors[b.color] : PINK
      const pulse=reduced ? f32(0) : Mathf.sin(time*3.6+f32(i)*.65)
      draw(glow,b.x,b.y,79,50,color,.69+pulse*.11)
      draw(null,b.x,b.y,28,8,color)
      if (b.star) draw(star,b.x,b.y,25+pulse,27+pulse)
      else draw(null,b.x,b.y,7,7,0xffffff,1,.7854)
    }
    if (b.fuse>0) {
      draw(glow,b.x,b.y,104,80,art.colors[b.color],.92)
      draw(star,b.x,b.y,57,31)
    }
  }
}

function player(): void {
  const dip=reduced || bounce<0 ? f32(0) : Mathf.sin(bounce*19.64)
  const scale=halfPad/78
  if (dip>0) draw(glow,pad,padY,280*scale,84,CYAN,dip*.85)
  const thickness: f32=1+(ink-1)*.22
  draw(paddle,pad,padY+dip*3+9*(thickness-1),192*scale+dip*8,48*thickness-dip*6)
  if (state==OVER || state==WON || state==CLEAR) return
  const color=charged ? PINK : CYAN
  if (state==READY) {
    const angle=serveAngle()
    const room=padY-9*rowGap
    const compact=surfaceWidth()<=585 && room>415
    const span=clamp(compact ? room*.62-160 : room*.52,74,320)
    for (let i=0; i<10; ++i) {
      const d: f32=23+f32(i)*span*.1
      const u=x+d*Mathf.sin(angle)
      const size: f32=(6-f32(i)*.24)*Mathf.min(ink,2)
      draw(ball,u,y-d*Mathf.cos(angle),size,size,0xffffff,.92-f32(i)*.064)
    }
    if (compact) {
      const cy: f32=9*rowGap+room*.32
      draw(title,450,cy,600,56)
      draw(drag,450,cy+78,356,28,0xc0c9d2)
    } else {
      const cy: f32=9*rowGap+room*.24
      const factor=height>860 ? f32(1.3) : f32(.72)
      draw(ready,450,cy,132*factor,28*factor,0xffffff,.87)
      for (let side=-1; side<=1; side+=2)
        draw(null,450+f32(side)*107*factor,cy,44*factor,Mathf.max(2,ink),0xffffff,.42)
    }
  } else if (!reduced) {
    for (let i=min(18,trail); i>0; --i) {
      const t=(trail-i)%18, k=(f32(19)-f32(i))/18
      draw(ball,trailX[t],trailY[t],k*18,k*18,i>10 ? (charged ? CYAN : PINK) : color,k*.72)
    }
  }
  const halo: f32=charged ? 119 : 74+24*(ink-1)
  draw(glow,x,y,halo,halo,color,1)
  if (ink>1.25) draw(ball,x,y,23,23,color)
  if (charged) draw(ring,x,y,33,33,color)
  draw(ball,x,y,19,19)
}

function paint(): void {
  scenery()
  gems()
  for (let i=0; i<sparks.length; i++) {
    const s=sparks[i]
    if (s.life<=0) continue
    if (s.ring) {
      const w: f32=149-s.life*380
      if (!reduced) draw(ring,s.x,s.y,w,w,s.color,s.life*2.45)
      draw(glow,s.x,s.y,182,143,s.color,s.life*3.8)
      draw(star,s.x,s.y,370*s.life,136*s.life,0xffffff,s.life*4)
    } else if (!reduced) {
      const w=Mathf.min(4,s.life*11)
      if (i%4==0) {
        draw(glow,s.x,s.y,w*12,w*12,s.color,s.life*1.6)
        draw(star,s.x,s.y,w*6,w*8,s.color,s.life*3)
      } else draw(null,s.x,s.y,w*4,w*.78,s.color,s.life*4,s.angle)
    }
  }
  // The ball stays legible through the brightest part of an explosion.
  player()
  if (state>=PAUSED) {
    const banner=banners[state-PAUSED], w=f32(banner.width)*1.25
    const cy=height*.5
    draw(null,450,cy,viewWidth,height,0x000000,state==CLEAR || state==WON ? .2 : .72)
    const color=state==OVER ? PINK : state==PAUSED ? CYAN : GOLD
    draw(glow,450,cy,640,146,color,.22)
    draw(star,416-w*.5,cy,25,35,color)
    draw(star,484+w*.5,cy,25,35,color)
    draw(banner,450,cy,w,35)
  }
  pass.present()
}

function resize(aspect: f32): void {
  const h=Mathf.max(474,W/Mathf.max(.45,aspect))
  viewWidth=Mathf.max(W,h*aspect)
  if (h==height) return
  // Keep the ball above the paddle when resizing in the middle of a rally.
  const gap=clamp(h*.06,28,47)
  if (y<=9*rowGap) y*=gap/rowGap
  else y=9*gap+(y-9*rowGap)*(h-62-9*gap)/(height-62-9*rowGap)
  height=h
  padY=height-44
  rowGap=gap
  if (state==READY) catchBall()
  trail=0
}

export function start(): void {
  window("Prism Break")
  size(900,680)
  for (let i=0; i<4; i++) {
    const p=i*11, u=f32(i%2), v=f32(i/2)
    vertices[p]=u-.5; vertices[p+1]=v-.5
    vertices[p+3]=vertices[p+4]=vertices[p+5]=vertices[p+8]=1
    vertices[p+9]=u; vertices[p+10]=v
  }
  indices[0]=0; indices[1]=2; indices[2]=1
  indices[3]=1; indices[4]=2; indices[5]=3
  m[10]=m[15]=1; m[14]=.5
  for (let i=0; i<8; ++i) glass.push(art.brick(i))
  for (let i=0; i<180; ++i) sparks.push(new Spark())
  reset()
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  resize(aspect)
  reduced=prefersReducedMotion()
  ink=surfaceWidth()>0 ? clamp(viewWidth/surfaceWidth(),1,2.8) : 1
  const key=keyDown(Key.Space), mouse=pointerX(), held=pressed!=0
  const dir=i32(keyDown(Key.Right) || keyDown(Key.D))-i32(keyDown(Key.Left) || keyDown(Key.A))
  // Moving the mouse takes control back from the keyboard.
  if ((state==PLAY || state==READY) && dir==0 && (held || (mouse!=lastMouse && Mathf.abs(pointerY())<=1 && Mathf.abs(mouse)<=1))) {
    target=clamp(W*.5+mouse*viewWidth*.5,halfPad,W-halfPad)
  }
  const click=held && !pointerHeld
  if (click && state==READY) {
    pad=target
    catchBall()
  }
  if ((key && !keyHeld) || (click && state!=PLAY)) action()
  lastMouse=mouse
  keyHeld=key
  pointerHeld=held
  accumulator+=clamp(dt,0,.075)
  while (accumulator>=STEP) {
    tick(dir)
    accumulator-=STEP
  }
  if (scoreChanged) { showScore(); hint() }
  paint()
}
