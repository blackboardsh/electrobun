// A little print shop for the court, the players and the lettering. Each
// image is drawn once in Wasm. Thunder reuses it for the rest of the match.
import { Texture } from "electrobun/thunder"

export const INK: u32 = 0x0b3034, PAPER: u32 = 0xfff9de, LIME: u32 = 0xeaff71
const CORAL: u32 = 0xff583d, BLUE: u32 = 0x525dff

function mix(a: u32, b: u32, t: i32): u32 {
  let rgb: u32 = 0
  for (let i = 0; i <= 16; i += 8) {
    const n = i32(a >> i & 255), m = i32(b >> i & 255)
    rgb |= u32(n + ((m - n) * t >> 8)) << i
  }
  return rgb
}

function rgba(c: u32, a: i32): u32 {
  return u32(a) << 24 | (c & 255) << 16 | (c & 0xff00) | c >> 16
}

class Paper {
  data: Uint8Array
  seed: u32 = 931
  constructor(public w: i32, public h: i32) {
    this.data = new Uint8Array(w * h * 4)
  }
  texture(): Texture { return new Texture(this.w, this.h, this.data) }
  rand(n: i32): i32 {
    this.seed = 1664525 * this.seed + 1013904223
    return i32(this.seed >> 8) % n
  }
  dot(x: i32, y: i32, c: u32, a: i32 = 255): void {
    if (x < 0 || y < 0 || x >= this.w || y >= this.h) return
    store<u32>(this.data.dataStart + (y * this.w + x) * 4, rgba(c, a))
  }
  // Clip the span, pack a pixel as one RGBA word and double the filled
  // section with bulk copies. Cost grows slowly even for very long lines.
  span(x: i32, y: i32, end: i32, color: u32): void {
    const first = max(0, x), bytes = (min(end, this.w) - first) * 4
    if (bytes <= 0 || y < 0 || y >= this.h) return
    const row = this.data.dataStart + (y * this.w + first) * 4
    for (let i = 0; i < min(bytes, 32); i += 4) store<u32>(row + i, color)
    for (let i = 32; i < bytes; i *= 2) memory.copy(row + i, row, min(i, bytes - i))
  }
  box(x: i32, y: i32, w: i32, h: i32, c: u32, r: i32 = 0, a: i32 = 255): void {
    const color = rgba(c, a)
    for (let j = max(0, -y); j < min(h, this.h - y); j++) {
      let inset = 0
      if (r > 0) {
        const dy = max(0, r - min(j + 1, h - j))
        inset = r - i32(Mathf.sqrt(f32(r * r - dy * dy)) + .5)
      }
      this.span(x + inset, y + j, x + w - inset, color)
    }
  }
  disk(x: i32, y: i32, r: i32, c: u32, a: i32 = 255): void {
    this.box(x - r, y - r, 2 * r + 1, 2 * r + 1, c, r, a)
  }
  line(x: f32, y: f32, u: f32, v: f32, thick: f32, c: u32): void {
    const r = i32(thick * .5)
    if (x == u || y == v) {
      const x0 = i32(Mathf.min(x, u)), y0 = i32(Mathf.min(y, v))
      this.box(x0 - r, y0 - r, i32(Mathf.abs(x - u)) + 2 * r + 1, i32(Mathf.abs(y - v)) + 2 * r + 1, c, r)
      return
    }
    const n = max(1, i32(Mathf.max(Mathf.abs(x - u), Mathf.abs(y - v))))
    for (let i = 0; i <= n; i++) {
      const t = f32(i) / f32(n)
      this.disk(i32(x + (u - x) * t), i32(y + (v - y) * t), r, c)
    }
  }
  // A tapered triangle, swept in scan lines.
  tri(x: f32, y: f32, u: f32, v: f32, p: f32, q: f32, c: u32): void {
    let tmp: f32 = 0
    if (y > v) { tmp = x; x = u; u = tmp; tmp = y; y = v; v = tmp }
    if (v > q) { tmp = p; p = u; u = tmp; tmp = q; q = v; v = tmp }
    if (y > v) { tmp = x; x = u; u = tmp; tmp = y; y = v; v = tmp }
    for (let i = max(0, i32(Mathf.ceil(y))); i < min(this.h, i32(Mathf.ceil(q))); i++) {
      const j = f32(i)
      const a = x + (p - x) * (j - y) / (q - y)
      const b = j < v ? x + (u - x) * (j - y) / (v - y) : u + (p - u) * (j - v) / (q - v)
      this.span(i32(Mathf.min(a, b)), i, i32(Mathf.max(a, b)) + 1, rgba(c, 255))
    }
  }
}

