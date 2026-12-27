// A tiny cutout puppet. Paint each part once, then pose it with Thunder transforms.
import { IndexedGeometry, RenderPass, Texture } from "electrobun/thunder"

const pass = new RenderPass()
const matrix = new Float32Array(16)
const vertices = new Float32Array(44)
const indices = new Uint32Array(6)
const quad = new IndexedGeometry(vertices, indices)
const ink: u32 = 0x462e40
const cream: u32 = 0xfffdf6
const shade: u32 = 0xe5d4dc
const coral: u32 = 0xff646b
let scale: f32 = 1

class Part {
  pixels: Uint8Array
  texture: Texture

  constructor(public w: i32, public h: i32, public detail: i32 = 2) {
    const pixels = new Uint8Array(w * h * detail * detail * 4)
    this.pixels = pixels
    this.texture = new Texture(detail * w, detail * h, pixels)
  }

  // Work in points, with extra texels for small parts that rotate.
  oval(x: f32, y: f32, rx: f32, ry: f32, color: u32, opacity: f32 = 1): this {
    const density = f32(this.detail), stride = this.texture.width
    const left = max(0, i32(density * (x - rx - 1)))
    const right = min(stride, i32(density * (x + rx + 1)))
    const top = max(0, i32(density * (y - ry - 1)))
    const bottom = min(this.texture.height, i32(density * (y + ry + 1)))
    const packed = 0xff000000 | (color >> 16) | (color & 0xff00) | (color << 16)
    for (let j = top; j < bottom; j++) {
      const dy = ((f32(j) + 0.5) / density - y) / ry
      for (let i = left; i < right; i++) {
        const dx = ((f32(i) + 0.5) / density - x) / rx
        const inside: f32 = 1 - dx * dx - dy * dy
        if (inside < -1) continue
        const edge: f32 = 0.50 / Mathf.sqrt(dx * dx / (rx * rx) + dy * dy / (ry * ry) + 0.00001)
        const a = opacity * Mathf.min(1, 0.5 + inside * edge)
        if (a <= 0) continue
        const p = 4 * (j * stride + i)
        if (a == 1) {
          store<u32>(this.pixels.dataStart + p, packed)
          continue
        }
        const under: f32 = (1 - a) * f32(this.pixels[p + 3]) / 255
        for (let k = 0; k < 3; k++) {
          const c = (color >> (16 - k * 8)) & 255
          this.pixels[p + k] = u8((a * f32(c) + under * f32(this.pixels[p + k])) / (a + under) + 0.5)
        }
        this.pixels[p + 3] = u8(255 * (a + under) + 0.5)
      }
    }
    return this
  }

  stroke(x: f32, y: f32, endX: f32, endY: f32, radius: f32, color: u32): this {
    const n = i32(Mathf.ceil(Mathf.max(Mathf.abs(endX - x), Mathf.abs(endY - y)) * 2))
    for (let i = 0; i <= n; i++) {
      const t = f32(i) / f32(n)
      this.oval(x + (endX - x) * t, y + (endY - y) * t, radius, radius, color)
    }
    return this
  }

  draw(x: f32, y: f32, turn: f32 = 0, sx: f32 = 1, sy: f32 = 1,
       tint: u32 = 0xffffff, alpha: f32 = 1): void {
    const c = Mathf.cos(turn), s = Mathf.sin(turn)
    const w = sx * f32(this.w) * scale / 144, h = sy * f32(this.h) * scale / 144
    matrix[0] = c * w
    matrix[1] = -s * w
    matrix[4] = -s * h
    matrix[5] = -c * h
    matrix[12] = x * scale / 72
    matrix[13] = -y * scale / 72
    pass.draw(quad, matrix, tint, true, null, null, this.texture, alpha, true)
  }
}

const ear = new Part(21, 49, 4)
const head = new Part(74, 56)
const body = new Part(54, 46)
const paw = new Part(16, 22, 4)
const foot = new Part(25, 16, 3)
const tail = new Part(21, 21)
const eye = new Part(13, 16)
const lid = new Part(14, 7)
const cheek = new Part(15, 9)
const nose = new Part(17, 12)
const scarf = new Part(47, 15)
const ribbon = new Part(15, 24)
const bell = new Part(12, 12)
const shadow = new Part(75, 12)
const heart = new Part(16, 16)
const dream = new Part(15, 14)

