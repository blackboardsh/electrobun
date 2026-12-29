// Cross sections traced in the 400 × 393.56 coordinate system of
// package/assets/electrobun-logo.svg. Each row joins two points on the SVG
// outline (ax, ay, bx, by) and gives that slice its own depth radius.
import { IndexedGeometry, Texture } from "electrobun/thunder"

const TAU: f32 = 6.2831853
export const PEARL = 0, GLASS = 1, GOLD = 2

// Cubic interpolation keeps the silhouettes tangent through the samples.
// Continue through a pole by swapping the endpoints and negating the depth.
function sample(profile: f32[], i: i32, lane: i32): f32 {
  if (i < 0 || 5*i >= profile.length) {
    i = i < 0 ? 1 : profile.length/5-2
    if (lane == 4) return -profile[i*5+4]
    lane = lane ^ 2
  }
  return profile[i*5+lane]
}

function cubic(profile: f32[], i: i32, k: i32, t: f32): f32 {
  const a = sample(profile,i-1,k), b = sample(profile,i,k)
  const c = sample(profile,i+1,k), d = sample(profile,i+2,k)
  return b + .5*t*((c-a)+t*((2*a-5*b+4*c-d)+t*(3*(b-c)+d-a)))
}

function sq(v: f32): f32 { return v*v }
function saturate(v: f32): f32 { return Mathf.max(0,Mathf.min(1,v)) }

function polish(v: Float32Array, i: i32, kind: i32): void {
  const x = v[i+6], y = v[i+7], z = Mathf.abs(v[i+8])
  // Bake the wrap light, a pair of softbox reflections and the colored
  // bounce from below. Thunder adds a moving key light in world space.
  const edge = sq(1-z*z)
  const top = saturate(.62+y*.46-x*.23)
  const bounce = sq(saturate(-y*.94+x*.23))
  const key = sq(sq(saturate(-x*.47+y*.58+z*.664)))
  const strip = sq(sq(saturate(x*.822+y*.34+z*.452)))
  const key16 = sq(sq(key)), strip16 = sq(sq(strip))
  const arc = sq(saturate(1-sq((y+.7)*3.8)-sq((x-.29)*1.6)))
  let gloss: f32 = .13*key16+.69*sq(sq(key16))+.12*strip16+.40*sq(sq(strip16))
  let r: f32, g: f32, b: f32
  if (kind == GLASS) {
    r = .043 + .13*edge + .31*bounce
    g = .033 + .12*edge + .12*bounce
    b = .095 + .21*edge + .41*bounce
    gloss = .13*key16+.15*strip16
  } else if (kind == GOLD) {
    r = .965 + top*.19
    g = .35 + top*.58 + .28*edge
    b = .14 + top*.24 + .29*edge
  } else {
    const wrap = saturate(.47+.34*y-.10*x+.28*z)
    const fade = sq(wrap)
    const lower = sq(saturate(1-top*2))
    const rim = edge*(.38+.62*y*y)
    r = .18 + .21*fade + .20*key + .32*lower + .31*rim + .27*bounce + .26*arc
    g = .30 + .73*wrap + .16*key - .18*edge + .14*rim + .14*bounce + .37*arc
    b = .85 + .08*fade + .16*edge + .17*bounce + .15*arc
    // Cool occlusion immediately above the floor.
    const contact = saturate(1-v[i+1]/17)
    r -= contact*.19
    g -= contact*.22
    b -= contact*.15
    const occlusion = saturate(1-sq((v[i]+44)/60)-sq((v[i+1]-103)/31))
    const shade: f32 = 1-.35*occlusion*saturate(1-Mathf.abs(v[i+2])/30)
    r *= shade
    g *= shade
    b *= shade
  }
  v[i+3] = r+gloss
  v[i+4] = g+gloss
  v[i+5] = b+gloss
}

