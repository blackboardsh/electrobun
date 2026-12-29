import { Texture } from "electrobun/thunder"

function channel(x: f32): u8 {
  return u8(Mathf.max(0, Mathf.min(255, x)))
}

// The grooves in oak run with the grain. Birch peels in horizontal strips.
// Each octave has a different aspect ratio so the shadows break up as well.
function hash(x: i32, y: i32): f32 {
  let n = u32(x) * 0x9e3779b9 + u32(y) * 0x17e6d17b
  n = (n ^ (n >> 16)) * 0x21f0aaad
  return f32((n ^ (n >> 15)) >> 8) / 16777216
}
function noise(x: f32, y: f32): f32 {
  const i = i32(Mathf.floor(x)),
    j = i32(Mathf.floor(y))
  let u = x - f32(i),
    v = y - f32(j)
  u = u * u * (3 - 2 * u)
  v = v * v * (3 - 2 * v)
  return (
    (hash(i, j) * (1 - u) + hash(i + 1, j) * u) * (1 - v) +
    (hash(i, j + 1) * (1 - u) + hash(i + 1, j + 1) * u) * v
  )
}

const D = isDefined(SPARK_NATIVE) ? 2 : 1
const barkPixels = new Uint8Array((128 / D) * (512 / D) * 4)
export function bark(birch: bool): Texture {
  const bytes = barkPixels
  let p = 0
  for (let j = 0; j < 512; j += D)
    for (let i = 0; i < 128; i += D) {
      const y = f32(j),
        x = f32(i) + 10 * noise(f32(i) * 0.038, y * 0.012) + 2 * noise(f32(i) * 0.15, y * 0.06)
      const groove = noise(x * 0.31, y * 0.045),
        grain = noise(x * 0.59, y * 0.19)
      const rough = hash(i, j) - 0.5
      let l: f32
      if (birch) {
        const mark = noise(f32(i) * 0.12, y * 0.7 + noise(f32(i) * 0.03, y * 0.07))
        l = 205 + 36 * grain + 28 * rough - 21 * groove - 1850 * Mathf.max(0, mark - 0.81)
      } else {
        l = 115 + 82 * rough + 46 * grain + 61 * groove - 190 * Mathf.max(0, 0.47 - groove)
      }
      unchecked((bytes[p++] = channel(l)))
      unchecked((bytes[p++] = channel(l * (birch ? 0.964 : 0.848))))
      unchecked((bytes[p++] = channel(l * (birch ? 0.9 : 0.688))))
      unchecked((bytes[p++] = 255))
    }
  return new Texture(128 / D, 512 / D, bytes)
}

const TILE = 128,
  SIDE = TILE * 4
let sequence: u32 = 123
function unit(): f32 {
  sequence = sequence * 1664525 + 1013904223
  return f32(sequence >> 8) / 16777216
}

// Paint one bent blade or twig, including the vein and the change in
// reflectance across the midrib. The source alpha preserves the fine tips.
function blade(
  pixels: Uint8Array,
  tile: i32,
  x: f32,
  y: f32,
  a: f32,
  len: f32,
  width: f32,
  light: f32,
  stem: bool
): void {
  const u = Mathf.sin(a),
    v = -Mathf.cos(a),
    ex = x + u * len,
    ey = y + v * len
  const left = max(0, i32(Mathf.min(x, ex) - width * 1.6 - 2))
  const right = min(TILE - 1, i32(Mathf.max(x, ex) + width * 1.6 + 2))
  const top = max(0, i32(Mathf.min(y, ey) - width * 1.6 - 2))
  const bottom = min(TILE - 1, i32(Mathf.max(y, ey) + width * 1.6 + 2))
  const bend = (unit() - 0.5) * width,
    warm = unit() * 0.33 + 0.7
  for (let j = top; j <= bottom; j++)
    for (let i = left; i <= right; i++) {
      const t = ((f32(i) - x) * u + (f32(j) - y) * v) / len
      if (t < 0 || t > 1) continue
      const k: f32 = 4 * t * (1 - t)
      const h = (f32(i) - x) * v - (f32(j) - y) * u - (stem ? f32(0) : k * bend)
      const r: f32 = width * (stem ? 1 - t * 0.6 : k * (0.68 + 0.58 * t + 0.09 * Mathf.sin(t * 27)))
      const cover = Mathf.min(1, (r - Mathf.abs(h)) * 0.68 + 0.52)
      if (cover <= 0) continue
      const p = 4 * ((j + (tile >> 2) * TILE) * SIDE + i + (tile & 3) * TILE)
      const intensity: f32 = light * (h < 0 ? 0.85 : 1.09) * (0.86 + 0.23 * t) + (Mathf.abs(h) < 0.45 ? 28 : 0)
      const alpha: f32 = cover + ((1 - cover) * unchecked(pixels[p + 3])) / 255
      const mix = cover / alpha
      unchecked((pixels[p] = channel(pixels[p] * (1 - mix) + intensity * (stem ? 1 : warm) * mix)))
      unchecked((pixels[p + 1] = channel(pixels[p + 1] * (1 - mix) + intensity * (stem ? 0.74 : 1) * mix)))
      unchecked(
        (pixels[p + 2] = channel(
          pixels[p + 2] * (1 - mix) + intensity * (stem ? 0.55 : 1.32 - 0.48 * warm) * mix
        ))
      )
      unchecked((pixels[p + 3] = channel(alpha * 255)))
    }
}

