import { window, size, text, signal } from "electrobun"
import { Key, keyDown, pointerX, pointerY, prefersReducedMotion, IndexedGeometry, Texture, RenderPass } from "electrobun/thunder"
import * as art from "./artwork"

// Remix the match. Try 164 for taller paddles, then 1 for sudden death.
// Distances are in court pixels. Speeds are in pixels per second.
const PADDLE_HEIGHT: f32 = 102   // 40–180. Changes both the artwork and the reach.
const POINTS_TO_WIN = 5          // 1–9. The scoreboard has one digit per side.
const PADDLE_SPEED: f32 = 680    // 200–1200. Human movement with keys or drag.
const SERVE_SPEED: f32 = 490     // 250–850. Club speed. Easy is 55 slower, Pro 55 faster.
const RETURN_BOOST: f32 = 1.055  // 1–1.5. Each hit multiplies speed by this, then adds 15.

// Keep the game playable if you try numbers outside the ranges above.
const WIN = i32(Mathf.round(clamp(f32(POINTS_TO_WIN), 1, 9)))
const HALF_PADDLE: f32 = clamp(PADDLE_HEIGHT, 40, 180) * .5
const STEP: f32 = 1.0 / 120
const R: f32 = 13
const TOP: f32 = f32(art.TOP) + R, BOTTOM: f32 = f32(art.BOTTOM) - R
const MID: f32 = (TOP + BOTTOM) * .5
const LEFT: f32 = f32(art.LEFT) + 37, RIGHT: f32 = f32(art.RIGHT) - 37
const FACE: f32 = 12 + R
const MAX_SPEED: f32 = 1150

enum Phase { Ready, Live, Point, Over }
let phase: Phase = Phase.Ready, paused = false, duo = false, level = 1
let time: f32 = 0, elapsed: f32 = 0, clock: f32 = 0
let held = false, space = false, resetHeld = false, dragRight = false, reduced = false
let random: u32 = 941
function roll(): f32 {
  random = 1664525 * random + 1013904223
  return f32(random >> 8) / 16777216
}
function clamp(x: f32, lo: f32, hi: f32): f32 { return Mathf.max(lo, Mathf.min(x, hi)) }

class Player {
  y: f32 = MID
  speed: f32 = 0
  points: i32 = 0
  hit: f32 = 0
  move(v: f32): void {
    const y = clamp(this.y + v * STEP, f32(art.TOP) + HALF_PADDLE, f32(art.BOTTOM) - HALF_PADDLE)
    this.speed = (y - this.y) / STEP
    this.y = y
    this.hit = Mathf.max(0, this.hit - STEP)
  }
}
const left = new Player(), right = new Player()
let ballX: f32 = 500, ballY: f32 = MID, vx: f32 = 0, vy: f32 = 0, spin: f32 = 0
let rally = 0, leftScored = false
let reaction: f32 = 0, aim: f32 = MID, error: f32 = 0

function buttons(): void {
  signal("solo", duo ? 0 : 1)
  signal("duo", duo ? 1 : 0)
  text("level", level == 0 ? "CPU · Easy" : level == 1 ? "CPU · Club" : "CPU · Pro")
  const play = phase == Phase.Live || phase == Phase.Point
  text("action", paused ? "Resume" : play ? "Pause" : phase == Phase.Over ? "Replay" : "Serve")
  let hint = duo ? "P1   W / S or ← / →     ·     P2   ↑ / ↓" : "Drag or use ↑ / ↓"
  if (phase == Phase.Over) {
    const winner = duo ? (leftScored ? "P1 wins" : "P2 wins") : leftScored ? "You win" : "CPU wins"
    hint = winner + "  " + left.points.toString() + " – " + right.points.toString()
  } else if (phase == Phase.Point && !paused) {
    const scorer = duo ? (leftScored ? "P1" : "P2") : leftScored ? "You" : "CPU"
    hint = scorer + "  +1     ·     " + rally.toString() + (rally == 1 ? " return" : " returns")
  } else {
    hint += paused ? "     ·     Space to resume" : play ? "     ·     Space to pause" : "     ·     First to " + WIN.toString()
  }
  text("hint", hint)
}