// Sweep an ellipse through each slice. The front and back share all edges
// including a single vertex at each pole, giving every piece a closed shell.
function loft(profile: f32[], sides: i32, steps: i32, kind: i32 = PEARL): IndexedGeometry {
  assert(profile.length % 5 == 0 && profile.length >= 15 && sides % 4 == 0)
  const ring = new Float32Array(sides*2)
  for (let s = 0; s < sides; s++) {
    const angle = TAU*f32(s)/f32(sides)
    ring[2*s] = .5+.5*Mathf.cos(angle)
    ring[2*s+1] = Mathf.sin(angle)
  }
  const rows = (profile.length/5-1)*steps-1
  const last = rows*sides+1
  const v = new Float32Array((last+1)*11)
  const indices = new Uint32Array(rows*sides*6)
  v[0] = profile[0]-203
  v[1] = 324-profile[1]
  v[last*11] = profile[profile.length-5]-203
  v[last*11+1] = 324-profile[profile.length-4]
  let n = 0
  for (let j = 0; j < rows; j++) {
    const k = (j+1)/steps, t = f32((j+1)%steps)/f32(steps)
    const ax = cubic(profile,k,0,t), ay = cubic(profile,k,1,t)
    const bx = cubic(profile,k,2,t), by = cubic(profile,k,3,t)
    const d = cubic(profile,k,4,t)
    for (let s = 0; s < sides; s++) {
      const a = 1+j*sides+s, b = 1+j*sides+(s+1)%sides
      const u = ring[2*s]
      v[a*11] = ax+(bx-ax)*u-203
      v[a*11+1] = 324-ay-(by-ay)*u
      v[a*11+2] = d*ring[2*s+1]
      if (j == 0) {
        indices[n++] = 0
        indices[n++] = b
        indices[n++] = a
      } else {
        indices[n++] = b-sides
        indices[n++] = b
        indices[n++] = a
      }
      indices[n++] = a
      indices[n++] = b
      indices[n++] = j == rows-1 ? last : a+sides
    }
  }
  // Centered tangents avoid the diagonal bias of triangle-averaged normals.
  for (let p = 0; p <= last; p++) {
    let a: i32, b: i32, c: i32, d: i32
    if (p == 0 || p == last) {
      a = p == 0 ? 1 : last-sides+sides/2
      b = p == 0 ? 1+sides/2 : last-sides
      d = min(a,b)+sides/4
      c = d+sides/2
    } else {
      a = (p-1)%sides == 0 ? p+sides-1 : p-1
      b = p%sides == 0 ? p-sides+1 : p+1
      c = max(0,p-sides)
      d = min(last,p+sides)
    }
    a *= 11
    b *= 11
    c *= 11
    d *= 11
    const ux = v[b]-v[a], uy = v[b+1]-v[a+1], uz = v[b+2]-v[a+2]
    const vx = v[d]-v[c], vy = v[d+1]-v[c+1], vz = v[d+2]-v[c+2]
    const x = uy*vz-uz*vy, y = uz*vx-ux*vz, z = ux*vy-uy*vx
    const inv: f32 = 1/Mathf.sqrt(x*x+y*y+z*z)
    v[p*11+6] = x*inv
    v[p*11+7] = y*inv
    v[p*11+8] = z*inv
    polish(v,p*11,kind)
  }
  return new IndexedGeometry(v,indices)
}

export function head(): IndexedGeometry {
  return loft([
    156,141,156,141,0,
    136,145,176,144,17,
    119,156,193,154,31,
    109,171,204,169,40,
    105,187,208,186,43,
    109,204,204,203,40,
    121,219,193,218,31,
    138,230,178,229,19,
    158,234,158,234,0
  ],64,6)
}

export function ear(rear: bool): IndexedGeometry {
  if (rear) return loft([
    215,52,215,52,0,
    209,50,220,58,6,
    198,53,221,68,10,
    183,65,212,82,12,
    167,83,196,99,13,
    153,104,181,116,13,
    143,124,171,128,10,
    143,131,164,131,7,
    154,132,154,132,0
  ],32,3)
  return loft([
    281,78,281,78,0,
    272,74,284,88,8,
    252,77,275,104,14,
    227,92,255,124,17,
    204,110,230,140,17,
    184,129,206,150,16,
    169,148,197,160,13,
    172,159,190,166,9,
    180,165,180,165,0
  ],36,4)
}