// Sixteen different sprays, each with its own branching and leaf angles.
// Daylight, ambient occlusion and seasonal pigments are applied in the mesh.
const foliagePixels = new Uint8Array(SIDE * SIDE * 4)
export const foliage = new Texture(SIDE, SIDE, foliagePixels)
export function paintSprays(birch: bool, row: i32): void {
  const pixels = foliagePixels
  if (row == 0) {
    sequence = 1377
    pixels.fill(0)
  }
  for (let tile = row * 4; tile < row * 4 + 4; tile++) {
    for (let sprig = 0; sprig < 8; sprig++) {
      const a: f32 = (f32(sprig) - 3.5) * 0.39 + (unit() - 0.5) * 0.42
      const reach: f32 = 23 + unit() * 24
      const x: f32 = 64,
        y: f32 = 72
      blade(pixels, tile, x, y, a, reach, 1.2, 104, true)
      const base: f32 = 92 + unit() * 102
      for (let k = 0; k < 9; k++) {
        const f: f32 = (f32(k) + 1) * 0.11
        const ox = x + Mathf.sin(a) * reach * f,
          oy = y - Mathf.cos(a) * reach * f
        const angle: f32 = a + (k % 2 == 1 ? f32(1) : -1) * (0.35 + unit() * 1.25) * (1 - f * 0.45)
        const length: f32 = 9 + unit() * 10
        blade(
          pixels,
          tile,
          ox,
          oy,
          angle,
          length,
          (birch ? 2.2 : 2.7) + unit() * 3,
          base * (0.61 + 0.55 * f) + unit() * 58,
          false
        )
      }
    }
  }
}

// A single, deterministic landscape. Paint distant details first so a blade
// can overlap the far hedgerow and a bank of haze can veil the next ridge.
namespace Meadow {
  // Native Spark interprets each pixel in Wasm. A softer, half-resolution
  // backdrop keeps the tree in focus and reduces startup work by about 75%.
  const D = isDefined(SPARK_NATIVE) ? 2 : 1
  export const W = 1440 / D,
    H = 810 / D
  let seed: u32 = 913572
  @inline
  function random(): f32 {
    seed = seed * 1664525 + 1013904223
    return f32(seed >> 8) / 16777216
  }
  @inline
  function mix(a: u32, b: u32, t: i32): u32 {
    const k = u32(min(256, max(0, t)))
    const rb = (a & 0xff00ff) * (256 - k) + (b & 0xff00ff) * k
    const g = (a & 0xff00) * (256 - k) + (b & 0xff00) * k
    return ((rb >> 8) & 0xff00ff) | ((g >> 8) & 0xff00)
  }
  @inline
  function fade(t: f32): f32 {
    return t * t * (3 - 2 * t)
  }
  @inline
  function blend(a: f32, b: f32, t: f32): f32 {
    return a + (b - a) * t
  }
  const field = new Float32Array(128 * 128)
  @inline
  function noise(x: f32, y: f32): f32 {
    const u = Mathf.floor(x),
      v = Mathf.floor(y)
    const l = i32(u) & 127,
      r = (l + 1) & 127,
      t = (i32(v) & 127) * 128,
      b = (t + 128) & 16383
    const fx = fade(x - u)
    const a = blend(unchecked(field[t + l]), unchecked(field[t + r]), fx)
    const c = blend(unchecked(field[b + l]), unchecked(field[b + r]), fx)
    return blend(a, c, fade(y - v))
  }

