import { signal, size, text, window } from "electrobun"
import { IndexedGeometry, Key, RenderPass, Texture, keyDown, pointerX, pointerY, prefersReducedMotion } from "electrobun/thunder"
import * as art from "./artwork"

// Draw the first stage here. A dot leaves a gap and * makes a gold star.
// r red, o orange, y yellow, g green, c cyan, b blue, v violet, p pink.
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

const skies: u32[] = [0xffffff, 0x9dedff, 0xffc3d3, 0xb6bdff, 0xffdeaa]
const W: f32 = 900
const R: f32 = 9
const halfPad = clamp(PADDLE_WIDTH, 60, 360) * .5
const STEP: f32 = 1.0/120
const READY = 0, PLAY = 1, PAUSED = 2, CLEAR = 3, OVER = 4, WON = 5
let state = READY, level = 0, lives = 3, score = 0, combo = 0, remaining = 0
let height: f32 = 550, viewWidth: f32 = W, rowGap: f32 = 33
let pad: f32 = 450, target: f32 = 450, padY: f32 = 506, bounce: f32 = 0
let x: f32 = 450, y: f32 = 480, vx: f32 = 0, vy: f32 = 0, speed: f32 = 0
let time: f32 = 0, accumulator: f32 = 0, lastMouse: f32 = 0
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
}
const bricks: Brick[] = [], sparks: Spark[] = []
const trailX = new Float32Array(18), trailY = new Float32Array(18)
let nextSpark = 0, trail = 0

function clamp(v: f32, low: f32, high: f32): f32 {
  return Mathf.max(low, Mathf.min(high,v))
}

function showScore(): void {
  const s = score.toString()
  text("points", "000000".slice(s.length) + s)
}

function showLives(): void {
  signal("one", lives>0 ? 1 : 0)
  signal("two", lives>1 ? 1 : 0)
  signal("three", lives>2 ? 1 : 0)
  text("livesLabel", lives.toString() + (lives==1 ? " life" : " lives"))
}

function hint(): void {
  const streak = state==PLAY && combo>1
  const plain = (state==READY || state==PLAY) && !streak
  signal("emphasis", plain ? 0 : 1)
  text("message", plain ? "Stars blast nearby bricks" :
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
  bounce=accumulator=0
  setup(0)
}

function serveAngle(): f32 { return lives==2 ? -.46 : .46 }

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
  if (reduced) count=2
  for (let i=0; i<=count; i++) {
    const s=sparks[nextSpark++ % sparks.length]
    const angle=f32(i)*2.4+time
    const force: f32=52+f32((i*71)%139)
    s.x=cx; s.y=cy
    s.ring=i==0
    s.vx=Mathf.cos(angle)*force
    s.vy=Mathf.sin(angle)*force-32
    s.life=i==0 ? .27 : .32+f32(i%4)*.074
    s.color=i%4==2 ? 0xffffff : color
  }
}