export function foreleg(): IndexedGeometry {
  return loft([
    153,206,153,206,0,
    145,211,161,211,10,
    143,229,162,229,13,
    143,273,162,273,13,
    143,306,162,306,13,
    144,320,161,320,11,
    147,324,158,324,6,
    152,324,152,324,0
  ],28,3)
}

// Start at the foot, round the shoulder and follow the inner cutout
// back down the haunch. One continuous sweep keeps the arch open.
export function back(): IndexedGeometry {
  return loft([
    182,324,182,324,0,
    188,323,175,323,9,
    191,316,172,316,13,
    191,296,172,290,13,
    192,277,172,259,14,
    198,265,172,230,18,
    207,256,176,207,24,
    219,250,192,210,22,
    230,249,207,216,20,
    236,251,226,220,21,
    237,256,244,230,22,
    234,260,257,243,23,
    226,261,267,258,25,
    215,264,272,275,28,
    206,274,272,291,31,
    202,288,268,305,31,
    202,306,258,317,28,
    203,320,246,324,22,
    209,324,234,324,14,
    220,324,220,324,0
  ],52,4)
}

export function paw(): IndexedGeometry {
  return loft([
    130,307,130,307,0,
    123,310,133,310,6,
    118,316,133,316,9,
    117,322,132,322,7,
    124,324,124,324,0
  ],24,3)
}

export function tail(): IndexedGeometry {
  return loft([
    286,279,286,279,0,
    282,282,291,282,8,
    282,290,299,290,14,
    280,302,301,302,17,
    274,314,295,314,15,
    270,322,287,322,9,
    277,324,277,324,0
  ],32,4)
}

export function gem(kind: i32): IndexedGeometry {
  return loft([
    203,314,203,314,0,
    196,317,210,317,7,
    193,324,213,324,10,
    196,331,210,331,7,
    203,334,203,334,0
  ],32,5,kind)
}

export function star(): IndexedGeometry {
  return loft([
    203,307,203,307,0,
    201,309,205,309,2,
    200,314,206,314,3.5,
    196,320,210,320,5.5,
    190,322.5,216,322.5,6,
    188,324,218,324,6.1,
    190,325.5,216,325.5,6,
    196,328,210,328,5.5,
    200,334,206,334,3.5,
    201,339,205,339,2,
    203,341,203,341,0
  ],24,2,GOLD)
}

// A seamless curved studio backdrop, painted in vertex colors.
export function studio(): IndexedGeometry {
  // Extend below the visible floor to allow for portrait framing.
  const w = 30, h = 40
  const v = new Float32Array((w+1)*(h+1)*11)
  const indices = new Uint32Array(w*h*6)
  let n = 0
  for (let j = 0; j <= h; j++) {
    const y: f32 = 1-f32(j)/15
    for (let k = 0; k <= w; k++) {
      const x: f32 = 2*f32(k)/f32(w)-1
      const a = j*(w+1)+k, i = a*11
      const light = sq(saturate(1-.82*x*x-.28*sq(y+.20)))
      const floor = sq(saturate(1-3.7*sq(y+.82)))
      const glow = sq(saturate(1-1.6*x*x-19*sq(y+.77)))
      v[i] = x
      v[i+1] = y
      v[i+2] = .99
      v[i+3] = .07+.19*light+.18*floor+.035*x+.16*glow
      v[i+4] = .05+.17*light+.15*floor-.015*x+.08*glow
      v[i+5] = .17+.35*light+.12*floor+.12*glow
      v[i+8] = 1
      if (k && j) {
        indices[n++] = a-w-2
        indices[n++] = a-1
        indices[n++] = a
        indices[n++] = a-w-2
        indices[n++] = a
        indices[n++] = a-w-1
      }
    }
  }
  return new IndexedGeometry(v,indices)
}

export function shadowTexture(): Texture {
  const size = 96
  const pixels = new Uint8Array(size*size*4)
  for (let i = 0; i < size*size; i++) {
    const x: f32 = (f32(i%size)+.5)/48-1
    const y: f32 = (f32(i/size)+.5)/48-1
    const falloff = saturate(1-x*x-y*y)
    pixels[i*4] = pixels[i*4+1] = pixels[i*4+2] = 255
    pixels[i*4+3] = u8(255*sq(sq(falloff)))
  }
  return new Texture(size,size,pixels)
}
