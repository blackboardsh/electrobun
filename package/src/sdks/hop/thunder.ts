// Thunder v1. One submission per frame, triangle list in homogeneous clip
// coordinates. Each vertex has seven f32 lanes (x,y,z,w,r,g,b).
@external("hop", "submit")
declare function submit(ptr: usize, vertices: i32): void

export class Frame {
  private data: Float32Array = new Float32Array(7 * 48)
  private used: i32 = 0

  vertex(x: f32, y: f32, z: f32, w: f32, color: u32): void {
    if (this.used == this.data.length) {
      assert(this.used < 7 * 49152)
      const next = new Float32Array(this.used * 2)
      next.set(this.data)
      this.data = next
    }
    const a = this.data
    let i = this.used
    a[i++] = x
    a[i++] = y
    a[i++] = z
    a[i++] = w
    a[i++] = f32(color >> 16 & 255) / 255
    a[i++] = f32(color >> 8 & 255) / 255
    a[i++] = f32(color & 255) / 255
    this.used = i
  }

  // Reject clockwise triangles in homogeneous coordinates. Retain triangles
  // crossing the eye plane so the GPU can clip them before rasterization.
  cullBackFace(): void {
    const a = this.data
    const i = this.used - 21
    assert(i >= 0 && this.used % 21 == 0)
    const j = i + 7, k = i + 14
    const w0 = a[i+3], w1 = a[j+3], w2 = a[k+3]
    if (w0 <= 0 || w1 <= 0 || w2 <= 0) return
    const x = a[i]/w0, y = a[i+1]/w0
    const area = (a[j]/w1-x)*(a[k+1]/w2-y) - (a[k]/w2-x)*(a[j+1]/w1-y)
    if (area <= 0) this.used = i
  }

  present(): void {
    assert(this.used % 21 == 0)
    submit(this.data.dataStart, this.used / 7)
    this.used = 0
  }
}

// Thunder v2. Upload immutable geometry and textures lazily on first use.
// Later frames transfer only the draw records (48 floats per object).
@external("hop", "resource")
declare function resource(kind: i32, data: usize, count: i32, indices: usize, length: i32): i32
@external("hop", "indexed")
declare function indexed(data: usize, count: i32, background: i32): void

export class IndexedGeometry {
  private id: i32 = 0
  // Interleaved xyz, linear RGB, normal xyz and UV, in that order.
  constructor(public vertices: Float32Array, public indices: Uint32Array) {
    assert(vertices.length > 0 && vertices.length % 11 == 0 && vertices.length <= 65536 * 11)
    assert(indices.length > 0 && indices.length % 3 == 0 && indices.length <= 393216)
  }
  handle(): i32 {
    if (this.id == 0) {
      this.id = resource(0, this.vertices.dataStart, this.vertices.length / 11, this.indices.dataStart, this.indices.length)
      assert(this.id > 0)
    }
    return this.id
  }
  dispose(): void {
    if (this.id) resource(this.id, 0, 0, 0, 0)
    this.id = 0
  }
}

export class Texture {
  private id: i32 = 0
  // RGBA8, row-major, top left origin. The opaque pass uses RGB.
  constructor(public width: i32, public height: i32, public rgba: Uint8Array) {
    assert(width > 0 && width <= 2048 && height > 0 && height <= 2048)
    assert(rgba.length == width * height * 4)
  }
  handle(): i32 {
    if (this.id == 0) {
      assert(this.rgba.length == this.width * this.height * 4)
      this.id = resource(-1, this.rgba.dataStart, this.width, 0, this.height)
      assert(this.id > 0)
    }
    return this.id
  }
  dispose(): void {
    if (this.id) resource(this.id, 0, 0, 0, 0)
    this.id = 0
  }
}

export class RenderPass {
  private data: Float32Array = new Float32Array(48 * 4)
  private used: i32 = 0
  constructor(public background: i32 = -1) {}