export function reset(): void {
  paused = leftScored = false
  phase = Phase.Ready
  rally = left.points = right.points = 0
  left.y = right.y = aim = ballY = MID
  left.speed = right.speed = left.hit = right.hit = spin = vx = vy = clock = elapsed = 0
  ballX = 500
  clearEffects()
  buttons()
}

export function onePlayer(): void { if (duo) { duo = false; reset() } }
export function twoPlayers(): void { if (!duo) { duo = true; reset() } }
export function difficulty(): void { level = (level + 1) % 3; buttons() }

function serve(): void {
  phase = Phase.Live
  rally = 0
  clock = 0
  ballX = 500
  ballY = MID
  const angle = (roll() * .25 + .15) * (roll() < .5 ? 1 : -1)
  const base = clamp(SERVE_SPEED, 250, 850)
  const speed: f32 = duo ? base + 30 : base + f32(level - 1) * 55
  vx = (leftScored ? -1 : 1) * speed * Mathf.cos(angle)
  vy = speed * Mathf.sin(angle)
  reaction = .08
  error = (roll() - .5) * 45
  aim = MID
  clearEffects()
  buttons()
}

export function toggle(): void {
  if (phase == Phase.Over) reset()
  if (phase == Phase.Ready) serve()
  else { paused = !paused; buttons() }
}

// Reflect the projected landing point at both sidelines. The computer
// commits to a shot after a delay and sometimes misreads a fast return.
function opponent(): f32 {
  reaction -= STEP
  if (vx < 0) aim = MID + (ballY - MID) * .2
  else if (reaction <= 0) {
    const span = BOTTOM - TOP
    const future = ballY + (RIGHT - FACE - ballX) * vy / vx
    const distance = Mathf.abs(future - TOP) % (2 * span)
    aim = TOP + span - Mathf.abs(distance - span) + error
  }
  const speed: f32 = level == 0 ? 230 : level == 1 ? 340 : 500
  return clamp((aim - right.y) * 13, -speed, speed)
}

function point(): void {
  leftScored = ballX > 500
  const scorer = leftScored ? left : right
  scorer.points++
  phase = scorer.points == WIN ? Phase.Over : Phase.Point
  clock = 0
  burst(ballX, ballY, true)
  buttons()
}

function strike(player: Player, dir: f32): void {
  // Hit the ends for sharp cuts. A paddle moving into the ball adds
  // a little more angle. A centred, still paddle returns a flat shot.
  const offset = clamp((ballY - player.y) / HALF_PADDLE, -1, 1)
  const angle = clamp(offset * .96 + player.speed * .00046, -1.15, 1.15)
  const boost = clamp(RETURN_BOOST, 1, 1.5)
  const speed = Mathf.min(MAX_SPEED, Mathf.sqrt(vx * vx + vy * vy) * boost + 15)
  vx = dir * speed * Mathf.cos(angle)
  vy = speed * Mathf.sin(angle)
  rally++
  player.hit = .15
  burst(ballX, ballY, false)
  if (dir > 0) {
    reaction = .39 - f32(level) * .11 + .05 * roll()
    const pressure = f32(min(rally, 16)) * 3 + Mathf.abs(angle) * 17
    error = (roll() * 2 - 1) * (80 - 21 * f32(level) + pressure)
  }
}

function step(l: i32, r: i32, drag: bool, py: f32): void {
  clock += STEP
  advanceEffects()
  if (phase == Phase.Ready || phase == Phase.Over) return

  const speed = clamp(PADDLE_SPEED, 200, 1200)
  const pointerL = drag && !dragRight && l == 0, pointerR = drag && dragRight && r == 0
  left.move(pointerL ? clamp((py - left.y) * 28, -speed, speed) : f32(l) * speed)
  right.move(!duo ? opponent() : pointerR ? clamp((py - right.y) * 28, -speed, speed) : f32(r) * speed)
  if (phase == Phase.Point) {
    if (clock > 1.15) serve()
    return
  }
  const previous = ballX
  ballX += vx * STEP
  ballY += vy * STEP
  spin += (vx * .016 + vy * .025) * STEP
  if (ballY < TOP || ballY > BOTTOM) {
    ballY = 2 * (ballY < TOP ? TOP : BOTTOM) - ballY
    vy = -vy
    burst(ballX, ballY, false)
  }
  // Check crossing the front plane once. Reflect only the overshoot so
  // a fast ball never sinks into the paddle or hits a second time.
  const goingLeft = vx < 0
  const x = goingLeft ? LEFT + FACE : RIGHT - FACE
  const p = goingLeft ? left : right
  if ((goingLeft ? previous >= x && ballX < x : previous <= x && ballX > x) && Mathf.abs(ballY - p.y) <= HALF_PADDLE + R * .72) {
    ballX = 2 * x - ballX
    strike(p, goingLeft ? 1 : -1)
  }
  if (ballX < f32(art.LEFT) - R || ballX > f32(art.RIGHT) + R) point()
  sampleTrail()
}

