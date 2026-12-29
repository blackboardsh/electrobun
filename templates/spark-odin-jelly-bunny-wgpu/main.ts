import { window, size, text } from "electrobun"
import { IndexedGeometry, Key, RenderPass, keyDown, pointerX, pointerY, prefersReducedMotion } from "electrobun/thunder"
import { Matrix3, Matrix4, PlaneGeometry } from "electrobun/thumper"
import * as art from "./artwork"

// All distances use the logo's coordinate system. The feet are the pivot.
const EARTH: f32 = 840, MOON: f32 = 295, IMPULSE: f32 = 288
const SOFT: f32 = 50, FIRM: f32 = 118

const pass = new RenderPass(0x1b1738)
const projection = new Matrix4(), backdrop = new Matrix4()
const body = new Matrix4(), world = new Matrix4(), mvp = new Matrix4()
const local = new Matrix4(), normal = new Matrix3()
const lamp = new Float32Array(9), shine = new Float32Array(9)

const face = art.head(), frontEar = art.ear(false), rearEar = art.ear(true)
const bodyCurve = art.back(), foot = art.paw(), leg = art.foreleg(), tail = art.tail()
const eye = art.gem(art.GLASS), spark = art.star(), bead = art.gem(art.GOLD)
const background = art.studio(), plane = new PlaneGeometry(2,2)
const penumbra = art.shadowTexture()

export function start(): void {
  window("Jelly Bunny")
  size(1100,760)
  shine[3] = shine[4] = shine[5] = 8
  lamp[0] = -.51
  lamp[1] = .73
  lamp[2] = .45
  lamp[3] = .81
  lamp[4] = .81
  lamp[5] = .93
  lamp[6] = .27
  lamp[7] = .24
  lamp[8] = .12
  reset()
}

function part(mesh: IndexedGeometry, tint: u32 = 0xffffff): void {
  pass.draw(mesh,mvp.multiplyMatrices(projection,world).elements,tint,false,
    normal.getNormalMatrix(world).elements,lamp)
}

// Place a hinge relative to the outline, in logo coordinates.
function hinge(x: f32, y: f32, depth: f32, angle: f32): void {
  world.copy(body)
    .multiply(local.makeTranslation(x-203,324-y,depth))
    .multiply(local.makeRotationZ(angle))
    .multiply(local.makeTranslation(203-x,y-324,0))
}

function beadAt(mesh: IndexedGeometry, x: f32, y: f32, z: f32, sx: f32, sy: f32, sz: f32, tint: u32 = 0xffffff): void {
  world.copy(body).multiply(local.makeTranslation(x-203,324-y,z))
    .multiply(local.makeScale(sx,sy,sz))
  part(mesh,tint)
}

let x: f32 = 0, y: f32 = 0, vx: f32 = 0, vy: f32 = 0
let stretch: f32 = 0, rate: f32 = 0, bend: f32 = 0, angular: f32 = 0
let held = false, turning = false, wasPressed = false, jumping = false
let ox: f32 = 0, oy: f32 = 0, yaw: f32 = 0, time: f32 = 0
let gravity: f32 = EARTH, stiffness: f32 = FIRM

function labels(): void {
  text("gravity",gravity == MOON ? "Moon" : "Earth")
  text("spring",stiffness == SOFT ? "Soft" : "Firm")
}

export function soften(): void {
  stiffness = stiffness == FIRM ? SOFT : FIRM
  rate -= 1.3
  labels()
}
export function moon(): void {
  gravity = gravity == EARTH ? MOON : EARTH
  labels()
}
export function jump(): void {
  if (!held) vy = IMPULSE
}
export function reset(): void {
  x = y = vx = vy = stretch = rate = bend = angular = time = yaw = 0
  held = turning = wasPressed = jumping = false
  gravity = EARTH
  stiffness = FIRM
  labels()
}

function clamp(n: f32, low: f32, high: f32): f32 {
  return Mathf.min(high, Mathf.max(low,n))
}

function shadow(cx: f32, cy: f32, w: f32, h: f32, alpha: f32): void {
  world.makeTranslation(cx,cy,-150).multiply(local.makeScale(w,h,1))
  pass.draw(plane.retained(),mvp.multiplyMatrices(projection,world).elements,
    0x0c0730,false,null,null,penumbra,alpha,true)
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  dt = clamp(dt,.001,.04)
  if (!prefersReducedMotion()) time += dt
  const hh = Mathf.max(193,133/aspect), hw = hh*aspect
  const floor: f32 = -147-.21*(hh-193)
  projection.makeScale(1/hw,1/hh,-.002).elements[14] = .5
  simulate(dt,hw,hh,floor,pressed)
  draw(hh,floor)
}

function space(hw: f32): f32 {
  return Mathf.max(0,hw-114/Mathf.sqrt(Mathf.min(1,1+stretch))-45*Mathf.abs(bend))
}