// Tile a faint layer of paper grain, sharing one sample across the court.
export function grain(): Texture {
  const a = new Paper(200, 200)
  for (let i = 0; i < a.data.length; i += 4) {
    store<u32>(a.data.dataStart + i, 0xff000000 | u32(a.rand(256)) * 0x010101)
  }
  return a.texture()
}

// Playing surface, sandy apron and wooden bleachers. All dimensions in
// court coordinates, with a 1:1 match between painted lines and walls.
export const LEFT = 88, RIGHT = 912, TOP = 90, BOTTOM = 544
export function court(): Texture {
  const a = new Paper(1000, 600)
  a.box(0, 0, 1000, 600, 0xf4ad74)
  for (let i = 0; i < 1000; i += 44) {
    a.box(i, 0, 1, 600, 0xd69265)
    a.box(i + 1, 0, 1, 600, 0xffc38b)
  }
  for (let i = 0; i < 600; i += 46) a.box(0, i, 1000, 1, 0xda9164)
  a.box(37, 36, 938, 556, 0xaf7259, 8)
  a.box(30, 26, 940, 558, PAPER, 8)
  a.box(34, 30, 932, 550, 0x166a65, 5)
  for (let y = 32; y < 578; y++) {
    a.box(37, y, 926, 1, mix(0x269e87, 0x087c76, (y - 32) * 256 / 546))
  }
  for (let y = TOP; y <= BOTTOM; y++) {
    const t = (y - TOP) * 256 / (BOTTOM - TOP)
    const tone = mix(0x53e5ba, 0x20ba9f, t)
    a.box(LEFT, y, RIGHT - LEFT, 1, tone)
    if (y >= 158 && y <= 476) a.box(LEFT, y, RIGHT - LEFT, 1, mix(0x16c6ac, 0x0ca194, t))
    for (let i = 0; i < 8; i++) {
      const x = LEFT + 103 * i
      a.box(x, y, 51, 1, mix((y >= 158 && y <= 476 ? mix(0x16c6ac, 0x0ca194, t) : tone), 0xfaffe3, 9))
    }
  }
  const mint: u32 = 0xe0ffdf
  a.box(LEFT - 3, TOP - 3, 830, 5, PAPER)
  a.box(LEFT - 3, BOTTOM - 2, 830, 5, PAPER)
  for (let i = 0; i < 2; i++) {
    const x = i == 0 ? LEFT : RIGHT
    a.box(x - 2, TOP, 5, 455, PAPER)
    a.box(i == 0 ? LEFT : RIGHT - 13, 315, 13, 4, PAPER)
    a.box(i == 0 ? 289 : 708, 157, 3, 321, mint)
    a.box(LEFT, i == 0 ? 156 : 475, 824, 3, mint)
  }
  a.box(290, 316, 420, 3, mint)
  // The net and its diagonal shadow.
  for (let y = 62; y <= 571; y++) {
    if (y % 8 == 0) a.box(502, y, 10, 1, 0x138b7b)
    if (y % 6 == 0) a.box(495, y, 8, 1, 0x125b58)
  }
  a.box(510, 67, 2, 508, 0x138b7b)
  a.box(495, 63, 2, 508, 0x124f50)
  a.box(500, 63, 3, 508, 0x124f50)
  a.box(498, 63, 3, 508, PAPER)
  for (let i = 0; i < 2; i++) {
    const y = i == 0 ? 65 : 566
    a.disk(504, y + 4, 9, 0x104449)
    a.disk(499, y, 9, INK)
    a.disk(499, y, 6, PAPER)
    a.disk(498, y - 1, 3, 0xb9c9b9)
  }
  // Benches along the sidelines, with rolled towels and a few spare balls.
  for (let i = 0; i < 2; i++) {
    const x = i == 0 ? 10 : 966, y = i == 0 ? 250 : 202
    a.box(x + 6, y + 9, 25, 133, 0x905f46, 4)
    a.box(x - 2, y + 10, 28, 8, INK, 1)
    a.box(x - 2, y + 114, 28, 8, INK, 1)
    for (let k = 0; k < 3; k++) {
      a.box(x + 9 * k, y, 8, 133, 0x995840, 2)
      a.box(x + 9 * k, y, 8, 130, 0xffcb80, 1)
      a.box(x + 9 * k, y, 2, 130, PAPER)
      a.dot(x + 9 * k + 3, y + 12, INK)
      a.dot(x + 9 * k + 3, y + 117, INK)
    }
    const towel = i == 0 ? CORAL : BLUE
    a.box(x - 1, y + 28, 26, 32, towel, 2)
    a.box(x, y + 31, 25, 3, PAPER)
    a.box(x, y + 37, 25, 2, PAPER)
    for (let j = 0; j < 3; j++) {
      const bx = x + 6 + a.rand(16), by = y + 81 + 10 * j
      a.disk(bx + 2, by + 3, 5, 0x936852)
      a.disk(bx, by, 5, LIME)
      a.disk(bx - 2, by - 2, 2, PAPER)
    }
  }
  return a.texture()
}