  // Build a low-resolution density field, then sample back toward the sun
  // through successively larger lobes for the silver edges and cool undersides.
  const SW = W / 2 + 1,
    SH = 256 / D + 2
  function sky(p: Uint32Array, step: i32): void {
    // The unpainted lower rows hold both half-resolution maps.
    // Reuse their memory once the sky has been upsampled.
    const vapor = Float32Array.wrap(p.buffer, (512 / D) * W * 4, SW * SH)
    const clouds = Uint32Array.wrap(p.buffer, ((512 / D) * W + SW * SH) * 4, SW * SH)
    if (step < 2) {
      for (let j = (step * SH) / 2; j < ((step + 1) * SH) / 2; j++) {
        const y = f32(j * D) * 2
        for (let i = 0; i < SW; i++) {
          const x = f32(i * D) * 2
          const upper = Mathf.max(
            1.125 - Mathf.abs(y - 361 + x * 0.156) * 0.023 - (1440.0 - x) * 0.0018,
            1.32 - Mathf.abs(y - 203 + x * 0.23) * 0.011 - x * 0.0014
          )
          const bank = Mathf.max(
            upper,
            Mathf.max(
              1.34 - Mathf.abs(y - 345) * 0.012 - Mathf.abs(x - 120) * 0.0015,
              1.23 - Mathf.abs(y - 370) * 0.015 - Mathf.abs(x - 1330) * 0.002
            )
          )
          let v: f32 = Mathf.max(bank, 0.57 - Mathf.abs(y - 447) * 0.021) - 0.48 + noise(x * 0.006, y * 0.008)
          if (v < -0.98) continue
          v += 0.5 * noise(x * 0.013, y * 0.018) + 0.24 * noise(x * 0.029, y * 0.04)
          if (v < -0.24) continue
          v +=
            0.13 * noise(x * 0.06, y * 0.089) +
            0.07 * noise(x * 0.137, y * 0.17) +
            0.04 * noise(x * 0.23, y * 0.32)
          unchecked((vapor[j * SW + i] = Mathf.max(0, v)))
        }
      }
    } else if (step == 2) {
      for (let j = 0; j < SH; j++) {
        const grad = mix(0x327ab0, 0xb4d9e3, j * D)
        const sky = mix(grad, 0xfff0d5, ((j * D - 114) * 5) / 4)
        for (let i = 0; i < SW; i++) {
          const k = j * SW + i,
            v = unchecked(vapor[k])
          const dx = f32(i * D - 112) * 0.0048,
            dy = f32(j * D - 130) * 0.009
          const glow: f32 = 1 / (1.0 + dx * dx + dy * dy)
          let c = mix(sky, 0xfff4d5, i32(glow * 132 + glow * glow * glow * 118))
          if (v > 0) {
            const near = unchecked(vapor[max(0, j - 3 / D) * SW + max(0, i - 4 / D)])
            const far = unchecked(vapor[max(0, j - 13 / D) * SW + max(0, i - 16 / D)])
            const sun = 1.1 - 0.92 * near - 0.36 * far + 0.94 * v
            const cloud = mix(0xa1b5cd, 0xfffff7, i32(256 * sun))
            c = mix(c, mix(cloud, 0xfff3d4, i32(glow * 139)), i32(v * 390))
          }
          // A small, diffuse glint through the broken cloud.
          const glare = 1.0 / (1.0 + 110.0 * (3.5 * dx * dx + dy * dy))
          unchecked((clouds[k] = mix(c, 0xfffef5, i32(glare * 302))))
        }
      }
    } else {
      for (let y = ((step - 3) * 256) / D; y < ((step - 2) * 256) / D; y++) {
        const row = y * W,
          n = (y / 2) * SW
        for (let x = 0; x < W; x += 2) {
          const k = n + x / 2
          let a = unchecked(clouds[k]),
            b = unchecked(clouds[k + 1])
          if (y & 1) {
            a = mix(a, unchecked(clouds[k + SW]), 128)
            b = mix(b, unchecked(clouds[k + SW + 1]), 128)
          }
          unchecked((p[row + x] = a))
          unchecked((p[row + x + 1] = mix(a, b, 128)))
        }
      }
      if (step == 4) {
        for (let y = 512 / D; y < 580 / D; y++)
          memory.copy(p.dataStart + y * W * 4, p.dataStart + (512 / D - 1) * W * 4, W * 4)
      }
    }
  }