// Fuse neighboring tiles instead of removing them immediately. A second
// star starts a new wave when its fuse burns down.
function shatter(b: Brick): void {
  b.gone=true
  remaining--
  combo++
  score+=100*min(9,combo)
  burst(b.x,b.y,art.colors[b.color],b.star?25:13)
  if (b.star) {
    for (let i=0; i<bricks.length; i++) {
      const next=bricks[i]
      if (!next.gone && next.fuse==0 && abs(next.row-b.row)<=1 && abs(next.col-b.col)<=1) {
        next.fuse=.07+f32(abs(next.col-b.col))*.04
      }
    }
  }
  showScore()
  if (remaining==0) {
    setState(level+1>=levels.length ? WON : CLEAR)
    for (let i=0; i<7; i++) burst(120+f32(i)*110,height*(.24+f32(i%3)*.08),art.colors[i],19)
  } else hint()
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
    shatter(b)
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
  burst(x,y+7,0x79faff,7)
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
  x+=vx*dt
  y+=vy*dt
  if (x<R || x>W-R) {
    x=x<R ? R*2-x : 2*(W-R)-x
    vx=-vx
    burst(x,y,0xaf9dff,4)
  }
  if (y<R) {
    y=2*R-y
    vy=-vy
    burst(x,y,0xacfaff,4)
  }
  const line=padY-9-R
  if (vy>0 && oldY<=line && y>=line && Mathf.abs(x-pad)<halfPad+R*.7) {
    y=2*line-y
    rebound()
  } else if (y>height+R) {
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
    if (!s.ring) {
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
const pass=new RenderPass(0x100c2c)
const vertices=new Float32Array(44), indices=new Uint32Array(6)
const quad=new IndexedGeometry(vertices,indices)
const m=new Float32Array(16)
const sky=art.postcard(), paddle=art.paddle(), ball=art.orb()
const star=art.flare(true), glow=art.flare(), ring=art.flare(false,true)
const glass: Texture[] = []
const banners: Texture[] = [
  art.banner("PAUSED",0x94f7ff), art.banner("STAGE CLEAR",0xffcf65),
  art.banner("GAME OVER",0xff659d), art.banner("YOU WIN",0x54ffc8),
]
let nextSlice=0
function prepare(steps: i32): bool {
  for (let i=0; i<steps && glass.length<8; i++) {
    if (nextSlice<art.SLICES) art.landscape(nextSlice++)
    else glass.push(art.brick(glass.length))
  }
  return glass.length==8
}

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
  // Anchor the landscape at the water's edge, keeping the sun circular.
  // On a wide display, mirror the forest beyond the two side rails.
  const w=clamp(height*18/11,W,1170)
  const h=w*11/18, cx: f32=450+(w-W)*.15
  draw(sky,cx,height-h*.5,w,h,skies[level%skies.length])
  if (viewWidth>W+.01) {
    draw(sky,-450,height-h*.5,-w,h,0x63567c)
    draw(sky,1350,height-h*.5,-w,h,0x63567c)
    draw(null,0,height*.5,2,height,0xcdbaff,.35)
    draw(null,W,height*.5,2,height,0xcdbaff,.35)
  }
  for (let i=0; i<25; ++i) {
    const u=f32((i*181)%863)+23, v=(f32((i*43)%65)+5)*.01
    const k=reduced ? f32(.3) : .5+.5*Mathf.sin(time*1.7+u)
    draw(star,u,v*height,11*k,15*k,0xfff1ff,.2+.66*k)
  }
  if (reduced) return
  for (let i=0; i<12; ++i) {
    const px=cx-w*(.18+.061*Mathf.sin(f32(i)*17))
    const py=height-h*(.20-f32(i)*.009)
    const b=Mathf.sin(time*2.2+f32(i))
    draw(glow,px+b*8,py,55,4,0xffd8b8,.45+b*.36)
  }
}

function gems(): void {
  for (let i=0; i<bricks.length; i++) {
    const b=bricks[i]
    if (b.gone) continue
    draw(glass[b.color],b.x,b.y,80,rowGap*1.39)
    if (b.star) {
      const pulse=reduced ? f32(0) : Mathf.sin(time*4+f32(i))
      draw(glow,b.x,b.y,51,38,0x331035,.56)
      draw(star,b.x,b.y,26,28,0x451855,.69)
      draw(star,b.x,b.y,21+pulse,23+pulse)
    }
    if (b.fuse>0) draw(glow,b.x,b.y,105,83,0xffffff,.9)
    else if (!reduced) {
      const k=Mathf.max(0,1-Mathf.abs((time*2.3+f32(i)*4.81)%14-7))
      if (k>0) draw(star,b.x-20,b.y-rowGap*.3,23*k,28*k)
    }
  }
}

function player(): void {
  const dip=reduced || bounce<0 ? f32(0) : Mathf.sin(bounce*19.64)
  // The glass is 156 units wide inside a 192-unit texture with a halo.
  const scale=halfPad/78
  draw(glow,pad,padY+3,280*scale,83,0x4681ff,.51+dip*.4)
  draw(paddle,pad,padY+dip*3,192*scale+dip*11,48-dip*8)
  if (state==OVER || state==WON || state==CLEAR) return
  if (state==READY) {
    for (let i=0; i<9; ++i) {
      const d: f32=22+f32(i)*13
      const u=x+d*Mathf.sin(serveAngle())
      const size: f32=6-f32(i)*.39
      draw(ball,u>W-R ? (W-R)*2-u : u,y-d*Mathf.cos(serveAngle()),size,size,
        0xe6faff,.92-f32(i)*.086)
    }
  } else if (!reduced) {
    for (let i=min(18,trail); i>0; --i) {
      const t=(trail-i)%18, k=(f32(19)-f32(i))/18
      draw(ball,trailX[t],trailY[t],k*18,k*18,i>8 ? 0xee7cff : 0x66edff,k*.5)
    }
  }
  draw(glow,x,y,77,77,0x74f4ff,.95)
  draw(ball,x,y,19,19)
  draw(star,x-4,y-4,12,12)
}

function paint(): void {
  scenery()
  gems()
  player()
  for (let i=0; i<sparks.length; i++) {
    const s=sparks[i]
    if (s.life<=0) continue
    if (s.ring) {
      const w: f32=114-s.life*340
      draw(ring,s.x,s.y,w,w,s.color,s.life*2.8)
    } else {
      const w=s.life*14
      if (i%4==0) draw(star,s.x,s.y,w*3,w*4,s.color,s.life*2)
      else draw(null,s.x,s.y,w,w*1.64,s.color,s.life*3,s.life*11)
    }
  }
  if (state>=PAUSED) {
    const title=banners[state-PAUSED], w=f32(title.width)
    const cy=height*.5
    draw(null,450,cy,viewWidth,height,0x090621,state==CLEAR || state==WON ? .2 : .67)
    draw(glow,450,cy,810,292,0x291859,.97)
    draw(star,420-w*.5,cy,27,33,0xffde8f)
    draw(star,480+w*.5,cy,27,33,0xffde8f)
    draw(title,450,cy,w,39)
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
  if (!isDefined(SPARK_NATIVE)) prepare(art.SLICES+8)
  for (let i=0; i<180; ++i) sparks.push(new Spark())
  reset()
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  resize(aspect)
  if (isDefined(SPARK_NATIVE) && !prepare(2)) {
    const w: f32=300*f32(nextSlice+glass.length)/f32(art.SLICES+8)
    draw(null,450,height*.5,300,6,0x37325b)
    draw(null,300+w*.5,height*.5,w,6,0x77e4fa)
    pass.present()
    return
  }
  reduced=prefersReducedMotion()
  const key=keyDown(Key.Space), mouse=pointerX(), held=pressed!=0
  const dir=i32(keyDown(Key.Right))-i32(keyDown(Key.Left))
  // Moving the mouse takes control back from the keyboard.
  if (dir==0 && (held || (mouse!=lastMouse && Mathf.abs(pointerY())<=1 && Mathf.abs(mouse)<=1))) {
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
  paint()
}