// A circular buffer keeps the trail glued to the path, including rebounds.
// Confetti and the shorter contact sparks share one small particle pool.
const PATH = 20
const pathX = new Float32Array(PATH), pathY = new Float32Array(PATH)
let head = 0, count = 0, next = 0
class Particle {
  x: f32 = 0
  y: f32 = 0
  vx: f32 = 0
  vy: f32 = 0
  life: f32 = 0
  color: u32 = 0
  paper: bool = false
}
const bits: Particle[] = []
function clearEffects(): void {
  count = head = 0
  for (let i = 0; i < bits.length; i++) bits[i].life = 0
}
function sampleTrail(): void {
  pathX[head] = ballX
  pathY[head] = ballY
  head = (head + 1) % PATH
  count = min(count + 1, PATH)
}
function burst(x: f32, y: f32, goal: bool): void {
  if (reduced) return
  const total = goal ? (phase == Phase.Over ? 90 : 36) : 12
  for (let i = 0; i < total; i++) {
    const p = bits[next]
    next = (next + 1) % bits.length
    const a = f32(i) * 2.4
    p.paper = goal
    // Cosmetic variation is independent of the match random seed.
    const scatter = Mathf.abs(Mathf.sin(a * 7))
    p.life = goal ? .65 + scatter * .6 : .2 + scatter * .16
    p.x = x
    p.y = y
    p.vx = goal ? (x > 500 ? -1 : 1) * (140 + Mathf.abs(Mathf.cos(a)) * 710) : Mathf.cos(a) * 165
    p.vy = goal ? -100 - scatter * 380 : Mathf.sin(a) * 165
    p.color = i % 3 == 0 ? art.LIME : i % 3 == 1 ? art.PAPER : goal ? 0xff694e : art.PAPER
  }
}
function advanceEffects(): void {
  for (let i = 0; i < bits.length; i++) {
    const p = bits[i]
    if (p.life <= 0) continue
    p.life -= STEP
    p.x += p.vx * STEP
    p.y += p.vy * STEP
    if (p.paper) p.vy += STEP * 870
  }
}

// One square mesh, one transform and a collection of permanent stamps.
const pass = new RenderPass(art.INK)
const vertices = new Float32Array(44), indices = new Uint32Array(6)
const quad = new IndexedGeometry(vertices, indices), m = new Float32Array(16)
// Allocate the large background layers in start(), keeping both global
// initialization and start below the native guest instruction limit.
let court!: Texture, grain!: Texture, palm!: Texture, parasol!: Texture, logo!: Texture
const ball = art.tennisBall(), dot = art.spot(), spark = art.star()
const red = art.paddle(false), blue = art.paddle(true)
const scoreCard = art.badge(340, 64, 20), pill = art.badge(240, 50, 25)
const tile = art.badge(50, 48, 7), ink = art.badge(1, 1, 0)
const you = art.label("YOU"), cpu = art.label("CPU"), p1 = art.label("P1"), p2 = art.label("P2")
const prompt = art.label("CLICK TO SERVE"), resume = art.label("CLICK TO RESUME")
const replay = art.label("PLAY AGAIN"), pausedLabel = art.label("PAUSED", 4)
const pointLabels: Texture[] = [art.label("YOU +1"), art.label("CPU +1"), art.label("P1 +1"), art.label("P2 +1")]
const wins: Texture[] = [art.label("YOU WIN", 4), art.label("CPU WINS", 4), art.label("P1 WINS", 4), art.label("P2 WINS", 4)]
const digits: Texture[] = []
let sx: f32 = 1, sy: f32 = 1