  // Matrices are column-major. A light contains the world-space direction
  // toward the light, ambient RGB and directional RGB (three floats each).
  draw(geometry: IndexedGeometry, mvp: Float32Array, color: u32 = 0xffffff,
       doubleSided: bool = false, normalMatrix: Float32Array | null = null,
       light: Float32Array | null = null, texture: Texture | null = null,
       opacity: f32 = 1, transparent: bool = false, showNormals: bool = false): void {
    assert(mvp.length == 16)
    if (normalMatrix) assert(normalMatrix.length == 9)
    if (light) assert(light.length == 9)
    if (this.used == this.data.length) {
      assert(this.used < 1024 * 48)
      const next = new Float32Array(this.used * 2)
      next.set(this.data)
      this.data = next
    }
    const a = this.data
    const p = this.used
    a.set(mvp, p)
    for (let k = 0; k < 9; k++) {
      const lane = k + k / 3
      a[p + 16 + lane] = normalMatrix ? normalMatrix[k] : (k % 4 == 0 ? 1 : 0)
      a[p + 28 + lane] = light ? light[k] : (k >= 3 && k < 6 ? 1 : 0)
    }
    a[p+19] = showNormals ? 1 : 0
    a[p+31] = Mathf.min(1, Mathf.max(0, opacity))
    a[p+35] = transparent || opacity < 1 ? 1 : 0
    a[p+40] = f32(color >> 16 & 255) / 255
    a[p+41] = f32(color >> 8 & 255) / 255
    a[p+42] = f32(color & 255) / 255
    a[p+44] = f32(geometry.handle())
    a[p+45] = texture ? f32(texture.handle()) : 0
    a[p+46] = doubleSided ? 1 : 0
    this.used += 48
  }

  present(): void {
    indexed(this.data.dataStart, this.used / 48, this.background)
    this.used = 0
  }
}

// Read the same input snapshot throughout a frame. Coordinates span -1 to 1
// over the view, +Y up. A captured pointer may move outside the view.
@external("hop", "input")
declare function sample(channel: i32): i32
export function pointerX(): f32 { return reinterpret<f32>(sample(0)) }
export function pointerY(): f32 { return reinterpret<f32>(sample(1)) }
export enum Key { Left = 1, Right = 2, Up = 4, Down = 8, Space = 16,
  W = 32, A = 64, S = 128, D = 256, Q = 512, E = 1024, Shift = 2048,
  O = 4096, L = 8192, G = 16384, R = 32768, N = 65536 }
// Additional input for interactive fullscreen passes in the browser.
export function wheelDelta(): f32 { return reinterpret<f32>(sample(8)) }
export function secondaryDown(): bool { return sample(9) != 0 }
export function keyDown(key: Key): bool { return (sample(2) & i32(key)) != 0 }
// Logical dimensions of this GPU view, independent of the backing scale.
export function surfaceWidth(): f32 { return reinterpret<f32>(sample(3)) }
export function surfaceHeight(): f32 { return reinterpret<f32>(sample(4)) }

// Programmable fullscreen passes for the browser renderer. Slots 0–7 are
// texture units. Render target -1 selects the surface. Each pass
// draws a fullscreen triangle or successive groups of four volume slices.
@external("hop","pass")
declare function encode(op: i32, slot: i32, ptr: usize, len: i32, a: f32, b: f32, c: f32, d: f32): void
export function prefersReducedMotion(): bool {
  return sample(5) != 0
}
export function pixelWidth(): f32 {
  return reinterpret<f32>(sample(6))
}
export function pixelHeight(): f32 {
  return reinterpret<f32>(sample(7))
}
export namespace Pass {
  // The same native Wasm can carry Metal, SPIR-V and HLSL.
  export function usesHlsl(): bool { return reinterpret<f32>(sample(10)) == 2 }
  export function usesSpirv(): bool { return reinterpret<f32>(sample(10)) == 1 }
  export function program(slot: i32, fragment: string): void {
    encode(0, slot, changetype<usize>(fragment), fragment.length, 0, 0, 0, 0)
  }
  // The storage format is R8, RG8 or RGBA8. wrap 0 clamps, 1 repeats,
  // 2 mirrors the horizontal axes. Renderable volumes include mip levels.
  export function volume(
    slot: i32,
    w: i32,
    h: i32,
    depth: i32,
    channels: i32,
    wrap: i32 = 0,
    data: Uint8Array | null = null,
  ): void {
    encode(
      1,
      slot,
      data ? data.dataStart : 0,
      data ? data.length : 0,
      f32(w),
      f32(h),
      f32(depth),
      f32(channels + wrap * 8),
    )
  }
  export function target(slot: i32): void {
    encode(2, slot, 0, 0, 0, 0, 0, 0)
  }
  export function uniform(name: string, x: f32, y: f32 = 0, z: f32 = 0, w: f32 = 0): void {
    encode(3, 0, changetype<usize>(name), name.length, x, y, z, w)
  }
  export function draw(program: i32, output: i32 = -1): void {
    encode(4, program, 0, 0, f32(output), 0, 0, 0)
  }
  // Custom point shaders can use gl_VertexID and gl_InstanceID. Attribute
  // widths and interleaved stride are expressed in floats, not bytes.
  export function pointProgram(slot:i32, vertex:string, fragment:string):void {
    encode(6,slot,changetype<usize>(vertex),vertex.length,0,0,0,0)
    program(slot,fragment)
  }
  export function instances(slot:i32,data:Float32Array,stride:i32,first:i32,second:i32=0):void {
    encode(7,slot,data.dataStart,data.byteLength,f32(stride),f32(first),f32(second),0)
  }
  export function additivePoints(program:i32,output:i32,source:i32,points:i32,count:i32):void {
    encode(4,program,0,0,f32(output),f32(points),f32(count),f32(source))
  }
  export function present(): void {
    encode(5, 0, 0, 0, 0, 0, 0, 0)
  }
}