// Arching fronds built from pairs of tapered leaflets. Reuse their silhouette
// with a dark tint for the long afternoon shadows cast onto the court.
export function palm(): Texture {
  const a = new Paper(380, 380)
  for (let k = 0; k < 8; k++) {
    const theta = f32(k) * 2.39 + .12
    const dx = Mathf.cos(theta), dy = Mathf.sin(theta)
    const size: f32 = 177 - f32(k * 4) + f32(a.rand(10))
    const dark = k < 3 ? 0x074448 : k < 6 ? 0x007353 : 0x0e9151
    const light = k < 3 ? 0x0b6b53 : k < 6 ? 0x2ba356 : 0x84c75b
    let px: f32 = 190, py: f32 = 190
    for (let j = 1; j < 18; j++) {
      const t = f32(j) / 18
      const curve = size * (.28 * t * t - .14 * t)
      const x: f32 = 190 + dx * size * t - dy * curve, y: f32 = 190 + dy * size * t + dx * curve
      a.line(px, py, x, y, 4 - 3 * t, light)
      for (let side = -1; side <= 1; side += 2) {
        const s = f32(side)
        const span = size * (.15 + .064 * Mathf.sin(t * 3) - t * .095) * (.85 + f32(a.rand(26)) * .01)
        const tipX = x + (dx * .82 - s * dy) * span, tipY = y + (dy * .82 + s * dx) * span
        const c = side == 1 ? dark : light
        const midX = x + (dx * .22 - s * dy * .66) * span, midY = y + (dy * .22 + s * dx * .66) * span
        a.tri(x - dx * 6, y - dy * 6, x + dx * 1, y + dy * 1, midX, midY, c)
        a.tri(midX, midY, tipX, tipY, x + dx, y + dy, c)
        if (j % 4 != 0) a.tri(x - dx * 3, y - dy * 3, midX, midY, tipX, tipY, mix(c, 0xc8e963, 37))
      }
      px = x; py = y
    }
    a.line(190, 190, 190 + dx * size * .5, 190 + dy * size * .5, 1, 0xc6db63)
  }
  return a.texture()
}