export function paint(): void {
  indices[1] = 2
  indices[2] = 1
  indices[3] = 1
  indices[4] = 2
  indices[5] = 3
  matrix[15] = 1
  for (let i = 0; i < 4; i++) {
    const p = i * 11, u = f32(i % 2), v = f32(i / 2)
    vertices[p] = u * 2 - 1
    vertices[p + 1] = v * 2 - 1
    vertices[p + 3] = vertices[p + 4] = vertices[p + 5] = vertices[p + 8] = 1
    vertices[p + 9] = u
    vertices[p + 10] = v
  }

  ear.oval(10.5, 24.5, 10, 24, ink).oval(10.5, 24.5, 7.7, 21.7, cream)
     .oval(10.5, 26, 4.6, 17.8, 0xef8f98).oval(10.5, 29, 4.2, 14.7, 0xffb4aa)
  head.oval(37, 28, 36.5, 27.5, ink).oval(37, 28, 34, 25, shade)
      .oval(37, 26, 33.8, 23.9, cream).oval(28, 11, 8, 3.5, 0xffffff)
  body.oval(27, 23, 26.5, 22.5, ink).oval(27, 23, 24, 20, shade)
      .oval(26, 21, 23, 18.6, cream).oval(26, 29, 12, 9.5, 0xffeedc)
  paw.oval(8, 11, 7.5, 10.5, ink).oval(8, 11, 5.4, 8.4, shade).oval(8, 10, 5.1, 7.2, cream)
  foot.oval(12.5, 8, 12, 7.5, ink).oval(12.5, 8, 9.7, 5.3, cream)
      .oval(11, 11.5, 0.8, 1.5, 0xca9fa4).oval(15, 11.5, 0.8, 1.5, 0xca9fa4)
  tail.oval(10.5, 10.5, 10, 10, ink).oval(10.5, 10.5, 8, 8, shade).oval(10, 9, 7.5, 6.5, cream)
  eye.oval(6.5, 8, 5.7, 7.3, 0x35233a).oval(6.5, 11.2, 4.2, 2.9, 0x86504b)
     .oval(4.7, 5.3, 2.4, 2.4, 0xffffff).oval(8.6, 10.5, 1.2, 1.2, 0xffe6ac)
  for (let i = -5; i <= 5; i++) lid.oval(f32(i + 7), 2 + f32(i * i) * 0.11, 1.25, 1.25, ink)
  cheek.oval(7.5, 4.5, 7.2, 4, 0xff9c9b).oval(5.5, 3.6, 1.5, 0.9, 0xffddcf)
  nose.oval(8.5, 3.7, 3, 2, 0xaa5262).oval(8.5, 5, 1.7, 1.4, 0xaa5262)
  for (let i = -6; i <= 6; i++) {
    const t = f32(abs(i) - 3)
    nose.oval(8.5 + f32(i), 8.6 - 0.22 * t * t, 0.86, 0.86, ink)
  }
  scarf.oval(23.5, 7.5, 23, 7, ink).oval(23.5, 7.5, 20.7, 4.9, 0xd83756)
       .oval(23, 6, 18.6, 3.6, coral)
  ribbon.oval(7.5, 12, 7, 11.5, ink).oval(7.5, 12, 5, 9.6, coral)
        .oval(7.5, 16.5, 4.5, 1.7, 0xffc795)
  bell.oval(6, 6, 5.8, 5.8, ink).oval(6, 6, 4, 4, 0xffb83d).oval(4.5, 4.6, 1.7, 1.7, 0xfff4aa)
  shadow.oval(37.5, 6, 37, 5, 0x21152e, 0.20).oval(37.5, 6, 28, 3.5, 0x21152e, 0.18)
  heart.oval(5, 6, 4.5, 4.5, coral).oval(11, 6, 4.5, 4.5, coral)
       .stroke(5, 7, 8, 11, 3.3, coral).stroke(11, 7, 8, 11, 3.3, coral)
       .oval(4, 4.5, 1.5, 1.2, 0xffdbcc)
  for (let i = 0; i < 2; i++) {
    const r: f32 = i == 0 ? 2.2 : 1.15
    const c: u32 = i == 0 ? ink : 0xfff8ea
    dream.stroke(3, 2.5, 12, 2.5, r, c).stroke(12, 2.5, 3, 11.5, r, c).stroke(3, 11.5, 12, 11.5, r, c)
  }
}

