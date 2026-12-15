// Thumper is compiled into a Hop app. Only reachable functions and imports
// enter the guest. Matrices use column vectors and column-major storage.
import { Frame, IndexedGeometry, RenderPass, Texture } from "electrobun/thunder"

export namespace MathUtils {
  export function clamp(x: f32, low: f32, high: f32): f32 {
    return Mathf.max(low, Mathf.min(high, x))
  }
  export function lerp(a: f32, b: f32, t: f32): f32 {
    return a + (b - a) * t
  }
  export function degToRad(x: f32): f32 {
    return (x * Mathf.PI) / 180
  }
  export function radToDeg(x: f32): f32 {
    return (x * 180) / Mathf.PI
  }
  export function damp(a: f32, b: f32, lambda: f32, dt: f32): f32 {
    return lerp(a, b, 1 - Mathf.exp(-lambda * dt))
  }
}

export class Vector2 {
  constructor(
    public x: f32 = 0,
    public y: f32 = 0,
  ) {}
  set(x: f32, y: f32): this {
    this.x = x
    this.y = y
    return this
  }
  clone(): Vector2 {
    return new Vector2(this.x, this.y)
  }
  copy(v: Vector2): this {
    return this.set(v.x, v.y)
  }
  add(v: Vector2): this {
    return this.set(this.x + v.x, this.y + v.y)
  }
  sub(v: Vector2): this {
    return this.set(this.x - v.x, this.y - v.y)
  }
  multiplyScalar(s: f32): this {
    return this.set(this.x * s, this.y * s)
  }
  dot(v: Vector2): f32 {
    return this.x * v.x + this.y * v.y
  }
  lengthSq(): f32 {
    return this.dot(this)
  }
  length(): f32 {
    return Mathf.sqrt(this.lengthSq())
  }
  normalize(): this {
    const len = this.length()
    return len > 0 ? this.multiplyScalar(1 / len) : this
  }
}

export class Vector3 {
  constructor(
    public x: f32 = 0,
    public y: f32 = 0,
    public z: f32 = 0,
  ) {}
  set(x: f32, y: f32, z: f32): this {
    this.x = x
    this.y = y
    this.z = z
    return this
  }
  setScalar(s: f32): this {
    return this.set(s, s, s)
  }
  clone(): Vector3 {
    return new Vector3(this.x, this.y, this.z)
  }
  copy(v: Vector3): this {
    return this.set(v.x, v.y, v.z)
  }
  equals(v: Vector3): bool {
    return this.x == v.x && this.y == v.y && this.z == v.z
  }
  add(v: Vector3): this {
    return this.addVectors(this, v)
  }
  sub(v: Vector3): this {
    return this.subVectors(this, v)
  }
  addVectors(a: Vector3, b: Vector3): this {
    return this.set(a.x + b.x, a.y + b.y, a.z + b.z)
  }
  subVectors(a: Vector3, b: Vector3): this {
    return this.set(a.x - b.x, a.y - b.y, a.z - b.z)
  }
  addScaledVector(v: Vector3, s: f32): this {
    return this.set(this.x + s * v.x, this.y + s * v.y, this.z + s * v.z)
  }
  multiply(v: Vector3): this {
    return this.set(this.x * v.x, this.y * v.y, this.z * v.z)
  }
  multiplyScalar(s: f32): this {
    return this.set(this.x * s, this.y * s, this.z * s)
  }
  divideScalar(s: f32): this {
    return this.multiplyScalar(1 / s)
  }
  negate(): this {
    return this.multiplyScalar(-1)
  }
  min(v: Vector3): this {
    return this.set(Mathf.min(this.x, v.x), Mathf.min(this.y, v.y), Mathf.min(this.z, v.z))
  }
  max(v: Vector3): this {
    return this.set(Mathf.max(this.x, v.x), Mathf.max(this.y, v.y), Mathf.max(this.z, v.z))
  }
  lerp(v: Vector3, t: f32): this {
    return this.set(
      MathUtils.lerp(this.x, v.x, t),
      MathUtils.lerp(this.y, v.y, t),
      MathUtils.lerp(this.z, v.z, t),
    )
  }
  dot(v: Vector3): f32 {
    return this.x * v.x + this.y * v.y + this.z * v.z
  }
  cross(v: Vector3): this {
    return this.crossVectors(this, v)
  }
  crossVectors(a: Vector3, b: Vector3): this {
    return this.set(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
  }
  lengthSq(): f32 {
    return this.dot(this)
  }
  length(): f32 {
    return Mathf.sqrt(this.lengthSq())
  }
  normalize(): this {
    const len = this.length()
    return len > 0 ? this.divideScalar(len) : this
  }
  distanceToSquared(v: Vector3): f32 {
    const x = this.x - v.x,
      y = this.y - v.y,
      z = this.z - v.z
    return x * x + y * y + z * z
  }
  distanceTo(v: Vector3): f32 {
    return Mathf.sqrt(this.distanceToSquared(v))
  }
  setFromMatrixPosition(m: Matrix4): this {
    const e = m.elements
    return this.set(e[12], e[13], e[14])
  }
  applyMatrix3(m: Matrix3): this {
    const e = m.elements,
      x = this.x,
      y = this.y,
      z = this.z
    return this.set(
      e[0] * x + e[3] * y + e[6] * z,
      e[1] * x + e[4] * y + e[7] * z,
      e[2] * x + e[5] * y + e[8] * z,
    )
  }
  applyMatrix4(m: Matrix4): this {
    const e = m.elements,
      x = this.x,
      y = this.y,
      z = this.z
    const invW: f32 = 1 / (e[3] * x + e[7] * y + e[11] * z + e[15])
    return this.set(
      (e[0] * x + e[4] * y + e[8] * z + e[12]) * invW,
      (e[1] * x + e[5] * y + e[9] * z + e[13]) * invW,
      (e[2] * x + e[6] * y + e[10] * z + e[14]) * invW,
    )
  }
  transformDirection(m: Matrix4): this {
    const e = m.elements,
      x = this.x,
      y = this.y,
      z = this.z
    return this.set(
      e[0] * x + e[4] * y + e[8] * z,
      e[1] * x + e[5] * y + e[9] * z,
      e[2] * x + e[6] * y + e[10] * z,
    ).normalize()
  }
  applyQuaternion(q: Quaternion): this {
    const x = this.x,
      y = this.y,
      z = this.z
    const tx: f32 = 2 * (q.y * z - q.z * y),
      ty: f32 = 2 * (q.z * x - q.x * z),
      tz: f32 = 2 * (q.x * y - q.y * x)
    return this.set(
      x + q.w * tx + q.y * tz - q.z * ty,
      y + q.w * ty + q.z * tx - q.x * tz,
      z + q.w * tz + q.x * ty - q.y * tx,
    )
  }
  project(camera: Camera): this {
    return this.applyMatrix4(camera.matrixWorldInverse).applyMatrix4(camera.projectionMatrix)
  }
  unproject(camera: Camera): this {
    return this.applyMatrix4(camera.projectionMatrixInverse).applyMatrix4(camera.matrixWorld)
  }
}

export class Vector4 {
  constructor(
    public x: f32 = 0,
    public y: f32 = 0,
    public z: f32 = 0,
    public w: f32 = 1,
  ) {}
  set(x: f32, y: f32, z: f32, w: f32): this {
    this.x = x
    this.y = y
    this.z = z
    this.w = w
    return this
  }
  applyMatrix4(m: Matrix4): this {
    const e = m.elements,
      x = this.x,
      y = this.y,
      z = this.z,
      w = this.w
    return this.set(
      e[0] * x + e[4] * y + e[8] * z + e[12] * w,
      e[1] * x + e[5] * y + e[9] * z + e[13] * w,
      e[2] * x + e[6] * y + e[10] * z + e[14] * w,
      e[3] * x + e[7] * y + e[11] * z + e[15] * w,
    )
  }
}

export class Euler extends Vector3 {
  // Intrinsic XYZ order.
  setFromQuaternion(q: Quaternion): this {
    const x = q.x,
      y = q.y,
      z = q.z,
      w = q.w
    const s = MathUtils.clamp(2 * (x * z + w * y), -1, 1)
    if (Mathf.abs(s) > 0.9999999) {
      this.set(
        Mathf.atan2(2 * (y * z + w * x), 1 - 2 * (x * x + z * z)),
        s > 0 ? Mathf.PI / 2 : -Mathf.PI / 2,
        0,
      )
      return this
    }
    this.set(
      Mathf.atan2(2 * (w * x - y * z), 1 - 2 * (x * x + y * y)),
      Mathf.asin(s),
      Mathf.atan2(2 * (w * z - x * y), 1 - 2 * (y * y + z * z)),
    )
    return this
  }
}

export class Quaternion {
  constructor(
    public x: f32 = 0,
    public y: f32 = 0,
    public z: f32 = 0,
    public w: f32 = 1,
  ) {}
  set(x: f32, y: f32, z: f32, w: f32): this {
    this.x = x
    this.y = y
    this.z = z
    this.w = w
    return this
  }
  identity(): this {
    return this.set(0, 0, 0, 1)
  }
  clone(): Quaternion {
    return new Quaternion(this.x, this.y, this.z, this.w)
  }
  copy(q: Quaternion): this {
    return this.set(q.x, q.y, q.z, q.w)
  }
  equals(q: Quaternion): bool {
    return this.x == q.x && this.y == q.y && this.z == q.z && this.w == q.w
  }
  dot(q: Quaternion): f32 {
    return this.x * q.x + this.y * q.y + this.z * q.z + this.w * q.w
  }
  normalize(): this {
    const len = Mathf.sqrt(this.dot(this))
    if (!len) return this.identity()
    return this.set(this.x / len, this.y / len, this.z / len, this.w / len)
  }
  conjugate(): this {
    return this.set(-this.x, -this.y, -this.z, this.w)
  }
  invert(): this {
    return this.conjugate()
  }
  setFromEuler(r: Euler): this {
    const cx = Mathf.cos(r.x / 2),
      sx = Mathf.sin(r.x / 2)
    const cy = Mathf.cos(r.y / 2),
      sy = Mathf.sin(r.y / 2)
    const cz = Mathf.cos(r.z / 2),
      sz = Mathf.sin(r.z / 2)
    return this.set(
      sx * cy * cz + cx * sy * sz,
      cx * sy * cz - sx * cy * sz,
      cx * cy * sz + sx * sy * cz,
      cx * cy * cz - sx * sy * sz,
    )
  }
  setFromAxisAngle(axis: Vector3, angle: f32): this {
    const s = Mathf.sin(angle / 2)
    return this.set(axis.x * s, axis.y * s, axis.z * s, Mathf.cos(angle / 2))
  }
  setFromRotationMatrix(m: Matrix4): this {
    const e = m.elements
    const trace = e[0] + e[5] + e[10]
    if (trace > 0) {
      const s: f32 = 2 * Mathf.sqrt(trace + 1)
      return this.set((e[6] - e[9]) / s, (e[8] - e[2]) / s, (e[1] - e[4]) / s, s / 4)
    }
    if (e[0] > e[5] && e[0] > e[10]) {
      const s: f32 = 2 * Mathf.sqrt(1 + e[0] - e[5] - e[10])
      return this.set(s / 4, (e[4] + e[1]) / s, (e[8] + e[2]) / s, (e[6] - e[9]) / s)
    }
    if (e[5] > e[10]) {
      const s: f32 = 2 * Mathf.sqrt(1 + e[5] - e[0] - e[10])
      return this.set((e[4] + e[1]) / s, s / 4, (e[9] + e[6]) / s, (e[8] - e[2]) / s)
    }
    const s: f32 = 2 * Mathf.sqrt(1 + e[10] - e[0] - e[5])
    return this.set((e[8] + e[2]) / s, (e[9] + e[6]) / s, s / 4, (e[1] - e[4]) / s)
  }
  multiply(q: Quaternion): this {
    return this.multiplyQuaternions(this, q)
  }
  premultiply(q: Quaternion): this {
    return this.multiplyQuaternions(q, this)
  }
  multiplyQuaternions(a: Quaternion, b: Quaternion): this {
    return this.set(
      a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
      a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
      a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
      a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
    )
  }
  slerp(q: Quaternion, t: f32): this {
    let d = this.dot(q)
    const sign: f32 = d < 0 ? -1 : 1
    d = Mathf.min(1, Mathf.abs(d))
    let a: f32 = 1 - t,
      b: f32 = t
    if (d < 0.9995) {
      const theta = Mathf.acos(d),
        divisor = Mathf.sin(theta)
      a = Mathf.sin(a * theta) / divisor
      b = Mathf.sin(b * theta) / divisor
    }
    b *= sign
    return this.set(
      a * this.x + b * q.x,
      a * this.y + b * q.y,
      a * this.z + b * q.z,
      a * this.w + b * q.w,
    ).normalize()
  }
}

export class Matrix3 {
  elements: Float32Array = new Float32Array(9)
  constructor() {
    this.elements[0] = this.elements[4] = this.elements[8] = 1
  }
  getNormalMatrix(m: Matrix4): this {
    const a = m.elements,
      e = this.elements
    e[0] = a[5] * a[10] - a[6] * a[9]
    e[1] = a[6] * a[8] - a[4] * a[10]
    e[2] = a[4] * a[9] - a[5] * a[8]
    e[3] = a[2] * a[9] - a[1] * a[10]
    e[4] = a[0] * a[10] - a[2] * a[8]
    e[5] = a[1] * a[8] - a[0] * a[9]
    e[6] = a[1] * a[6] - a[2] * a[5]
    e[7] = a[2] * a[4] - a[0] * a[6]
    e[8] = a[0] * a[5] - a[1] * a[4]
    const det = a[0] * e[0] + a[1] * e[1] + a[2] * e[2]
    if (det == 0) e.fill(0)
    else for (let i = 0; i < 9; i++) e[i] /= det
    return this
  }
}

export class Matrix4 {
  elements: Float32Array = new Float32Array(16)
  constructor() {
    this.identity()
  }
  identity(): this {
    const e = this.elements
    e.fill(0)
    e[0] = e[5] = e[10] = e[15] = 1
    return this
  }
  clone(): Matrix4 {
    return new Matrix4().copy(this)
  }
  copy(m: Matrix4): this {
    this.elements.set(m.elements)
    return this
  }
  makeTranslation(x: f32, y: f32, z: f32): this {
    this.identity()
    const e = this.elements
    e[12] = x
    e[13] = y
    e[14] = z
    return this
  }
  makeScale(x: f32, y: f32, z: f32): this {
    this.identity()
    const e = this.elements
    e[0] = x
    e[5] = y
    e[10] = z
    return this
  }
  makeRotationX(angle: f32): this {
    const e = this.identity().elements
    e[5] = e[10] = Mathf.cos(angle)
    e[6] = Mathf.sin(angle)
    e[9] = -e[6]
    return this
  }
  makeRotationY(angle: f32): this {
    const e = this.identity().elements
    e[0] = e[10] = Mathf.cos(angle)
    e[8] = Mathf.sin(angle)
    e[2] = -e[8]
    return this
  }
  makeRotationZ(angle: f32): this {
    const e = this.identity().elements
    e[0] = e[5] = Mathf.cos(angle)
    e[1] = Mathf.sin(angle)
    e[4] = -e[1]
    return this
  }
  setPosition(v: Vector3): this {
    this.elements[12] = v.x
    this.elements[13] = v.y
    this.elements[14] = v.z
    return this
  }
  decompose(position: Vector3, q: Quaternion, scale: Vector3): this {
    const normalized = this.clone(),
      e = normalized.elements
    const sign: f32 = this.determinant() < 0 ? -1 : 1
    const sx = sign * Mathf.sqrt(e[0] * e[0] + e[1] * e[1] + e[2] * e[2])
    const sy = Mathf.sqrt(e[4] * e[4] + e[5] * e[5] + e[6] * e[6])
    const sz = Mathf.sqrt(e[8] * e[8] + e[9] * e[9] + e[10] * e[10])
    position.setFromMatrixPosition(this)
    scale.set(sx, sy, sz)
    if (!sx || !sy || !sz) {
      q.identity()
      return this
    }
    for (let i = 0; i < 3; i++) {
      e[i] /= sx
      e[4 + i] /= sy
      e[8 + i] /= sz
    }
    q.setFromRotationMatrix(normalized)
    return this
  }
  compose(position: Vector3, q: Quaternion, scale: Vector3): this {
    const e = this.elements
    const x = q.x,
      y = q.y,
      z = q.z,
      w = q.w
    e[0] = (1 - 2 * (y * y + z * z)) * scale.x
    e[1] = 2 * (x * y + z * w) * scale.x
    e[2] = 2 * (x * z - y * w) * scale.x
    e[4] = 2 * (x * y - z * w) * scale.y
    e[5] = (1 - 2 * (x * x + z * z)) * scale.y
    e[6] = 2 * (y * z + x * w) * scale.y
    e[8] = 2 * (x * z + y * w) * scale.z
    e[9] = 2 * (y * z - x * w) * scale.z
    e[10] = (1 - 2 * (x * x + y * y)) * scale.z
    e[12] = position.x
    e[13] = position.y
    e[14] = position.z
    e[3] = e[7] = e[11] = 0
    e[15] = 1
    return this
  }
  lookAt(eye: Vector3, target: Vector3, up: Vector3): this {
    const z = new Vector3().subVectors(eye, target).normalize()
    if (!z.lengthSq()) z.z = 1
    const x = new Vector3().crossVectors(up, z)
    if (!x.lengthSq()) {
      if (Mathf.abs(up.z) == 1) z.x += 0.0001
      else z.z += 0.0001
      x.crossVectors(up, z.normalize())
    }
    x.normalize()
    const y = new Vector3().crossVectors(z, x)
    const e = this.elements
    e[0] = x.x
    e[1] = x.y
    e[2] = x.z
    e[4] = y.x
    e[5] = y.y
    e[6] = y.z
    e[8] = z.x
    e[9] = z.y
    e[10] = z.z
    return this
  }
  multiply(m: Matrix4): this {
    return this.multiplyMatrices(this, m)
  }
  premultiply(m: Matrix4): this {
    return this.multiplyMatrices(m, this)
  }
  multiplyMatrices(a: Matrix4, b: Matrix4): this {
    // Cache the left operand. Right operand columns can be read as we go.
    const l = a.elements,
      r = b.elements,
      e = this.elements
    const a0 = l[0],
      a1 = l[1],
      a2 = l[2],
      a3 = l[3],
      a4 = l[4],
      a5 = l[5],
      a6 = l[6],
      a7 = l[7]
    const a8 = l[8],
      a9 = l[9],
      a10 = l[10],
      a11 = l[11],
      a12 = l[12],
      a13 = l[13],
      a14 = l[14],
      a15 = l[15]
    for (let c = 0; c < 16; c += 4) {
      const x = r[c],
        y = r[c + 1],
        z = r[c + 2],
        w = r[c + 3]
      e[c] = a0 * x + a4 * y + a8 * z + a12 * w
      e[c + 1] = a1 * x + a5 * y + a9 * z + a13 * w
      e[c + 2] = a2 * x + a6 * y + a10 * z + a14 * w
      e[c + 3] = a3 * x + a7 * y + a11 * z + a15 * w
    }
    return this
  }
  determinant(): f32 {
    const e = this.elements
    return (
      (e[0] * e[5] - e[1] * e[4]) * (e[10] * e[15] - e[11] * e[14]) -
      (e[0] * e[6] - e[2] * e[4]) * (e[9] * e[15] - e[11] * e[13]) +
      (e[0] * e[7] - e[3] * e[4]) * (e[9] * e[14] - e[10] * e[13]) +
      (e[1] * e[6] - e[2] * e[5]) * (e[8] * e[15] - e[11] * e[12]) -
      (e[1] * e[7] - e[3] * e[5]) * (e[8] * e[14] - e[10] * e[12]) +
      (e[2] * e[7] - e[3] * e[6]) * (e[8] * e[13] - e[9] * e[12])
    )
  }
  invert(): this {
    const e = this.elements
    const a = e[0],
      b = e[1],
      c = e[2],
      d = e[3],
      f = e[4],
      g = e[5],
      h = e[6],
      i = e[7]
    const j = e[8],
      k = e[9],
      l = e[10],
      m = e[11],
      n = e[12],
      p = e[13],
      q = e[14],
      r = e[15]
    const det = this.determinant()
    if (det == 0) {
      e.fill(0)
      return this
    }
    const s: f32 = 1 / det
    const a0 = a * g - b * f,
      a1 = a * h - c * f,
      a2 = a * i - d * f,
      a3 = b * h - c * g,
      a4 = b * i - d * g,
      a5 = c * i - d * h
    const b0 = j * p - k * n,
      b1 = j * q - l * n,
      b2 = j * r - m * n,
      b3 = k * q - l * p,
      b4 = k * r - m * p,
      b5 = l * r - m * q
    e[0] = (g * b5 - h * b4 + i * b3) * s
    e[1] = (c * b4 - b * b5 - d * b3) * s
    e[2] = (p * a5 - q * a4 + r * a3) * s
    e[3] = (l * a4 - k * a5 - m * a3) * s
    e[4] = (h * b2 - f * b5 - i * b1) * s
    e[5] = (a * b5 - c * b2 + d * b1) * s
    e[6] = (q * a2 - n * a5 - r * a1) * s
    e[7] = (j * a5 - l * a2 + m * a1) * s
    e[8] = (f * b4 - g * b2 + i * b0) * s
    e[9] = (b * b2 - a * b4 - d * b0) * s
    e[10] = (n * a4 - p * a2 + r * a0) * s
    e[11] = (k * a2 - j * a4 - m * a0) * s
    e[12] = (g * b1 - f * b3 - h * b0) * s
    e[13] = (a * b3 - b * b1 + c * b0) * s
    e[14] = (p * a1 - n * a3 - q * a0) * s
    e[15] = (j * a3 - k * a1 + l * a0) * s
    return this
  }
}

export class Layers {
  mask: u32 = 1
  set(channel: i32): void {
    this.mask = 1 << channel
  }
  enable(channel: i32): void {
    this.mask |= 1 << channel
  }
  disable(channel: i32): void {
    this.mask &= ~(1 << channel)
  }
  enableAll(): void {
    this.mask = 0xffffffff
  }
  test(layers: Layers): bool {
    return (this.mask & layers.mask) != 0
  }
}

export class Object3D {
  name: string = ""
  visible: bool = true
  layers: Layers = new Layers()
  position: Vector3 = new Vector3()
  scale: Vector3 = new Vector3(1, 1, 1)
  up: Vector3 = new Vector3(0, 1, 0)
  private xyz: Euler = new Euler()
  private q: Quaternion = new Quaternion()
  private lastEuler: Vector3 = new Vector3()
  private lastQ: Quaternion = new Quaternion()
  matrix: Matrix4 = new Matrix4()
  matrixWorld: Matrix4 = new Matrix4()
  matrixAutoUpdate: bool = true
  parent: Object3D | null = null
  children: Object3D[] = []