function draw(tex: Texture, x: f32, y: f32, w: f32, h: f32, angle: f32 = 0, color: u32 = 0xffffff, alpha: f32 = 1): void {
  const c = Mathf.cos(angle), s = Mathf.sin(angle)
  m[0] = c * w * sx; m[1] = -s * w * sy
  m[4] = -s * h * sx; m[5] = -c * h * sy
  m[12] = (x - 500) * sx; m[13] = (300 - y) * sy
  pass.draw(quad, m, color, true, null, null, tex, alpha, true)
}

function board(): void {
  draw(scoreCard, 506, 48, 338, 65, 0, art.INK, .38)
  draw(scoreCard, 500, 42, 340, 64, 0, art.INK)
  draw(tile, 466, 42, 50, 48, 0, art.PAPER)
  draw(tile, 534, 42, 50, 48, 0, art.PAPER)
  draw(dot, 500, 37, 4, 4, 0, art.PAPER)
  draw(dot, 500, 47, 4, 4, 0, art.PAPER)
  draw(dot, 355, 42, 14, 14, 0, 0xff6048)
  draw(dot, 645, 42, 14, 14, 0, 0x828cff)
  draw(duo ? p1 : you, 400, 42, duo ? 33 : 49, 21, 0, art.PAPER)
  draw(duo ? p2 : cpu, 600, 42, duo ? 33 : 49, 21, 0, art.PAPER)
  draw(digits[left.points], 466, 42, 29, 37, 0, art.INK)
  draw(digits[right.points], 534, 42, 29, 37, 0, art.INK)
}

function title(): void {
  const bob: f32 = reduced ? 0 : Mathf.sin(time * 2) * 3
  const y: f32 = 296 + bob
  const angle: f32 = -.078
  // A thick, offset ink edge anchors the lettering to the court.
  draw(logo, 505, y + 20, 740, 128, angle, art.INK, .32)
  for (let i = 0; i < 12; i++) {
    const t = f32(i) * Mathf.PI / 6
    draw(logo, 500 + Mathf.cos(t) * 5, y + 3 + Mathf.sin(t) * 8, 740, 128, angle, art.INK)
  }
  draw(logo, 500, y, 740, 128, angle)
  draw(ball, 501, 192 + bob, 61, 61, .65 + bob * .05)
  draw(spark, 182, y - 54, 30, 39, 0, art.PAPER)
  draw(spark, 832, y + 55, 28, 40, 0, art.LIME)
  draw(spark, 849, y + 75, 9, 11, 0, art.PAPER)
}

function callout(label: Texture): void {
  draw(pill, 501, 414, 244, 52, 0, art.INK, .45)
  draw(pill, 500, 409, 244, 52, 0, art.INK)
  draw(label, 500, 409, f32(label.width) * .56, 18, 0, art.PAPER)
}

function player(p: Player, x: f32, face: Texture): void {
  const y = phase == Phase.Ready ? MID + (x < 500 ? -1 : 1) * (52 + Mathf.sin(time * 2) * 14) : p.y
  const kick: f32 = reduced ? 0 : p.hit * 54
  // Include the sprite margin around the playable face.
  const height = HALF_PADDLE * 2 + 10 - kick
  draw(face, x + 7, y + 9, 28 + kick, height, 0, art.INK, .45)
  draw(face, x, y, 28 + kick, height)
}

function flight(): void {
  for (let i = 0; i < count; i++) {
    const j = (head - count + i + PATH) % PATH
    const t = f32(i) / f32(PATH)
    const d: f32 = 5 + t * 20
    draw(dot, pathX[j], pathY[j], d, d, 0, art.LIME, t * .55)
  }
  draw(dot, ballX + 7, ballY + 10, 25, 25, 0, art.INK, .42)
  draw(ball, ballX, ballY, 29, 29, spin)
}

