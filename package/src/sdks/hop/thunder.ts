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

  present(): void {
    assert(this.used % 21 == 0)
    submit(this.data.dataStart, this.used / 7)
    this.used = 0
  }
}