  // Synchronize lazily so mutating individual components stays cheap.
  private syncRotation(): void {
    if (!this.xyz.equals(this.lastEuler)) this.q.setFromEuler(this.xyz)
    else if (!this.q.equals(this.lastQ)) this.xyz.setFromQuaternion(this.q)
    else return
    this.lastEuler.copy(this.xyz)
    this.lastQ.copy(this.q)
  }
  get rotation(): Euler {
    this.syncRotation()
    return this.xyz
  }
  get quaternion(): Quaternion {
    this.syncRotation()
    return this.q
  }
  add(child: Object3D): this {
    let ancestor: Object3D | null = this
    while (ancestor) {
      assert(ancestor != child, "A scene graph cannot contain cycles")
      ancestor = ancestor.parent
    }
    child.removeFromParent()
    this.children.push(child)
    child.parent = this
    return this
  }
  remove(child: Object3D): this {
    const index = this.children.indexOf(child)
    if (index >= 0) {
      this.children.splice(index, 1)
      child.parent = null
    }
    return this
  }
  removeFromParent(): this {
    const p = this.parent
    if (p) p.remove(this)
    return this
  }
  clear(): this {
    while (this.children.length) this.children.pop().parent = null
    return this
  }
  getObjectByName(name: string): Object3D | null {
    if (this.name == name) return this
    for (let i = 0; i < this.children.length; i++) {
      const result = this.children[i].getObjectByName(name)
      if (result) return result
    }
    return null
  }
  traverse(callback: (node: Object3D) => void): void {
    callback(this)
    for (let i = 0; i < this.children.length; i++) this.children[i].traverse(callback)
  }
  rotateOnAxis(axis: Vector3, angle: f32): this {
    this.quaternion.multiply(new Quaternion().setFromAxisAngle(axis, angle))
    return this
  }
  rotateX(angle: f32): this {
    return this.rotateOnAxis(new Vector3(1, 0, 0), angle)
  }
  rotateY(angle: f32): this {
    return this.rotateOnAxis(new Vector3(0, 1, 0), angle)
  }
  rotateZ(angle: f32): this {
    return this.rotateOnAxis(new Vector3(0, 0, 1), angle)
  }
  translateOnAxis(axis: Vector3, distance: f32): this {
    this.position.addScaledVector(axis.clone().applyQuaternion(this.quaternion), distance)
    return this
  }
  translateX(distance: f32): this {
    return this.translateOnAxis(new Vector3(1, 0, 0), distance)
  }
  translateY(distance: f32): this {
    return this.translateOnAxis(new Vector3(0, 1, 0), distance)
  }
  translateZ(distance: f32): this {
    return this.translateOnAxis(new Vector3(0, 0, 1), distance)
  }
  updateMatrix(): void {
    this.matrix.compose(this.position, this.quaternion, this.scale)
  }
  updateWorldMatrix(parents: bool, children: bool): void {
    const p = this.parent
    if (parents && p) p.updateWorldMatrix(true, false)
    if (this.matrixAutoUpdate) this.updateMatrix()
    if (p) this.matrixWorld.multiplyMatrices(p.matrixWorld, this.matrix)
    else this.matrixWorld.copy(this.matrix)
    if (children) {
      for (let i = 0; i < this.children.length; i++) this.children[i].updateWorldMatrix(false, true)
    }
  }
  updateMatrixWorld(): void {
    this.updateWorldMatrix(false, true)
  }
  getWorldPosition(target: Vector3): Vector3 {
    this.updateWorldMatrix(true, false)
    return target.setFromMatrixPosition(this.matrixWorld)
  }
  localToWorld(point: Vector3): Vector3 {
    this.updateWorldMatrix(true, false)
    return point.applyMatrix4(this.matrixWorld)
  }
  worldToLocal(point: Vector3): Vector3 {
    this.updateWorldMatrix(true, false)
    return point.applyMatrix4(this.matrixWorld.clone().invert())
  }
  lookAt(target: Vector3): void {
    const p = this.parent
    const localTarget = p ? p.worldToLocal(target.clone()) : target
    const m = new Matrix4()
    if (this instanceof Camera) m.lookAt(this.position, localTarget, this.up)
    else m.lookAt(localTarget, this.position, this.up)
    this.quaternion.setFromRotationMatrix(m)
  }
}

export class Group extends Object3D {}
export class Scene extends Object3D {
  background: i32 = -1
}

export class Camera extends Object3D {
  projectionMatrix: Matrix4 = new Matrix4()
  projectionMatrixInverse: Matrix4 = new Matrix4()
  matrixWorldInverse: Matrix4 = new Matrix4()
  zoom: f32 = 1
  constructor(
    public near: f32,
    public far: f32,
  ) {
    super()
  }
  updateWorldMatrix(parents: bool, children: bool): void {
    super.updateWorldMatrix(parents, children)
    this.matrixWorldInverse.copy(this.matrixWorld).invert()
  }
  updateProjectionMatrix(): void {
    this.projectionMatrixInverse.copy(this.projectionMatrix).invert()
  }
}

// Right-handed camera looking down -Z. Thunder clips depth to [0,w].
export class PerspectiveCamera extends Camera {
  constructor(
    public fov: f32 = 50,
    public aspect: f32 = 1,
    near: f32 = 0.1,
    far: f32 = 2000,
  ) {
    super(near, far)
    this.updateProjectionMatrix()
  }
  updateProjectionMatrix(): void {
    assert(this.near > 0 && this.far > this.near && this.zoom > 0 && this.aspect > 0)
    const e = this.projectionMatrix.elements
    const f: f32 = this.zoom / Mathf.tan(MathUtils.degToRad(this.fov) / 2)
    e.fill(0)
    e[0] = f / this.aspect
    e[5] = f
    e[10] = this.far / (this.near - this.far)
    e[11] = -1
    e[14] = e[10] * this.near
    super.updateProjectionMatrix()
  }
}

export class OrthographicCamera extends Camera {
  constructor(
    public left: f32 = -1,
    public right: f32 = 1,
    public top: f32 = 1,
    public bottom: f32 = -1,
    near: f32 = 0.1,
    far: f32 = 2000,
  ) {
    super(near, far)
    this.updateProjectionMatrix()
  }
  updateProjectionMatrix(): void {
    assert(this.right != this.left && this.top != this.bottom && this.far > this.near && this.zoom > 0)
    const e = this.projectionMatrix.identity().elements
    e[0] = (2 * this.zoom) / (this.right - this.left)
    e[5] = (2 * this.zoom) / (this.top - this.bottom)
    e[10] = 1 / (this.near - this.far)
    e[12] = (-(this.left + this.right) * e[0]) / 2
    e[13] = (-(this.top + this.bottom) * e[5]) / 2
    e[14] = this.near * e[10]
    super.updateProjectionMatrix()
  }
}

export class Color {
  r: f32 = 1
  g: f32 = 1
  b: f32 = 1
  constructor(hex: u32 = 0xffffff) {
    this.setHex(hex)
  }
  setRGB(r: f32, g: f32, b: f32): this {
    this.r = r
    this.g = g
    this.b = b
    return this
  }
  setHex(hex: u32): this {
    return this.setRGB(f32((hex >> 16) & 255) / 255, f32((hex >> 8) & 255) / 255, f32(hex & 255) / 255)
  }
  getHex(): u32 {
    return (
      (u32(MathUtils.clamp(this.r, 0, 1) * 255 + 0.5) << 16) |
      (u32(MathUtils.clamp(this.g, 0, 1) * 255 + 0.5) << 8) |
      u32(MathUtils.clamp(this.b, 0, 1) * 255 + 0.5)
    )
  }
  multiplyScalar(s: f32): this {
    return this.setRGB(this.r * s, this.g * s, this.b * s)
  }
  lerp(c: Color, t: f32): this {
    return this.setRGB(
      MathUtils.lerp(this.r, c.r, t),
      MathUtils.lerp(this.g, c.g, t),
      MathUtils.lerp(this.b, c.b, t),
    )
  }
}

export class Box3 {
  min: Vector3 = new Vector3(Infinity, Infinity, Infinity)
  max: Vector3 = new Vector3(-Infinity, -Infinity, -Infinity)
  makeEmpty(): this {
    this.min.setScalar(Infinity)
    this.max.setScalar(-Infinity)
    return this
  }
  isEmpty(): bool {
    return this.min.x > this.max.x || this.min.y > this.max.y || this.min.z > this.max.z
  }
  expandByPoint(v: Vector3): this {
    this.min.min(v)
    this.max.max(v)
    return this
  }
  setFromPoints(points: Vector3[]): this {
    this.makeEmpty()
    for (let i = 0; i < points.length; i++) this.expandByPoint(points[i])
    return this
  }
  private expandObject(node: Object3D, transform: Matrix4, point: Vector3): void {
    if (node instanceof Mesh) {
      const positions = (<Mesh>node).geometry.positions
      const count = node instanceof InstancedMesh ? (<InstancedMesh>node).count : 1
      for (let i = 0; i < count; i++) {
        const matrix =
          node instanceof InstancedMesh ? (<InstancedMesh>node).worldAt(i, transform) : node.matrixWorld
        for (let j = 0; j < positions.length; j++)
          this.expandByPoint(point.copy(positions[j]).applyMatrix4(matrix))
      }
    }
    for (let j = 0; j < node.children.length; j++) this.expandObject(node.children[j], transform, point)
  }
  setFromObject(root: Object3D): this {
    root.updateWorldMatrix(true, true)
    this.makeEmpty()
    this.expandObject(root, new Matrix4(), new Vector3())
    return this
  }
  getCenter(target: Vector3): Vector3 {
    return this.isEmpty() ? target.setScalar(0) : target.addVectors(this.min, this.max).multiplyScalar(0.5)
  }
  getSize(target: Vector3): Vector3 {
    return this.isEmpty() ? target.setScalar(0) : target.subVectors(this.max, this.min)
  }
  containsPoint(p: Vector3): bool {
    return (
      p.x >= this.min.x &&
      p.x <= this.max.x &&
      p.y >= this.min.y &&
      p.y <= this.max.y &&
      p.z >= this.min.z &&
      p.z <= this.max.z
    )
  }
}

export class Sphere {
  constructor(
    public center: Vector3 = new Vector3(),
    public radius: f32 = -1,
  ) {}
  containsPoint(p: Vector3): bool {
    return this.radius >= 0 && this.center.distanceToSquared(p) <= this.radius * this.radius
  }
}

export class BufferAttribute {
  constructor(
    public array: Float32Array,
    public itemSize: i32,
  ) {
    assert(itemSize > 0 && array.length % itemSize == 0)
  }
  get count(): i32 {
    return this.array.length / this.itemSize
  }
  getX(i: i32): f32 {
    return this.array[i * this.itemSize]
  }
  getY(i: i32): f32 {
    return this.array[i * this.itemSize + 1]
  }
  getZ(i: i32): f32 {
    return this.array[i * this.itemSize + 2]
  }
}
export class Float32BufferAttribute extends BufferAttribute {}

export class BufferGeometry {
  positions: Vector3[] = []
  indices: i32[] = []
  normals: Vector3[] = []
  uvs: Vector2[] = []
  colors: Color[] = []
  boundingBox: Box3 = new Box3()
  boundingSphere: Sphere = new Sphere()
  private resource: IndexedGeometry | null = null
  private dirty: bool = true
  boundsDirty: bool = true
  get needsUpdate(): bool {
    return this.dirty
  }
  set needsUpdate(value: bool) {
    this.dirty = value
    if (value) this.boundsDirty = true
  }