  // Haze settles in the valley. A thinner fringe of trees catches sunlight
  // on the near slopes and breaks up their silhouettes at several scales.
  function hills(p: Uint32Array, step: i32): void {
    for (let tier = step * 2; tier < min(4, step * 2 + 2); tier++) {
      const color = tier == 0 ? 0x7699aa : tier == 1 ? 0x537884 : tier == 2 ? 0x436054 : 0x2b483a
      const veil = tier < 2 ? 0xffeff0 : 0xe3d69a
      for (let x = 0; x < W; x++) {
        const u = f32(x * D),
          edge = Mathf.abs(u - 720) / 720,
          phase = f32(tier * 8 + 37)
        const gust = noise(u * 0.0028, phase) * 39 + noise(u * 0.0077, phase) * 12 + noise(u * 0.018, phase) * 4
        const rough = noise(u * 0.054, phase) + noise(u * 0.158, phase) * 0.63 + random() * 0.6
        const ridge = 485 + tier * 31 - i32((54.0 - 11.0 * f32(tier)) * edge + gust + rough * f32(tier + 2))
        const crest = min(ridge, 572 - i32(rough * 4 + noise(u * 0.009, 12) * 8)) / D
        const light = i32((1.0 - u / 1440.0) * 61)
        const sun = 46 - 12 * tier + light + i32(noise(u * 0.013, phase) * 8)
        for (let y = crest; y < (593 + D - 1) / D; y++) {
          const shade = i32((noise(u * 0.031, f32(y * D) * 0.055) + random() * 0.6) * f32(tier * 7))
          const mist = max(0, y * D - 445 - 30 * tier)
          const c = mix(color, veil, sun + mist + shade)
          unchecked((p[y * W + x] = mix(c, 0xffedc0, light)))
        }
      }
    }
    // A thin fringe of woods in the valley and taller stands at the sides.
    if (step != 2) return
    for (let i = 0; i < 630; i++) {
      const x = i32(random() * f32(W)),
        y = i32(566.0 + random() * 29)
      const height = i32((noise(f32(x * D) * 0.013, 3) + 1) * 10 + random() * 13)
      crown(p, x, (y - height / 2) / D, height / (2 * D), i32(114.0 - f32(x * D) * 0.042 + random() * 26))
    }
    for (let i = 0; i < 124; i++) {
      const x = i32(random() * f32(W))
      const y = 581 + i32(random() * 12)
      const size = i32((noise(f32(x * D) * 0.007, 29) + 1) * 23 + random() * 36)
      const h = (size * abs(x * D - 720)) / 598
      if (h < 24) continue
      const light = i32(70.0 - f32(x * D) * 0.027 + random() * 32)
      for (let j = 0; j < 18; j++) {
        const u = f32(j) * 0.35,
          d = f32(h) * random() * 0.35
        const radius = i32((0.075 + random() * 0.105) * f32(h))
        crown(
          p,
          x + i32(Mathf.cos(u) * d) / D,
          (y - (h * 2) / 3 + i32(Mathf.sin(u) * d)) / D,
          radius / D,
          light + i32(random() * 20)
        )
      }
    }
  }

  function crown(p: Uint32Array, x: i32, y: i32, r: i32, light: i32): void {
    if (r < 3) return
    const shade = mix(0x19382c, 0xdcca82, light)
    for (let a = -r; a <= r; a++) {
      if (u32(x + a) >= u32(W)) continue
      const span = Mathf.sqrt(f32(r * r - a * a))
      const top = y - i32(span * (0.75 + random() * 0.42))
      const bottom = y + i32(span * (0.75 + random() * 0.47))
      for (let b = top; b <= bottom; b++) {
        const highlight = i32(random() * f32((top - b) * 6 - a * 5 + 95))
        unchecked((p[b * W + x + a] = mix(shade, 0xdacb76, highlight)))
      }
    }
  }

  // Paint a fine blade with subpixel coverage on both sides of its stem.
  function blade(p: Uint32Array, x: i32, y: i32, h: i32, lean: i32, c: u32, head: bool): void {
    const step = (lean << 8) / h
    let pos = x << 8
    for (let j = 0; j < h; j++) {
      pos += step
      if (y - j >= H || u32(pos >> 8) >= u32(W - 1)) continue
      const k = (y - j) * W + (pos >> 8),
        f = pos & 255
      const shade = head && j > (h * 4) / 5 ? mix(0xdeba62, 0xfffdda, i32(random() * 256)) : c
      unchecked((p[k] = mix(p[k], shade, 256 - f)))
      unchecked((p[k + 1] = mix(p[k + 1], shade, f)))
    }
  }