// All joints share a ground line. The paws leave it a beat after the head.
export function pose(time: f32, gait: f32, run: f32, face: f32, look: f32,
                     nap: f32, joy: f32, zoom: f32, fur: u32, still: bool): void {
  scale = zoom
  const wave = Mathf.sin(gait), step = wave * run
  const happy: f32 = joy > 0 ? (still ? 1 : Mathf.sin(joy * Mathf.PI)) : 0
  const bounce: f32 = (1 - Mathf.cos(gait)) * run * 0.5
  const lift: f32 = still ? 0 : Mathf.max(8 * bounce, 9 * happy)
  const breath: f32 = still ? 0 : Mathf.sin(time * 3) * 0.85
  const wag: f32 = still ? 0 : Mathf.sin(joy * 14) * happy
  const lean: f32 = 4 * face + 3 * wag
  const hx: f32 = lean * 0.8
  const hy: f32 = -3 + 22 * nap - lift + breath
  const by: f32 = 27 + 4 * nap - lift
  const sleep: bool = nap > 0.55
  const blink: bool = !still && time % 3.7 > 3.55
  const tailSide: f32 = face > 0 ? -1 : 1

  shadow.draw(0, 50, 0, 1 - lift * 0.02, 1, 0xffffff, 1 - lift * 0.036)
  // Two little puffs trail behind the heels during a dash.
  if (run > 0.72) {
    const dust: f32 = (run - 0.72) * 3
    tail.draw(tailSide * (41 + step * 3), 37, 0, 0.42, 0.37, cream, dust)
    tail.draw(tailSide * (53 + step * 2), 31 - step * 3, 0, 0.23, 0.2, cream, dust * 0.82)
  }
  tail.draw(tailSide * 26, by + 2 + step * 4 + breath, 0, 1, 1, fur)
  body.draw(0, by, 0.1 * step, 1 + nap * 0.14, 1 - nap * 0.22, fur)
  for (let side: f32 = -1; side <= 1; side += 2) {
    foot.draw(side * (14 + step * 3), 45 - lift * 0.75 + side * step * 3,
              side * (0.07 - bounce * 0.44), 1, 1, fur)
    const twitch: f32 = still ? 0 : Mathf.sin(4 * time + side) * 0.055
    const tilt = side * (0.22 + 1.01 * nap + happy * 0.28 + twitch) - face * (0.08 + 0.56 * run) + step * 0.14
    ear.draw(hx + side * 13 + Mathf.sin(tilt) * 18, hy - 14 - Mathf.cos(tilt) * 18,
             tilt, 1, 1, fur)
  }
  ribbon.draw(19 * tailSide, by + 3, -tailSide * (0.65 + run * 0.5))
  scarf.draw(0, by - 1)
  bell.draw(lean + 3 * step, by + 3)
  for (let side: f32 = -1; side <= 1; side += 2) {
    const up = happy * 15 + nap * 2 + side * step * 4
    paw.draw(side * (13 + 20 * happy + 3 * nap), by + 8 - up,
             side * (0.31 - happy * 1.15 - nap * 0.7), 1, 1, fur)
  }
  head.draw(hx, hy, wag * 0.09, 1 + nap * 0.03, 1 - nap * 0.1, fur)
  const fx = hx + lean, fy = hy + look * 3
  for (let side: f32 = -1; side <= 1; side += 2) {
    const ex = fx + side * 14.5, ey = fy + 2.8 + side * wag
    cheek.draw(fx + side * 22.5, fy + 11.5, side * 0.08, 0.90, 0.86)
    if (happy > 0.16) lid.draw(ex, ey)
    else if (sleep || blink) lid.draw(ex, ey, 0, 1, -1)
    else eye.draw(ex, ey)
  }
  nose.draw(fx, fy + 9 + breath * 0.35)
  if (sleep) {
    for (let i = 0; i < 2; i++) {
      const u: f32 = still ? 0.25 + f32(i) * 0.5 : (time * 0.52 + f32(i) * 0.5) % 1
      const size: f32 = 0.6 + 0.6 * u
      dream.draw(19 + u * 15, -14 - u * 29, -0.14, size, size, 0xffffff, Mathf.sin(u * Mathf.PI))
    }
  }
  if (happy > 0) {
    const rise: f32 = still ? 0.5 : joy
    heart.draw(41, -51 + rise * 25, 0.16, 1.25, 1.25, 0xffffff, happy)
    heart.draw(-42, -39 + rise * 24, -0.22, 0.85, 0.85, 0xffffff, happy)
  }
  pass.present()
}