  setAttribute(name: string, attr: BufferAttribute): this {
    assert(attr.itemSize == (name == "uv" ? 2 : 3))
    if (name == "position") this.positions = []
    else if (name == "normal") this.normals = []
    else if (name == "uv") this.uvs = []
    else if (name == "color") this.colors = []
    else assert(false, "Unsupported vertex attribute")
    for (let i = 0; i < attr.count; i++) {
      const x = attr.getX(i),
        y = attr.getY(i)
      if (name == "uv") this.uvs.push(new Vector2(x, y))
      else if (name == "color") this.colors.push(new Color().setRGB(x, y, attr.getZ(i)))
      else {
        const v = new Vector3(x, y, attr.getZ(i))
        if (name == "position") this.positions.push(v)
        else this.normals.push(v)
      }
    }
    this.needsUpdate = true
    return this
  }
  setIndex(index: i32[]): this {
    this.indices = index
    this.needsUpdate = true
    return this
  }
  get count(): i32 {
    return this.indices.length ? this.indices.length : this.positions.length
  }
  index(i: i32): i32 {
    return this.indices.length ? this.indices[i] : i
  }
  protected triangle(a: i32, b: i32, c: i32): void {
    this.indices.push(a)
    this.indices.push(b)
    this.indices.push(c)
  }
  protected quad(a: i32, b: i32, c: i32, d: i32): void {
    this.triangle(a, b, c)
    this.triangle(a, c, d)
  }
  computeBoundingBox(): void {
    this.boundingBox.setFromPoints(this.positions)
  }
  computeBoundingSphere(): void {
    this.computeBoundingBox()
    const center = this.boundingBox.getCenter(this.boundingSphere.center)
    let r2: f32 = 0
    for (let i = 0; i < this.positions.length; i++)
      r2 = Mathf.max(r2, center.distanceToSquared(this.positions[i]))
    this.boundingSphere.radius = Mathf.sqrt(r2)
    this.boundsDirty = false
  }
  computeVertexNormals(): void {
    assert(this.count % 3 == 0)
    this.normals = []
    for (let i = 0; i < this.positions.length; i++) this.normals.push(new Vector3())
    const u = new Vector3(),
      v = new Vector3()
    for (let i = 0; i < this.count; i += 3) {
      const a = this.index(i),
        b = this.index(i + 1),
        c = this.index(i + 2)
      const p = this.positions[a]
      u.subVectors(this.positions[b], p).cross(v.subVectors(this.positions[c], p))
      this.normals[a].add(u)
      this.normals[b].add(u)
      this.normals[c].add(u)
    }
    for (let i = 0; i < this.normals.length; i++) this.normals[i].normalize()
    this.needsUpdate = true
  }
  applyMatrix4(m: Matrix4): this {
    const normal = new Matrix3().getNormalMatrix(m)
    for (let i = 0; i < this.positions.length; i++) this.positions[i].applyMatrix4(m)
    for (let i = 0; i < this.normals.length; i++) this.normals[i].applyMatrix3(normal).normalize()
    this.needsUpdate = true
    this.computeBoundingSphere()
    return this
  }
  dispose(): void {
    const old = this.resource
    if (old) old.dispose()
    this.resource = null
  }
  // Bake a transformed copy into an indexed mesh. Useful for static props
  // sharing one material. Independent copies allow reusing the source mesh.
  append(source: BufferGeometry, transform: Matrix4, tint: u32 = 0xffffff): this {
    assert(source !== this && source.count % 3 == 0)
    const n = this.positions.length
    assert(!n || (this.indices.length && this.colors.length == n && this.normals.length == n))
    assert(source.positions.length <= 65536 - n && source.count <= 393216 - this.indices.length)
    if (!source.normals.length) source.computeVertexNormals()
    const normal = new Matrix3().getNormalMatrix(transform)
    const base = new Color(tint)
    if (source.uvs.length && !this.uvs.length) {
      for (let i = 0; i < n; i++) this.uvs.push(new Vector2())
    }
    for (let i = 0; i < source.positions.length; i++) {
      this.positions.push(source.positions[i].clone().applyMatrix4(transform))
      this.normals.push(source.normals[i].clone().applyMatrix3(normal).normalize())
      if (source.uvs.length) this.uvs.push(source.uvs[i].clone())
      else if (this.uvs.length) this.uvs.push(new Vector2())
      if (source.colors.length) {
        const c = source.colors[i]
        this.colors.push(new Color().setRGB(c.r * base.r, c.g * base.g, c.b * base.b))
      } else this.colors.push(new Color(tint))
    }
    const flip = transform.determinant() < 0
    for (let i = 0; i < source.count; i += 3) {
      this.triangle(
        n + source.index(i),
        n + source.index(i + (flip ? 2 : 1)),
        n + source.index(i + (flip ? 1 : 2)),
      )
    }
    this.needsUpdate = true
    return this
  }
  retained(): IndexedGeometry {
    const old = this.resource
    if (old && !this.needsUpdate) return old
    this.dispose()
    const n = this.positions.length
    assert(n > 0 && n <= 65536 && this.count % 3 == 0 && this.count <= 393216)
    if (!this.normals.length) this.computeVertexNormals()
    assert(this.normals.length == n)
    assert(!this.uvs.length || this.uvs.length == n)
    assert(!this.colors.length || this.colors.length == n)
    const vertices = new Float32Array(n * 11)
    for (let i = 0; i < n; i++) {
      const j = i * 11,
        p = this.positions[i],
        normal = this.normals[i]
      vertices[j] = p.x
      vertices[j + 1] = p.y
      vertices[j + 2] = p.z
      if (this.colors.length) {
        const color = this.colors[i]
        vertices[j + 3] = color.r
        vertices[j + 4] = color.g
        vertices[j + 5] = color.b
      } else vertices[j + 3] = vertices[j + 4] = vertices[j + 5] = 1
      vertices[j + 6] = normal.x
      vertices[j + 7] = normal.y
      vertices[j + 8] = normal.z
      if (this.uvs.length) {
        vertices[j + 9] = this.uvs[i].x
        vertices[j + 10] = this.uvs[i].y
      }
    }
    const index = new Uint32Array(this.count)
    for (let i = 0; i < this.count; i++) {
      const j = this.index(i)
      assert(j >= 0 && j < n)
      index[i] = j
    }
    const resource = new IndexedGeometry(vertices, index)
    this.resource = resource
    this.needsUpdate = false
    return resource
  }
}

// Four vertices per face preserve hard edges and independent texture seams.
// Faces stay in the starter's original -Z, +Z, -X, +X, -Y, +Y color order.
export class BoxGeometry extends BufferGeometry {
  constructor(width: f32 = 1, height: f32 = 1, depth: f32 = 1) {
    super()
    const x = width / 2,
      y = height / 2,
      z = depth / 2
    this.face(new Vector3(x, -y, -z), new Vector3(-width, 0, 0), new Vector3(0, height, 0))
    this.face(new Vector3(-x, -y, z), new Vector3(width, 0, 0), new Vector3(0, height, 0))
    this.face(new Vector3(-x, -y, -z), new Vector3(0, 0, depth), new Vector3(0, height, 0))
    this.face(new Vector3(x, -y, z), new Vector3(0, 0, -depth), new Vector3(0, height, 0))
    this.face(new Vector3(-x, -y, -z), new Vector3(width, 0, 0), new Vector3(0, 0, depth))
    this.face(new Vector3(-x, y, z), new Vector3(width, 0, 0), new Vector3(0, 0, -depth))
  }
  setFaceColors(colors: u32[]): this {
    assert(colors.length == 6)
    this.colors = []
    for (let i = 0; i < 24; i++) this.colors.push(new Color(colors[i / 4]))
    this.needsUpdate = true
    return this
  }
  private face(p: Vector3, u: Vector3, v: Vector3): void {
    const k = this.positions.length
    const normal = new Vector3().crossVectors(u, v).normalize()
    for (let i = 0; i < 4; i++) {
      const x: f32 = i == 1 || i == 2 ? 1 : 0
      const y: f32 = i >= 2 ? 1 : 0
      this.positions.push(p.clone().addScaledVector(u, x).addScaledVector(v, y))
      this.normals.push(normal.clone())
      this.uvs.push(new Vector2(x, 1 - y))
    }
    this.quad(k, k + 1, k + 2, k + 3)
  }
}

export class DataTexture extends Texture {}
export class MeshBasicMaterial {
  doubleSided: bool = false
  faceColors: u32[] = []
  opacity: f32 = 1
  transparent: bool = false
  map: Texture | null = null
  visible: bool = true
  constructor(public color: u32 = 0xffffff) {}
}
export class MeshLambertMaterial extends MeshBasicMaterial {}
export class MeshNormalMaterial extends MeshBasicMaterial {}

export class Mesh extends Object3D {
  frustumCulled: bool = true
  constructor(
    public geometry: BufferGeometry,
    public material: MeshBasicMaterial = new MeshBasicMaterial(),
  ) {
    super()
  }
}

// Each instance has a local matrix and optional RGB tint. Thunder batches
// adjacent draws that share the same resources, winding and blend state.
export class InstancedMesh extends Mesh {
  private matrices: Matrix4[] = []
  private colors: Uint32Array
  private active: i32 = 0
  constructor(geometry: BufferGeometry, material: MeshBasicMaterial, count: i32) {
    super(geometry, material)
    assert(count >= 0 && count <= 1024)
    this.colors = new Uint32Array(count)
    this.colors.fill(0xffffff)
    for (let i = 0; i < count; i++) this.matrices.push(new Matrix4())
    this.active = count
  }
  get count(): i32 {
    return this.active
  }
  set count(n: i32) {
    assert(n >= 0 && n <= this.matrices.length)
    this.active = n
  }
  setMatrixAt(i: i32, m: Matrix4): void {
    this.matrices[i].copy(m)
  }
  getMatrixAt(i: i32, target: Matrix4): void {
    target.copy(this.matrices[i])
  }
  setColorAt(i: i32, color: Color): void {
    this.colors[i] = color.getHex()
  }
  getColorAt(i: i32, target: Color): void {
    target.setHex(this.colors[i])
  }
  worldAt(i: i32, target: Matrix4): Matrix4 {
    return target.multiplyMatrices(this.matrixWorld, this.matrices[i])
  }
  tintAt(i: i32): u32 {
    const a = this.material.color,
      b = this.colors[i]
    let result: u32 = 0
    for (let shift = 0; shift < 24; shift += 8) {
      const channel = (((a >> shift) & 255) * ((b >> shift) & 255) + 127) / 255
      result |= channel << shift
    }
    return result
  }
}

export class Light extends Object3D {
  constructor(
    public color: u32 = 0xffffff,
    public intensity: f32 = 1,
  ) {
    super()
  }
}
export class AmbientLight extends Light {}
export class DirectionalLight extends Light {
  target: Object3D = new Object3D()
  constructor(color: u32 = 0xffffff, intensity: f32 = 1) {
    super(color, intensity)
    this.position.set(0, 1, 0)
  }
}

// Small immediate renderer for the original clip-space triangle stream.
export class Renderer {
  private frame: Frame = new Frame()
  private vertex: Vector4 = new Vector4()
  private viewProjection: Matrix4 = new Matrix4()
  private mvp: Matrix4 = new Matrix4()