export function parasol(): Texture {
  const a = new Paper(202, 202)
  for (let i = 0; i < 16; i++) {
    const t = f32(i) * Mathf.PI / 8
    const x: f32 = 101 + Mathf.cos(t) * 97, y: f32 = 101 + Mathf.sin(t) * 97
    const u: f32 = 101 + Mathf.cos(t + Mathf.PI / 8) * 97, v: f32 = 101 + Mathf.sin(t + Mathf.PI / 8) * 97
    const m = (x + u) * .5, n = (y + v) * .5
    const c = i % 2 == 0 ? CORAL : PAPER
    const shadow = i % 2 == 0 ? 0xb83032 : 0xd79471
    const shade = i32((Mathf.sin(t + .5) + 1) * 68)
    a.tri(x, y, u, v, 101, 101, mix(c, shadow, shade))
    a.tri(101, 101, m, n, u, v, mix(c, shadow, shade + 36))
    a.tri(101, 101, x, y, x + (m - x) * .22, y + (n - y) * .22, mix(c, PAPER, 45))
  }
  a.disk(103, 104, 9, 0xc75637)
  a.disk(101, 101, 8, PAPER)
  a.disk(101, 101, 4, CORAL)
  return a.texture()
}

export function paddle(right: bool): Texture {
  const a = new Paper(28, 112)
  const side = right ? 0x29319a : 0xbc3029, face = right ? BLUE : CORAL
  a.box(1, 3, 26, 106, INK, 11)
  a.box(3, 5, 22, 102, side, 10)
  a.box(3, 4, 21, 99, PAPER, 10)
  a.box(5, 6, 17, 95, face, 8)
  a.box(7, 11, 2, 76, mix(face, PAPER, 95), 1)
  for (let i = 0; i < 3; i++) a.box(5, 20 + 5 * i, 17, 3, PAPER)
  for (let j = 0; j < 5; j++) for (let i = 0; i < 2; i++) a.disk(11 + i * 5, 69 + 5 * j, 1, side)
  return a.texture()
}

export function tennisBall(): Texture {
  const a = new Paper(64, 64)
  for (let y = 0; y < 64; y++) for (let x = 0; x < 64; x++) {
    const dx = f32(x) - 31.5, dy = f32(y) - 31.5
    const d = Mathf.sqrt(dx * dx + dy * dy)
    if (d > 31) continue
    const seam = Mathf.abs(Mathf.abs(dx) - 11 - dy * dy * .028) < 2.4
    const hue = seam ? PAPER : mix(0xfaff79, 0xbcdc17, max(0, i32(2.6 * (dx + dy + d))))
    a.dot(x, y, d > 28 ? INK : hue)
  }
  return a.texture()
}

export function spot(): Texture {
  const a = new Paper(64, 64)
  a.disk(32, 32, 31, 0xffffff)
  return a.texture()
}

export function star(): Texture {
  const a = new Paper(40, 40)
  for (let i = 0; i < 40; i++) {
    const k = i32(f32(19) * Mathf.pow(1 - Mathf.abs(f32(i) - 19.5) / 20, 3))
    a.box(19 - k, i, k * 2 + 2, 1, 0xffffff)
  }
  return a.texture()
}

export function badge(w: i32, h: i32, r: i32): Texture {
  const a = new Paper(w, h)
  a.box(0, 0, w, h, 0xffffff, r)
  return a.texture()
}