function paint(): void {
  draw(court, 500, 300, 1000, 600)
  for (let y = 100; y < 600; y += 200) for (let x = 100; x < 1000; x += 200) draw(grain, f32(x), f32(y), 200, 200, 0, 0xffffff, .052)
  const wind = Mathf.sin(time * .86) * .028
  draw(palm, 55, 549, 551, 541, wind + .35, art.INK, .33)
  draw(palm, 992, 75, 568, 574, wind + 2, art.INK, .33)
  draw(palm, 4, 582, 338, 338, wind + .35)
  draw(palm, 988, 4, 362, 362, wind + 2)
  draw(parasol, 74, 52, 192, 192, .18, art.INK, .38)
  draw(parasol, 47, 28, 192, 192, .18)
  draw(parasol, 979, 601, 212, 212, 1, art.INK, .38)
  draw(parasol, 950, 577, 212, 212, 1)
  player(left, LEFT, red)
  player(right, RIGHT, blue)
  if (phase == Phase.Live) flight()
  if (phase == Phase.Ready) {
    title()
    callout(prompt)
  } else if (paused || phase == Phase.Over) {
    draw(scoreCard, 504, 317, 354, 98, 0, art.INK, .42)
    draw(scoreCard, 500, 310, 354, 98, 0, art.INK)
    const label = paused ? pausedLabel : wins[(duo ? 2 : 0) + (leftScored ? 0 : 1)]
    draw(label, 500, 310, f32(label.width) * .74, 48, 0, art.LIME)
    callout(paused ? resume : replay)
  } else if (phase == Phase.Point) {
    const label = pointLabels[(duo ? 2 : 0) + (leftScored ? 0 : 1)]
    const py: f32 = reduced ? 315 : 315 + Mathf.max(0, .14 - clock) * 110
    draw(pill, 500, py, 212, 64, 0, art.INK)
    draw(label, 500, py, duo ? 112 : 136, 30, 0, art.LIME)
  }
  for (let i = 0; i < bits.length; i++) {
    const p = bits[i]
    if (p.life <= 0) continue
    if (p.paper) draw(scoreCard, p.x, p.y, 10, 5, p.life * 7, p.color)
    else draw(spark, p.x, p.y, 36 * p.life, 58 * p.life, p.life * 4, p.color)
  }
  board()
  // Clip canopy and umbrella overhangs when the view has letterboxing.
  const side: f32 = 1 / sx - 500, end: f32 = 1 / sy - 300
  if (side > .01) {
    draw(ink, -side / 2, 300, side, 600, 0, art.INK)
    draw(ink, 1000 + side / 2, 300, side, 600, 0, art.INK)
  }
  if (end > .01) {
    draw(ink, 500, -end / 2, 1000, end, 0, art.INK)
    draw(ink, 500, 600 + end / 2, 1000, end, 0, art.INK)
  }
  pass.present()
}

export function start(): void {
  window("Rally Club")
  size(1000, 664)
  court = art.court()
  grain = art.grain()
  palm = art.palm()
  parasol = art.parasol()
  logo = art.logo()
  for (let i = 0; i < 4; i++) {
    const u = f32(i % 2), v = f32(i / 2), k = i * 11
    vertices[k] = u - .5; vertices[k + 1] = v - .5
    vertices[k + 3] = vertices[k + 4] = vertices[k + 5] = vertices[k + 8] = 1
    vertices[k + 9] = u; vertices[k + 10] = v
  }
  indices[0] = 0; indices[1] = 2; indices[2] = 1; indices[3] = 1; indices[4] = 2; indices[5] = 3
  m[10] = m[15] = 1; m[14] = .5
  for (let i = 0; i <= WIN; i++) digits.push(art.label(i.toString(), 4))
  for (let i = 0; i < 96; i++) bits.push(new Particle())
  reset()
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  reduced = prefersReducedMotion()
  sx = Mathf.min(2.0 / 1000, 2.0 / (600 * aspect))
  sy = sx * aspect
  const key = keyDown(Key.Space), restart = keyDown(Key.R)
  const click = pressed != 0 && !held
  // In two-player mode W/S or Left/Right drive red. Up/Down drive blue.
  const l = i32(keyDown(Key.S) || keyDown(Key.Right)) - i32(keyDown(Key.W) || keyDown(Key.Left))
  const r = i32(keyDown(Key.Down)) - i32(keyDown(Key.Up))
  if (click) dragRight = duo && pointerX() > 0
  if (restart && !resetHeld) reset()
  else if ((key && !space) || (click && (phase == Phase.Ready || phase == Phase.Over || paused))) toggle()
  else if (phase == Phase.Ready && (l != 0 || r != 0)) serve()
  resetHeld = restart; space = key; held = pressed != 0
  if (!paused) {
    elapsed += clamp(dt, 0, .08)
    while (elapsed >= STEP) {
      if (!reduced) time += STEP
      step(!duo && l == 0 ? r : l, r, held, 300 - pointerY() / sy)
      elapsed -= STEP
    }
  }
  paint()
}