  private draw(node: Object3D, camera: Camera): void {
    if (!node.visible) return
    if (node instanceof Mesh && (<Mesh>node).material.visible && camera.layers.test(node.layers)) {
      const mesh = <Mesh>node,
        geometry = mesh.geometry,
        material = mesh.material
      const colors = material.faceColors
      const mvp = this.mvp.multiplyMatrices(this.viewProjection, mesh.matrixWorld)
      const mirror = mesh.matrixWorld.determinant() < 0
      const count = geometry.count
      assert(count % 3 == 0)
      for (let i = 0; i < count; i++) {
        const j = mirror && i % 3 != 0 ? (i % 3 == 1 ? i + 1 : i - 1) : i
        const p = geometry.positions[geometry.index(j)]
        const v = this.vertex.set(p.x, p.y, p.z, 1).applyMatrix4(mvp)
        this.frame.vertex(v.x, v.y, v.z, v.w, i / 6 < colors.length ? colors[i / 6] : material.color)
        if (i % 3 == 2 && !material.doubleSided) this.frame.cullBackFace()
      }
    }
    for (let i = 0; i < node.children.length; i++) this.draw(node.children[i], camera)
  }
  render(scene: Scene, camera: Camera): void {
    scene.updateMatrixWorld()
    camera.updateWorldMatrix(true, false)
    camera.updateProjectionMatrix()
    this.viewProjection.multiplyMatrices(camera.projectionMatrix, camera.matrixWorldInverse)
    if (scene.background >= 0) {
      const color = u32(scene.background)
      this.frame.vertex(-1, -1, 0.99999994, 1, color)
      this.frame.vertex(3, -1, 0.99999994, 1, color)
      this.frame.vertex(-1, 3, 0.99999994, 1, color)
    }
    this.draw(scene, camera)
    this.frame.present()
  }
}

export class Plane {
  constructor(
    public normal: Vector3 = new Vector3(1, 0, 0),
    public constant: f32 = 0,
  ) {}
  setComponents(x: f32, y: f32, z: f32, w: f32): this {
    this.normal.set(x, y, z)
    this.constant = w
    return this
  }
  setFromNormalAndCoplanarPoint(normal: Vector3, point: Vector3): this {
    this.normal.copy(normal)
    this.constant = -normal.dot(point)
    return this
  }
  normalize(): this {
    const len = this.normal.length()
    if (len > 0) {
      this.normal.divideScalar(len)
      this.constant /= len
    }
    return this
  }
  distanceToPoint(v: Vector3): f32 {
    return this.normal.dot(v) + this.constant
  }
}

export class Frustum {
  planes: Plane[] = [new Plane(), new Plane(), new Plane(), new Plane(), new Plane(), new Plane()]
  setFromProjectionMatrix(m: Matrix4): this {
    const e = m.elements
    // Clip-space inequalities -w <= x,y <= w and 0 <= z <= w.
    for (let i = 0; i < 3; i++) {
      const low = this.planes[2 * i]
      if (i == 2) low.setComponents(e[2], e[6], e[10], e[14]).normalize()
      else low.setComponents(e[3] + e[i], e[7] + e[i + 4], e[11] + e[i + 8], e[15] + e[i + 12]).normalize()
      this.planes[2 * i + 1]
        .setComponents(e[3] - e[i], e[7] - e[i + 4], e[11] - e[i + 8], e[15] - e[i + 12])
        .normalize()
    }
    return this
  }
  intersectsSphere(sphere: Sphere): bool {
    for (let i = 0; i < 6; i++) {
      if (this.planes[i].distanceToPoint(sphere.center) < -sphere.radius) return false
    }
    return true
  }
  containsPoint(point: Vector3): bool {
    for (let i = 0; i < 6; i++) if (this.planes[i].distanceToPoint(point) < 0) return false
    return true
  }
}

export class RenderInfo {
  calls: i32 = 0
  triangles: i32 = 0
}

class TransparentDraw {
  mesh: Mesh | null = null
  world: Matrix4 = new Matrix4()
  color: u32 = 0
  depth: f32 = 0
}

// Retained renderer for all Thunder backends. Matrices and lights can change
// every frame without another geometry or texture upload.
export class ThunderRenderer {
  private pass: RenderPass = new RenderPass()
  private viewProjection: Matrix4 = new Matrix4()
  private mvp: Matrix4 = new Matrix4()
  private normal: Matrix3 = new Matrix3()
  private view: Matrix4 = new Matrix4()
  private modelView: Matrix4 = new Matrix4()
  private frustum: Frustum = new Frustum()
  private lighting: Float32Array = new Float32Array(9)
  private direction: Vector3 = new Vector3()
  private target: Vector3 = new Vector3()
  private sun: bool = false
  info: RenderInfo = new RenderInfo()