function simulate(dt: f32, hw: f32, hh: f32, floor: f32, pressed: i32): void {
  const side = space(hw), top = hh-floor-286
  const px = pointerX()*hw, py = pointerY()*hh-floor
  // Preserve the grab offset. On a sky drag, turn around the vertical axis.
  if (pressed && !wasPressed) {
    ox = x-px
    oy = y-py
    const reach = Mathf.max(60,112*Mathf.abs(Mathf.cos(yaw)))/Mathf.sqrt(1+stretch)
    held = Mathf.abs(ox) < reach && oy <= 12 && oy > -290*(1+stretch)
    turning = !held
    if (turning) ox = yaw-px*.014
  }
  wasPressed = pressed != 0
  if (!pressed) held = turning = false
  if (turning) yaw = ox+px*.014
  if (keyDown(Key.Left)) yaw -= dt*2
  if (keyDown(Key.Right)) yaw += dt*2
  if (!jumping && keyDown(Key.Space)) jump()
  jumping = keyDown(Key.Space)
  if (keyDown(Key.R)) reset()

  if (held) {
    // Filter the last few pointer samples before releasing the bunny.
    const tx = clamp(px+ox,-side,side), ty = clamp(py+oy,0,top)
    vx = vx*.45+clamp((tx-x)/dt,-680,680)*.55
    vy = vy*.45+clamp((ty-y)/dt,-580,580)*.55
    x = tx
    y = ty
  } else {
    vy -= gravity*dt
    x += vx*dt
    y += vy*dt
    if (x < -side || x > side) {
      x = clamp(x,-side,side)
      if (x*vx > 0) {
        rate += Mathf.abs(vx)*.004
        vx *= -.65
      }
    }
    if (y < 0 || y > top) {
      y = clamp(y,0,top)
      if (Mathf.abs(vy) > 45) rate -= Mathf.abs(vy)*.008
      vy = Mathf.abs(vy) < 45 ? 0 : -vy*.56
      vx *= .89
    }
  }
  // Separate damped springs for compression and ear lag.
  const target = held ? vy*.00041 : vy*.00010
  rate += (stiffness*(target-stretch)-5.6*rate)*dt
  stretch = clamp(stretch+rate*dt,-.29,.28)
  angular += (58*(vx*.00048-bend)-7*angular)*dt
  bend = clamp(bend+angular*dt,-.34,.34)

  // Leave room for the stars and the lean as the springs widen the model.
  const room = space(hw)
  x = clamp(x,-room,room)
}

function draw(hh: f32, floor: f32): void {
  // Stretch around the feet and preserve volume (sx * sy * sx = 1).
  const sy = Mathf.min(1+stretch+.008*Mathf.sin(2.8*time),(hh-floor-y-5)/285)
  const sx: f32 = 1/Mathf.sqrt(sy)
  const turn = yaw+.094+.158*Mathf.sin(time*1.15)
  const turnSin = Mathf.sin(turn), turnCos = Mathf.cos(turn)
  const pitch: f32 = .069

  body.makeTranslation(x,floor+y,0)
    .multiply(local.makeRotationX(pitch))
    .multiply(local.makeRotationZ(-bend*.21))
    .multiply(local.makeScale(sx,sy,sx))
    .multiply(local.makeRotationY(turn))
  pass.draw(background,backdrop.makeTranslation(0,floor/hh+.76,0).elements)
  // The cast shadow spreads in flight. Each contact follows its own foot.
  const h = y*.006
  const shadowFade: f32 = 1/(1+24*h)
  const width = sx*turnCos
  const depth = sx*turnSin
  shadow(x+7,floor-2,(166+34*h)*sx,27+12*h,.69/(1+h))
  shadow(x,floor,(145-77*Mathf.abs(turnSin))*sx,11,.66*shadowFade)
  shadow(x-78*width-5*depth,floor-pitch*(78*depth-5*width),23*sx,5,.85*shadowFade)
  shadow(x-50*width-7*depth,floor-pitch*(50*depth-7*width),29*sx,6,.82*shadowFade)
  shadow(x-21*width,floor-pitch*21*depth,27*sx,6,.78*shadowFade)
  shadow(x+28*width,floor+pitch*28*depth,58*sx,11,.85*shadowFade)
  shadow(x+76*width-3*depth,floor+pitch*(76*depth+3*width),24*sx,6,.82*shadowFade)

  const lag = bend*.72-stretch*.46
  hinge(156,131,-18,lag*1.25+.018*Mathf.sin(time*3.1))
  part(rearEar,0x9ccfff)
  hinge(183,154,9,lag+.015*Mathf.sin(time*3.1+.7))
  part(frontEar)
  hinge(282,317,-3,-lag*.95)
  part(tail)
  hinge(126,323,-5,0)
  part(foot)
  hinge(153,221,-7,0)
  part(leg,0xc5e7ff)
  world.copy(body)
  part(bodyCurve)
  part(face)
  gaze(turnSin,turnCos)

  const pulse = Mathf.sin(time*3.4)
  hinge(296,157,15,.09*pulse)
  world.multiply(local.makeTranslation(93,167+2*pulse,0))
  part(spark)
  beadAt(spark,237,174,-4,.39,.39,.39)
  beadAt(bead,275,214,18,.28,.28,.28)
  beadAt(bead,295,199,9,.16,.16,.16)
  beadAt(bead,229,197,5,.13,.13,.13)
  pass.present()
}

// As the snout turns toward the viewer the eyes slide forward on the
// ellipsoid. A single nose follows the same surface between profiles.
function gaze(turnSin: f32, turnCos: f32): void {
  const forward = Mathf.max(0,turnSin)
  const shift: f32 = .73*forward*forward
  const blink = clamp((1+Mathf.cos(time*1.49)) * 70,.12,1)
  for (let s = -1; s <= 1; s += 2) {
    const sign = f32(s)
    world.copy(body)
      .multiply(local.makeTranslation(-47-50*Mathf.sin(shift),143,sign*41.5*Mathf.cos(shift)))
      .multiply(local.makeRotationY(-sign*shift*.82))
      .multiply(local.makeScale(1.15,1.15*blink,.49))
    part(eye)
    world.multiply(local.makeTranslation(-3,3.2,sign*8.6))
      .multiply(local.makeScale(.21,.21,.25))
    pass.draw(bead,mvp.multiplyMatrices(projection,world).elements,0xffffff,false,null,shine)
  }
  const nose: f32 = .91*turnCos
  beadAt(eye,156-50*Mathf.cos(nose),196,41*Mathf.sin(nose),.34,.34,.34)
}