  function grass(p: Uint32Array, step: i32): void {
    // The field's lighting varies in broad, foreshortened swathes.
    for (let y = (568 + (268 * step) / 3) / D; y < (568 + (268 * (step + 1)) / 3) / D; y++) {
      const d = f32(y * D - 568) / 242
      const haze = i32(126.0 - 210.0 * d)
      for (let x = 0; x < W; x += 4) {
        const u = f32(x * D)
        if (y * D < 593 && y * D < 581 + i32(8.0 * noise(u * 0.003, 7) + 2.0 * random())) continue
        const n = noise(u * 0.006, f32(y * D) * 0.033) + 0.42 * noise(u * 0.032, f32(y * D) * 0.098)
        const shade = i32(101.0 + 64.0 * n - 56.0 * d * d)
        const c = mix(0x1d3619, 0xacb742, shade)
        for (let j = 0; j < 4; j++) {
          const ink = mix(c, random() < 0.52 ? 0x112d15 : 0xe6d555, i32(random() * 100))
          if (y < H) unchecked((p[y * W + x + j] = mix(ink, 0xfbe88e, haze)))
        }
        if (y * D < 585 || random() > 0.72) continue
        const h = i32(1.0 + d * d * 18 + d * 6) / D
        const lit = i32(53.0 + 73.0 * n + 187.0 * random() - 75.0 * d)
        const color = mix(mix(0x142f19, 0xbabb3e, lit), 0xffea89, haze + i32(random() * 32))
        const length = 1 + i32(f32(h) * random())
        const root = x + i32(random() * 4),
          lean = i32((random() - 0.32) * f32(length) * 1.32)
        blade(p, root, y, length, lean, color, false)
        // A few stalks rise above each tuft. Group daisies loosely in patches.
        if (random() < 0.026) {
          const tall = 2 + h + i32(f32(h) * random())
          const seed = mix(color, 0xf1d580, i32(random() * 225))
          blade(p, root, y, tall, lean, seed, true)
          if (d > 0.19 && random() < 0.17 + 0.18 * noise(u * 0.024, d * 16)) {
            const px = root + lean,
              py = y - tall
            if (px < 3 || px >= W - 3 || py >= H - 2) continue
            const petal = random() < 0.68 ? 0xfffced : 0xffc224
            const r = i32(1.0 + (random() * d * 2.4) / f32(D)),
              k = py * W + px
            for (let l = -r; l <= r; l++) {
              const c = mix(petal, 0xac7931, i32(random() * 70))
              unchecked((p[k + l] = c))
              if (r > 1 && random() < 0.7) unchecked((p[k + l - W] = c))
            }
            unchecked((p[k] = 0xd68217))
          }
        }
      }
    }
  }

  export function paint(p: Uint32Array, step: i32): bool {
    if (step == 0) {
      seed = 913572
      for (let i = 0; i < field.length; i++) unchecked((field[i] = random() * 2 - 1))
    }
    if (step < 5) sky(p, step)
    else if (step < 8) hills(p, step - 5)
    else if (step < 11) grass(p, step - 8)
    else if (step < 13) {
      // Limit aliasing in grasses and distant treetops when the view shrinks.
      for (let i = ((425 + 192 * (step - 11)) / D) * W; i < ((425 + 192 * (step - 10)) / D) * W; i++) {
        const a = unchecked(p[i - 1]),
          b = unchecked(p[i + 1])
        const c = unchecked(p[i - W]),
          d = unchecked(p[i + W])
        const mean = ((a & 0xfcfcfc) + (b & 0xfcfcfc) + (c & 0xfcfcfc) + (d & 0xfcfcfc)) >> 2
        unchecked((p[i] = mix(p[i], mean, min(128, (i - (425 / D) * W) >> 8))))
      }
    } else if (step == 13) {
      // Thunder expects little-endian RGBA8.
      for (let i = 0; i < p.length; i++) {
        const c = unchecked(p[i])
        unchecked((p[i] = 0xff000000 | (c >> 16) | (c & 0xff00) | ((c & 255) << 16)))
      }
    }
    return step >= 13
  }
}

export function meadow(): Texture {
  return new Texture(Meadow.W, Meadow.H, new Uint8Array(Meadow.W * Meadow.H * 4))
}

// Start at zero and increment once per step. The texture can be uploaded
// after the final step converts the remaining pixels to RGBA.
export function paintMeadow(scene: Texture, step: i32): bool {
  return Meadow.paint(Uint32Array.wrap(scene.rgba.buffer), step)
}
