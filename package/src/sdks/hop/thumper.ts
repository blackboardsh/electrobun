import { Frame } from "electrobun/thunder"

export class Vector3 {
  constructor(public x: f32 = 0, public y: f32 = 0, public z: f32 = 0) {}
  set(x: f32, y: f32, z: f32): void {
    this.x = x
    this.y = y
    this.z = z
  }
}

export class BufferGeometry {
  positions: Vector3[] = []
  indices: i32[] = []
}

export class BoxGeometry extends BufferGeometry {
  constructor(width: f32 = 1, height: f32 = 1, depth: f32 = 1) {
    super()
    for (let i = 0; i < 8; i++) {
      this.positions.push(new Vector3(
        (i & 1 ? width : -width) / 2,
        (i & 2 ? height : -height) / 2,
        (i & 4 ? depth : -depth) / 2
      ))
    }
    this.indices = [
      0,2,3, 0,3,1, 4,5,7, 4,7,6,
      0,4,6, 0,6,2, 1,3,7, 1,7,5,
      0,1,5, 0,5,4, 2,6,7, 2,7,3
    ]
  }
}

export class MeshBasicMaterial {
  doubleSided: bool = false
  faceColors: u32[] = []
  constructor(public color: u32 = 0xffffff) {}
}

export class Mesh {
  position: Vector3 = new Vector3()
  rotation: Vector3 = new Vector3()
  scale: Vector3 = new Vector3(1, 1, 1)
  constructor(public geometry: BufferGeometry, public material: MeshBasicMaterial) {}
}

export class Scene {
  background: i32 = -1
  children: Mesh[] = []
  add(mesh: Mesh): void { this.children.push(mesh) }
  remove(mesh: Mesh): void {
    const index = this.children.indexOf(mesh)
    if (index >= 0) this.children.splice(index, 1)
  }
}

// Looks down -Z, with WebGPU/Metal depth range [0,w].
export class PerspectiveCamera {
  position: Vector3 = new Vector3()
  constructor(public fov: f32, public aspect: f32, public near: f32, public far: f32) {}
}

export class Renderer {
  private frame: Frame = new Frame()
  render(scene: Scene, camera: PerspectiveCamera): void {
    if (scene.background >= 0) {
      // One oversized triangle covers the viewport behind all scene geometry.
      const color = u32(scene.background)
      this.frame.vertex(-1, -1, 0.99999994, 1, color)
      this.frame.vertex(3, -1, 0.99999994, 1, color)
      this.frame.vertex(-1, 3, 0.99999994, 1, color)
    }
    const f: f32 = 1 / Mathf.tan(camera.fov * Mathf.PI / 360)
    const depth = camera.far / (camera.far - camera.near)
    for (let m = 0; m < scene.children.length; m++) {
      const mesh = scene.children[m]
      const r = mesh.rotation
      const cx = Mathf.cos(r.x), sx = Mathf.sin(r.x)
      const cy = Mathf.cos(r.y), sy = Mathf.sin(r.y)
      const cz = Mathf.cos(r.z), sz = Mathf.sin(r.z)
      const geo = mesh.geometry
      const colors = mesh.material.faceColors
      for (let i = 0; i < geo.indices.length; i++) {
        const v = geo.positions[geo.indices[i]]
        const x = v.x * mesh.scale.x, y = v.y * mesh.scale.y, z = v.z * mesh.scale.z
        const a = cz*x - sz*y, b = sz*x + cz*y
        const u = cy*a + sy*z, c = cy*z - sy*a
        const px = u + mesh.position.x - camera.position.x
        const py = cx*b - sx*c + mesh.position.y - camera.position.y
        const w = camera.position.z - mesh.position.z - (sx*b + cx*c)
        this.frame.vertex(px*f/camera.aspect, py*f, (w-camera.near)*depth, w,
          i/6 < colors.length ? colors[i/6] : mesh.material.color)
        if (i%3 == 2 && !mesh.material.doubleSided) this.frame.cullBackFace()
      }
    }
    this.frame.present()
  }
}