  private lights(node: Object3D, camera: Camera): void {
    if (!node.visible) return
    if (node instanceof Light && node.layers.test(camera.layers)) {
      const light = <Light>node
      let offset = 3
      if (node instanceof DirectionalLight) {
        // The v2 fixed pipeline takes one world-space directional light.
        assert(!this.sun, "Thunder supports one directional light")
        this.sun = true
        const dir = this.direction.setFromMatrixPosition(node.matrixWorld)
        dir.sub((<DirectionalLight>node).target.getWorldPosition(this.target)).normalize()
        this.lighting[0] = dir.x
        this.lighting[1] = dir.y
        this.lighting[2] = dir.z
        offset = 6
      }
      for (let i = 0; i < 3; i++) {
        const c = (light.color >> (16 - 8 * i)) & 255
        this.lighting[offset + i] += (f32(c) * light.intensity) / 255
      }
    }
    for (let i = 0; i < node.children.length; i++) this.lights(node.children[i], camera)
  }
  private instance: Matrix4 = new Matrix4()
  private transparent: TransparentDraw[] = []
  private transparentCount: i32 = 0

  private submit(mesh: Mesh, world: Matrix4, color: u32): void {
    const material = mesh.material,
      geometry = mesh.geometry
    const lit = material instanceof MeshLambertMaterial
    const showNormals = material instanceof MeshNormalMaterial
    const normal = this.normal.getNormalMatrix(
      showNormals ? this.modelView.multiplyMatrices(this.view, world) : world,
    )
    this.pass.draw(
      geometry.retained(),
      this.mvp.elements,
      color,
      material.doubleSided || world.determinant() < 0,
      normal.elements,
      lit ? this.lighting : null,
      material.map,
      material.opacity,
      material.transparent,
      showNormals,
    )
    this.info.calls++
    this.info.triangles += geometry.count / 3
  }
  private draw(mesh: Mesh, world: Matrix4, color: u32): void {
    const material = mesh.material,
      geometry = mesh.geometry
    if (!material.visible || geometry.count == 0 || material.opacity <= 0) return
    const mvp = this.mvp.multiplyMatrices(this.viewProjection, world)
    const blend = material.transparent || material.opacity < 1
    if ((mesh.frustumCulled || blend) && geometry.boundsDirty) geometry.computeBoundingSphere()
    if (
      mesh.frustumCulled &&
      !this.frustum.setFromProjectionMatrix(mvp).intersectsSphere(geometry.boundingSphere)
    )
      return
    if (!blend) {
      this.submit(mesh, world, color)
      return
    }
    // Back-to-front, stable for coplanar entries, sorted per instance.
    const p = geometry.boundingSphere.center,
      e = mvp.elements
    const z = e[2] * p.x + e[6] * p.y + e[10] * p.z + e[14]
    const w = e[3] * p.x + e[7] * p.y + e[11] * p.z + e[15]
    const depth: f32 = w > 0 ? z / w : 0
    let k = this.transparentCount++
    if (k == this.transparent.length) this.transparent.push(new TransparentDraw())
    const entry = this.transparent[k]
    while (k > 0 && this.transparent[k - 1].depth < depth) {
      this.transparent[k] = this.transparent[k - 1]
      k--
    }
    entry.mesh = mesh
    entry.world.copy(world)
    entry.color = color
    entry.depth = depth
    this.transparent[k] = entry
  }
  private visit(node: Object3D, camera: Camera): void {
    if (!node.visible) return
    if (node instanceof Mesh && node.layers.test(camera.layers)) {
      if (node instanceof InstancedMesh) {
        const batch = <InstancedMesh>node
        for (let i = 0; i < batch.count; i++)
          this.draw(batch, batch.worldAt(i, this.instance), batch.tintAt(i))
      } else this.draw(<Mesh>node, node.matrixWorld, (<Mesh>node).material.color)
    }
    for (let i = 0; i < node.children.length; i++) this.visit(node.children[i], camera)
  }
  render(scene: Scene, camera: Camera): void {
    scene.updateMatrixWorld()
    camera.updateWorldMatrix(true, false)
    camera.updateProjectionMatrix()
    this.viewProjection.multiplyMatrices(camera.projectionMatrix, camera.matrixWorldInverse)
    this.view.copy(camera.matrixWorldInverse)
    this.pass.background = scene.background
    this.info.calls = this.info.triangles = 0
    this.lighting.fill(0)
    this.sun = false
    this.lights(scene, camera)
    this.transparentCount = 0
    this.visit(scene, camera)
    for (let i = 0; i < this.transparentCount; i++) {
      const entry = this.transparent[i]
      this.mvp.multiplyMatrices(this.viewProjection, entry.world)
      this.submit(entry.mesh!, entry.world, entry.color)
      entry.mesh = null
    }
    this.pass.present()
  }
}

export class WebGPURenderer extends ThunderRenderer {}

// Procedural meshes duplicate seam vertices so the UVs never interpolate
// across a full texture. Texture coordinates start in the top-left corner.
const TAU: f32 = 2 * Mathf.PI

export class PlaneGeometry extends BufferGeometry {
  constructor(width: f32 = 1, height: f32 = 1, widthSegments: i32 = 1, heightSegments: i32 = 1) {
    super()
    const w = max(1, widthSegments),
      h = max(1, heightSegments)
    for (let j = 0; j <= h; j++) {
      const v = f32(j) / f32(h)
      for (let i = 0; i <= w; i++) {
        const u = f32(i) / f32(w)
        this.positions.push(new Vector3((u - 0.5) * width, (0.5 - v) * height, 0))
        this.normals.push(new Vector3(0, 0, 1))
        this.uvs.push(new Vector2(u, v))
        if (j && i) {
          const k = this.positions.length - 1
          this.quad(k - w - 2, k - 1, k, k - w - 1)
        }
      }
    }
  }
}

export class SphereGeometry extends BufferGeometry {
  constructor(radius: f32 = 1, widthSegments: i32 = 32, heightSegments: i32 = 16) {
    super()
    const w = max(3, widthSegments),
      h = max(2, heightSegments)
    for (let j = 0; j <= h; j++) {
      const v = f32(j) / f32(h),
        pitch = v * Mathf.PI
      const r: f32 = j == 0 || j == h ? 0 : Mathf.sin(pitch)
      for (let i = 0; i <= w; i++) {
        const u = f32(i) / f32(w),
          yaw = u * TAU
        const normal = new Vector3(-r * Mathf.cos(yaw), Mathf.cos(pitch), r * Mathf.sin(yaw))
        this.positions.push(normal.clone().multiplyScalar(radius))
        this.normals.push(normal)
        this.uvs.push(new Vector2(u, v))
        if (i && j) {
          const k = this.positions.length - 1
          if (j != h) this.triangle(k - w - 2, k - 1, k)
          if (j != 1) this.triangle(k - w - 2, k, k - w - 1)
        }
      }
    }
  }
}

export class CylinderGeometry extends BufferGeometry {
  constructor(
    radiusTop: f32 = 1,
    radiusBottom: f32 = 1,
    height: f32 = 1,
    radialSegments: i32 = 32,
    heightSegments: i32 = 1,
    openEnded: bool = false,
  ) {
    super()
    assert(height > 0 && radiusTop >= 0 && radiusBottom >= 0)
    const w = max(3, radialSegments),
      h = max(1, heightSegments)
    for (let j = 0; j <= h; j++) {
      const v = f32(j) / f32(h),
        r = MathUtils.lerp(radiusTop, radiusBottom, v)
      for (let i = 0; i <= w; i++) {
        const u = f32(i) / f32(w),
          x = Mathf.sin(TAU * u),
          z = Mathf.cos(TAU * u)
        this.positions.push(new Vector3(r * x, (0.5 - v) * height, r * z))
        this.normals.push(new Vector3(x, (radiusBottom - radiusTop) / height, z).normalize())
        this.uvs.push(new Vector2(u, v))
        if (i && j) {
          const k = this.positions.length - 1
          if (j != h || radiusBottom > 0) this.triangle(k - w - 2, k - 1, k)
          if (j != 1 || radiusTop > 0) this.triangle(k - w - 2, k, k - w - 1)
        }
      }
    }
    if (!openEnded) {
      if (radiusTop > 0) this.cap(radiusTop, height / 2, w, 1)
      if (radiusBottom > 0) this.cap(radiusBottom, -height / 2, w, -1)
    }
  }
  private cap(radius: f32, y: f32, segments: i32, side: f32): void {
    const center = this.positions.length
    this.positions.push(new Vector3(0, y, 0))
    this.normals.push(new Vector3(0, side, 0))
    this.uvs.push(new Vector2(0.5, 0.5))
    for (let i = 0; i <= segments; i++) {
      const angle = (side * TAU * f32(i)) / f32(segments),
        x = Mathf.sin(angle),
        z = Mathf.cos(angle)
      this.positions.push(new Vector3(radius * x, y, radius * z))
      this.normals.push(new Vector3(0, side, 0))
      this.uvs.push(new Vector2((1 + x) / 2, (1 + side * z) / 2))
      if (i) this.triangle(center, center + i, center + i + 1)
    }
  }
}

export class ConeGeometry extends CylinderGeometry {
  constructor(
    radius: f32 = 1,
    height: f32 = 1,
    radialSegments: i32 = 32,
    heightSegments: i32 = 1,
    openEnded: bool = false,
  ) {
    super(0, radius, height, radialSegments, heightSegments, openEnded)
  }
}

export class TorusGeometry extends BufferGeometry {
  constructor(
    radius: f32 = 1,
    tube: f32 = 0.4,
    radialSegments: i32 = 12,
    tubularSegments: i32 = 48,
    arc: f32 = TAU,
  ) {
    super()
    const w = max(3, tubularSegments),
      h = max(3, radialSegments)
    for (let j = 0; j <= h; j++) {
      const v = f32(j) / f32(h),
        c = Mathf.cos(TAU * v),
        s = Mathf.sin(TAU * v)
      for (let i = 0; i <= w; i++) {
        const u = f32(i) / f32(w),
          x = Mathf.cos(arc * u),
          y = Mathf.sin(arc * u)
        this.positions.push(new Vector3((radius + tube * c) * x, (radius + tube * c) * y, tube * s))
        this.normals.push(new Vector3(c * x, c * y, s))
        this.uvs.push(new Vector2(u, v))
        if (i && j) {
          const k = this.positions.length - 1
          this.quad(k - w - 2, k - w - 1, k, k - 1)
        }
      }
    }
  }
}

export class RingGeometry extends BufferGeometry {
  constructor(
    innerRadius: f32 = 0.5,
    outerRadius: f32 = 1,
    thetaSegments: i32 = 32,
    phiSegments: i32 = 1,
    thetaStart: f32 = 0,
    thetaLength: f32 = TAU,
  ) {
    super()
    assert(innerRadius >= 0 && outerRadius > innerRadius)
    const w = max(3, thetaSegments),
      h = max(1, phiSegments)
    for (let j = 0; j <= h; j++) {
      const r = MathUtils.lerp(innerRadius, outerRadius, f32(j) / f32(h))
      for (let i = 0; i <= w; i++) {
        const angle = thetaStart + (thetaLength * f32(i)) / f32(w)
        const x = r * Mathf.cos(angle),
          y = r * Mathf.sin(angle)
        this.positions.push(new Vector3(x, y, 0))
        this.normals.push(new Vector3(0, 0, 1))
        this.uvs.push(new Vector2((1 + x / outerRadius) / 2, (1 - y / outerRadius) / 2))
        if (i && j) {
          const k = this.positions.length - 1
          this.triangle(k - w - 2, k - 1, k)
          if (j != 1 || innerRadius > 0) this.triangle(k - w - 2, k, k - w - 1)
        }
      }
    }
  }
}

export class CircleGeometry extends RingGeometry {
  constructor(radius: f32 = 1, segments: i32 = 32, thetaStart: f32 = 0, thetaLength: f32 = TAU) {
    super(0, radius, segments, 1, thetaStart, thetaLength)
  }
}

export class Ray {
  constructor(
    public origin: Vector3 = new Vector3(),
    public direction: Vector3 = new Vector3(0, 0, -1),
  ) {}
  set(origin: Vector3, direction: Vector3): this {
    this.origin.copy(origin)
    this.direction.copy(direction)
    return this
  }
  at(t: f32, out: Vector3): Vector3 {
    return out.copy(this.origin).addScaledVector(this.direction, t)
  }
  applyMatrix4(m: Matrix4): this {
    this.origin.applyMatrix4(m)
    this.direction.transformDirection(m)
    return this
  }
  intersectPlane(plane: Plane, out: Vector3): Vector3 | null {
    const d = this.direction.dot(plane.normal)
    const distance = plane.distanceToPoint(this.origin)
    if (d == 0) return distance == 0 ? out.copy(this.origin) : null
    const t = -distance / d
    return t >= 0 ? this.at(t, out) : null
  }
  intersectsSphere(sphere: Sphere): bool {
    const c = sphere.center,
      o = this.origin,
      d = this.direction
    const t = Mathf.max(0, (c.x - o.x) * d.x + (c.y - o.y) * d.y + (c.z - o.z) * d.z)
    return o.distanceToSquared(c) - t * t <= sphere.radius * sphere.radius
  }
  // Möller–Trumbore. Write the hit's barycentric coordinates for UV picking.
  intersectTriangle(
    a: Vector3,
    b: Vector3,
    c: Vector3,
    cull: bool,
    out: Vector3,
    barycentric: Vector3 | null = null,
  ): Vector3 | null {
    const ex = b.x - a.x,
      ey = b.y - a.y,
      ez = b.z - a.z
    const fx = c.x - a.x,
      fy = c.y - a.y,
      fz = c.z - a.z
    const d = this.direction
    const px = d.y * fz - d.z * fy,
      py = d.z * fx - d.x * fz,
      pz = d.x * fy - d.y * fx
    const det = ex * px + ey * py + ez * pz
    if (det == 0 || (cull && det < 0)) return null
    const x = this.origin.x - a.x,
      y = this.origin.y - a.y,
      z = this.origin.z - a.z
    const u = (x * px + y * py + z * pz) / det
    if (u < 0 || u > 1) return null
    const qx = y * ez - z * ey,
      qy = z * ex - x * ez,
      qz = x * ey - y * ex
    const v = (d.x * qx + d.y * qy + d.z * qz) / det
    if (v < 0 || u + v > 1) return null
    const t = (fx * qx + fy * qy + fz * qz) / det
    if (t < 0) return null
    if (barycentric) barycentric.set(1 - u - v, u, v)
    return this.at(t, out)
  }
}

export class Intersection {
  instanceId: i32 = -1
  uv: Vector2 | null = null
  constructor(
    public distance: f32,
    public point: Vector3,
    public object: Mesh,
    public faceIndex: i32,
  ) {}
}

function compareHits(a: Intersection, b: Intersection): i32 {
  return a.distance == b.distance ? 0 : a.distance < b.distance ? -1 : 1
}

export class Raycaster {
  layers: Layers = new Layers()
  ray: Ray
  private local: Ray = new Ray()
  private inverse: Matrix4 = new Matrix4()
  private hit: Vector3 = new Vector3()
  private bary: Vector3 = new Vector3()
  constructor(
    origin: Vector3 = new Vector3(),
    direction: Vector3 = new Vector3(0, 0, -1),
    public near: f32 = 0,
    public far: f32 = Infinity,
  ) {
    this.ray = new Ray(origin, direction)
  }
  set(origin: Vector3, direction: Vector3): void {
    this.ray.set(origin, direction)
  }
  setFromCamera(coords: Vector2, camera: Camera): void {
    camera.updateWorldMatrix(true, false)
    camera.updateProjectionMatrix()
    const o = this.ray.origin,
      d = this.ray.direction
    if (camera instanceof OrthographicCamera) {
      // Origin lies on the camera's local XY plane.
      o.set(coords.x, coords.y, camera.projectionMatrix.elements[14]).unproject(camera)
      d.set(0, 0, -1).transformDirection(camera.matrixWorld)
    } else {
      o.setFromMatrixPosition(camera.matrixWorld)
      d.set(coords.x, coords.y, 0.5).unproject(camera).sub(o).normalize()
    }
  }
  private instance: Matrix4 = new Matrix4()
  private intersectMesh(mesh: Mesh, world: Matrix4, instanceId: i32, results: Intersection[]): void {
    const g = mesh.geometry
    if (world.determinant() == 0 || g.count == 0) return
    const ray = this.local.set(this.ray.origin, this.ray.direction)
    ray.applyMatrix4(this.inverse.copy(world).invert())
    if (g.boundsDirty) g.computeBoundingSphere()
    if (!ray.intersectsSphere(g.boundingSphere)) return
    const point = this.hit,
      bary = this.bary
    for (let i = 0; i + 2 < g.count; i += 3) {
      const a = g.index(i),
        b = g.index(i + 1),
        c = g.index(i + 2)
      if (
        !ray.intersectTriangle(
          g.positions[a],
          g.positions[b],
          g.positions[c],
          !mesh.material.doubleSided,
          point,
          bary,
        )
      )
        continue
      point.applyMatrix4(world)
      const distance = point.distanceTo(this.ray.origin)
      if (distance < this.near || distance > this.far) continue
      const hit = new Intersection(distance, point.clone(), mesh, i / 3)
      hit.instanceId = instanceId
      if (g.uvs.length) {
        const ua = g.uvs[a],
          ub = g.uvs[b],
          uc = g.uvs[c]
        hit.uv = new Vector2(
          ua.x * bary.x + ub.x * bary.y + uc.x * bary.z,
          ua.y * bary.x + ub.y * bary.y + uc.y * bary.z,
        )
      }
      results.push(hit)
    }
  }
  private visit(node: Object3D, recursive: bool, results: Intersection[]): void {
    if (node instanceof Mesh && this.layers.test(node.layers)) {
      if (node instanceof InstancedMesh) {
        const batch = <InstancedMesh>node
        for (let i = 0; i < batch.count; i++)
          this.intersectMesh(batch, batch.worldAt(i, this.instance), i, results)
      } else this.intersectMesh(<Mesh>node, node.matrixWorld, -1, results)
    }
    if (recursive) {
      for (let i = 0; i < node.children.length; i++) this.visit(node.children[i], true, results)
    }
  }
  intersectObject(node: Object3D, recursive: bool = true): Intersection[] {
    node.updateWorldMatrix(true, recursive)
    const hits: Intersection[] = []
    this.visit(node, recursive, hits)
    hits.sort(compareHits)
    return hits
  }
  intersectObjects(nodes: Object3D[], recursive: bool = true): Intersection[] {
    const hits: Intersection[] = []
    for (let i = 0; i < nodes.length; i++) {
      nodes[i].updateWorldMatrix(true, recursive)
      this.visit(nodes[i], recursive, hits)
    }
    hits.sort(compareHits)
    return hits
  }
}

// Gesture adapter for an unparented, Y-up camera. Rotate accepts Hop pointer
// deltas in logical pixels so apps can use it without DOM event listeners.
export class OrbitControls {
  target: Vector3 = new Vector3()
  minDistance: f32 = 0.01
  maxDistance: f32 = Infinity
  minPolarAngle: f32 = 0.0001
  maxPolarAngle: f32 = Mathf.PI - 0.0001
  rotateSpeed: f32 = 0.01
  private deltaTheta: f32 = 0
  private deltaPhi: f32 = 0
  private zoomFactor: f32 = 1
  private offset: Vector3 = new Vector3()
  constructor(public camera: Camera) {}
  rotate(dx: f32, dy: f32): this {
    this.deltaTheta -= dx * this.rotateSpeed
    this.deltaPhi -= dy * this.rotateSpeed
    return this
  }
  dolly(factor: f32): this {
    assert(factor > 0)
    this.zoomFactor *= factor
    return this
  }
  pan(dx: f32, dy: f32): this {
    const delta = this.offset.set(dx, dy, 0).applyQuaternion(this.camera.quaternion)
    this.camera.position.add(delta)
    this.target.add(delta)
    return this
  }
  update(): void {
    const offset = this.offset.subVectors(this.camera.position, this.target)
    const len = offset.length()
    const theta = Mathf.atan2(offset.x, offset.z) + this.deltaTheta
    const start = len > 0 ? Mathf.acos(MathUtils.clamp(offset.y / len, -1, 1)) : Mathf.PI / 2
    const phi = MathUtils.clamp(start + this.deltaPhi, this.minPolarAngle, this.maxPolarAngle)
    const r = MathUtils.clamp(len * this.zoomFactor, this.minDistance, this.maxDistance)
    const s = r * Mathf.sin(phi)
    this.camera.position.set(s * Mathf.sin(theta), r * Mathf.cos(phi), s * Mathf.cos(theta)).add(this.target)
    this.camera.lookAt(this.target)
    this.deltaTheta = this.deltaPhi = 0
    this.zoomFactor = 1
  }
}

// Sweep an (x = radius, y = elevation) profile around the Y axis.
export class LatheGeometry extends BufferGeometry {
  constructor(points: Vector2[], segments: i32 = 12, phiStart: f32 = 0, phiLength: f32 = TAU) {
    super()
    assert(points.length >= 2)
    const w = max(3, segments),
      h = points.length - 1
    for (let j = 0; j <= h; j++) {
      const p = points[j],
        a = points[max(j - 1, 0)],
        b = points[min(j + 1, h)]
      const tangent = b.clone().sub(a).normalize()
      for (let i = 0; i <= w; i++) {
        const u = f32(i) / f32(w),
          angle = phiStart + u * phiLength
        const x = Mathf.sin(angle),
          z = Mathf.cos(angle)
        this.positions.push(new Vector3(p.x * x, p.y, p.x * z))
        this.normals.push(new Vector3(tangent.y * x, -tangent.x, tangent.y * z))
        this.uvs.push(new Vector2(u, 1 - f32(j) / f32(h)))
        if (i && j) {
          const k = this.positions.length - 1
          if (a.x > 0) this.triangle(k - w - 2, k - w - 1, k)
          if (p.x > 0) this.triangle(k - w - 2, k, k - 1)
        }
      }
    }
  }
}

function capsulePoints(radius: f32, length: f32, caps: i32): Vector2[] {
  assert(radius > 0 && length >= 0)
  const points: Vector2[] = []
  for (let side = -1; side <= 1; side += 2) {
    for (let i = 0; i <= caps; i++) {
      if (side == 1 && i == 0 && length == 0) continue
      const angle = (Mathf.PI / 2) * (f32(i) / f32(caps) - (side < 0 ? 1 : 0))
      const pole = side < 0 ? i == 0 : i == caps
      points.push(
        new Vector2(
          pole ? 0 : radius * Mathf.cos(angle),
          (f32(side) * length) / 2 + radius * Mathf.sin(angle),
        ),
      )
    }
  }
  return points
}

export class CapsuleGeometry extends LatheGeometry {
  constructor(radius: f32 = 1, length: f32 = 1, capSegments: i32 = 4, radialSegments: i32 = 8) {
    super(capsulePoints(radius, length, max(1, capSegments)), radialSegments)
    // The analytic normals keep the poles and the cap/cylinder joins smooth.
    for (let i = 0; i < this.positions.length; i++) {
      const p = this.positions[i]
      this.normals[i].set(p.x, p.y - MathUtils.clamp(p.y, -length / 2, length / 2), p.z).normalize()
    }
  }
}

export class TorusKnotGeometry extends BufferGeometry {
  constructor(
    radius: f32 = 1,
    tube: f32 = 0.4,
    tubularSegments: i32 = 64,
    radialSegments: i32 = 8,
    p: i32 = 2,
    q: i32 = 3,
  ) {
    super()
    assert(radius > 0 && p > 0 && q > 0)
    const w = max(3, radialSegments),
      h = max(3, tubularSegments)
    for (let j = 0; j <= h; j++) {
      const u = f32(j) / f32(h),
        a = u * TAU * f32(p),
        b = u * TAU * f32(q)
      const x = Mathf.cos(a),
        y = Mathf.sin(a),
        c = Mathf.cos(b),
        s = Mathf.sin(b)
      const r = (radius * (2 + c)) / 2,
        dr = (-radius * s * f32(q)) / 2
      const center = new Vector3(r * x, r * y, (radius * s) / 2)
      const tangent = new Vector3(
        dr * x - r * y * f32(p),
        dr * y + r * x * f32(p),
        (radius * c * f32(q)) / 2,
      ).normalize()
      const binormal = new Vector3().crossVectors(tangent, center).normalize()
      const normal = new Vector3().crossVectors(binormal, tangent)
      for (let i = 0; i <= w; i++) {
        const v = f32(i) / f32(w)
        const n = normal
          .clone()
          .multiplyScalar(Mathf.cos(v * TAU))
          .addScaledVector(binormal, Mathf.sin(v * TAU))
        this.positions.push(center.clone().addScaledVector(n, tube))
        this.normals.push(n)
        this.uvs.push(new Vector2(u, v))
        if (i && j) {
          const k = this.positions.length - 1
          this.quad(k - w - 2, k - w - 1, k, k - 1)
        }
      }
    }
  }
}

// Subdivide each triangle on the unit sphere. Vertices are duplicated at
// face boundaries to support flat normals and longitude seams.
export class PolyhedronGeometry extends BufferGeometry {
  constructor(vertices: f32[], indices: i32[], radius: f32 = 1, detail: i32 = 0) {
    super()
    assert(vertices.length % 3 == 0 && indices.length % 3 == 0 && detail >= 0 && detail <= 5)
    const points: Vector3[] = []
    for (let i = 0; i < vertices.length; i += 3) {
      points.push(new Vector3(vertices[i], vertices[i + 1], vertices[i + 2]).normalize())
    }
    for (let i = 0; i < indices.length; i += 3) {
      this.subdivide(points[indices[i]], points[indices[i + 1]], points[indices[i + 2]], radius, detail)
    }
    if (detail == 0) this.computeVertexNormals()
  }
  private subdivide(a: Vector3, b: Vector3, c: Vector3, radius: f32, depth: i32): void {
    if (depth > 0) {
      const ab = a.clone().add(b).normalize(),
        bc = b.clone().add(c).normalize(),
        ca = c.clone().add(a).normalize()
      this.subdivide(a, ab, ca, radius, depth - 1)
      this.subdivide(ab, b, bc, radius, depth - 1)
      this.subdivide(ca, bc, c, radius, depth - 1)
      this.subdivide(ab, bc, ca, radius, depth - 1)
      return
    }
    const base = this.positions.length
    for (let j = 0; j < 3; j++) {
      const n = j == 0 ? a : j == 1 ? b : c
      this.positions.push(n.clone().multiplyScalar(radius))
      this.normals.push(n.clone())
      this.uvs.push(new Vector2(0.5 + Mathf.atan2(n.z, -n.x) / TAU, Mathf.acos(n.y) / Mathf.PI))
    }
    this.triangle(base, base + 1, base + 2)
  }
}

export class TetrahedronGeometry extends PolyhedronGeometry {
  constructor(radius: f32 = 1, detail: i32 = 0) {
    super([1, 1, 1, -1, -1, 1, -1, 1, -1, 1, -1, -1], [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3], radius, detail)
  }
}

export class OctahedronGeometry extends PolyhedronGeometry {
  constructor(radius: f32 = 1, detail: i32 = 0) {
    super(
      [1, 0, 0, 0, 1, 0, -1, 0, 0, 0, -1, 0, 0, 0, 1, 0, 0, -1],
      [4, 0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0, 5, 1, 0, 5, 2, 1, 5, 3, 2, 5, 0, 3],
      radius,
      detail,
    )
  }
}

export class IcosahedronGeometry extends PolyhedronGeometry {
  constructor(radius: f32 = 1, detail: i32 = 0) {
    const t: f32 = (1 + Mathf.sqrt(5)) / 2
    super(
      [
        -1,
        t,
        0,
        1,
        t,
        0,
        -1,
        -t,
        0,
        1,
        -t,
        0,
        0,
        -1,
        t,
        0,
        1,
        t,
        0,
        -1,
        -t,
        0,
        1,
        -t,
        t,
        0,
        -1,
        t,
        0,
        1,
        -t,
        0,
        -1,
        -t,
        0,
        1,
      ],
      [
        0, 11, 5, 0, 5, 1, 0, 1, 7, 0, 7, 10, 0, 10, 11, 1, 5, 9, 5, 11, 4, 11, 10, 2, 10, 7, 6, 7, 1, 8, 3,
        9, 4, 3, 4, 2, 3, 2, 6, 3, 6, 8, 3, 8, 9, 4, 9, 5, 2, 4, 11, 6, 2, 10, 8, 6, 7, 9, 8, 1,
      ],
      radius,
      detail,
    )
  }
}

// Transform tracks use ".property" for the mixer root or "name.property"
// for a named descendant. Binding happens once per action.
export class KeyframeTrack {
  constructor(
    public name: string,
    public times: f32[],
    public values: f32[],
    public stride: i32,
  ) {
    assert(times.length > 0 && values.length == times.length * stride)
    for (let i = 0; i < times.length; i++) {
      assert(isFinite(times[i]) && times[i] >= 0 && (i == 0 || times[i] > times[i - 1]))
    }
  }
  interval(t: f32): i32 {
    let low = 0,
      high = this.times.length
    while (low + 1 < high) {
      const mid = (low + high) >> 1
      if (this.times[mid] <= t) low = mid
      else high = mid
    }
    return low
  }
}
export class VectorKeyframeTrack extends KeyframeTrack {
  constructor(name: string, times: f32[], values: f32[]) {
    super(name, times, values, 3)
  }
}
export class QuaternionKeyframeTrack extends KeyframeTrack {
  constructor(name: string, times: f32[], values: f32[]) {
    super(name, times, values, 4)
  }
}
export class NumberKeyframeTrack extends KeyframeTrack {
  constructor(name: string, times: f32[], values: f32[]) {
    super(name, times, values, 1)
  }
}

export class AnimationClip {
  constructor(
    public name: string,
    public duration: f32 = -1,
    public tracks: KeyframeTrack[] = [],
  ) {
    if (duration < 0) this.resetDuration()
  }
  resetDuration(): this {
    this.duration = 0
    for (let i = 0; i < this.tracks.length; i++) {
      const times = this.tracks[i].times
      this.duration = Mathf.max(this.duration, times[times.length - 1])
    }
    return this
  }
}

class TrackBinding {
  node: Object3D
  property: string
  component: string
  private from: Quaternion = new Quaternion()
  private to: Quaternion = new Quaternion()
  constructor(
    root: Object3D,
    public track: KeyframeTrack,
  ) {
    const dot = track.name.lastIndexOf(".")
    const target = dot <= 0 ? root : root.getObjectByName(track.name.substring(0, dot))
    assert(target != null, "Unknown animation target")
    this.node = target!
    const path = track.name.substring(dot + 1)
    const bracket = path.indexOf("[")
    this.property = bracket < 0 ? path : path.substring(0, bracket)
    this.component = bracket < 0 ? "" : path.substring(bracket + 1, path.length - 1)
    const property = this.property
    if (track.stride == 4) assert(property == "quaternion" && bracket < 0)
    else {
      assert(property == "position" || property == "scale" || property == "rotation")
      if (track.stride == 1) assert(this.component == "x" || this.component == "y" || this.component == "z")
      else assert(track.stride == 3 && bracket < 0)
    }
  }
  sample(time: f32): void {
    const track = this.track,
      t = track.times,
      v = track.values
    const i = track.interval(time),
      j = min(i + 1, t.length - 1)
    const factor: f32 = i == j ? 0 : MathUtils.clamp((time - t[i]) / (t[j] - t[i]), 0, 1)
    const a = i * track.stride,
      b = j * track.stride
    if (track.stride == 4) {
      this.from.set(v[a], v[a + 1], v[a + 2], v[a + 3]).normalize()
      this.to.set(v[b], v[b + 1], v[b + 2], v[b + 3]).normalize()
      this.node.quaternion.copy(this.from.slerp(this.to, factor))
      return
    }
    const target: Vector3 =
      this.property == "position"
        ? this.node.position
        : this.property == "scale"
          ? this.node.scale
          : this.node.rotation
    const x = MathUtils.lerp(v[a], v[b], factor)
    if (track.stride == 3)
      target.set(x, MathUtils.lerp(v[a + 1], v[b + 1], factor), MathUtils.lerp(v[a + 2], v[b + 2], factor))
    else if (this.component == "x") target.x = x
    else if (this.component == "y") target.y = x
    else target.z = x
  }
}

export class AnimationAction {
  time: f32 = 0
  timeScale: f32 = 1
  paused: bool = false
  loop: bool = true
  private active: bool = false
  private bindings: TrackBinding[] = []
  constructor(
    root: Object3D,
    public clip: AnimationClip,
  ) {
    for (let i = 0; i < clip.tracks.length; i++) this.bindings.push(new TrackBinding(root, clip.tracks[i]))
  }
  play(): this {
    this.active = true
    return this
  }
  stop(): this {
    this.active = false
    return this.reset()
  }
  reset(): this {
    this.time = 0
    this.paused = false
    return this
  }
  isRunning(): bool {
    return this.active && !this.paused
  }
  update(dt: f32): void {
    if (!this.isRunning()) return
    const duration = this.clip.duration
    let t = this.time + dt * this.timeScale
    if (duration > 0 && this.loop) {
      t -= Mathf.floor(t / duration) * duration
    } else {
      if (t >= duration || t < 0) this.active = false
      t = MathUtils.clamp(t, 0, duration)
    }
    this.time = t
    for (let i = 0; i < this.bindings.length; i++) this.bindings[i].sample(t)
  }
}

export class AnimationMixer {
  timeScale: f32 = 1
  private actions: AnimationAction[] = []
  constructor(public root: Object3D) {}
  clipAction(clip: AnimationClip): AnimationAction {
    for (let i = 0; i < this.actions.length; i++) {
      if (this.actions[i].clip == clip) return this.actions[i]
    }
    const action = new AnimationAction(this.root, clip)
    this.actions.push(action)
    return action
  }
  update(dt: f32): this {
    for (let i = 0; i < this.actions.length; i++) this.actions[i].update(dt * this.timeScale)
    return this
  }
  stopAllAction(): this {
    for (let i = 0; i < this.actions.length; i++) this.actions[i].stop()
    return this
  }
}

// GLB files contain a UTF-8 JSON manifest followed by one binary chunk.
// Parsing stays entirely in the guest, without a JS runtime or host access.
// Only the fields used by the geometry loader are interpreted.
enum JsonKind {
  Missing,
  Object,
  Array,
  String,
  Number,
  True,
  False,
  Null,
}

class JsonValue {
  private static empty: JsonValue | null = null
  static get missing(): JsonValue {
    if (!JsonValue.empty) JsonValue.empty = new JsonValue(JsonKind.Missing)
    return JsonValue.empty!
  }
  text: string = ""
  number: f64 = 0
  key: string = ""
  children: JsonValue[] | null = null
  constructor(public kind: JsonKind) {}
  get size(): i32 {
    const c = this.children
    return c ? c.length : 0
  }
  child(key: string): JsonValue {
    const c = this.children
    if (c && this.kind == JsonKind.Object) {
      for (let i = 0; i < c.length; i++) if (c[i].key == key) return c[i]
    }
    return JsonValue.missing
  }
  at(index: i32): JsonValue {
    const c = this.children
    if (c && this.kind == JsonKind.Array && index >= 0 && index < c.length) return c[index]
    return JsonValue.missing
  }
  integer(fallback: i32 = -1): i32 {
    if (this.kind == JsonKind.Missing) return fallback
    if (
      this.kind != JsonKind.Number ||
      this.number < 0 ||
      this.number > 0x7fffffff ||
      Math.floor(this.number) != this.number
    )
      return -1
    return i32(this.number)
  }
  floats(n: i32): bool {
    if (this.kind != JsonKind.Array || this.size != n) return false
    for (let i = 0; i < n; i++)
      if (this.at(i).kind != JsonKind.Number || !isFinite(f32(this.at(i).number))) return false
    return true
  }
  value(i: i32): f32 {
    return f32(this.at(i).number)
  }
}

// Bounded recursive descent. Collection sizes and nesting are capped before
// allocation so corrupt metadata can't trigger an unbounded traversal.
class ManifestReader {
  private cursor: i32 = 0
  private entries: i32 = 0
  constructor(private source: string) {}
  private peek(): i32 {
    return this.cursor < this.source.length ? this.source.charCodeAt(this.cursor) : -1
  }
  private skipSpace(): void {
    while (true) {
      const c = this.peek()
      if (c != 32 && c != 9 && c != 10 && c != 13) break
      this.cursor++
    }
  }
  private consume(code: i32): bool {
    if (this.peek() != code) return false
    this.cursor++
    return true
  }
  private quoted(): string | null {
    if (!this.consume(34)) return null
    let start = this.cursor
    const parts: string[] = []
    while (this.cursor - start <= 8192 && parts.length <= 2048) {
      const c = this.peek()
      if (c < 32) return null
      if (c == 34 || c == 92) {
        parts.push(this.source.substring(start, this.cursor++))
        if (c == 34) return parts.join("")
        const code = this.peek()
        this.cursor++
        if (code == 117) {
          let value = 0
          for (let i = 0; i < 4; i++) {
            const digit = this.peek()
            this.cursor++
            value <<= 4
            if (digit >= 48 && digit <= 57) value += digit - 48
            else if (digit >= 65 && digit <= 70) value += digit - 55
            else if (digit >= 97 && digit <= 102) value += digit - 87
            else return null
          }
          parts.push(String.fromCharCode(value))
        } else {
          const index = '"\\/bfnrt'.indexOf(String.fromCharCode(code))
          if (index < 0) return null
          parts.push('"\\/\b\f\n\r\t'.charAt(index))
        }
        start = this.cursor
      } else this.cursor++
    }
    return null
  }
  private digits(): bool {
    const start = this.cursor
    while (this.peek() >= 48 && this.peek() <= 57) this.cursor++
    return this.cursor > start
  }
  private parse(depth: i32): JsonValue | null {
    if (depth > 32 || ++this.entries > 12000) return null
    this.skipSpace()
    const c = this.peek()
    if (c == 123 || c == 91) {
      const object = c == 123
      const close = object ? 125 : 93
      const result = new JsonValue(object ? JsonKind.Object : JsonKind.Array)
      const values: JsonValue[] = []
      result.children = values
      this.cursor++
      this.skipSpace()
      if (this.consume(close)) return result
      while (true) {
        let key = ""
        if (object) {
          if (values.length >= 256) return null
          const name = this.quoted()
          if (name == null) return null
          key = name
          this.skipSpace()
          if (!this.consume(58)) return null
        }
        const child = this.parse(depth + 1)
        if (!child) return null
        child.key = key
        values.push(child)
        this.skipSpace()
        if (this.consume(close)) return result
        if (!this.consume(44)) return null
        this.skipSpace()
      }
    }
    if (c == 34) {
      const value = this.quoted()
      if (value == null) return null
      const result = new JsonValue(JsonKind.String)
      result.text = value
      return result
    }
    if (c == 116 || c == 102 || c == 110) {
      const literal = c == 116 ? "true" : c == 102 ? "false" : "null"
      if (this.source.substring(this.cursor, this.cursor + literal.length) != literal) return null
      this.cursor += literal.length
      return new JsonValue(c == 116 ? JsonKind.True : c == 102 ? JsonKind.False : JsonKind.Null)
    }
    const start = this.cursor
    this.consume(45)
    if (!this.consume(48) && !this.digits()) return null
    if (this.consume(46) && !this.digits()) return null
    if (this.consume(69) || this.consume(101)) {
      if (!this.consume(43)) this.consume(45)
      if (!this.digits()) return null
    }
    if (this.cursor - start > 64) return null
    const number = parseFloat(this.source.substring(start, this.cursor))
    if (!isFinite(number)) return null
    const result = new JsonValue(JsonKind.Number)
    result.number = number
    return result
  }
  read(): JsonValue | null {
    const value = this.parse(0)
    this.skipSpace()
    return this.cursor == this.source.length ? value : null
  }
}

class GlbAccessor {
  constructor(
    public data: DataView,
    public start: i32,
    public stride: i32,
    public count: i32,
    public component: i32,
    public lanes: i32,
  ) {}
  index(i: i32): i32 {
    const p = this.start + this.stride * i
    if (this.component == 5121) return this.data.getUint8(p)
    if (this.component == 5123) return this.data.getUint16(p, true)
    return this.data.getInt32(p, true)
  }
  read(i: i32, lane: i32): f32 {
    const p = this.start + this.stride * i
    if (this.component == 5121) return f32(this.data.getUint8(p + lane)) / 255
    if (this.component == 5123) return f32(this.data.getUint16(p + 2 * lane, true)) / 65535
    return this.data.getFloat32(p + 4 * lane, true)
  }
}

class GlbDocument {
  private vertices: i32 = 0
  private indices: i32 = 0
  constructor(
    public json: JsonValue,
    public binary: DataView,
  ) {}