// Native-only, experimental WGSL compute queries. One scene per runner.
// The browser and UI-only runner expose no ray capability.
@external("hop","rayCreate")
declare function createRays(xyz:usize, count:i32, indices:usize, elements:i32, source:usize, length:i32):i32
@external("hop","rayCommand")
declare function rays(handle:i32, op:i32, ptr:usize, size:i32):i32

export enum RayBackend { None, CPU, Metal, MetalApple9, Vulkan, DirectX12 }

// Portable batches use eight floats per input and overwrite them with hits.
// Call backend() after tracing to detect fallback during dispatch.
export class RayBatch {
  private constructor(private id:i32) {}
  static supported():bool { return rays(0,7,0,0)!=0 }
  static create(xyz:Float32Array, indices:Uint32Array):RayBatch|null {
    if (!RayBatch.supported() || xyz.length%3 || indices.length%3) return null
    const id = createRays(xyz.dataStart,xyz.length/3,indices.dataStart,indices.length,0,0)
    return id ? new RayBatch(id) : null
  }
  backend():RayBackend { return <RayBackend>rays(this.id,9,0,0) }
  instances(transforms:Float32Array):bool {
    return rays(this.id,3,transforms.dataStart,transforms.byteLength)!=0
  }
  trace(io:Float32Array):bool {
    return rays(this.id,8,io.dataStart,io.byteLength)!=0
  }
  dispose():void {
    if (this.id) rays(this.id,1,0,0)
    this.id = 0
  }
}

export class RayScene {
  private constructor(private id:i32) {}
  static supported():bool { return rays(0,0,0,0)!=0 }
  static backend():RayBackend { return <RayBackend>rays(0,10,0,0) }

  static create(xyz:Float32Array, indices:Uint32Array, metal:string):RayScene|null {
    if (!metal.length || !RayScene.supported() || xyz.length%3 || indices.length%3) return null
    const bytes = String.UTF8.encode(metal)
    const handle = createRays(xyz.dataStart, xyz.length/3, indices.dataStart, indices.length,
                              changetype<usize>(bytes), bytes.byteLength)
    return handle ? new RayScene(handle) : null
  }

  // Twelve floats per column-major affine transform. Replaces the TLAS.
  instances(transforms:Float32Array):bool {
    return rays(this.id,3,transforms.dataStart,transforms.byteLength)!=0
  }
  write(buffer:ArrayBuffer):bool { return rays(this.id,4,changetype<usize>(buffer),buffer.byteLength)!=0 }
  dispatch(threads:i32):bool { return rays(this.id,2,0,threads)!=0 }
  // Present packed xyzwrgb triangles from storage during frame(), without readback.
  present(vertices:i32):bool { return rays(this.id,6,0,vertices)!=0 }
  read(buffer:ArrayBuffer):bool { return rays(this.id,5,changetype<usize>(buffer),buffer.byteLength)!=0 }
  dispose():void {
    if (this.id) rays(this.id,1,0,0)
    this.id = 0
  }
}
