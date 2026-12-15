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