// Build the slanted wordmark from solid blocks, carved counters and wedges.
// Tilt the finished rows to get the italic cut.
export function logo(): Texture {
  const a = new Paper(754, 126)
  for (let i = 0; i < 9; i++) {
    const x = 33 + i * 76 + (i < 5 ? 0 : 17)
    const letter = "RALLYCLUB".charAt(i)
    const color = i < 5 ? PAPER : LIME
    if (letter == "L") {
      a.box(x, 8, 25, 96, color)
      a.box(x, 82, 69, 22, color)
    } else if (letter == "A") {
      a.box(x, 8, 70, 96, color, 18)
      a.box(x, 50, 70, 54, color)
      a.box(x + 25, 30, 20, 29, 0, 4, 0)
      a.box(x + 25, 79, 20, 25, 0, 0, 0)
    } else if (letter == "Y") {
      for (let j = 0; j < 64; j++) {
        const b = j * 22 / 64
        a.box(x + b, 8 + j, 26, 1, color)
        a.box(x + 44 - b, 8 + j, 26, 1, color)
      }
      a.box(x + 22, 72, 26, 32, color)
    } else if (letter == "U") {
      a.box(x, 8, 70, 96, color, 19)
      a.box(x, 8, 70, 56, color)
      a.box(x + 25, 8, 20, 74, 0, 5, 0)
      a.box(x + 25, 8, 20, 23, 0, 0, 0)
    } else if (letter == "C") {
      a.box(x, 8, 70, 96, color, 19)
      a.box(x + 25, 30, 20, 52, 0, 6, 0)
      a.box(x + 34, 44, 37, 24, 0, 0, 0)
    } else {
      a.box(x, 8, 69, 55, color, 15)
      a.box(x, 8, 25, 96, color)
      if (letter == "B") {
        a.box(x, 48, 71, 56, color, 15)
        a.box(x + 25, 64, 21, 19, 0, 5, 0)
      } else {
        for (let j = 0; j < 50; j++) a.box(x + 26 + j * 20 / 50, 54 + j, 26, 1, color)
      }
      a.box(x + 25, 28, 19, 18, 0, 4, 0)
    }
  }
  const ink = new Paper(754, 126)
  for (let y = 0; y < a.h; y++) {
    const slant = 12 - (y - 8) / 4
    memory.copy(ink.data.dataStart + 4 * (y * a.w + slant + 20), a.data.dataStart + 4 * (y * a.w + 20), 4 * (a.w - 40))
  }
  return ink.texture()
}

// A tiny single-stroke alphabet, on an 8 by 12 grid. Two hexadecimal
// digits give the column and row of each corner. A space lifts the pen.
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+"
const strokes = [
  "0c032060838c 0787", "0c006081846606 66888a6c0c", "826020020a2c6c8a", "000c5c8a826000",
  "80000c8c 0666", "80000c 0666", "826020020a2c6c8a8747", "000c 808c 0686",
  "1080 404c 1c7c", "1080885c2c0a08", "000c 80068c", "000c8c",
  "0c0046808c", "0c008c80", "022060828a6c2c0a02", "0c006082856707",
  "022060828a6c2c0a02 578c", "0c006082846606 468c", "82602002042666888a6c2c0a", "0080 404c",
  "000a2c6c8a80", "003c5c80", "001c4a7c80", "008c 800c", "004680 464c", "00800c8c",
  "022060828a6c2c0a02", "13404c 1c7c", "03206082850b0c8c", "00804666888a6c1c0b", "606c 500888",
  "80000666888a6c1c0b", "7060030a2c6c8a886606", "00802c", "022060828466260402 26080a2c6c8a8866",
  "1c6c8a82602002042686", "0686 424a",
]

export function label(s: string, scale: i32 = 2): Texture {
  const a = new Paper((s.length * 12 + 1) * scale, 16 * scale)
  const size = f32(scale)
  for (let k = 0; k < s.length; k++) {
    const n = alphabet.indexOf(s.charAt(k))
    if (n < 0) continue
    const path = strokes[n]
    let px: f32 = 0, py: f32 = 0, draw = false
    for (let j = 0; j < path.length;) {
      if (path.charAt(j) == " ") { draw = false; j++; continue }
      const x = f32(k * 12 + 2 + "0123456789abc".indexOf(path.charAt(j++))) * size
      const y: f32 = (2 + f32("0123456789abc".indexOf(path.charAt(j++)))) * size
      if (draw) a.line(px, py, x, y, size * 2, 0xffffff)
      px = x; py = y; draw = true
    }
  }
  return a.texture()
}