  private accessor(index: i32, lanes: i32, allowNormalized: bool = false): GlbAccessor | null {
    const accessor = this.json.child("accessors").at(index)
    const view = this.json.child("bufferViews").at(accessor.child("bufferView").integer())
    if (view.child("buffer").integer() != 0 || accessor.child("sparse").kind != JsonKind.Missing) return null
    const type = accessor.child("type").text
    const width = type == "SCALAR" ? 1 : type == "VEC2" ? 2 : type == "VEC3" ? 3 : type == "VEC4" ? 4 : 0
    if (width != lanes && !(lanes == 0 && (width == 3 || width == 4))) return null
    const count = accessor.child("count").integer()
    const component = accessor.child("componentType").integer()
    const normalized = accessor.child("normalized").kind == JsonKind.True
    const small = component == 5121 || component == 5123
    if (width == 1) {
      if ((!small && component != 5125) || normalized) return null
    } else if (small ? !allowNormalized || !normalized : component != 5126 || normalized) return null
    const bytes = component == 5121 ? 1 : component == 5123 ? 2 : 4
    const base = view.child("byteOffset").integer(0)
    const size = view.child("byteLength").integer()
    const start = accessor.child("byteOffset").integer(0)
    const stride = view.child("byteStride").integer(width * bytes)
    if (
      base < 0 ||
      size < 0 ||
      base > this.binary.byteLength - size ||
      start < 0 ||
      start > size ||
      count <= 0 ||
      stride < width * bytes ||
      stride > 252 ||
      stride % bytes != 0 ||
      (base + start) % bytes != 0 ||
      size - start < width * bytes ||
      count - 1 > (size - start - width * bytes) / stride
    ) {
      return null
    }
    return new GlbAccessor(this.binary, base + start, stride, count, component, width)
  }
  private attribute(g: BufferGeometry, attrs: JsonValue, name: string, width: i32): bool {
    const item = attrs.child(name)
    if (item.kind == JsonKind.Missing) return name != "POSITION"
    const a = this.accessor(item.integer(), width, name == "TEXCOORD_0" || name == "COLOR_0")
    if (!a) return false
    if (name == "POSITION") {
      if (a.count > 32768 - this.vertices) return false
      this.vertices += a.count
    } else if (a.count != g.positions.length) return false
    for (let i = 0; i < a.count; i++) {
      const x = a.read(i, 0),
        y = a.read(i, 1)
      const z: f32 = a.lanes >= 3 ? a.read(i, 2) : 0
      if (!isFinite(x) || !isFinite(y) || !isFinite(z)) return false
      if (name == "POSITION") g.positions.push(new Vector3(x, y, z))
      else if (name == "NORMAL") g.normals.push(new Vector3(x, y, z))
      else if (name == "TEXCOORD_0") g.uvs.push(new Vector2(x, y))
      else g.colors.push(new Color().setRGB(x, y, z))
    }
    return true
  }
  private primitive(p: JsonValue): Mesh | null {
    if (p.child("mode").integer(4) != 4) return null
    const g = new BufferGeometry(),
      attrs = p.child("attributes")
    if (
      !this.attribute(g, attrs, "POSITION", 3) ||
      !this.attribute(g, attrs, "NORMAL", 3) ||
      !this.attribute(g, attrs, "TEXCOORD_0", 2) ||
      !this.attribute(g, attrs, "COLOR_0", 0)
    )
      return null
    const index = p.child("indices")
    if (index.kind != JsonKind.Missing) {
      const a = this.accessor(index.integer(), 1)
      if (!a || a.count > 98304 - this.indices) return null
      for (let i = 0; i < a.count; i++) {
        const j = a.index(i)
        if (j < 0 || j >= g.positions.length) return null
        g.indices.push(j)
      }
    }
    if (g.count % 3 || g.count > 98304 - this.indices) return null
    this.indices += g.count
    if (!g.normals.length) g.computeVertexNormals()
    const material = new MeshBasicMaterial()
    const mat = p.child("material")
    if (mat.kind != JsonKind.Missing) {
      const spec = this.json.child("materials").at(mat.integer())
      if (spec.kind != JsonKind.Object) return null
      material.doubleSided = spec.child("doubleSided").kind == JsonKind.True
      material.transparent = spec.child("alphaMode").text == "BLEND"
      const rgba = spec.child("pbrMetallicRoughness").child("baseColorFactor")
      if (rgba.kind != JsonKind.Missing) {
        if (!rgba.floats(4)) return null
        material.color = new Color().setRGB(rgba.value(0), rgba.value(1), rgba.value(2)).getHex()
        if (material.transparent) material.opacity = rgba.value(3)
      }
    }
    return new Mesh(g, material)
  }
  private transform(node: JsonValue, group: Group): bool {
    group.name = node.child("name").text
    const matrix = node.child("matrix")
    if (matrix.kind != JsonKind.Missing) {
      if (!matrix.floats(16)) return false
      for (let k = 0; k < 16; k++) group.matrix.elements[k] = matrix.value(k)
      group.matrix.decompose(group.position, group.quaternion, group.scale)
      return true
    }
    const t = node.child("translation"),
      q = node.child("rotation"),
      s = node.child("scale")
    if (t.kind != JsonKind.Missing) {
      if (!t.floats(3)) return false
      group.position.set(t.value(0), t.value(1), t.value(2))
    }
    if (q.kind != JsonKind.Missing) {
      if (!q.floats(4)) return false
      group.quaternion.set(q.value(0), q.value(1), q.value(2), q.value(3)).normalize()
    }
    if (s.kind != JsonKind.Missing) {
      if (!s.floats(3)) return false
      group.scale.set(s.value(0), s.value(1), s.value(2))
    }
    return true
  }
  build(): Scene | null {
    if (this.json.child("asset").child("version").text != "2.0" || this.json.child("extensionsRequired").size)
      return null
    const meshes = this.json.child("meshes"),
      nodes = this.json.child("nodes")
    if (!meshes.size || meshes.size > 512 || nodes.size > 1024) return null
    const library: Mesh[][] = []
    for (let i = 0; i < meshes.size; i++) {
      const primitives = meshes.at(i).child("primitives")
      if (!primitives.size) return null
      const parts: Mesh[] = []
      for (let j = 0; j < primitives.size; j++) {
        const mesh = this.primitive(primitives.at(j))
        if (!mesh) return null
        parts.push(mesh)
      }
      library.push(parts)
    }
    const scene = new Scene()
    if (nodes.kind == JsonKind.Missing) {
      for (let i = 0; i < library.length; i++) {
        for (let j = 0; j < library[i].length; j++) scene.add(library[i][j])
      }
      return scene
    }
    const groups: Group[] = []
    const parents = new Int32Array(nodes.size)
    parents.fill(-1)
    let draws = 0
    for (let i = 0; i < nodes.size; i++) {
      const node = nodes.at(i),
        group = new Group()
      if (node.kind != JsonKind.Object || !this.transform(node, group)) return null
      groups.push(group)
      const ref = node.child("mesh")
      if (ref.kind != JsonKind.Missing) {
        const id = ref.integer()
        if (id < 0 || id >= library.length) return null
        const parts = library[id]
        draws += parts.length
        if (draws > 1024) return null
        for (let j = 0; j < parts.length; j++) group.add(new Mesh(parts[j].geometry, parts[j].material))
      }
      const children = node.child("children")
      for (let j = 0; j < children.size; j++) {
        const id = children.at(j).integer()
        if (id < 0 || id >= nodes.size || parents[id] != -1) return null
        parents[id] = i
      }
    }
    // Validate every parent chain before linking any potentially cyclic input.
    for (let i = 0; i < nodes.size; i++) {
      let depth = 0
      for (let id = parents[i]; id >= 0; id = parents[id]) if (++depth > 64) return null
    }
    for (let i = 0; i < nodes.size; i++) if (parents[i] >= 0) groups[parents[i]].add(groups[i])
    const scenes = this.json.child("scenes")
    if (scenes.kind == JsonKind.Missing) {
      for (let i = 0; i < nodes.size; i++) if (parents[i] == -1) scene.add(groups[i])
    } else {
      const selected = scenes.at(this.json.child("scene").integer(0))
      if (selected.kind != JsonKind.Object) return null
      scene.name = selected.child("name").text
      const roots = selected.child("nodes")
      for (let i = 0; i < roots.size; i++) {
        const id = roots.at(i).integer()
        if (id < 0 || id >= nodes.size || parents[id] != -1 || groups[id].parent) return null
        scene.add(groups[id])
      }
    }
    return scene
  }
}

export class GLTF {
  constructor(public scene: Scene) {}
}

export class GLTFLoader {
  // A single GLB 2.0 buffer. Offsets below are relative to the supplied view,
  // including when the caller passes a subarray from a larger resource.
  parse(bytes: Uint8Array): GLTF | null {
    const n = bytes.length
    if (n < 28 || n > 8 * 1024 * 1024) return null
    const view = new DataView(bytes.buffer, bytes.byteOffset, n)
    if (
      view.getUint32(0, true) != 0x46546c67 ||
      view.getUint32(4, true) != 2 ||
      view.getInt32(8, true) != n ||
      view.getUint32(16, true) != 0x4e4f534a
    )
      return null
    const length = view.getInt32(12, true)
    if (length < 4 || length > 262144 || length % 4 != 0 || length > n - 28) return null
    const next = 20 + length,
      size = view.getInt32(next, true)
    if (view.getUint32(next + 4, true) != 0x004e4942 || size != n - next - 8 || size % 4 != 0) return null
    const reader = new ManifestReader(String.UTF8.decode(bytes.slice(20, next).buffer))
    const json = reader.read()
    if (!json) return null
    const buffers = json.child("buffers"),
      buffer = buffers.at(0)
    const used = buffer.child("byteLength").integer()
    if (
      buffers.size != 1 ||
      buffer.child("uri").kind != JsonKind.Missing ||
      used <= 0 ||
      used > size ||
      size - used > 3
    )
      return null
    const data = new DataView(bytes.buffer, bytes.byteOffset + next + 8, used)
    const scene = new GlbDocument(json, data).build()
    return scene ? new GLTF(scene) : null
  }
}
